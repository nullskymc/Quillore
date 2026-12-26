import { TextField } from "@radix-ui/themes"
import { useEffect, useMemo, useRef, useState } from "preact/hooks"
import { AccessibleIconButton } from "./a11y/AccessibleIconButton"
import { hasClosingOccludingOverlay } from "./useAnimatedPresence"
import {
  highlightColor,
  highlightMode,
  loadAnnotations,
  materializeAttachment,
  parseDownloadEvent,
} from "../annotations-state"
import {
  bridgeAvailable,
  callBridge,
  setAnnotationsChangedListener,
  setAttachmentDownloadListener,
  setPdfErrorListener,
  setPdfStateListener,
  vaultRevision,
} from "../bridge"
import { editModalOpen } from "../edit-state"
import { t } from "../i18n"
import { attachmentKind, availability, availabilityLabel, primaryPdf } from "../library"
import { ANNOUNCE_DEBOUNCE_MS, announcePolite } from "../live-announcer"
import {
  commandPaletteOpen,
  conflictsModalOpen,
  DEFAULT_STUDIO_PDF_STATE,
  externalDragActive,
  focusedChildKey,
  isCompanionDrawerOpen,
  isCompanionVisible,
  outlineSidebarOpen,
  pendingAnnotationKey,
  readerPage,
  setOutlineSidebarOpen,
  settingsOpen,
  studioFindOpen,
  studioPdfState,
} from "../state"
import type { Attachment, LibraryItem, PaperTone, PdfDisplayMode, PdfFindResult, PdfOpenResult, PdfOutlineNode, PdfStateEvent, PdfZoomMode } from "../types"
import { activePdfController, getPdfController, invokePdfController } from "../lib/pdfController"
import { hasBlockingOverlay } from "../lib/blocking-overlay"
import { selectPdfRenderMode } from "../lib/pdfMode"
import { annotations } from "../annotations-state"
import type { PdfJsStage as PdfJsStageComponent } from "./PdfJsStage"
import { PaneErrorBoundary, PaneErrorFallback } from "./PaneErrorBoundary"
import { DownloadPanel } from "./Annotations"
import { contextMenuOpen } from "./ContextMenu"
import { ChevronIcon, ChevronLeftIcon, ChevronRightIcon, CloseIcon, SearchIcon } from "./Icons"
import "./reader-inspector.css"

type Phase = "loading" | "ready" | "error" | "downloading" | "download-failed" | "unavailable"

function chosenPdf(item: LibraryItem): Attachment | null {
  const focused = focusedChildKey.value
  if (focused) {
    const match = item.attachments.find((attachment) => attachment.key === focused && attachmentKind(attachment) === "pdf")
    if (match) return match
  }
  return primaryPdf(item)
}

function downloadDemo(): "progress" | "failed" | null {
  if (!import.meta.env?.DEV) return null
  const demo = new URLSearchParams(window.location.search).get("demo")
  if (demo === "download") return "progress"
  if (demo === "download-failed") return "failed"
  return null
}

function resolveZoomMode(rawMode: unknown, rawFit: unknown): PdfZoomMode {
  if (rawMode === "fit-width" || rawMode === "fit-page" || rawMode === "manual") return rawMode
  return rawFit === true ? "fit-width" : "manual"
}

function resolvePaperTone(raw: unknown): PaperTone {
  if (raw === "pureWhite" || raw === "warmMatte" || raw === "smartDark") return raw
  return "warmMatte"
}

function resolveDisplayMode(raw: unknown): PdfDisplayMode {
  return raw === "twoUp" ? "twoUp" : "single"
}

