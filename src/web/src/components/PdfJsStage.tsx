import { useCallback, useEffect, useMemo, useRef, useState } from "preact/hooks"
import pdfWorkerSrc from "pdfjs-dist/legacy/build/pdf.worker.mjs?url"
import { DEFAULT_HIGHLIGHT_COLOR, ZOTERO_COLORS } from "../annotation-geometry"
import { createAnnotation, type PdfAnnotation } from "../annotations-state"
import { showEditToast } from "../edit-state"
import { t } from "../i18n"
import { ANNOUNCE_DEBOUNCE_MS, announcePolite } from "../live-announcer"
import { HighlightColorPicker } from "./a11y/HighlightColorPicker"
import { getPdfAssetBase } from "../lib/assetUrl"
import {
  clearActivePdfController,
  createPdfJsController,
  setActivePdfController,
  type PdfViewOptionsPatch,
  type PdfZoomCommand,
} from "../lib/pdfController"
import {
  clampScale,
  clientRectsToPdfPointRects,
  computeFitPageScale,
  computeFitWidthScale,
  computeRenderWindow,
  createNavigationHistory,
  findMatchesAcrossPages,
  formatZoomPercent,
  MAX_PDF_SCALE,
  MIN_PDF_SCALE,
  normalizePdfOutline,
  normalizeRotation,
  pickActivePage,
  recordHistoryJump,
  stepHistoryBack,
  stepHistoryForward,
  stepMatchIndex,
  stepScale,
  type PdfNavigationHistory,
  type PdfOutlineItem,
  type PdfPageTextEntry,
  type PdfSearchMatch,
} from "../lib/pdfJsHelpers"
import { pdfPointsToUnitRects, unitRectToViewportPx } from "../lib/pdfMode"
import type { PaperTone, PdfDisplayMode, PdfFindResult, PdfStateEvent, PdfZoomMode } from "../types"

type PdfJsStageProps = {
  attachmentKey: string
  parentItemKey?: string
  initialPage: number
  scale: number
  findQuery: string
  annotations: PdfAnnotation[]
  highlightColor?: string
  outlineOpen?: boolean
  onOutlineOpenChange?: (open: boolean) => void
  onStateChange: (state: PdfStateEvent) => void
  onFindResult: (result: PdfFindResult) => void
  onSelectRect?: (pageIndex: number, rect: [number, number, number, number], text: string) => void
}

export async function executeCreateHighlight(options: {
  attachmentKey: string
  parentItemKey: string
  color: string
  pendingSelection: PendingSelection
  onSelectRect?: (pageIndex: number, rect: [number, number, number, number], text: string) => void
  create?: typeof createAnnotation
  notifyError?: (message: string) => void
  clearSelection?: () => void
  clearPendingSelection: () => void
}): Promise<PdfAnnotation | null> {
  const create = options.create ?? createAnnotation
  const notifyError = options.notifyError ?? showEditToast
  const clearSelection = options.clearSelection ?? (() => window.getSelection()?.removeAllRanges())
  try {
    const created = await create({
      attachmentKey: options.attachmentKey,
      parentItemKey: options.parentItemKey,
      color: options.color,
      pageIndex: options.pendingSelection.pageNum - 1,
      pageLabel: String(options.pendingSelection.pageNum),
      text: options.pendingSelection.text,
      rects: options.pendingSelection.rects,
      pageHeight: options.pendingSelection.pageHeight,
    })
    if (!created) {
      notifyError(t("operationFailed"))
      return null
    }
    if (options.onSelectRect && options.pendingSelection.rects.length > 0) {
      options.onSelectRect(options.pendingSelection.pageNum - 1, options.pendingSelection.rects[0], options.pendingSelection.text)
    }
    clearSelection()
    options.clearPendingSelection()
    return created
  } catch (error) {
    notifyError(error instanceof Error && error.message ? error.message : t("operationFailed"))
    return null
  }
}

type PendingSelection = {
  pageNum: number
  text: string
  rects: [number, number, number, number][]
  pageHeight: number
}

type PageDimensions = {
  pdfWidth: number
  pdfHeight: number
}

function pdfAssetUrl(attachmentKey: string): string {
  const base = getPdfAssetBase()
  if (base === "quillore://") return "quillore://pdf/" + encodeURIComponent(attachmentKey)
  return base + "/pdf/" + encodeURIComponent(attachmentKey)
}

function highlightTextLayerMatches(
  container: HTMLElement,
  query: string,
  activeIndexInPage: number | null,
) {
  const q = query.trim().toLowerCase()
  const spans = Array.from(container.querySelectorAll<HTMLElement>("span"))
  for (const span of spans) {
    span.classList.remove("pdf-js-find-match", "pdf-js-find-match-active")
  }
  if (!q) return

  let seenOnPage = 0
  let activeSpan: HTMLElement | null = null
  for (const span of spans) {
    const raw = (span.textContent ?? "").toLowerCase()
    if (!raw) continue
    let pos = 0
    let matchedInSpan = false
    let isActive = false
    while ((pos = raw.indexOf(q, pos)) !== -1) {
      matchedInSpan = true
      if (activeIndexInPage !== null && seenOnPage === activeIndexInPage) {
        isActive = true
      }
      seenOnPage += 1
      pos += q.length
    }
    if (matchedInSpan) {
      span.classList.add("pdf-js-find-match")
      if (isActive) {
        span.classList.add("pdf-js-find-match-active")
        activeSpan = span
      }
    }
  }
  if (activeSpan) {
    activeSpan.scrollIntoView({ block: "nearest", inline: "nearest" })
  }
}

