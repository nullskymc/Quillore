import { useEffect, useMemo, useRef, useState } from "preact/hooks"
import {
  annotationSidebarOpen,
  highlightColor,
  highlightMode,
  loadAnnotations,
  materializeAttachment,
  parseDownloadEvent,
  type PdfAnnotation,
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
import { commandPaletteOpen, focusMode, focusedChildKey, pendingAnnotationKey, pendingPdfFindQuery, settingsOpen } from "../state"
import { persistedBoolSignal } from "../storage"
import type { Attachment, LibraryItem, PdfFindResult, PdfOpenResult, PdfOutlineNode, PdfStateEvent, PdfZoomMode } from "../types"
import { AnnotationSidebar, AnnotationTools, DownloadPanel, rightInspectorTab } from "./Annotations"
import { ChevronIcon, ChevronLeftIcon, ChevronRightIcon, CloseIcon, FitPageIcon, FitWidthIcon, MinusIcon, OutlineIcon, PlusIcon, SearchIcon } from "./Icons"
import "./reader-inspector.css"

type Phase = "loading" | "ready" | "error" | "downloading" | "download-failed" | "unavailable"

const outlineSidebarOpen = persistedBoolSignal("quillore.outlineSidebarOpen", false)

function chosenPdf(item: LibraryItem): Attachment | null {
  const focused = focusedChildKey.value
  if (focused) {
    const match = item.attachments.find((attachment) => attachment.key === focused && attachmentKind(attachment) === "pdf")
    if (match) return match
  }
  return primaryPdf(item)
}

function downloadDemo(): "progress" | "failed" | null {
  if (!import.meta.env.DEV) return null
  const demo = new URLSearchParams(window.location.search).get("demo")
  if (demo === "download") return "progress"
  if (demo === "download-failed") return "failed"
  return null
}

function resolveZoomMode(rawMode: unknown, rawFit: unknown): PdfZoomMode {
  if (rawMode === "fit-width" || rawMode === "fit-page" || rawMode === "manual") return rawMode
  return rawFit === true ? "fit-width" : "manual"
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

export function PdfView({
  item,
  initialPage = null,
}: {
  item: LibraryItem
  initialPage?: number | null
}) {
  const attachment = chosenPdf(item)
  const stageSlotRef = useRef<HTMLDivElement>(null)
  const [pageCount, setPageCount] = useState(0)
  const [current, setCurrent] = useState(1)
  const [scale, setScale] = useState(1)
  const [zoomMode, setZoomMode] = useState<PdfZoomMode>("fit-width")
  const [outline, setOutline] = useState<PdfOutlineNode[]>([])
  const [outlineLoading, setOutlineLoading] = useState(false)
  const [phase, setPhase] = useState<Phase>("loading")
  const [message, setMessage] = useState("")
  const [notice, setNotice] = useState("")
  const [progress, setProgress] = useState({ completed: 0, total: 0 })
  const [reloadToken, setReloadToken] = useState(0)
  const [findOpen, setFindOpen] = useState(false)
  const [findText, setFindText] = useState("")
  const [findResult, setFindResult] = useState<PdfFindResult>({ query: "", total: 0, current: 0, page: null })
  const findInputRef = useRef<HTMLInputElement>(null)
  const demo = downloadDemo()
  const revision = vaultRevision.value
  const modalOpen = settingsOpen.value || editModalOpen.value || commandPaletteOpen.value
  const sidebarOpen = annotationSidebarOpen.value
  const inspectorTab = rightInspectorTab.value
  const outlineOpen = outlineSidebarOpen.value
  const focused = focusMode.value
  const selecting = highlightMode.value
  const color = highlightColor.value
  const nativeAvailable = bridgeAvailable()

  useEffect(() => {
    setPdfStateListener((payload) => {
      const next = parseStateEvent(payload)
      if (!next) return
      setCurrent(next.currentPage)
      setPageCount(next.pageCount)
      setScale(next.scale)
      setZoomMode(next.zoomMode ?? (next.fitMode ? "fit-width" : "manual"))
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
    }
  }, [])

  useEffect(() => {
    if (!notice) return
    const timer = window.setTimeout(() => setNotice(""), 3200)
    return () => window.clearTimeout(timer)
  }, [notice])

  useEffect(() => {
    if (!attachment) return
    void loadAnnotations(attachment.key)
    if (nativeAvailable && phase === "ready") {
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
    if (!nativeAvailable) {
      setPhase("error")
      setMessage(t("pdfNeedsMacApp"))
      return
    }
    let cancelled = false
    setPhase("loading")
    setMessage("")
    setNotice("")
    setPageCount(0)
    setCurrent(1)
    setScale(1)
    setZoomMode("fit-width")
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
            return
          }
          setPhase("downloading")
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
            setReloadToken((value) => value + 1)
          } catch (error) {
            if (cancelled) return
            setMessage(failure || (error instanceof Error ? error.message : t("downloadFailed")))
            setPhase("download-failed")
          } finally {
            setAttachmentDownloadListener(() => {})
          }
          return
        }

        if (result.status === "error") {
          setPhase("error")
          setMessage(result.message || t("cannotOpenPdf"))
          return
        }

        if (result.status === "ready") {
          setPageCount(result.pageCount ?? 0)
          setCurrent(result.currentPage ?? 1)
          setScale(result.scale ?? 1)
          setZoomMode(result.zoomMode ?? (result.fitMode === false ? "manual" : "fit-width"))
          setPhase("ready")
        }
      } catch (error) {
        if (cancelled) return
        setPhase("error")
        setMessage(error instanceof Error ? error.message : t("cannotOpenPdf"))
      }
    })()

    return () => {
      cancelled = true
      void callBridge("pdf.close").catch(() => undefined)
    }
  }, [attachment?.key, reloadToken, demo, nativeAvailable])

  useEffect(() => {
    if (!nativeAvailable || phase !== "ready" || !attachment) {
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
  }, [phase, attachment?.key, nativeAvailable])

  useEffect(() => {
    if (!nativeAvailable || phase !== "ready" || !initialPage) return
    void callBridge("pdf.goToPage", { page: initialPage }).catch(() => undefined)
  }, [initialPage, attachment?.key, phase, nativeAvailable])

  useEffect(() => {
    const annKey = pendingAnnotationKey.value
    if (!nativeAvailable || phase !== "ready" || !annKey) return
    pendingAnnotationKey.value = null
    void callBridge("pdf.focusAnnotation", { key: annKey }).catch(() => undefined)
  }, [pendingAnnotationKey.value, attachment?.key, phase, nativeAvailable])

  useEffect(() => {
    const findQ = pendingPdfFindQuery.value
    if (!nativeAvailable || phase !== "ready" || !findQ) return
    pendingPdfFindQuery.value = null
    const phrase = findQ.trim().split(/\s+/).find((token) => token.length >= 2 || /[^\x00-\x7f]/.test(token)) || findQ.trim()
    if (!phrase) return
    void callBridge("pdf.find", { query: phrase, preferredPage: initialPage ?? undefined })
      .then((res) => {
        if (res && typeof res === "object") {
          const r = res as Partial<PdfFindResult>
          setFindResult({
            query: typeof r.query === "string" ? r.query : phrase,
            total: typeof r.total === "number" ? r.total : 0,
            current: typeof r.current === "number" ? r.current : 0,
            page: typeof r.page === "number" ? r.page : null,
          })
        }
      })
      .catch(() => undefined)
  }, [pendingPdfFindQuery.value, attachment?.key, phase, nativeAvailable])

  useEffect(() => {
    const onOpenFind = () => {
      setFindOpen(true)
      requestAnimationFrame(() => {
        findInputRef.current?.focus()
        findInputRef.current?.select()
      })
    }
    window.addEventListener("quillore:pdf-find", onOpenFind)
    return () => window.removeEventListener("quillore:pdf-find", onOpenFind)
  }, [])

  useEffect(() => {
    setFindOpen(false)
    setFindText("")
    setFindResult({ query: "", total: 0, current: 0, page: null })
  }, [attachment?.key])

  useEffect(() => {
    if (!nativeAvailable || phase !== "ready" || !findOpen) return
    const q = findText.trim()
    if (!q) {
      setFindResult({ query: "", total: 0, current: 0, page: null })
      void callBridge("pdf.clearFind").catch(() => undefined)
      return
    }
    const timer = window.setTimeout(() => {
      void callBridge("pdf.find", { query: q })
        .then((res) => {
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
    return () => window.clearTimeout(timer)
  }, [findText, findOpen, phase, nativeAvailable])

  function stepFind(direction: "next" | "prev") {
    if (!nativeAvailable || !findText.trim()) return
    void callBridge(direction === "next" ? "pdf.findNext" : "pdf.findPrevious")
      .then((res) => {
        if (res && typeof res === "object") {
          const r = res as Partial<PdfFindResult>
          setFindResult({
            query: typeof r.query === "string" ? r.query : findText.trim(),
            total: typeof r.total === "number" ? r.total : 0,
            current: typeof r.current === "number" ? r.current : 0,
            page: typeof r.page === "number" ? r.page : null,
          })
        }
      })
      .catch(() => undefined)
  }

  function closeFind() {
    setFindOpen(false)
    setFindText("")
    setFindResult({ query: "", total: 0, current: 0, page: null })
    if (nativeAvailable) {
      void callBridge("pdf.clearFind").catch(() => undefined)
    }
  }

  useEffect(() => {
    if (!nativeAvailable || phase !== "ready") return
    void callBridge("pdf.setHighlightStyle", { enabled: selecting, color }).catch(() => undefined)
  }, [selecting, color, phase, nativeAvailable])

  useEffect(() => {
    if (!nativeAvailable) return
    function syncLayout() {
      const slot = stageSlotRef.current
      if (phase !== "ready" || modalOpen || !slot) {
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
  }, [phase, modalOpen, sidebarOpen, outlineOpen, findOpen, focused, attachment?.key, nativeAvailable])

  function goToPage(target: number) {
    if (!nativeAvailable || pageCount === 0) return
    const page = Math.min(pageCount, Math.max(1, target))
    void callBridge("pdf.goToPage", { page }).catch(() => undefined)
  }

  function jump(annotation: PdfAnnotation) {
    if (!nativeAvailable) return
    void callBridge("pdf.focusAnnotation", { key: annotation.key }).catch(() => undefined)
  }

  function setZoom(params: Record<string, unknown>) {
    if (!nativeAvailable || phase !== "ready") return
    void callBridge("pdf.zoom", params).catch(() => undefined)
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

  const showRightDrawer = phase === "ready" || (phase === "error" && inspectorTab === "info")

  return (
    <div className="pdf-view">
      <div className="pdf-tools">
        <button
          type="button"
          className={outlineOpen ? "icon-btn active" : "icon-btn"}
          aria-pressed={outlineOpen}
          aria-label={t("outline")}
          disabled={phase !== "ready"}
          title={outlineOpen ? t("hideOutline") : t("showOutline")}
          onClick={() => (outlineSidebarOpen.value = !outlineOpen)}
        >
          <OutlineIcon size={15} />
        </button>
        <div className="pdf-tool-group" aria-label={t("paginationAria")}>
          <button
            type="button"
            className="pdf-tool-btn"
            aria-label={t("prevPage")}
            title={t("prevPage")}
            disabled={pageCount === 0 || current <= 1}
            onClick={() => goToPage(current - 1)}
          >
            <ChevronLeftIcon size={13} />
          </button>
          <span className="pdf-page-pill">{pageCount === 0 ? "—" : `${current} / ${pageCount}`}</span>
          <button
            type="button"
            className="pdf-tool-btn"
            aria-label={t("nextPage")}
            title={t("nextPage")}
            disabled={pageCount === 0 || current >= pageCount}
            onClick={() => goToPage(current + 1)}
          >
            <ChevronRightIcon size={13} />
          </button>
        </div>
        <div className="pdf-tool-group" aria-label={t("zoomAria")}>
          <button
            type="button"
            className="pdf-tool-btn"
            aria-label={t("zoomOut")}
            title={t("zoomOut")}
            disabled={phase !== "ready"}
            onClick={() => setZoom({ action: "out" })}
          >
            <MinusIcon size={13} />
          </button>
          <button
            type="button"
            className="pdf-tool-btn pdf-zoom-pill"
            aria-label={t("resetZoom100")}
            title={t("resetZoom100Title")}
            disabled={phase !== "ready"}
            onClick={() => setZoom({ mode: "actual" })}
          >
            {Math.round(scale * 100)}%
          </button>
          <button
            type="button"
            className="pdf-tool-btn"
            aria-label={t("zoomIn")}
            title={t("zoomIn")}
            disabled={phase !== "ready"}
            onClick={() => setZoom({ action: "in" })}
          >
            <PlusIcon size={13} />
          </button>
        </div>
        <div className="pdf-fit-group" role="group" aria-label={t("pageFitAria")}>
          <button
            type="button"
            className={zoomMode === "fit-width" ? "pdf-tool-btn active" : "pdf-tool-btn"}
            aria-pressed={zoomMode === "fit-width"}
            aria-label={t("fitWidth")}
            title={t("fitWidth")}
            disabled={phase !== "ready"}
            onClick={() => setZoom({ mode: "fit-width" })}
          >
            <FitWidthIcon size={14} />
          </button>
          <button
            type="button"
            className={zoomMode === "fit-page" ? "pdf-tool-btn active" : "pdf-tool-btn"}
            aria-pressed={zoomMode === "fit-page"}
            aria-label={t("fitPage")}
            title={t("fitPage")}
            disabled={phase !== "ready"}
            onClick={() => setZoom({ mode: "fit-page" })}
          >
            <FitPageIcon size={14} />
          </button>
        </div>
        {notice ? <span className="pdf-tool-notice">{notice}</span> : null}
        <span className="pdf-tools-spacer" />
        <button
          type="button"
          className={findOpen ? "icon-btn active" : "icon-btn"}
          aria-pressed={findOpen}
          aria-label={t("findInPdf")}
          title={t("findInPdf")}
          disabled={phase !== "ready"}
          onClick={() => {
            if (findOpen) {
              closeFind()
            } else {
              setFindOpen(true)
              requestAnimationFrame(() => {
                findInputRef.current?.focus()
                findInputRef.current?.select()
              })
            }
          }}
        >
          <SearchIcon size={14} />
        </button>
        <AnnotationTools />
      </div>
      {findOpen ? (
        <div className="pdf-find-bar" role="search">
          <SearchIcon size={13} />
          <input
            ref={findInputRef}
            type="text"
            className="pdf-find-input"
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
          />
          <span className="pdf-find-count">
            {findText.trim()
              ? findResult.total > 0
                ? `${findResult.current} / ${findResult.total}`
                : t("findNoMatches")
              : ""}
          </span>
          <button
            type="button"
            className="pdf-tool-btn"
            aria-label={t("findPrev")}
            title={t("findPrev")}
            disabled={findResult.total === 0}
            onClick={() => stepFind("prev")}
          >
            <ChevronLeftIcon size={13} />
          </button>
          <button
            type="button"
            className="pdf-tool-btn"
            aria-label={t("findNext")}
            title={t("findNext")}
            disabled={findResult.total === 0}
            onClick={() => stepFind("next")}
          >
            <ChevronRightIcon size={13} />
          </button>
          <button
            type="button"
            className="pdf-tool-btn"
            aria-label={t("findClose")}
            title={t("findClose")}
            onClick={closeFind}
          >
            <CloseIcon size={12} />
          </button>
        </div>
      ) : null}
      <div className="pdf-body">
        {phase === "ready" && outlineOpen ? (
          <OutlineSidebar
            attachmentKey={attachment.key}
            items={outline}
            loading={outlineLoading}
            currentPage={current}
            onGoToPage={goToPage}
          />
        ) : null}
        {phase === "loading" ? (
          <div className="pdf-status-inline">{t("openingPdf")}</div>
        ) : phase === "error" ? (
          <div className="pdf-status-inline">{message}</div>
        ) : (
          <div className="pdf-native-stage" ref={stageSlotRef} />
        )}
        {showRightDrawer ? <AnnotationSidebar item={item} attachmentKey={attachment.key} onJump={jump} /> : null}
      </div>
    </div>
  )
}