function parseStateEvent(payload: unknown): PdfStateEvent | null {
  if (!payload || typeof payload !== "object") return null
  const record = payload as Record<string, unknown>
  const currentPage = Number(record.currentPage)
  const pageCount = Number(record.pageCount)
  const scale = Number(record.scale)
  if (!Number.isFinite(currentPage) || !Number.isFinite(pageCount) || !Number.isFinite(scale)) return null
  const zoomMode = resolveZoomMode(record.zoomMode, record.fitMode)
  return {
    currentPage: Math.max(1, Math.trunc(currentPage)),
    pageCount: Math.max(0, Math.trunc(pageCount)),
    scale: Math.max(0.1, scale),
    fitMode: record.fitMode === true || zoomMode !== "manual",
    zoomMode,
    canGoBack: record.canGoBack === true,
    canGoForward: record.canGoForward === true,
    autoCrop: record.autoCrop === true,
    paperTone: resolvePaperTone(record.paperTone),
    displayMode: resolveDisplayMode(record.displayMode),
    areaSelectMode: record.areaSelectMode === true,
    rotation: typeof record.rotation === "number" && Number.isFinite(record.rotation) ? Math.trunc(record.rotation) : 0,
  }
}

function parseOutlineNode(raw: unknown): PdfOutlineNode | null {
  if (!raw || typeof raw !== "object") return null
  const record = raw as Record<string, unknown>
  const title = typeof record.title === "string" ? record.title.trim() : ""
  if (!title) return null
  const rawPage = record.page
  const page = typeof rawPage === "number" && Number.isFinite(rawPage) ? Math.max(1, Math.trunc(rawPage)) : null
  const children = Array.isArray(record.children)
    ? record.children.map(parseOutlineNode).filter((node): node is PdfOutlineNode => node !== null)
    : []
  return { title, page, children }
}

function parseOutlineResult(payload: unknown): PdfOutlineNode[] {
  if (!payload || typeof payload !== "object") return []
  const items = (payload as { items?: unknown }).items
  if (!Array.isArray(items)) return []
  return items.map(parseOutlineNode).filter((node): node is PdfOutlineNode => node !== null)
}

function activeOutlinePath(nodes: PdfOutlineNode[], currentPage: number, prefix = ""): string | null {
  let active: string | null = null
  nodes.forEach((node, index) => {
    const path = prefix ? `${prefix}.${index}` : String(index)
    if (node.page !== null && node.page <= currentPage) active = path
    if (node.children.length > 0) {
      const childActive = activeOutlinePath(node.children, currentPage, path)
      if (childActive) active = childActive
    }
  })
  return active
}

function OutlineBranch({
  nodes,
  depth,
  prefix,
  activePath,
  collapsed,
  onToggle,
  onGoToPage,
}: {
  nodes: PdfOutlineNode[]
  depth: number
  prefix: string
  activePath: string | null
  collapsed: Set<string>
  onToggle: (path: string) => void
  onGoToPage: (page: number) => void
}) {
  const indent = Math.min(depth, 5) * 12
  return (
    <ul className="pdf-outline-list">
      {nodes.map((node, index) => {
        const path = prefix ? `${prefix}.${index}` : String(index)
        const hasChildren = node.children.length > 0
        const isCollapsed = collapsed.has(path)
        const isActive = activePath === path
        return (
          <li key={path}>
            <div className="pdf-outline-row" style={{ paddingLeft: `${indent}px` }}>
              {hasChildren ? (
                <button
                  type="button"
                  className="pdf-outline-toggle"
                  aria-label={isCollapsed ? t("expandSuboutline") : t("collapseSuboutline")}
                  aria-expanded={!isCollapsed}
                  onClick={() => onToggle(path)}
                >
                  <ChevronIcon open={!isCollapsed} size={11} />
                </button>
              ) : (
                <span className="pdf-outline-spacer" aria-hidden="true" />
              )}
              <button
                type="button"
                className={isActive ? "pdf-outline-btn active" : "pdf-outline-btn"}
                title={node.title}
                disabled={node.page === null}
                onClick={() => {
                  if (node.page !== null) onGoToPage(node.page)
                }}
              >
                <span className="pdf-outline-label">{node.title}</span>
                {node.page !== null ? <span className="pdf-outline-page">{node.page}</span> : null}
              </button>
            </div>
            {hasChildren && !isCollapsed ? (
              <OutlineBranch
                nodes={node.children}
                depth={depth + 1}
                prefix={path}
                activePath={activePath}
                collapsed={collapsed}
                onToggle={onToggle}
                onGoToPage={onGoToPage}
              />
            ) : null}
          </li>
        )
      })}
    </ul>
  )
}