type PdfJsPageProps = {
  pdfjs: any
  doc: any
  pageNum: number
  scale: number
  rotation: 0 | 90 | 180 | 270
  shouldRender: boolean
  defaultDims: PageDimensions
  annotations: PdfAnnotation[]
  focusedAnnotationKey: string | null
  findQuery: string
  activeMatchIndexInPage: number | null
  onMeasured: (pageNum: number, dims: PageDimensions) => void
  onSelectionCaptured: (sel: PendingSelection | null) => void
  registerSlot: (pageNum: number, el: HTMLDivElement | null) => void
}

function PdfJsPage({
  pdfjs,
  doc,
  pageNum,
  scale,
  rotation,
  shouldRender,
  defaultDims,
  annotations,
  focusedAnnotationKey,
  findQuery,
  activeMatchIndexInPage,
  onMeasured,
  onSelectionCaptured,
  registerSlot,
}: PdfJsPageProps) {
  const wrapRef = useRef<HTMLDivElement | null>(null)
  const canvasRef = useRef<HTMLCanvasElement | null>(null)
  const textLayerRef = useRef<HTMLDivElement | null>(null)
  const [dims, setDims] = useState<PageDimensions>(defaultDims)
  const [rendered, setRendered] = useState(false)

  const rotated = rotation === 90 || rotation === 270
  const displayPdfWidth = rotated ? dims.pdfHeight : dims.pdfWidth
  const displayPdfHeight = rotated ? dims.pdfWidth : dims.pdfHeight
  const viewportWidth = Math.max(1, Math.round(displayPdfWidth * scale))
  const viewportHeight = Math.max(1, Math.round(displayPdfHeight * scale))

  useEffect(() => {
    if (!shouldRender || !doc || !pdfjs) {
      setRendered(false)
      return
    }
    let cancelled = false
    let renderTask: { cancel: () => void; promise: Promise<unknown> } | null = null
    let textLayerInstance: { cancel?: () => void; render: () => Promise<unknown> } | null = null

    ;(async () => {
      try {
        const page = await doc.getPage(pageNum)
        if (cancelled) return
        const unscaled = page.getViewport({ scale: 1 })
        const nextDims = { pdfWidth: unscaled.width, pdfHeight: unscaled.height }
        setDims(nextDims)
        onMeasured(pageNum, nextDims)

        const viewport = page.getViewport({ scale, rotation })
        const canvas = canvasRef.current
        if (!canvas || cancelled) return
        const ctx = canvas.getContext("2d")
        if (!ctx) return

        const dpr = Math.min(window.devicePixelRatio || 1, 3)
        canvas.width = Math.max(1, Math.floor(viewport.width * dpr))
        canvas.height = Math.max(1, Math.floor(viewport.height * dpr))
        canvas.style.width = viewport.width + "px"
        canvas.style.height = viewport.height + "px"

        const renderParams: Record<string, unknown> = {
          canvasContext: ctx,
          viewport,
        }
        if (dpr !== 1) {
          renderParams.transform = [dpr, 0, 0, dpr, 0, 0]
        }
        renderTask = page.render(renderParams)
        await renderTask!.promise
        if (cancelled) return
        setRendered(true)

        const textEl = textLayerRef.current
        if (textEl && pdfjs.TextLayer) {
          textEl.innerHTML = ""
          textEl.style.setProperty("--scale-factor", String(viewport.scale))
          const textContent = await page.getTextContent()
          if (cancelled) return
          textLayerInstance = new pdfjs.TextLayer({
            textContentSource: textContent,
            container: textEl,
            viewport,
          })
          await textLayerInstance!.render()
          if (!cancelled && findQuery.trim()) {
            highlightTextLayerMatches(textEl, findQuery, activeMatchIndexInPage)
          }
        }
      } catch (err: any) {
        if (err?.name === "RenderingCancelledException") return
      }
    })()

    return () => {
      cancelled = true
      try {
        renderTask?.cancel()
      } catch {
        // ignore cancellation errors
      }
      try {
        textLayerInstance?.cancel?.()
      } catch {
        // ignore cancellation errors
      }
    }
  }, [shouldRender, doc, pdfjs, pageNum, scale, rotation])

  useEffect(() => {
    const textEl = textLayerRef.current
    if (!textEl || !rendered) return
    highlightTextLayerMatches(textEl, findQuery, activeMatchIndexInPage)
  }, [findQuery, activeMatchIndexInPage, rendered])

  const handleMouseUp = () => {
    const host = wrapRef.current
    if (!host) return
    const sel = window.getSelection()
    if (!sel || sel.isCollapsed || sel.rangeCount === 0) {
      onSelectionCaptured(null)
      return
    }
    const text = sel.toString().trim()
    if (!text) {
      onSelectionCaptured(null)
      return
    }
    const range = sel.getRangeAt(0)
    if (!host.contains(range.commonAncestorContainer)) {
      return
    }
    const hostRect = host.getBoundingClientRect()
    const rawRects = Array.from(range.getClientRects()).map((r) => ({
      left: r.left - hostRect.left,
      top: r.top - hostRect.top,
      width: r.width,
      height: r.height,
    }))
    const pdfRects = clientRectsToPdfPointRects(
      rawRects,
      hostRect.width || viewportWidth,
      hostRect.height || viewportHeight,
      dims.pdfWidth,
      dims.pdfHeight,
    )
    if (pdfRects.length === 0) {
      onSelectionCaptured(null)
      return
    }
    onSelectionCaptured({
      pageNum,
      text,
      rects: pdfRects,
      pageHeight: dims.pdfHeight,
    })
  }

  return (
    <div
      ref={(el) => registerSlot(pageNum, el)}
      className="pdf-js-page-slot"
      data-page={pageNum}
      style={{ width: viewportWidth + "px", height: viewportHeight + "px" }}
    >
      {shouldRender ? (
        <div
          ref={wrapRef}
          className="pdf-js-page-wrap"
          style={{ width: viewportWidth + "px", height: viewportHeight + "px" }}
          onMouseUp={handleMouseUp}
        >
          <canvas ref={canvasRef} className="pdf-js-canvas" />
          <div className="pdf-js-annotation-layer">
            {annotations.flatMap((ann) =>
              pdfPointsToUnitRects(ann.rects, dims.pdfWidth, dims.pdfHeight).map((unit, idx) => {
                const box = unitRectToViewportPx(unit, viewportWidth, viewportHeight)
                return (
                  <div
                    key={ann.key + "-" + idx}
                    data-annotation-key={ann.key}
                    className={
                      "pdf-js-highlight" +
                      (focusedAnnotationKey === ann.key ? " is-focused" : "")
                    }
                    title={ann.text || undefined}
                    style={{
                      position: "absolute",
                      left: box.left + "px",
                      top: box.top + "px",
                      width: box.width + "px",
                      height: box.height + "px",
                      backgroundColor: ann.color || DEFAULT_HIGHLIGHT_COLOR,
                    }}
                  />
                )
              }),
            )}
          </div>
          <div
            ref={textLayerRef}
            className="pdf-js-text-layer textLayer"
            aria-label={`PDF page ${pageNum} text`}
          />
        </div>
      ) : (
        <div className="pdf-js-page-placeholder" aria-hidden="true">
          <span>{pageNum}</span>
        </div>
      )}
    </div>
  )
}