function OutlineSidebar({
  attachmentKey,
  items,
  loading,
  currentPage,
  onGoToPage,
}: {
  attachmentKey: string
  items: PdfOutlineNode[]
  loading: boolean
  currentPage: number
  onGoToPage: (page: number) => void
}) {
  const [collapsed, setCollapsed] = useState<Set<string>>(() => new Set())

  useEffect(() => {
    setCollapsed(new Set())
  }, [attachmentKey])

  const activePath = useMemo(() => activeOutlinePath(items, currentPage), [items, currentPage])

  const togglePath = (path: string) => {
    setCollapsed((previous) => {
      const next = new Set(previous)
      if (next.has(path)) next.delete(path)
      else next.add(path)
      return next
    })
  }

  return (
    <aside className="pdf-outline-sidebar" aria-label={t("docOutlineAria")}>
      <div className="pdf-outline-head">
        <span className="pdf-outline-title">{t("outline")}</span>
      </div>
      <div className="pdf-outline-scroll">
        {loading ? (
          <p className="pdf-outline-empty">{t("loadingOutline")}</p>
        ) : items.length === 0 ? (
          <p className="pdf-outline-empty">{t("noOutlineInPdf")}</p>
        ) : (
          <OutlineBranch
            nodes={items}
            depth={0}
            prefix=""
            activePath={activePath}
            collapsed={collapsed}
            onToggle={togglePath}
            onGoToPage={onGoToPage}
          />
        )}
      </div>
    </aside>
  )
}

export function isPdfFindBlocked(): boolean {
  return (
    hasBlockingOverlay() ||
    contextMenuOpen.value ||
    externalDragActive.value !== null ||
    isCompanionDrawerOpen() ||
    hasClosingOccludingOverlay.value
  )
}

export function PdfView({
  item,
  initialPage = null,
}: {
  item: LibraryItem
  initialPage?: number | null
}) {
  const attachment = chosenPdf(item)
  const stageSlotRef = useRef<HTMLDivElement>(null)
  const [outline, setOutline] = useState<PdfOutlineNode[]>([])
  const [outlineLoading, setOutlineLoading] = useState(false)
  const [phase, setPhase] = useState<Phase>("loading")
  const [message, setMessage] = useState("")
  const [notice, setNotice] = useState("")
  const [progress, setProgress] = useState({ completed: 0, total: 0 })
  const [reloadToken, setReloadToken] = useState(0)
  const [findText, setFindText] = useState("")
  const [findResult, setFindResult] = useState<PdfFindResult>({ query: "", total: 0, current: 0, page: null })
  const findInputRef = useRef<HTMLInputElement>(null)
  const pdfJsFindStepperRef = useRef<((direction: "next" | "prev") => void) | null>(null)
  const findRequestSeqRef = useRef(0)
  const demo = downloadDemo()
  const revision = vaultRevision.value
  const companionDrawer = isCompanionDrawerOpen()
  const occluded =
    settingsOpen.value ||
    editModalOpen.value ||
    commandPaletteOpen.value ||
    conflictsModalOpen.value ||
    contextMenuOpen.value ||
    externalDragActive.value !== null ||
    companionDrawer ||
    hasClosingOccludingOverlay.value
  const findOpen = studioFindOpen.value
  const outlineOpen = outlineSidebarOpen.value
  const companion = isCompanionVisible()
  const selecting = highlightMode.value
  const color = highlightColor.value
  const nativeAvailable = bridgeAvailable()
  const usePdfJs = selectPdfRenderMode({ nativeBridgeAvailable: nativeAvailable }) === "pdfjs"
  const nativePdfActive = nativeAvailable && !usePdfJs
  const activeController = activePdfController.value ?? getPdfController({ nativeBridgeAvailable: nativeAvailable })
  const [PdfJsStageMod, setPdfJsStageMod] = useState<typeof PdfJsStageComponent | null>(null)
  const [pdfJsLoadError, setPdfJsLoadError] = useState<unknown | null>(null)
  const [pdfJsImportAttempt, setPdfJsImportAttempt] = useState(0)
  const materializedKeysRef = useRef<Set<string>>(new Set())
  const current = studioPdfState.value.currentPage

  useEffect(() => {
    if (!usePdfJs || PdfJsStageMod || pdfJsLoadError) return
    let cancelled = false
    void import("./PdfJsStage")
      .then((m) => {
        if (!cancelled) {
          setPdfJsLoadError(null)
          setPdfJsStageMod(() => m.PdfJsStage)
        }
      })
      .catch((error: unknown) => {
        if (cancelled) return
        console.error("[Quillore ErrorBoundary:PdfJsStage] Failed to load PdfJsStage", error)
        setPdfJsLoadError(error)
      })
    return () => {
      cancelled = true
    }
  }, [usePdfJs, PdfJsStageMod, pdfJsLoadError, pdfJsImportAttempt])

  useEffect(() => {
    setPdfStateListener((payload) => {
      const next = parseStateEvent(payload)
      if (!next) return
      studioPdfState.value = { ...next, phase: "ready" }
    })
    setPdfErrorListener((payload) => {
      if (!payload || typeof payload !== "object") return
      const text = (payload as { message?: unknown }).message
      if (typeof text === "string" && text.trim()) {
        setNotice(text)
      }
    })
    return () => {
      setPdfStateListener(() => {})
      setPdfErrorListener(() => {})
      studioPdfState.value = DEFAULT_STUDIO_PDF_STATE
    }
  }, [])

  useEffect(() => {
    if (!attachment) return
    void loadAnnotations(attachment.key)
    if (nativePdfActive && phase === "ready") {
      void callBridge("pdf.syncAnnotations").catch(() => undefined)
    }
  }, [attachment?.key, revision])

  useEffect(() => {
    if (!attachment) return
    setAnnotationsChangedListener((payload) => {
      if (!payload || typeof payload !== "object") return
      const key = (payload as { attachmentKey?: unknown }).attachmentKey
      if (key === attachment.key) {
        void loadAnnotations(attachment.key)
      }
    })
    return () => setAnnotationsChangedListener(() => {})
  }, [attachment?.key])

  useEffect(() => {
    if (!attachment || demo) return
    let cancelled = false

    const runMaterialize = async (onComplete: () => void) => {
      setPhase("downloading")
      studioPdfState.value = { ...DEFAULT_STUDIO_PDF_STATE, phase: "downloading" }
      setProgress({ completed: 0, total: 0 })
      let failure = ""
      setAttachmentDownloadListener((payload) => {
        const event = parseDownloadEvent(payload)
        if (!event || event.attachmentKey !== attachment.key) return
        setProgress({ completed: event.bytesCompleted, total: event.totalBytes })
        if (event.state === "failed") failure = event.message || t("downloadFailed")
      })
      try {
        await materializeAttachment(attachment.key)
        if (cancelled) return
        materializedKeysRef.current.add(attachment.key)
        onComplete()
      } catch (error) {
        if (cancelled) return
        setMessage(failure || (error instanceof Error ? error.message : t("downloadFailed")))
        setPhase("download-failed")
        studioPdfState.value = { ...DEFAULT_STUDIO_PDF_STATE, phase: "download-failed" }
      } finally {
        setAttachmentDownloadListener(() => {})
      }
    }

    if (usePdfJs) {
      const state = availability(attachment)
      if (state === "local" || materializedKeysRef.current.has(attachment.key)) {
        setPhase("ready")
        return
      }
      if (state === "missing") {
        setPhase("unavailable")
        studioPdfState.value = { ...DEFAULT_STUDIO_PDF_STATE, phase: "unavailable" }
        return
      }
      setMessage("")
      setNotice("")
      void runMaterialize(() => {
        setPhase("ready")
      })
      return () => {
        cancelled = true
      }
    }

    if (!nativeAvailable) {
      setPhase("error")
      studioPdfState.value = { ...DEFAULT_STUDIO_PDF_STATE, phase: "error" }
      setMessage(t("pdfNeedsMacApp"))
      return
    }
    setPhase("loading")
    studioPdfState.value = { ...DEFAULT_STUDIO_PDF_STATE, phase: "loading" }
    setMessage("")
    setNotice("")
    setOutline([])

    void (async () => {
      try {
        const result = (await callBridge(
          "pdf.open",
          {
            attachmentKey: attachment.key,
            initialPage,
            highlightEnabled: highlightMode.value,
            highlightColor: highlightColor.value,
          },
          0,
        )) as PdfOpenResult
        if (cancelled) return

        if (result.status === "missing") {
          if (!result.downloadable) {
            setPhase("unavailable")
            studioPdfState.value = { ...DEFAULT_STUDIO_PDF_STATE, phase: "unavailable" }
            return
          }
          await runMaterialize(() => {
            setReloadToken((value) => value + 1)
          })
          return
        }

        if (result.status === "error") {
          setPhase("error")
          studioPdfState.value = { ...DEFAULT_STUDIO_PDF_STATE, phase: "error" }
          setMessage(result.message || t("cannotOpenPdf"))
          return
        }

        if (result.status === "ready") {
          const parsed = parseStateEvent(result)
          if (parsed) {
            studioPdfState.value = { ...parsed, phase: "ready" }
          } else {
            studioPdfState.value = {
              ...DEFAULT_STUDIO_PDF_STATE,
              pageCount: result.pageCount ?? 0,
              currentPage: result.currentPage ?? 1,
              scale: result.scale ?? 1,
              zoomMode: result.zoomMode ?? (result.fitMode === false ? "manual" : "fit-width"),
              displayMode: resolveDisplayMode(result.displayMode),
              phase: "ready",
            }
          }
          setPhase("ready")
        }
      } catch (error) {
        if (cancelled) return
        setPhase("error")
        studioPdfState.value = { ...DEFAULT_STUDIO_PDF_STATE, phase: "error" }
        setMessage(error instanceof Error ? error.message : t("cannotOpenPdf"))
      }
    })()

    return () => {
      cancelled = true
      void callBridge("pdf.close").catch(() => undefined)
    }
  }, [attachment?.key, reloadToken, demo, nativeAvailable, usePdfJs])

  useEffect(() => {
    if (!nativePdfActive || phase !== "ready" || !attachment) {
      setOutline([])
      setOutlineLoading(false)
      return
    }
    let cancelled = false
    setOutlineLoading(true)
    void (async () => {
      try {
        const result = await callBridge("pdf.outline")
        if (!cancelled) setOutline(parseOutlineResult(result))
      } catch {
        if (!cancelled) setOutline([])
      } finally {
        if (!cancelled) setOutlineLoading(false)
      }
    })()
    return () => {
      cancelled = true
    }
  }, [phase, attachment?.key, nativePdfActive])

  useEffect(() => {
    if (phase !== "ready" || !initialPage || !activeController) return
    // One-shot: consume the jump so a later reopen or the same deep link again
    // does not snap back to this page.
    readerPage.value = null
    void invokePdfController("goToPage", (ctrl) => ctrl.goToPage(initialPage))
  }, [initialPage, attachment?.key, phase, activeController])

  useEffect(() => {
    const annKey = pendingAnnotationKey.value
    if (phase !== "ready" || !annKey || !activeController) return
    pendingAnnotationKey.value = null
    void invokePdfController("focusAnnotation", (ctrl) => ctrl.focusAnnotation(annKey))
  }, [pendingAnnotationKey.value, attachment?.key, phase, activeController])

  useEffect(() => {
    const onOpenFind = () => {
      if (isPdfFindBlocked()) return
      studioFindOpen.value = true
      requestAnimationFrame(() => {
        if (isPdfFindBlocked()) return
        findInputRef.current?.focus()
        findInputRef.current?.select()
      })
    }
    window.addEventListener("quillore:pdf-find", onOpenFind)
    return () => window.removeEventListener("quillore:pdf-find", onOpenFind)
  }, [])

  useEffect(() => {
    findRequestSeqRef.current += 1
    studioFindOpen.value = false
    setFindText("")
    setFindResult({ query: "", total: 0, current: 0, page: null })
  }, [attachment?.key])

  useEffect(() => {
    if (!nativePdfActive || phase !== "ready" || !findOpen) {
      findRequestSeqRef.current += 1
      return
    }
    const q = findText.trim()
    if (!q) {
      findRequestSeqRef.current += 1
      setFindResult({ query: "", total: 0, current: 0, page: null })
      void callBridge("pdf.clearFind").catch(() => undefined)
      return
    }
    let cancelled = false
    const timer = window.setTimeout(() => {
      if (cancelled) return
      const seq = ++findRequestSeqRef.current
      void callBridge("pdf.find", { query: q })
        .then((res) => {
          if (cancelled || seq !== findRequestSeqRef.current) return
          if (res && typeof res === "object") {
            const r = res as Partial<PdfFindResult>
            setFindResult({
              query: typeof r.query === "string" ? r.query : q,
              total: typeof r.total === "number" ? r.total : 0,
              current: typeof r.current === "number" ? r.current : 0,
              page: typeof r.page === "number" ? r.page : null,
            })
          }
        })
        .catch(() => undefined)
    }, 140)
    return () => {
      cancelled = true
      findRequestSeqRef.current += 1
      window.clearTimeout(timer)
    }
  }, [findText, findOpen, phase, nativePdfActive])

  useEffect(() => {
    if (!nativePdfActive || !findOpen) return
    const q = findText.trim()
    if (!q || findResult.query !== q) return
    const message = findResult.total > 0 ? `${findResult.current} / ${findResult.total}` : t("findNoMatches")
    announcePolite(message, ANNOUNCE_DEBOUNCE_MS)
  }, [nativePdfActive, findOpen, findText, findResult])

  function stepFind(direction: "next" | "prev") {
    const q = findText.trim()
    if (!q) return
    if (usePdfJs) {
      pdfJsFindStepperRef.current?.(direction)
      return
    }
    if (!nativePdfActive || phase !== "ready" || !findOpen) return
    const seq = ++findRequestSeqRef.current
    void callBridge(direction === "next" ? "pdf.findNext" : "pdf.findPrevious")
      .then((res) => {
        if (seq !== findRequestSeqRef.current) return
        if (res && typeof res === "object") {
          const r = res as Partial<PdfFindResult>
          setFindResult({
            query: typeof r.query === "string" ? r.query : q,
            total: typeof r.total === "number" ? r.total : 0,
            current: typeof r.current === "number" ? r.current : 0,
            page: typeof r.page === "number" ? r.page : null,
          })
        }
      })
      .catch(() => undefined)
  }

  function closeFind() {
    findRequestSeqRef.current += 1
    studioFindOpen.value = false
    setFindText("")
    setFindResult({ query: "", total: 0, current: 0, page: null })
    if (nativePdfActive) {
      void callBridge("pdf.clearFind").catch(() => undefined)
    }
  }

  useEffect(() => {
    if (!nativePdfActive || phase !== "ready") return
    void callBridge("pdf.setHighlightStyle", { enabled: selecting, color }).catch(() => undefined)
  }, [selecting, color, phase, nativePdfActive])

  useEffect(() => {
    if (!nativePdfActive) return
    function syncLayout() {
      const slot = stageSlotRef.current
      if (phase !== "ready" || occluded || !slot) {
        void callBridge("pdf.layout", { visible: false }).catch(() => undefined)
        return
      }
      const rect = slot.getBoundingClientRect()
      if (rect.width < 10 || rect.height < 10) {
        void callBridge("pdf.layout", { visible: false }).catch(() => undefined)
        return
      }
      void callBridge("pdf.layout", {
        visible: true,
        x: rect.left,
        y: rect.top,
        width: rect.width,
        height: rect.height,
      }).catch(() => undefined)
    }

    const slot = stageSlotRef.current
    const observer = slot ? new ResizeObserver(syncLayout) : null
    if (slot && observer) observer.observe(slot)
    window.addEventListener("resize", syncLayout)
    const raf = window.requestAnimationFrame(syncLayout)
    syncLayout()

    return () => {
      window.cancelAnimationFrame(raf)
      window.removeEventListener("resize", syncLayout)
      observer?.disconnect()
    }
  }, [phase, occluded, outlineOpen, findOpen, companion, companionDrawer, attachment?.key, nativePdfActive])

  function goToPage(target: number) {
    const total = studioPdfState.value.pageCount
    if (total === 0) return
    const page = Math.min(total, Math.max(1, target))
    void invokePdfController("goToPage", (ctrl) => ctrl.goToPage(page))
  }

  if (!attachment) {
    return (
      <div className="pdf-status">
        <p>{t("noPdfInItem")}</p>
      </div>
    )
  }

  if (attachment.linkMode === "linked_url") {
    return (
      <div className="pdf-status">
        <p>{availabilityLabel("link")}</p>
        <p className="muted">{attachment.title}</p>
      </div>
    )
  }

  if (demo === "progress" || demo === "failed") {
    return (
      <div className="pdf-view">
        <DownloadPanel
          title={attachment.title || attachment.filename || "PDF"}
          phase={demo === "failed" ? "failed" : "downloading"}
          completed={7_728_640}
          total={18_400_000}
          message={t("connectionInterrupted")}
          onRetry={() => undefined}
        />
      </div>
    )
  }

  if (phase === "unavailable") {
    const state = availability(attachment)
    return (
      <div className="pdf-status">
        <p>{availabilityLabel(state === "local" ? "missing" : state)}</p>
        <p className="muted">{attachment.title}</p>
      </div>
    )
  }

  if (phase === "downloading" || phase === "download-failed") {
    return (
      <div className="pdf-view">
        <DownloadPanel
          title={attachment.title || attachment.filename || "PDF"}
          phase={phase === "download-failed" ? "failed" : "downloading"}
          completed={progress.completed}
          total={progress.total}
          message={message}
          onRetry={() => setReloadToken((value) => value + 1)}
        />
      </div>
    )
  }

  return (
    <div className="pdf-view">
      {notice ? (
        <div
          className="pdf-inline-notice"
          role="alert"
          onKeyDown={(event) => {
            if (event.key === "Escape") {
              event.preventDefault()
              event.stopPropagation()
              setNotice("")
            }
          }}
        >
          <span className="pdf-inline-notice-text">{notice}</span>
          <AccessibleIconButton
            size="1"
            variant="ghost"
            color="gray"
            className="pdf-inline-notice-close"
            label={t("close")}
            onClick={() => setNotice("")}
          >
            <CloseIcon size={12} />
          </AccessibleIconButton>
        </div>
      ) : null}
      {findOpen ? (
        <div className="pdf-find-bar" role="search">
          <TextField.Root
            ref={findInputRef}
            size="1"
            type="text"
            className="pdf-find-field"
            aria-label={t("findInPdfLabel")}
            placeholder={t("findPlaceholder")}
            value={findText}
            spellcheck={false}
            onInput={(event) => setFindText((event.currentTarget as HTMLInputElement).value)}
            onKeyDown={(event) => {
              if (event.key === "Escape") {
                event.preventDefault()
                closeFind()
              } else if (event.key === "Enter") {
                event.preventDefault()
                stepFind(event.shiftKey ? "prev" : "next")
              }
            }}
          >
            <TextField.Slot>
              <SearchIcon size={13} />
            </TextField.Slot>
          </TextField.Root>
          <span className="pdf-find-count">
            {findText.trim()
              ? findResult.total > 0
                ? `${findResult.current} / ${findResult.total}`
                : t("findNoMatches")
              : ""}
          </span>
          <AccessibleIconButton
            size="1"
            variant="ghost"
            color="gray"
            label={t("findPrev")}
            disabled={findResult.total === 0}
            onClick={() => stepFind("prev")}
          >
            <ChevronLeftIcon size={13} />
          </AccessibleIconButton>
          <AccessibleIconButton
            size="1"
            variant="ghost"
            color="gray"
            label={t("findNext")}
            disabled={findResult.total === 0}
            onClick={() => stepFind("next")}
          >
            <ChevronRightIcon size={13} />
          </AccessibleIconButton>
          <AccessibleIconButton
            size="1"
            variant="ghost"
            color="gray"
            label={t("findClose")}
            onClick={closeFind}
          >
            <CloseIcon size={12} />
          </AccessibleIconButton>
        </div>
      ) : null}
      <div className="pdf-body">
        {!usePdfJs && phase === "ready" && outlineOpen ? (
          <OutlineSidebar
            attachmentKey={attachment.key}
            items={outline}
            loading={outlineLoading}
            currentPage={current}
            onGoToPage={goToPage}
          />
        ) : null}
        {usePdfJs ? (
          phase !== "ready" ? (
            <div className="pdf-status-inline" role="status" aria-live="polite">{t("openingPdf")}</div>
          ) : pdfJsLoadError ? (
            <PaneErrorFallback
              paneName="PdfJsStage"
              title={t("errorBoundaryPdfLoadTitle")}
              description={t("errorBoundaryPdfLoadMessage")}
              error={pdfJsLoadError}
              onRetry={() => {
                setPdfJsLoadError(null)
                setPdfJsImportAttempt((attempt) => attempt + 1)
              }}
            />
          ) : PdfJsStageMod ? (
            <PaneErrorBoundary key={attachment.key} paneName="PdfJsStage">
              <PdfJsStageMod
                attachmentKey={attachment.key}
                parentItemKey={item.key}
                initialPage={initialPage ?? readerPage.value ?? 1}
                scale={studioPdfState.value.scale}
                findQuery={findOpen ? findText : ""}
                annotations={annotations.value}
                highlightColor={color}
                outlineOpen={outlineOpen}
                onOutlineOpenChange={setOutlineSidebarOpen}
                onStateChange={(next) => {
                  studioPdfState.value = { ...next, phase: "ready" }
                }}
                onFindResult={setFindResult}
                onRegisterFindStepper={(stepper) => {
                  pdfJsFindStepperRef.current = stepper
                }}
              />
            </PaneErrorBoundary>
          ) : (
            <div className="pdf-status-inline" role="status" aria-live="polite">{t("openingPdf")}</div>
          )
        ) : phase === "loading" ? (
          <div className="pdf-status-inline" role="status" aria-live="polite">{t("openingPdf")}</div>
        ) : phase === "error" ? (
          <div className="pdf-status-inline" role="alert">{message}</div>
        ) : (
          <div className="pdf-native-stage" ref={stageSlotRef} />
        )}
      </div>
    </div>
  )
}