function OutlineTree({
  items,
  depth,
  currentPage,
  onNavigate,
}: {
  items: PdfOutlineItem[]
  depth: number
  currentPage: number
  onNavigate: (page: number) => void
}) {
  return (
    <ul className="pdf-js-outline-list" style={{ paddingLeft: depth === 0 ? "0px" : "12px" }}>
      {items.map((node, idx) => (
        <li key={depth + "-" + idx + "-" + node.title} className="pdf-js-outline-item">
          <button
            type="button"
            className={
              "pdf-js-outline-btn" +
              (node.page !== null && node.page === currentPage ? " is-active" : "")
            }
            disabled={node.page === null}
            onClick={() => {
              if (node.page !== null) onNavigate(node.page)
            }}
            title={node.title}
          >
            <span className="pdf-js-outline-title">{node.title}</span>
            {node.page !== null ? <span className="pdf-js-outline-page">{node.page}</span> : null}
          </button>
          {node.children.length > 0 ? (
            <OutlineTree
              items={node.children}
              depth={depth + 1}
              currentPage={currentPage}
              onNavigate={onNavigate}
            />
          ) : null}
        </li>
      ))}
    </ul>
  )
}

export function PdfJsStage({
  attachmentKey,
  parentItemKey = "",
  initialPage,
  scale: initialScaleProp,
  findQuery: externalFindQuery,
  annotations,
  highlightColor: initialHighlightColor,
  outlineOpen: controlledOutlineOpen,
  onOutlineOpenChange,
  onStateChange,
  onFindResult,
  onSelectRect,
}: PdfJsStageProps) {
  const viewportRef = useRef<HTMLDivElement | null>(null)
  const findInputRef = useRef<HTMLInputElement | null>(null)
  const slotElementsRef = useRef<Map<number, HTMLDivElement>>(new Map())
  const intersectionRatiosRef = useRef<Map<number, number>>(new Map())
  const pageDimsRef = useRef<Map<number, PageDimensions>>(new Map())
  const pageTextsRef = useRef<PdfPageTextEntry[] | null>(null)
  const textExtractPromiseRef = useRef<Promise<PdfPageTextEntry[]> | null>(null)
  const docRef = useRef<any>(null)
  const pdfjsRef = useRef<any>(null)
  const pendingPageRef = useRef<number | null>(null)
  const pendingAnnotationKeyRef = useRef<string | null>(null)
  const focusTimerRef = useRef<number | null>(null)

  const [status, setStatus] = useState<"loading" | "ready" | "error">("loading")
  const [errorMsg, setErrorMsg] = useState("")
  const [pageCount, setPageCount] = useState(0)
  const [currentPage, setCurrentPage] = useState(Math.max(1, initialPage))
  const [pageInput, setPageInput] = useState(String(Math.max(1, initialPage)))
  const [defaultDims, setDefaultDims] = useState<PageDimensions>({ pdfWidth: 612, pdfHeight: 792 })
  const [zoomMode, setZoomMode] = useState<PdfZoomMode>("fit-width")
  const [scale, setScale] = useState(() => clampScale(initialScaleProp || 1))
  const [displayMode, setDisplayMode] = useState<PdfDisplayMode>("single")
  const [autoCrop, setAutoCrop] = useState(false)
  const [paperTone, setPaperTone] = useState<PaperTone>("warmMatte")
  const [rotation, setRotation] = useState<0 | 90 | 180 | 270>(0)
  const [areaSelectMode, setAreaSelectMode] = useState(false)
  const [navHistory, setNavHistory] = useState<PdfNavigationHistory>(() => createNavigationHistory())
  const [focusedAnnotationKey, setFocusedAnnotationKey] = useState<string | null>(null)
  const [visiblePages, setVisiblePages] = useState<Set<number>>(() => new Set([Math.max(1, initialPage)]))

  const [outline, setOutline] = useState<PdfOutlineItem[]>([])
  const [internalOutlineOpen, setInternalOutlineOpen] = useState(false)
  const outlineOpen = controlledOutlineOpen ?? internalOutlineOpen
  const setOutlineOpen = useCallback(
    (next: boolean | ((prev: boolean) => boolean)) => {
      const resolved = typeof next === "function" ? next(outlineOpen) : next
      if (onOutlineOpenChange) onOutlineOpenChange(resolved)
      else setInternalOutlineOpen(resolved)
    },
    [outlineOpen, onOutlineOpenChange],
  )

  const [localFindQuery, setLocalFindQuery] = useState(externalFindQuery)
  const [matches, setMatches] = useState<PdfSearchMatch[]>([])
  const [activeMatchIdx, setActiveMatchIdx] = useState(-1)
  const [searching, setSearching] = useState(false)

  const [pendingSelection, setPendingSelection] = useState<PendingSelection | null>(null)
  const [selectedColor, setSelectedColor] = useState<string>(initialHighlightColor || ZOTERO_COLORS[0])
  const [savingHighlight, setSavingHighlight] = useState(false)

  const stateRef = useRef({
    status,
    pageCount,
    currentPage,
    defaultDims,
    rotation,
    displayMode,
    annotations,
    navHistory,
  })
  stateRef.current = {
    status,
    pageCount,
    currentPage,
    defaultDims,
    rotation,
    displayMode,
    annotations,
    navHistory,
  }

  useEffect(() => {
    if (initialHighlightColor) setSelectedColor(initialHighlightColor)
  }, [initialHighlightColor])

  useEffect(() => {
    setLocalFindQuery(externalFindQuery)
  }, [externalFindQuery])

  useEffect(() => {
    setPageInput(String(currentPage))
  }, [currentPage])

  const computeEffectiveDims = useCallback((pageNum: number, rot: 0 | 90 | 180 | 270): PageDimensions => {
    const raw = pageDimsRef.current.get(pageNum) ?? stateRef.current.defaultDims
    return rot === 90 || rot === 270
      ? { pdfWidth: raw.pdfHeight, pdfHeight: raw.pdfWidth }
      : raw
  }, [])

  const scrollToPage = useCallback(
    (
      targetPage: number,
      behavior: ScrollBehavior = "smooth",
      opts?: { recordHistory?: boolean },
    ) => {
      const { pageCount: total, currentPage: fromPage } = stateRef.current
      if (total <= 0) {
        pendingPageRef.current = targetPage
        return
      }
      const clamped = Math.min(total, Math.max(1, Math.floor(targetPage)))
      if (opts?.recordHistory !== false && clamped !== fromPage) {
        setNavHistory((prev) => recordHistoryJump(prev, fromPage, clamped))
      }
      setCurrentPage(clamped)
      setVisiblePages((prev) => {
        const next = new Set(prev)
        next.add(clamped)
        return next
      })
      const el = slotElementsRef.current.get(clamped)
      if (el) {
        el.scrollIntoView({ behavior, block: "start" })
      }
    },
    [],
  )

  const focusAnnotationByKey = useCallback(
    (key: string) => {
      const { status: currentStatus, annotations: list } = stateRef.current
      if (currentStatus !== "ready") {
        pendingAnnotationKeyRef.current = key
        return
      }
      const match = list.find((a) => a.key === key)
      if (!match) return
      const targetPage = match.pageIndex + 1
      scrollToPage(targetPage, "smooth", { recordHistory: true })
      setFocusedAnnotationKey(key)
      if (focusTimerRef.current !== null) {
        window.clearTimeout(focusTimerRef.current)
      }
      focusTimerRef.current = window.setTimeout(() => {
        setFocusedAnnotationKey((curr) => (curr === key ? null : curr))
        focusTimerRef.current = null
      }, 2400)
      requestAnimationFrame(() => {
        const escaped = typeof CSS !== "undefined" && typeof CSS.escape === "function" ? CSS.escape(key) : key
        const el = viewportRef.current?.querySelector<HTMLElement>(`[data-annotation-key="${escaped}"]`)
        el?.scrollIntoView({ behavior: "smooth", block: "center" })
      })
    },
    [scrollToPage],
  )

  // Register unified PdfController for this PdfJsStage instance
  useEffect(() => {
    const controller = createPdfJsController({
      goToPage: (page) => {
        scrollToPage(page, "smooth", { recordHistory: true })
      },
      zoom: (command: PdfZoomCommand) => {
        if ("action" in command) {
          setZoomMode("manual")
          setScale((s) => stepScale(s, command.action))
          return
        }
        if (command.mode === "actual") {
          setZoomMode("manual")
          setScale(1)
          return
        }
        setZoomMode(command.mode)
        const el = viewportRef.current
        if (el) {
          const { currentPage: page, rotation: rot, displayMode: mode } = stateRef.current
          const dims = computeEffectiveDims(page, rot)
          const availW = mode === "twoUp" ? Math.max(160, (el.clientWidth - 64) / 2) : el.clientWidth
          if (command.mode === "fit-width") {
            setScale(computeFitWidthScale(availW, dims.pdfWidth))
          } else {
            setScale(computeFitPageScale(availW, el.clientHeight, dims.pdfWidth, dims.pdfHeight))
          }
        }
      },
      setViewOptions: (options: PdfViewOptionsPatch) => {
        if (options.displayMode === "single" || options.displayMode === "twoUp") {
          setDisplayMode(options.displayMode)
        }
        if (typeof options.autoCrop === "boolean") {
          setAutoCrop(options.autoCrop)
        }
        if (
          options.paperTone === "warmMatte" ||
          options.paperTone === "pureWhite" ||
          options.paperTone === "smartDark"
        ) {
          setPaperTone(options.paperTone)
        }
        if (typeof options.rotateDelta === "number" && Number.isFinite(options.rotateDelta)) {
          setRotation((prev) => normalizeRotation(prev + options.rotateDelta!))
        }
        if (typeof options.areaSelectMode === "boolean") {
          setAreaSelectMode(options.areaSelectMode)
        }
      },
      focusAnnotation: (key: string) => {
        focusAnnotationByKey(key)
      },
      goBack: () => {
        const { navHistory: hist, currentPage: curr } = stateRef.current
        const stepped = stepHistoryBack(hist, curr)
        if (stepped.targetPage === null) return
        setNavHistory(stepped.history)
        scrollToPage(stepped.targetPage, "smooth", { recordHistory: false })
      },
      goForward: () => {
        const { navHistory: hist, currentPage: curr } = stateRef.current
        const stepped = stepHistoryForward(hist, curr)
        if (stepped.targetPage === null) return
        setNavHistory(stepped.history)
        scrollToPage(stepped.targetPage, "smooth", { recordHistory: false })
      },
    })
    setActivePdfController(controller)
    return () => {
      clearActivePdfController(controller)
      if (focusTimerRef.current !== null) {
        window.clearTimeout(focusTimerRef.current)
        focusTimerRef.current = null
      }
    }
  }, [computeEffectiveDims, focusAnnotationByKey, scrollToPage])

  // Load PDF document, default page 1 dimensions, and outline
  useEffect(() => {
    let cancelled = false
    setStatus("loading")
    setErrorMsg("")
    setPageCount(0)
    setOutline([])
    setMatches([])
    setActiveMatchIdx(-1)
    setPendingSelection(null)
    setNavHistory(createNavigationHistory())
    setFocusedAnnotationKey(null)
    pendingPageRef.current = null
    pendingAnnotationKeyRef.current = null
    pageTextsRef.current = null
    textExtractPromiseRef.current = null
    pageDimsRef.current.clear()
    intersectionRatiosRef.current.clear()

    ;(async () => {
      try {
        // Legacy build ships the Map/WeakMap.getOrInsertComputed polyfills that
        // older WebView2 runtimes (e.g. 131) lack.
        const pdfjs = await import("pdfjs-dist/legacy/build/pdf.mjs")
        if (!pdfjs.GlobalWorkerOptions.workerSrc) {
          pdfjs.GlobalWorkerOptions.workerSrc = pdfWorkerSrc
        }
        pdfjsRef.current = pdfjs
        const loadingTask = pdfjs.getDocument({ url: pdfAssetUrl(attachmentKey) })
        const pdf = await loadingTask.promise
        if (cancelled) {
          await (pdf as unknown as { destroy?: () => Promise<void> }).destroy?.()
          return
        }
        docRef.current = pdf
        setPageCount(pdf.numPages)
        const clamped = Math.min(Math.max(1, initialPage), pdf.numPages)
        setCurrentPage(clamped)
        setVisiblePages(new Set([clamped]))

        // Measure page 1 for accurate initial slot sizes & fit-width calculation
        try {
          const firstPage = await pdf.getPage(1)
          if (!cancelled) {
            const unscaled = firstPage.getViewport({ scale: 1 })
            const firstDims = { pdfWidth: unscaled.width, pdfHeight: unscaled.height }
            pageDimsRef.current.set(1, firstDims)
            setDefaultDims(firstDims)
            if (viewportRef.current) {
              setScale(computeFitWidthScale(viewportRef.current.clientWidth, firstDims.pdfWidth))
            }
          }
        } catch {
          // fallback to Letter 612x792
        }

        // Load outline (TOC) asynchronously
        void (async () => {
          try {
            const rawOutline = await pdf.getOutline()
            if (cancelled || !rawOutline) return
            const normalized = await normalizePdfOutline(rawOutline, async (dest) => {
              const resolved = typeof dest === "string" ? await pdf.getDestination(dest) : dest
              if (!Array.isArray(resolved) || !resolved[0]) return null
              const pageIdx = await pdf.getPageIndex(resolved[0])
              return typeof pageIdx === "number" ? pageIdx + 1 : null
            })
            if (!cancelled) setOutline(normalized)
          } catch {
            // Outline is optional
          }
        })()

        if (!cancelled) {
          setStatus("ready")
          const target = pendingPageRef.current ?? clamped
          pendingPageRef.current = null
          const targetClamped = Math.min(Math.max(1, Math.floor(target)), pdf.numPages)
          if (targetClamped !== clamped) {
            setCurrentPage(targetClamped)
            setVisiblePages(new Set([targetClamped]))
          }
          if (targetClamped > 1) {
            requestAnimationFrame(() => {
              slotElementsRef.current.get(targetClamped)?.scrollIntoView({ behavior: "auto", block: "start" })
            })
          }
          if (pendingAnnotationKeyRef.current) {
            const key = pendingAnnotationKeyRef.current
            pendingAnnotationKeyRef.current = null
            requestAnimationFrame(() => focusAnnotationByKey(key))
          }
        }
      } catch (err) {
        if (!cancelled) {
          setStatus("error")
          setErrorMsg(err instanceof Error ? err.message : String(err))
        }
      }
    })()

    return () => {
      cancelled = true
      if (docRef.current) {
        void docRef.current.destroy()
        docRef.current = null
      }
    }
  }, [attachmentKey])

  // Keep fit-width / fit-page synced with viewport container resizes
  useEffect(() => {
    if ((zoomMode !== "fit-width" && zoomMode !== "fit-page") || status !== "ready") return
    const el = viewportRef.current
    if (!el) return
    const updateFit = () => {
      const dims = computeEffectiveDims(currentPage, rotation)
      const availW = displayMode === "twoUp" ? Math.max(160, (el.clientWidth - 64) / 2) : el.clientWidth
      if (zoomMode === "fit-width") {
        setScale(computeFitWidthScale(availW, dims.pdfWidth))
      } else {
        setScale(computeFitPageScale(availW, el.clientHeight, dims.pdfWidth, dims.pdfHeight))
      }
    }
    updateFit()
    const observer = new ResizeObserver(updateFit)
    observer.observe(el)
    return () => observer.disconnect()
  }, [zoomMode, status, defaultDims, currentPage, rotation, displayMode, computeEffectiveDims])

  // Emit state updates to parent PdfView
  useEffect(() => {
    if (status !== "ready" || pageCount <= 0) return
    onStateChange({
      currentPage,
      pageCount,
      scale,
      fitMode: zoomMode !== "manual",
      zoomMode,
      canGoBack: navHistory.back.length > 0,
      canGoForward: navHistory.forward.length > 0,
      autoCrop,
      paperTone,
      displayMode,
      areaSelectMode,
      rotation,
    })
  }, [
    status,
    currentPage,
    pageCount,
    scale,
    zoomMode,
    navHistory,
    autoCrop,
    paperTone,
    displayMode,
    areaSelectMode,
    rotation,
  ])

  // IntersectionObserver for lazy page rendering & live current-page tracking
  useEffect(() => {
    if (status !== "ready" || pageCount <= 0) return
    const root = viewportRef.current
    if (!root) return

    const observer = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          const p = Number((entry.target as HTMLElement).dataset.page)
          if (!Number.isFinite(p) || p < 1) continue
          if (entry.isIntersecting) {
            intersectionRatiosRef.current.set(p, entry.intersectionRatio)
          } else {
            intersectionRatiosRef.current.delete(p)
          }
        }
        const vis = new Set<number>(intersectionRatiosRef.current.keys())
        if (vis.size > 0) {
          setVisiblePages(vis)
          const active = pickActivePage(intersectionRatiosRef.current, currentPage)
          setCurrentPage(active)
        }
      },
      {
        root,
        rootMargin: "200px 0px",
        threshold: [0, 0.1, 0.25, 0.5, 0.75, 1],
      },
    )

    for (const el of slotElementsRef.current.values()) {
      observer.observe(el)
    }

    return () => observer.disconnect()
  }, [status, pageCount, scale])

  // Ctrl+F / Cmd+F keyboard shortcut and reader topbar find event to focus toolbar search input
  useEffect(() => {
    const focusFind = () => {
      findInputRef.current?.focus()
      findInputRef.current?.select()
    }
    const onKeyDown = (event: KeyboardEvent) => {
      if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "f") {
        event.preventDefault()
        focusFind()
      }
    }
    window.addEventListener("keydown", onKeyDown)
    window.addEventListener("quillore:pdf-find", focusFind)
    return () => {
      window.removeEventListener("keydown", onKeyDown)
      window.removeEventListener("quillore:pdf-find", focusFind)
    }
  }, [])

  // Extract all page texts once on demand for full-document Find
  const ensureAllPageTexts = useCallback(async (): Promise<PdfPageTextEntry[]> => {
    if (pageTextsRef.current) return pageTextsRef.current
    if (textExtractPromiseRef.current) return textExtractPromiseRef.current
    const doc = docRef.current
    if (!doc) return []
    const promise = (async () => {
      const entries: PdfPageTextEntry[] = []
      for (let p = 1; p <= doc.numPages; p += 1) {
        try {
          const page = await doc.getPage(p)
          const content = await page.getTextContent()
          const text = (content.items as Array<{ str?: string }>)
            .map((item) => item.str ?? "")
            .join(" ")
          entries.push({ page: p, text })
        } catch {
          entries.push({ page: p, text: "" })
        }
      }
      pageTextsRef.current = entries
      return entries
    })()
    textExtractPromiseRef.current = promise
    return promise
  }, [])

  // Run cross-page Find whenever query changes
  useEffect(() => {
    const q = localFindQuery.trim()
    if (!q || status !== "ready") {
      setMatches([])
      setActiveMatchIdx(-1)
      setSearching(false)
      onFindResult({ query: localFindQuery, current: 0, total: 0, page: null })
      return
    }
    let cancelled = false
    setSearching(true)
    const timer = window.setTimeout(() => {
      void ensureAllPageTexts().then((entries) => {
        if (cancelled) return
        const found = findMatchesAcrossPages(entries, q)
        setMatches(found)
        setSearching(false)
        if (found.length > 0) {
          setActiveMatchIdx(0)
          scrollToPage(found[0].page)
          onFindResult({
            query: localFindQuery,
            current: 1,
            total: found.length,
            page: found[0].page,
          })
        } else {
          setActiveMatchIdx(-1)
          onFindResult({ query: localFindQuery, current: 0, total: 0, page: null })
        }
      })
    }, 150)

    return () => {
      cancelled = true
      window.clearTimeout(timer)
    }
  }, [localFindQuery, status, ensureAllPageTexts])

  useEffect(() => {
    const q = localFindQuery.trim()
    if (!q || status !== "ready" || searching) return
    const message = matches.length > 0 ? `${activeMatchIdx + 1} / ${matches.length}` : t("findNoMatches")
    announcePolite(message, ANNOUNCE_DEBOUNCE_MS)
  }, [localFindQuery, status, searching, matches.length, activeMatchIdx])

  const stepFind = (direction: "next" | "prev") => {
    if (matches.length === 0) return
    const nextIdx = stepMatchIndex(activeMatchIdx, matches.length, direction)
    if (nextIdx < 0) return
    setActiveMatchIdx(nextIdx)
    const match = matches[nextIdx]
    scrollToPage(match.page)
    onFindResult({
      query: localFindQuery,
      current: nextIdx + 1,
      total: matches.length,
      page: match.page,
    })
  }

  const handleCreateHighlight = async (colorOverride?: string) => {
    if (!pendingSelection || savingHighlight) return
    const chosenColor = colorOverride || selectedColor
    if (colorOverride) setSelectedColor(colorOverride)
    setSavingHighlight(true)
    try {
      await executeCreateHighlight({
        attachmentKey,
        parentItemKey,
        color: chosenColor,
        pendingSelection,
        onSelectRect,
        clearPendingSelection: () => setPendingSelection(null),
      })
    } finally {
      setSavingHighlight(false)
    }
  }

  const registerSlot = useCallback((pageNum: number, el: HTMLDivElement | null) => {
    if (el) {
      slotElementsRef.current.set(pageNum, el)
    } else {
      slotElementsRef.current.delete(pageNum)
    }
  }, [])

  const handleMeasured = useCallback((pageNum: number, dims: PageDimensions) => {
    pageDimsRef.current.set(pageNum, dims)
  }, [])

  const renderedPages = useMemo(() => {
    const seeds = new Set<number>(visiblePages)
    seeds.add(currentPage)
    return computeRenderWindow(seeds, pageCount, 1)
  }, [visiblePages, currentPage, pageCount])

  const annotationsByPage = useMemo(() => {
    const map = new Map<number, PdfAnnotation[]>()
    for (const ann of annotations) {
      const p = ann.pageIndex + 1
      const list = map.get(p)
      if (list) list.push(ann)
      else map.set(p, [ann])
    }
    return map
  }, [annotations])

  const activeMatch = activeMatchIdx >= 0 && activeMatchIdx < matches.length ? matches[activeMatchIdx] : null

  const commitPageInput = () => {
    const parsed = Number.parseInt(pageInput.trim(), 10)
    if (Number.isFinite(parsed) && parsed >= 1 && parsed <= pageCount) {
      scrollToPage(parsed)
    } else {
      setPageInput(String(currentPage))
    }
  }

  return (
    <div
      className="pdf-js-stage"
      data-renderer="pdfjs"
      data-paper-tone={paperTone}
      data-display-mode={displayMode}
      data-auto-crop={autoCrop ? "true" : "false"}
      data-area-select={areaSelectMode ? "true" : "false"}
    >
      <div className="pdf-js-toolbar" role="toolbar" aria-label="PDF controls">
        <div className="pdf-js-toolbar-group">
          <button
            type="button"
            className={"pdf-js-btn" + (outlineOpen ? " is-active" : "")}
            disabled={status !== "ready"}
            onClick={() => setOutlineOpen((o) => !o)}
            title="Toggle Table of Contents"
            aria-pressed={outlineOpen}
          >
            TOC{outline.length > 0 ? ` (${outline.length})` : ""}
          </button>
        </div>

        <div className="pdf-js-toolbar-group">
          <button
            type="button"
            className="pdf-js-btn"
            disabled={currentPage <= 1}
            onClick={() => scrollToPage(currentPage - 1)}
            title="Previous page"
          >
            Prev
          </button>
          <div className="pdf-js-page-jump">
            <input
              type="text"
              inputMode="numeric"
              aria-label="Current page"
              className="pdf-js-page-input"
              value={pageInput}
              disabled={pageCount === 0}
              onInput={(e) => setPageInput((e.currentTarget as HTMLInputElement).value)}
              onBlur={commitPageInput}
              onKeyDown={(e) => {
                if (e.key === "Enter") {
                  e.preventDefault()
                  commitPageInput()
                }
              }}
            />
            <span className="pdf-js-page-total">/ {pageCount || "—"}</span>
          </div>
          <button
            type="button"
            className="pdf-js-btn"
            disabled={pageCount === 0 || currentPage >= pageCount}
            onClick={() => scrollToPage(currentPage + 1)}
            title="Next page"
          >
            Next
          </button>
        </div>

        <div className="pdf-js-toolbar-group">
          <button
            type="button"
            className="pdf-js-btn"
            disabled={scale <= MIN_PDF_SCALE}
            onClick={() => {
              setZoomMode("manual")
              setScale((s) => stepScale(s, "out"))
            }}
            title="Zoom out"
            aria-label="Zoom out"
          >
            -
          </button>
          <span className="pdf-js-zoom-readout">{formatZoomPercent(scale)}</span>
          <button
            type="button"
            className="pdf-js-btn"
            disabled={scale >= MAX_PDF_SCALE}
            onClick={() => {
              setZoomMode("manual")
              setScale((s) => stepScale(s, "in"))
            }}
            title="Zoom in"
            aria-label="Zoom in"
          >
            +
          </button>
          <button
            type="button"
            className={"pdf-js-btn" + (zoomMode === "fit-width" ? " is-active" : "")}
            aria-pressed={zoomMode === "fit-width"}
            onClick={() => setZoomMode((m) => (m === "fit-width" ? "manual" : "fit-width"))}
            title="Fit to page width"
          >
            Fit Width
          </button>
        </div>

        <div className="pdf-js-toolbar-group pdf-js-find-group">
          <input
            ref={findInputRef}
            type="search"
            className="pdf-js-find-input"
            placeholder="Find in PDF (Ctrl+F)"
            aria-label="Find in PDF"
            value={localFindQuery}
            onInput={(e) => setLocalFindQuery((e.currentTarget as HTMLInputElement).value)}
            onKeyDown={(e) => {
              if (e.key === "Enter") {
                e.preventDefault()
                stepFind(e.shiftKey ? "prev" : "next")
              } else if (e.key === "Escape") {
                e.preventDefault()
                setLocalFindQuery("")
              }
            }}
          />
          {localFindQuery.trim() ? (
            <span className="pdf-js-find-count">
              {searching
                ? "..."
                : matches.length > 0
                  ? `${activeMatchIdx + 1} / ${matches.length}`
                  : "0 / 0"}
            </span>
          ) : null}
          <button
            type="button"
            className="pdf-js-btn"
            disabled={matches.length === 0}
            onClick={() => stepFind("prev")}
            title="Previous match"
            aria-label="Previous match"
          >
            &lt;
          </button>
          <button
            type="button"
            className="pdf-js-btn"
            disabled={matches.length === 0}
            onClick={() => stepFind("next")}
            title="Next match"
            aria-label="Next match"
          >
            &gt;
          </button>
        </div>

        {pendingSelection ? (
          <div className="pdf-js-toolbar-group pdf-js-highlight-group">
            <HighlightColorPicker
              className="pdf-js-swatch-group"
              label={t("highlightColorPickerAria")}
              selectedColor={selectedColor}
              disabled={savingHighlight}
              onSelect={(color) => void handleCreateHighlight(color)}
            />
            <button
              type="button"
              className="pdf-js-btn is-active"
              disabled={savingHighlight}
              onClick={() => void handleCreateHighlight()}
            >
              {savingHighlight ? "Saving..." : "Highlight"}
            </button>
          </div>
        ) : null}
      </div>

      {status === "error" ? (
        <div className="pdf-status-inline" role="alert">{errorMsg || "Unable to render PDF"}</div>
      ) : (
        <div className="pdf-js-body">
          {outlineOpen ? (
            <aside className="pdf-js-outline-drawer" aria-label="PDF table of contents">
              <div className="pdf-js-outline-header">
                <span>Contents</span>
                <button
                  type="button"
                  className="pdf-js-btn"
                  onClick={() => setOutlineOpen(false)}
                  aria-label="Close outline"
                >
                  ×
                </button>
              </div>
              {outline.length === 0 ? (
                <div className="pdf-js-outline-empty">No outline available</div>
              ) : (
                <OutlineTree
                  items={outline}
                  depth={0}
                  currentPage={currentPage}
                  onNavigate={(p) => scrollToPage(p)}
                />
              )}
            </aside>
          ) : null}

          <div ref={viewportRef} className="pdf-js-viewport">
            {status === "loading" ? (
              <div className="pdf-status-inline" role="status">Loading PDF…</div>
            ) : (
              Array.from({ length: pageCount }, (_, i) => i + 1).map((p) => (
                <PdfJsPage
                  key={attachmentKey + "-" + p}
                  pdfjs={pdfjsRef.current}
                  doc={docRef.current}
                  pageNum={p}
                  scale={scale}
                  rotation={rotation}
                  shouldRender={renderedPages.has(p)}
                  defaultDims={pageDimsRef.current.get(p) ?? defaultDims}
                  annotations={annotationsByPage.get(p) ?? []}
                  focusedAnnotationKey={focusedAnnotationKey}
                  findQuery={localFindQuery}
                  activeMatchIndexInPage={activeMatch?.page === p ? activeMatch.indexInPage : null}
                  onMeasured={handleMeasured}
                  onSelectionCaptured={setPendingSelection}
                  registerSlot={registerSlot}
                />
              ))
            )}
          </div>
        </div>
      )}
    </div>
  )
}
