import { memo } from "preact/compat"
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "preact/hooks"
import pdfWorkerSrc from "pdfjs-dist/legacy/build/pdf.worker.mjs?url"
import { DEFAULT_HIGHLIGHT_COLOR, ZOTERO_COLORS } from "../annotation-geometry"
import {
  createAnnotation,
  deleteAnnotation,
  deleteAnnotationWithUndo,
  resolveAnnotationKey,
  updateAnnotation,
  type PdfAnnotation,
} from "../annotations-state"
import { appendExcerptToNote, showEditToast } from "../edit-state"
import { locale, t } from "../i18n"
import { itemsSignal } from "../library-data"
import { ANNOUNCE_DEBOUNCE_MS, announcePolite } from "../live-announcer"
import { MarkdownNoteDocument } from "../markdown/note-document"
import { HighlightColorPicker } from "./a11y/HighlightColorPicker"
import type { AnchorRectLike } from "./anchored-position"
import { AnchoredPopover } from "./AnchoredPopover"
import { TrashIcon } from "./Icons"
import { PdfStageSkeleton } from "./LoadingSkeletons"
import { PdfOutlinePanel } from "./PdfOutlinePanel"
import { getPdfAssetBase } from "../lib/assetUrl"
import { hasBlockingOverlay } from "../lib/blocking-overlay"
import { getScrollBehavior } from "../lib/motion"
import { useNarrowViewport } from "../lib/viewport"
import {
  commitOffscreenToLiveCanvas,
  computeBufferDimensions,
  getCappedDevicePixelRatio,
  releaseCanvasBuffer,
} from "../lib/pdfCanvasBuffer"
import {
  clearActivePdfController,
  createPdfJsController,
  setActivePdfController,
  type PdfViewOptionsPatch,
  type PdfZoomCommand,
} from "../lib/pdfController"
import {
  applyTextLayerFindHighlights,
  arePageSetsEqual,
  clampScale,
  clientRectsToPdfPointRectsWithViewport,
  computeAnchoredScrollOffset,
  computeAnnotationAnchorBox,
  computeDisplayDimensions,
  computeEffectiveRotation,
  computeFitPageScale,
  computeFitWidthScale,
  computeRenderWindow,
  computeSelectionAnchorBox,
  computeWheelZoomScale,
  createNavigationHistory,
  extractPdfPageTexts,
  findHitAnnotationAtPoint,
  findMatchesAcrossPages,
  FIT_RESIZE_DEBOUNCE_MS,
  formatZoomPercent,
  isZoomWheelEvent,
  normalizePdfOutline,
  normalizeRotation,
  normalizeWheelDeltaY,
  pickActivePage,
  projectPdfRectToViewportBox,
  reconcileActiveMatchIndex,
  recordHistoryJump,
  resolveSelectionAnchorRect,
  shouldCommitFitScale,
  shouldOpenHighlightOnClick,
  stepHistoryBack,
  stepHistoryForward,
  stepMatchIndex,
  stepScale,
  type PdfJsViewportLike,
  type PdfNavigationHistory,
  type PdfOutlineItem,
  type PdfPageTextEntry,
  type PdfSearchMatch,
  type SelectionAnchorBox,
} from "../lib/pdfJsHelpers"
import type { PaperTone, PdfDisplayMode, PdfFindResult, PdfStateEvent, PdfZoomMode } from "../types"
import "./pdf-highlight-popover.css"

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
  onRegisterFindStepper?: (stepper: ((direction: "next" | "prev") => void) | null) => void
  onSelectRect?: (pageIndex: number, rect: [number, number, number, number], text: string) => void
}

export function handlePdfJsFindKeyDown(event: KeyboardEvent): boolean {
  if (event.defaultPrevented) return false
  if (hasBlockingOverlay()) return false
  if ((event.ctrlKey || event.metaKey) && !event.altKey && !event.shiftKey && event.key.toLowerCase() === "f") {
    event.preventDefault()
    window.dispatchEvent(new CustomEvent("quillore:pdf-find"))
    return true
  }
  return false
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
  if (!options.attachmentKey || options.pendingSelection.rects.length === 0) {
    return null
  }
  const notifyError = options.notifyError ?? ((message: string) => showEditToast(message, undefined, 3600))
  const clearSelection = options.clearSelection ?? (() => window.getSelection()?.removeAllRanges())
  let notified = false
  const notify = (message: string) => {
    notified = true
    notifyError(message)
  }
  const payload = {
    attachmentKey: options.attachmentKey,
    parentItemKey: options.parentItemKey,
    color: options.color,
    pageIndex: options.pendingSelection.pageNum - 1,
    pageLabel: String(options.pendingSelection.pageNum),
    text: options.pendingSelection.text,
    rects: options.pendingSelection.rects,
    pageHeight: options.pendingSelection.pageHeight,
  }
  try {
    const createPromise = options.create
      ? options.create(payload)
      : createAnnotation(payload, { notifyError: notify })
    if (options.onSelectRect && options.pendingSelection.rects.length > 0) {
      options.onSelectRect(options.pendingSelection.pageNum - 1, options.pendingSelection.rects[0], options.pendingSelection.text)
    }
    clearSelection()
    options.clearPendingSelection()
    const created = await createPromise
    if (!created) {
      if (!notified) notify(t("operationFailed"))
      return null
    }
    showEditToast(t("highlightAdded"), () => {
      void deleteAnnotation(created.key)
    })
    return created
  } catch (error) {
    if (!notified) {
      notify(error instanceof Error && error.message ? error.message : t("operationFailed"))
    }
    return null
  }
}

export { computeSelectionAnchorBox, resolveSelectionAnchorRect, type SelectionAnchorBox }

export const SELECTION_CHANGE_DEBOUNCE_MS = 80
export const ZOOM_HUD_HIDE_DELAY_MS = 1200
export const PAGE_ARRIVAL_DURATION_MS = 700

const MANUAL_SCROLL_KEYS = new Set([
  "ArrowUp",
  "ArrowDown",
  "PageUp",
  "PageDown",
  "Home",
  "End",
  " ",
])

export type PendingSelection = {
  pageNum: number
  text: string
  rects: [number, number, number, number][]
  pageHeight: number
  anchorBox?: SelectionAnchorBox | null
}

type PageDimensions = {
  pdfWidth: number
  pdfHeight: number
  intrinsicRotation: 0 | 90 | 180 | 270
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
  applyTextLayerFindHighlights(container, query, activeIndexInPage)
}

const EMPTY_ANNOTATIONS: readonly PdfAnnotation[] = Object.freeze([])

export type PdfJsPageProps = {
  pdfjs: any
  doc: any
  pageNum: number
  scale: number
  rotation: 0 | 90 | 180 | 270
  shouldRender: boolean
  defaultDims: PageDimensions
  annotations: readonly PdfAnnotation[]
  focusedAnnotationKey: string | null
  editingAnnotationKey?: string | null
  findQuery: string
  activeMatchIndexInPage: number | null
  isArriving?: boolean
  hasPendingSelection?: boolean
  highlightBarRef?: { current: HTMLDivElement | null }
  onMeasured: (pageNum: number, dims: PageDimensions) => void
  onAnnotationsRendered?: (pageNum: number) => void
  onSelectionCaptured: (sel: PendingSelection | null) => void
  onSelectAnnotation?: (selection: {
    annotation: PdfAnnotation
    pageNum: number
    anchorBox: SelectionAnchorBox | null
    triggerEl?: HTMLElement | null
  }) => void
  onFocusHighlightBar?: () => boolean
  onDismissSelection?: () => void
  registerSlot: (pageNum: number, el: HTMLDivElement | null) => void
}

function isFocusInsideHighlightBar(highlightBarRef?: { current: HTMLDivElement | null }): boolean {
  if (typeof document === "undefined") return false
  const active = document.activeElement as (Node & { closest?: (selector: string) => Element | null }) | null
  if (!active) return false
  if (highlightBarRef?.current?.contains(active)) return true
  return Boolean(typeof active.closest === "function" && active.closest(".pdf-js-highlight-bar"))
}

export const PdfJsPage = memo(function PdfJsPage({
  pdfjs,
  doc,
  pageNum,
  scale,
  rotation,
  shouldRender,
  defaultDims,
  annotations,
  focusedAnnotationKey,
  editingAnnotationKey = null,
  findQuery,
  activeMatchIndexInPage,
  isArriving = false,
  hasPendingSelection = false,
  highlightBarRef,
  onMeasured,
  onAnnotationsRendered,
  onSelectionCaptured,
  onSelectAnnotation,
  onFocusHighlightBar,
  onDismissSelection,
  registerSlot,
}: PdfJsPageProps) {
  const wrapRef = useRef<HTMLDivElement | null>(null)
  const canvasRef = useRef<HTMLCanvasElement | null>(null)
  const textLayerRef = useRef<HTMLDivElement | null>(null)
  const pointerDownRef = useRef<{ x: number; y: number; button: number } | null>(null)
  const renderedDocRef = useRef<any>(null)
  const hasFrameRef = useRef(false)
  const swapRafRef = useRef<number | null>(null)
  const [dims, setDims] = useState<PageDimensions>(defaultDims)
  const [rendered, setRendered] = useState(false)
  const [swapping, setSwapping] = useState(false)
  const [textLayerReady, setTextLayerReady] = useState(false)
  const [activeViewport, setActiveViewport] = useState<PdfJsViewportLike | null>(null)

  const effectiveRotation = computeEffectiveRotation(dims.intrinsicRotation, rotation)
  const displayDims = computeDisplayDimensions(dims.pdfWidth, dims.pdfHeight, effectiveRotation)
  const viewportWidth = Math.max(1, Math.round(displayDims.width * scale))
  const viewportHeight = Math.max(1, Math.round(displayDims.height * scale))

  useEffect(() => {
    return () => {
      if (swapRafRef.current !== null) {
        window.cancelAnimationFrame?.(swapRafRef.current)
        swapRafRef.current = null
      }
      hasFrameRef.current = false
      renderedDocRef.current = null
      releaseCanvasBuffer(canvasRef.current)
    }
  }, [])

  useEffect(() => {
    setTextLayerReady(false)
    if (!shouldRender || !doc || !pdfjs) {
      hasFrameRef.current = false
      renderedDocRef.current = null
      setRendered(false)
      setSwapping(false)
      setActiveViewport(null)
      releaseCanvasBuffer(canvasRef.current)
      return
    }
    if (renderedDocRef.current !== doc) {
      hasFrameRef.current = false
      renderedDocRef.current = doc
      setRendered(false)
      setSwapping(false)
    }
    let cancelled = false
    let renderTask: { cancel: () => void; promise: Promise<unknown> } | null = null
    let textLayerInstance: { cancel?: () => void; render: () => Promise<unknown> } | null = null
    let offscreenCanvas: HTMLCanvasElement | null = null

    ;(async () => {
      try {
        const page = await doc.getPage(pageNum)
        if (cancelled) return
        const intrinsicRotation = normalizeRotation(page.rotate || 0)
        const unscaled = page.getViewport({ scale: 1, rotation: 0 })
        const nextDims: PageDimensions = {
          pdfWidth: unscaled.width,
          pdfHeight: unscaled.height,
          intrinsicRotation,
        }
        setDims(nextDims)
        onMeasured(pageNum, nextDims)

        const effectiveRot = computeEffectiveRotation(intrinsicRotation, rotation)
        const viewport = page.getViewport({ scale, rotation: effectiveRot })
        setActiveViewport(viewport)
        const liveCanvas = canvasRef.current
        if (!liveCanvas || cancelled) return

        const dpr = getCappedDevicePixelRatio(window.devicePixelRatio)
        const { width: targetWidth, height: targetHeight } = computeBufferDimensions(
          viewport.width,
          viewport.height,
          dpr,
        )

        offscreenCanvas = document.createElement("canvas")
        offscreenCanvas.width = targetWidth
        offscreenCanvas.height = targetHeight
        const offscreenCtx = offscreenCanvas.getContext("2d")
        if (!offscreenCtx) {
          releaseCanvasBuffer(offscreenCanvas)
          offscreenCanvas = null
          return
        }

        const renderParams: Record<string, unknown> = {
          canvasContext: offscreenCtx,
          viewport,
        }
        if (dpr !== 1) {
          renderParams.transform = [dpr, 0, 0, dpr, 0, 0]
        }
        renderTask = page.render(renderParams)
        await renderTask!.promise
        if (cancelled || !offscreenCanvas) {
          releaseCanvasBuffer(offscreenCanvas)
          offscreenCanvas = null
          return
        }

        const targetLiveCanvas = canvasRef.current
        if (!targetLiveCanvas) {
          releaseCanvasBuffer(offscreenCanvas)
          offscreenCanvas = null
          return
        }

        const hadPreviousFrame = hasFrameRef.current
        const committed = commitOffscreenToLiveCanvas(offscreenCanvas, targetLiveCanvas)
        offscreenCanvas = null
        if (!committed) return

        hasFrameRef.current = true
        if (hadPreviousFrame) {
          if (swapRafRef.current !== null) {
            window.cancelAnimationFrame?.(swapRafRef.current)
            swapRafRef.current = null
          }
          if (typeof window.requestAnimationFrame === "function") {
            setSwapping(true)
            swapRafRef.current = window.requestAnimationFrame(() => {
              swapRafRef.current = null
              setSwapping(false)
            })
          } else {
            setSwapping(false)
          }
        }
        setRendered(true)

        const textEl = textLayerRef.current
        if (textEl && pdfjs.TextLayer) {
          textEl.innerHTML = ""
          textEl.style.setProperty("--scale-factor", String(viewport.scale))
          textEl.style.setProperty("--total-scale-factor", String(viewport.scale))
          const textContent = await page.getTextContent()
          if (cancelled) return
          textLayerInstance = new pdfjs.TextLayer({
            textContentSource: textContent,
            container: textEl,
            viewport,
          })
          await textLayerInstance!.render()
          if (cancelled) return
          setTextLayerReady(true)
        }
      } catch (err: any) {
        releaseCanvasBuffer(offscreenCanvas)
        offscreenCanvas = null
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
      releaseCanvasBuffer(offscreenCanvas)
      offscreenCanvas = null
    }
  }, [shouldRender, doc, pdfjs, pageNum, scale, rotation])

  useEffect(() => {
    const textEl = textLayerRef.current
    if (!textEl || !textLayerReady) return
    highlightTextLayerMatches(textEl, findQuery, activeMatchIndexInPage)
  }, [findQuery, activeMatchIndexInPage, textLayerReady])

  useEffect(() => {
    if (!shouldRender || !activeViewport) return
    onAnnotationsRendered?.(pageNum)
  }, [shouldRender, activeViewport, annotations, pageNum, onAnnotationsRendered])

  const captureSelection = useCallback(
    (source: "pointer" | "keyboard" | "selectionchange") => {
      const host = wrapRef.current
      if (!host) return
      const sel = window.getSelection?.()
      if (!sel || sel.isCollapsed || sel.rangeCount === 0) {
        if (isFocusInsideHighlightBar(highlightBarRef)) return
        if (source === "selectionchange") {
          const anchorInHost = Boolean(sel?.anchorNode && host.contains(sel.anchorNode))
          if (!hasPendingSelection && !anchorInHost) return
        }
        onSelectionCaptured(null)
        return
      }
      const range = sel.getRangeAt(0)
      if (!host.contains(range.commonAncestorContainer)) {
        return
      }
      const text = sel.toString().trim()
      if (!text) {
        if (!isFocusInsideHighlightBar(highlightBarRef)) {
          onSelectionCaptured(null)
        }
        return
      }
      const hostRect = host.getBoundingClientRect()
      if (!activeViewport) {
        onSelectionCaptured(null)
        return
      }
      const rawRects = Array.from(range.getClientRects()).map((r) => ({
        left: r.left - hostRect.left,
        top: r.top - hostRect.top,
        width: r.width,
        height: r.height,
      }))
      const pageW = hostRect.width || viewportWidth
      const pageH = hostRect.height || viewportHeight
      const pdfRects = clientRectsToPdfPointRectsWithViewport(
        rawRects,
        activeViewport,
        pageW,
        pageH,
      )
      if (pdfRects.length === 0) {
        onSelectionCaptured(null)
        return
      }
      const anchorBox = computeSelectionAnchorBox(rawRects, pageW, pageH)
      onSelectionCaptured({
        pageNum,
        text,
        rects: pdfRects,
        pageHeight: dims.pdfHeight,
        anchorBox,
      })
    },
    [
      activeViewport,
      dims.pdfHeight,
      hasPendingSelection,
      highlightBarRef,
      onSelectionCaptured,
      pageNum,
      viewportHeight,
      viewportWidth,
    ],
  )

  useEffect(() => {
    if (!shouldRender || typeof document === "undefined") return
    let timer: ReturnType<typeof setTimeout> | null = null
    const handleSelectionChange = () => {
      const host = wrapRef.current
      if (!host) return
      const sel = window.getSelection?.()
      const hasRangeInHost = Boolean(
        sel && !sel.isCollapsed && sel.rangeCount > 0 && host.contains(sel.getRangeAt(0).commonAncestorContainer),
      )
      const anchorInHost = Boolean(sel?.anchorNode && host.contains(sel.anchorNode))
      if (!hasRangeInHost && !anchorInHost && !hasPendingSelection) {
        return
      }
      if (timer !== null) {
        clearTimeout(timer)
      }
      timer = setTimeout(() => {
        timer = null
        captureSelection("selectionchange")
      }, SELECTION_CHANGE_DEBOUNCE_MS)
    }
    document.addEventListener("selectionchange", handleSelectionChange)
    return () => {
      if (timer !== null) {
        clearTimeout(timer)
      }
      document.removeEventListener("selectionchange", handleSelectionChange)
    }
  }, [shouldRender, hasPendingSelection, captureSelection])

  const handleMouseDown = (event: MouseEvent) => {
    pointerDownRef.current = {
      x: event.clientX,
      y: event.clientY,
      button: event.button,
    }
  }

  const handleMouseUp = () => {
    captureSelection("pointer")
  }

  const handleClick = (event: MouseEvent) => {
    const down = pointerDownRef.current
    pointerDownRef.current = null
    const dragDistancePx = down ? Math.hypot(event.clientX - down.x, event.clientY - down.y) : 0
    const sel = window.getSelection?.()
    const selectionCollapsed = !sel || sel.isCollapsed
    const selectionText = sel ? sel.toString() : ""
    if (
      !shouldOpenHighlightOnClick({
        button: event.button,
        detail: event.detail,
        dragDistancePx,
        selectionCollapsed,
        selectionText,
      })
    ) {
      return
    }
    const host = wrapRef.current
    if (!host || !activeViewport || !onSelectAnnotation || annotations.length === 0) return
    const hostRect = host.getBoundingClientRect()
    const point = {
      x: event.clientX - hostRect.left,
      y: event.clientY - hostRect.top,
    }
    const pageW = hostRect.width || viewportWidth
    const pageH = hostRect.height || viewportHeight
    const hit = findHitAnnotationAtPoint(point, annotations, activeViewport, pageW, pageH)
    if (!hit) return
    onSelectAnnotation({
      annotation: hit.annotation,
      pageNum,
      anchorBox: hit.anchorBox,
      triggerEl: textLayerRef.current,
    })
  }

  const handleKeyUp = (event: KeyboardEvent) => {
    if (event.key === "Escape" || event.key === "Tab") return
    captureSelection("keyboard")
  }

  const handleKeyDown = (event: KeyboardEvent) => {
    if (!hasPendingSelection) return
    if (event.key === "Escape") {
      event.preventDefault()
      event.stopPropagation()
      onDismissSelection?.()
      return
    }
    if (event.key === "Tab" && !event.shiftKey && !event.altKey && !event.ctrlKey && !event.metaKey) {
      if (onFocusHighlightBar?.()) {
        event.preventDefault()
      }
    }
  }

  const slotRef = useCallback(
    (el: HTMLDivElement | null) => registerSlot(pageNum, el),
    [registerSlot, pageNum],
  )

  return (
    <div
      ref={slotRef}
      className={"pdf-js-page-slot" + (isArriving ? " is-arriving" : "")}
      data-page={pageNum}
      style={{ width: viewportWidth + "px", height: viewportHeight + "px" }}
    >
      {shouldRender ? (
        <div
          ref={wrapRef}
          className="pdf-js-page-wrap"
          style={{ width: viewportWidth + "px", height: viewportHeight + "px" }}
          onMouseDown={handleMouseDown}
          onMouseUp={handleMouseUp}
          onClick={handleClick}
          onKeyUp={handleKeyUp}
          onKeyDown={handleKeyDown}
        >
          <canvas
            ref={canvasRef}
            className={
              "pdf-js-canvas" +
              (rendered ? " is-rendered" : "") +
              (swapping ? " is-swapping" : "")
            }
          />
          <div className="pdf-js-annotation-layer">
            {activeViewport
              ? annotations.flatMap((ann) => {
                  const isFocused = focusedAnnotationKey === ann.key
                  const isEditing = editingAnnotationKey === ann.key
                  const snippet = (ann.text || (ann.type === "note" ? t("stickyNote") : t("highlight"))).slice(0, 60)
                  let renderedFirst = false
                  return ann.rects.flatMap((rect, idx) => {
                    const box = projectPdfRectToViewportBox(rect, activeViewport)
                    if (!box) return []
                    const isPrimaryTarget = !renderedFirst
                    renderedFirst = true
                    return [
                      <div
                        key={ann.key + "-" + idx}
                        data-annotation-key={ann.key}
                        className={
                          "pdf-js-highlight" +
                          (isFocused ? " is-focused" : "") +
                          (isEditing ? " is-editing" : "")
                        }
                        title={ann.text || undefined}
                        role={isPrimaryTarget ? "button" : undefined}
                        tabIndex={isPrimaryTarget ? 0 : undefined}
                        aria-label={
                          isPrimaryTarget
                            ? t("pdfHighlightTargetAria", ann.pageLabel || String(pageNum), snippet)
                            : undefined
                        }
                        aria-haspopup={isPrimaryTarget ? "dialog" : undefined}
                        aria-expanded={isPrimaryTarget ? isEditing : undefined}
                        onKeyDown={
                          isPrimaryTarget
                            ? (event) => {
                                if (event.key === "Enter" || event.key === " ") {
                                  event.preventDefault()
                                  event.stopPropagation()
                                  const anchorBox = computeAnnotationAnchorBox(
                                    ann.rects,
                                    activeViewport,
                                    viewportWidth,
                                    viewportHeight,
                                  )
                                  onSelectAnnotation?.({
                                    annotation: ann,
                                    pageNum,
                                    anchorBox,
                                    triggerEl: event.currentTarget as HTMLElement,
                                  })
                                }
                              }
                            : undefined
                        }
                        style={{
                          position: "absolute",
                          left: box.left + "px",
                          top: box.top + "px",
                          width: box.width + "px",
                          height: box.height + "px",
                          backgroundColor: ann.color || DEFAULT_HIGHLIGHT_COLOR,
                        }}
                      />,
                    ]
                  })
                })
              : null}
          </div>
          <div
            ref={textLayerRef}
            className="pdf-js-text-layer textLayer"
            role="region"
            tabIndex={0}
            aria-label={t("pdfPageTextAria", pageNum)}
          />
        </div>
      ) : (
        <div className="pdf-js-page-placeholder" aria-hidden="true">
          <span>{pageNum}</span>
        </div>
      )}
    </div>
  )
})

export type PdfHighlightBarProps = {
  barRef?: { current: HTMLDivElement | null }
  selectedColor: string
  savingHighlight?: boolean
  onSelectColor: (color: string) => void
  onCreateHighlight: () => void
  onDismiss: () => void
}

export function PdfHighlightBar({
  barRef,
  selectedColor,
  savingHighlight = false,
  onSelectColor,
  onCreateHighlight,
  onDismiss,
}: PdfHighlightBarProps) {
  return (
    <div
      ref={barRef}
      className="pdf-js-highlight-bar"
      role="toolbar"
      tabIndex={-1}
      aria-label={t("pdfHighlightBarAria")}
      onMouseDown={(event) => {
        event.preventDefault()
      }}
      onKeyDown={(event) => {
        if (event.key === "Escape") {
          event.preventDefault()
          event.stopPropagation()
          onDismiss()
        }
      }}
    >
      <HighlightColorPicker
        className="pdf-js-swatch-group"
        label={t("highlightColorPickerAria")}
        selectedColor={selectedColor}
        disabled={savingHighlight}
        onSelect={onSelectColor}
      />
      <button
        type="button"
        className="pdf-js-btn is-active"
        disabled={savingHighlight}
        onClick={onCreateHighlight}
      >
        {savingHighlight ? t("saving") : t("pdfHighlightAction")}
      </button>
    </div>
  )
}

export type PdfHighlightEditPopoverProps = {
  annotation: PdfAnnotation
  onChangeColor: (color: string) => void
  onSaveComment: (comment: string) => void
  onQuote?: () => void
  onDelete: () => void
  onClose: () => void
}

export function PdfHighlightEditPopover({
  annotation,
  onChangeColor,
  onSaveComment,
  onQuote,
  onDelete,
  onClose,
}: PdfHighlightEditPopoverProps) {
  const [commentDraft, setCommentDraft] = useState(annotation.comment)
  const syncedRef = useRef({ key: annotation.key, comment: annotation.comment })

  useEffect(() => {
    if (syncedRef.current.key !== annotation.key || syncedRef.current.comment !== annotation.comment) {
      syncedRef.current = { key: annotation.key, comment: annotation.comment }
      setCommentDraft(annotation.comment)
    }
  }, [annotation.key, annotation.comment])

  const trimmedDraft = commentDraft.trim()
  const isDirty = trimmedDraft !== annotation.comment.trim()

  const handleSubmit = (event: Event) => {
    event.preventDefault()
    if (isDirty) {
      onSaveComment(trimmedDraft)
    }
    onClose()
  }

  return (
    <div
      className="pdf-js-highlight-popover"
      onKeyDown={(event) => {
        if (event.key === "Escape") {
          event.preventDefault()
          event.stopPropagation()
          onClose()
        }
      }}
    >
      <div className="pdf-js-highlight-popover-row">
        <HighlightColorPicker
          className="pdf-js-swatch-group"
          label={t("highlightColorPickerAria")}
          selectedColor={annotation.color}
          onSelect={onChangeColor}
        />
        <div className="pdf-js-highlight-popover-actions">
          {onQuote ? (
            <button
              type="button"
              className="pdf-js-btn"
              onClick={onQuote}
              title={t("noteQuoteToNote")}
            >
              {t("noteQuoteToNote")}
            </button>
          ) : null}
          <button
            type="button"
            className="pdf-js-btn pdf-js-btn-danger"
            aria-label={t("deleteHighlightAria")}
            title={t("delete")}
            onClick={onDelete}
          >
            <TrashIcon size={13} />
          </button>
        </div>
      </div>
      <form className="pdf-js-highlight-popover-comment" onSubmit={handleSubmit}>
        <input
          type="text"
          className="pdf-js-comment-input"
          aria-label={t("annotationCommentAria")}
          placeholder={t("annotationCommentPlaceholder")}
          value={commentDraft}
          onInput={(event) => setCommentDraft((event.currentTarget as HTMLInputElement).value)}
        />
        <button
          type="submit"
          className="pdf-js-btn is-active"
          disabled={!isDirty}
        >
          {t("save")}
        </button>
      </form>
    </div>
  )
}

export function PdfJsStage({
  attachmentKey,
  parentItemKey = "",
  initialPage,
  scale: initialScaleProp,
  findQuery,
  annotations,
  highlightColor: initialHighlightColor,
  outlineOpen: controlledOutlineOpen,
  onOutlineOpenChange,
  onStateChange,
  onFindResult,
  onRegisterFindStepper,
  onSelectRect,
}: PdfJsStageProps) {
  const viewportRef = useRef<HTMLDivElement | null>(null)
  const highlightBarRef = useRef<HTMLDivElement | null>(null)
  const slotElementsRef = useRef<Map<number, HTMLDivElement>>(new Map())
  const intersectionRatiosRef = useRef<Map<number, number>>(new Map())
  const pageDimsRef = useRef<Map<number, PageDimensions>>(new Map())
  const pageTextsRef = useRef<PdfPageTextEntry[] | null>(null)
  const partialPageTextsRef = useRef<PdfPageTextEntry[]>([])
  const pageTextListenersRef = useRef<Set<(entries: PdfPageTextEntry[]) => void>>(new Set())
  const textExtractPromiseRef = useRef<Promise<PdfPageTextEntry[]> | null>(null)
  const docGenerationRef = useRef(0)
  const docAbortRef = useRef<AbortController | null>(null)
  const activeMatchRef = useRef<PdfSearchMatch | null>(null)
  const docRef = useRef<any>(null)
  const pdfjsRef = useRef<any>(null)
  const pendingPageRef = useRef<number | null>(null)
  const pendingAnnotationKeyRef = useRef<string | null>(null)
  const pendingHighlightCenterRef = useRef<{ key: string; pageNum: number } | null>(null)
  const focusTimerRef = useRef<number | null>(null)
  const zoomHudTimerRef = useRef<number | null>(null)
  const arrivingTimerRef = useRef<number | null>(null)
  const pendingWheelDeltaRef = useRef(0)
  const pendingWheelAnchorRef = useRef<{ x: number; y: number } | null>(null)
  const wheelRafRef = useRef<number | null>(null)
  const pendingScrollAnchorRef = useRef<{
    scrollLeft: number
    scrollTop: number
    pointerX: number
    pointerY: number
    prevScale: number
    nextScale: number
  } | null>(null)

  const [status, setStatus] = useState<"loading" | "ready" | "error">("loading")
  const [errorMsg, setErrorMsg] = useState("")
  const [pageCount, setPageCount] = useState(0)
  const [currentPage, setCurrentPage] = useState(Math.max(1, initialPage))
  const [defaultDims, setDefaultDims] = useState<PageDimensions>({
    pdfWidth: 612,
    pdfHeight: 792,
    intrinsicRotation: 0,
  })
  const [zoomMode, setZoomMode] = useState<PdfZoomMode>("fit-width")
  const [scale, setScale] = useState(() => clampScale(initialScaleProp || 1))
  const [zoomHudVisible, setZoomHudVisible] = useState(false)
  const [arrivingPage, setArrivingPage] = useState<number | null>(null)
  const [displayMode, setDisplayMode] = useState<PdfDisplayMode>("single")
  const [paperTone, setPaperTone] = useState<PaperTone>("warmMatte")
  const [rotation, setRotation] = useState<0 | 90 | 180 | 270>(0)
  const [navHistory, setNavHistory] = useState<PdfNavigationHistory>(() => createNavigationHistory())
  const [focusedAnnotationKey, setFocusedAnnotationKey] = useState<string | null>(null)
  const [visiblePages, setVisiblePages] = useState<Set<number>>(() => new Set([Math.max(1, initialPage)]))

  const isNarrowViewport = useNarrowViewport()
  const [outline, setOutline] = useState<PdfOutlineItem[]>([])
  const [outlineLoading, setOutlineLoading] = useState(false)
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

  const [matches, setMatches] = useState<PdfSearchMatch[]>([])
  const [activeMatchIdx, setActiveMatchIdx] = useState(-1)
  const [searching, setSearching] = useState(false)

  const [pendingSelection, setPendingSelection] = useState<PendingSelection | null>(null)
  const [selectedColor, setSelectedColor] = useState<string>(initialHighlightColor || ZOTERO_COLORS[0])
  const [editingTarget, setEditingTarget] = useState<{
    key: string
    pageNum: number
    anchorBox: SelectionAnchorBox | null
  } | null>(null)
  const editingTriggerRef = useRef<HTMLElement | null>(null)

  const stateRef = useRef({
    status,
    pageCount,
    currentPage,
    scale,
    zoomMode,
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
    scale,
    zoomMode,
    defaultDims,
    rotation,
    displayMode,
    annotations,
    navHistory,
  }

  const showZoomHud = useCallback(() => {
    setZoomHudVisible(true)
    if (zoomHudTimerRef.current !== null) {
      window.clearTimeout(zoomHudTimerRef.current)
    }
    zoomHudTimerRef.current = window.setTimeout(() => {
      setZoomHudVisible(false)
      zoomHudTimerRef.current = null
    }, ZOOM_HUD_HIDE_DELAY_MS)
  }, [])

  const triggerPageArrival = useCallback((targetPage: number) => {
    const total = stateRef.current.pageCount
    const clamped = total > 0 ? Math.min(total, Math.max(1, Math.floor(targetPage))) : Math.max(1, Math.floor(targetPage))
    setArrivingPage(clamped)
    if (arrivingTimerRef.current !== null) {
      window.clearTimeout(arrivingTimerRef.current)
    }
    arrivingTimerRef.current = window.setTimeout(() => {
      setArrivingPage(null)
      arrivingTimerRef.current = null
    }, PAGE_ARRIVAL_DURATION_MS)
  }, [])

  const cancelPendingHighlightCenter = useCallback(() => {
    pendingHighlightCenterRef.current = null
  }, [])

  const tryCenterPendingHighlight = useCallback((): boolean => {
    const pending = pendingHighlightCenterRef.current
    if (!pending) return false
    const escaped =
      typeof CSS !== "undefined" && typeof CSS.escape === "function" ? CSS.escape(pending.key) : pending.key
    const el = viewportRef.current?.querySelector<HTMLElement>(`[data-annotation-key="${escaped}"]`)
    if (!el) return false
    pendingHighlightCenterRef.current = null
    el.scrollIntoView({ behavior: getScrollBehavior("smooth"), block: "center", inline: "nearest" })
    return true
  }, [])

  const handleAnnotationsRendered = useCallback(
    (pageNum: number) => {
      const pending = pendingHighlightCenterRef.current
      if (!pending || pending.pageNum !== pageNum) return
      tryCenterPendingHighlight()
    },
    [tryCenterPendingHighlight],
  )

  useEffect(() => {
    return () => {
      if (zoomHudTimerRef.current !== null) {
        window.clearTimeout(zoomHudTimerRef.current)
        zoomHudTimerRef.current = null
      }
      if (arrivingTimerRef.current !== null) {
        window.clearTimeout(arrivingTimerRef.current)
        arrivingTimerRef.current = null
      }
      if (wheelRafRef.current !== null) {
        window.cancelAnimationFrame?.(wheelRafRef.current)
        wheelRafRef.current = null
      }
    }
  }, [])

  useEffect(() => {
    if (initialHighlightColor) setSelectedColor(initialHighlightColor)
  }, [initialHighlightColor])

  useEffect(() => {
    setEditingTarget(null)
  }, [attachmentKey])

  const editingAnnotation = useMemo(() => {
    if (!editingTarget) return null
    const resolvedKey = resolveAnnotationKey(editingTarget.key)
    return annotations.find((a) => a.key === resolvedKey || a.key === editingTarget.key) ?? null
  }, [editingTarget, annotations])

  const handleSelectionCaptured = useCallback((sel: PendingSelection | null) => {
    if (sel) {
      setEditingTarget(null)
    }
    setPendingSelection(sel)
  }, [])

  const handleSelectAnnotation = useCallback(
    (selection: {
      annotation: PdfAnnotation
      pageNum: number
      anchorBox: SelectionAnchorBox | null
      triggerEl?: HTMLElement | null
    }) => {
      setPendingSelection(null)
      editingTriggerRef.current = selection.triggerEl ?? null
      setEditingTarget({
        key: selection.annotation.key,
        pageNum: selection.pageNum,
        anchorBox: selection.anchorBox,
      })
    },
    [],
  )

  const closeEditingAnnotation = useCallback(() => {
    setEditingTarget(null)
  }, [])

  const computeEffectiveDims = useCallback((pageNum: number, rot: 0 | 90 | 180 | 270): PageDimensions => {
    const raw = pageDimsRef.current.get(pageNum) ?? stateRef.current.defaultDims
    const effectiveRot = computeEffectiveRotation(raw.intrinsicRotation, rot)
    const display = computeDisplayDimensions(raw.pdfWidth, raw.pdfHeight, effectiveRot)
    return {
      pdfWidth: display.width,
      pdfHeight: display.height,
      intrinsicRotation: raw.intrinsicRotation,
    }
  }, [])

  const scrollToPage = useCallback(
    (
      targetPage: number,
      behavior: ScrollBehavior = getScrollBehavior("smooth"),
      opts?: { recordHistory?: boolean },
    ) => {
      const { pageCount: total, currentPage: fromPage } = stateRef.current
      cancelPendingHighlightCenter()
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
        if (prev.has(clamped)) return prev
        const next = new Set(prev)
        next.add(clamped)
        return next
      })
      const el = slotElementsRef.current.get(clamped)
      if (el) {
        el.scrollIntoView({ behavior: getScrollBehavior(behavior), block: "start" })
      }
    },
    [cancelPendingHighlightCenter],
  )

  const focusAnnotationByKey = useCallback(
    (key: string) => {
      const { status: currentStatus, annotations: list } = stateRef.current
      if (currentStatus !== "ready") {
        pendingAnnotationKeyRef.current = key
        return
      }
      const match = list.find((a) => a.key === key)
      if (!match) {
        pendingAnnotationKeyRef.current = key
        return
      }
      if (pendingAnnotationKeyRef.current === key) {
        pendingAnnotationKeyRef.current = null
      }
      const targetPage = match.pageIndex + 1
      scrollToPage(targetPage, getScrollBehavior("smooth"), { recordHistory: true })
      pendingHighlightCenterRef.current = { key, pageNum: targetPage }
      setFocusedAnnotationKey(key)
      if (focusTimerRef.current !== null) {
        window.clearTimeout(focusTimerRef.current)
      }
      focusTimerRef.current = window.setTimeout(() => {
        setFocusedAnnotationKey((curr) => (curr === key ? null : curr))
        focusTimerRef.current = null
      }, 2400)
      requestAnimationFrame(() => {
        tryCenterPendingHighlight()
      })
    },
    [scrollToPage, tryCenterPendingHighlight],
  )

  // Replay pending annotation focus once the document is ready and annotations contain the key
  useEffect(() => {
    if (status !== "ready") return
    const key = pendingAnnotationKeyRef.current
    if (!key) return
    if (!annotations.some((a) => a.key === key)) return
    pendingAnnotationKeyRef.current = null
    const frameId = requestAnimationFrame(() => focusAnnotationByKey(key))
    return () => cancelAnimationFrame(frameId)
  }, [status, annotations, focusAnnotationByKey])

  // Register unified PdfController for this PdfJsStage instance
  useEffect(() => {
    const controller = createPdfJsController({
      goToPage: (page) => {
        scrollToPage(page, getScrollBehavior("smooth"), { recordHistory: true })
      },
      zoom: (command: PdfZoomCommand) => {
        if ("action" in command) {
          setZoomMode("manual")
          setScale((s) => stepScale(s, command.action))
          showZoomHud()
          return
        }
        if (command.mode === "actual") {
          setZoomMode("manual")
          setScale(1)
          showZoomHud()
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
        showZoomHud()
      },
      setViewOptions: (options: PdfViewOptionsPatch) => {
        if (options.displayMode === "single" || options.displayMode === "twoUp") {
          setDisplayMode(options.displayMode)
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
      },
      focusAnnotation: (key: string) => {
        focusAnnotationByKey(key)
      },
      goBack: () => {
        const { navHistory: hist, currentPage: curr } = stateRef.current
        const stepped = stepHistoryBack(hist, curr)
        if (stepped.targetPage === null) return
        setNavHistory(stepped.history)
        scrollToPage(stepped.targetPage, getScrollBehavior("smooth"), { recordHistory: false })
      },
      goForward: () => {
        const { navHistory: hist, currentPage: curr } = stateRef.current
        const stepped = stepHistoryForward(hist, curr)
        if (stepped.targetPage === null) return
        setNavHistory(stepped.history)
        scrollToPage(stepped.targetPage, getScrollBehavior("smooth"), { recordHistory: false })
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
  }, [computeEffectiveDims, focusAnnotationByKey, scrollToPage, showZoomHud])

  // Load PDF document, default page 1 dimensions, and outline
  useEffect(() => {
    let cancelled = false
    docGenerationRef.current += 1
    const abortController = new AbortController()
    docAbortRef.current = abortController
    setStatus("loading")
    setErrorMsg("")
    setPageCount(0)
    setOutline([])
    setOutlineLoading(true)
    setMatches([])
    setActiveMatchIdx(-1)
    activeMatchRef.current = null
    setPendingSelection(null)
    setNavHistory(createNavigationHistory())
    setFocusedAnnotationKey(null)
    setZoomHudVisible(false)
    setArrivingPage(null)
    pendingPageRef.current = null
    pendingAnnotationKeyRef.current = null
    pendingHighlightCenterRef.current = null
    pendingScrollAnchorRef.current = null
    pageTextsRef.current = null
    partialPageTextsRef.current = []
    pageTextListenersRef.current.clear()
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
            const intrinsicRotation = normalizeRotation(firstPage.rotate || 0)
            const unscaled = firstPage.getViewport({ scale: 1, rotation: 0 })
            const firstDims: PageDimensions = {
              pdfWidth: unscaled.width,
              pdfHeight: unscaled.height,
              intrinsicRotation,
            }
            pageDimsRef.current.set(1, firstDims)
            setDefaultDims(firstDims)
            if (viewportRef.current) {
              const effectiveRot = computeEffectiveRotation(intrinsicRotation, stateRef.current.rotation)
              const display = computeDisplayDimensions(firstDims.pdfWidth, firstDims.pdfHeight, effectiveRot)
              setScale(computeFitWidthScale(viewportRef.current.clientWidth, display.width))
            }
          }
        } catch {
          // fallback to Letter 612x792
        }

        // Load outline (TOC) asynchronously
        void (async () => {
          try {
            const rawOutline = await pdf.getOutline()
            if (cancelled || abortController.signal.aborted || !rawOutline) return
            const normalized = await normalizePdfOutline(
              rawOutline,
              async (dest) => {
                if (abortController.signal.aborted) return null
                const resolved = typeof dest === "string" ? await pdf.getDestination(dest) : dest
                if (abortController.signal.aborted || !Array.isArray(resolved) || !resolved[0]) return null
                const pageIdx = await pdf.getPageIndex(resolved[0])
                return typeof pageIdx === "number" ? pageIdx + 1 : null
              },
              { signal: abortController.signal },
            )
            if (!cancelled && !abortController.signal.aborted) setOutline(normalized)
          } catch {
            // Outline is optional
          } finally {
            if (!cancelled && !abortController.signal.aborted) setOutlineLoading(false)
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
        }
      } catch (err) {
        if (!cancelled) {
          setOutlineLoading(false)
          setStatus("error")
          setErrorMsg(err instanceof Error ? err.message : String(err))
        }
      }
    })()

    return () => {
      cancelled = true
      docGenerationRef.current += 1
      abortController.abort()
      if (docAbortRef.current === abortController) {
        docAbortRef.current = null
      }
      pendingPageRef.current = null
      pendingAnnotationKeyRef.current = null
      pendingHighlightCenterRef.current = null
      pendingScrollAnchorRef.current = null
      pageTextsRef.current = null
      pageTextListenersRef.current.clear()
      partialPageTextsRef.current = []
      textExtractPromiseRef.current = null
      if (docRef.current) {
        void docRef.current.destroy?.()
        docRef.current = null
      }
    }
  }, [attachmentKey])

  // Keep fit-width / fit-page synced with viewport container resizes
  useEffect(() => {
    if ((zoomMode !== "fit-width" && zoomMode !== "fit-page") || status !== "ready") return
    const el = viewportRef.current
    if (!el) return
    let resizeTimer: number | null = null
    const cancelPendingResize = () => {
      if (resizeTimer !== null) {
        window.clearTimeout(resizeTimer)
        resizeTimer = null
      }
    }
    const updateFit = () => {
      const dims = computeEffectiveDims(stateRef.current.currentPage, rotation)
      const availW = displayMode === "twoUp" ? Math.max(160, (el.clientWidth - 64) / 2) : el.clientWidth
      const nextScale =
        zoomMode === "fit-width"
          ? computeFitWidthScale(availW, dims.pdfWidth)
          : computeFitPageScale(availW, el.clientHeight, dims.pdfWidth, dims.pdfHeight)
      setScale((prev) => (shouldCommitFitScale(prev, nextScale) ? nextScale : prev))
    }
    updateFit()
    const observer = new ResizeObserver(() => {
      cancelPendingResize()
      resizeTimer = window.setTimeout(() => {
        resizeTimer = null
        updateFit()
      }, FIT_RESIZE_DEBOUNCE_MS)
    })
    observer.observe(el)
    return () => {
      cancelPendingResize()
      observer.disconnect()
    }
  }, [zoomMode, status, defaultDims, rotation, displayMode, computeEffectiveDims])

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
      autoCrop: false,
      paperTone,
      displayMode,
      areaSelectMode: false,
      rotation,
    })
  }, [
    status,
    currentPage,
    pageCount,
    scale,
    zoomMode,
    navHistory,
    paperTone,
    displayMode,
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
          setVisiblePages((prev) => (arePageSetsEqual(prev, vis) ? prev : vis))
          const active = pickActivePage(intersectionRatiosRef.current, stateRef.current.currentPage)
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
  }, [status, pageCount])

  // Adjust viewport scroll offsets proportionally after wheel/pinch scale updates
  useLayoutEffect(() => {
    const anchor = pendingScrollAnchorRef.current
    if (!anchor) return
    pendingScrollAnchorRef.current = null
    const el = viewportRef.current
    if (!el) return
    const nextOffset = computeAnchoredScrollOffset(anchor)
    el.scrollLeft = nextOffset.scrollLeft
    el.scrollTop = nextOffset.scrollTop
  }, [scale])

  // Non-passive wheel listener for Ctrl/Cmd+wheel & trackpad pinch zoom, plus manual-scroll highlight cancellation
  useEffect(() => {
    if (status === "error") return
    const viewport = viewportRef.current
    if (!viewport) return

    const flushWheelZoom = () => {
      wheelRafRef.current = null
      const deltaY = pendingWheelDeltaRef.current
      const anchor = pendingWheelAnchorRef.current
      pendingWheelDeltaRef.current = 0
      pendingWheelAnchorRef.current = null
      if (deltaY === 0 || stateRef.current.status !== "ready") return

      const prevScale = stateRef.current.scale
      const nextScale = computeWheelZoomScale(prevScale, deltaY, 0)
      setZoomMode("manual")
      showZoomHud()
      if (nextScale !== prevScale) {
        pendingScrollAnchorRef.current = {
          scrollLeft: viewport.scrollLeft,
          scrollTop: viewport.scrollTop,
          pointerX: anchor ? anchor.x : viewport.clientWidth / 2,
          pointerY: anchor ? anchor.y : viewport.clientHeight / 2,
          prevScale,
          nextScale,
        }
        setScale(nextScale)
      }
    }

    const onWheel = (event: WheelEvent) => {
      if (!isZoomWheelEvent(event)) {
        cancelPendingHighlightCenter()
        return
      }
      if (hasBlockingOverlay()) return
      event.preventDefault()
      cancelPendingHighlightCenter()
      const rect = viewport.getBoundingClientRect()
      pendingWheelDeltaRef.current += normalizeWheelDeltaY(event.deltaY, event.deltaMode)
      pendingWheelAnchorRef.current = {
        x: event.clientX - rect.left,
        y: event.clientY - rect.top,
      }
      if (wheelRafRef.current === null) {
        wheelRafRef.current = window.requestAnimationFrame(flushWheelZoom)
      }
    }

    const onManualInteraction = () => {
      cancelPendingHighlightCenter()
    }

    const onViewportKeyDown = (event: KeyboardEvent) => {
      if (MANUAL_SCROLL_KEYS.has(event.key)) {
        cancelPendingHighlightCenter()
      }
    }

    viewport.addEventListener("wheel", onWheel, { passive: false })
    viewport.addEventListener("touchstart", onManualInteraction, { passive: true })
    viewport.addEventListener("pointerdown", onManualInteraction, { passive: true })
    viewport.addEventListener("keydown", onViewportKeyDown)

    return () => {
      viewport.removeEventListener("wheel", onWheel)
      viewport.removeEventListener("touchstart", onManualInteraction)
      viewport.removeEventListener("pointerdown", onManualInteraction)
      viewport.removeEventListener("keydown", onViewportKeyDown)
      if (wheelRafRef.current !== null) {
        window.cancelAnimationFrame?.(wheelRafRef.current)
        wheelRafRef.current = null
      }
      pendingWheelDeltaRef.current = 0
      pendingWheelAnchorRef.current = null
    }
  }, [status, cancelPendingHighlightCenter, showZoomHud])

  // Ctrl+F / Cmd+F keyboard shortcut opens PdfView's unified find bar when not already handled
  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      handlePdfJsFindKeyDown(event)
    }
    window.addEventListener("keydown", onKeyDown)
    return () => {
      window.removeEventListener("keydown", onKeyDown)
    }
  }, [])

  // Extract all page texts once on demand for full-document Find
  const ensureAllPageTexts = useCallback(
    (
      onProgress?: (entries: PdfPageTextEntry[]) => void,
    ): { promise: Promise<PdfPageTextEntry[]>; unsubscribe: () => void } => {
      if (pageTextsRef.current) {
        return { promise: Promise.resolve(pageTextsRef.current), unsubscribe: () => {} }
      }
      const doc = docRef.current
      if (!doc) {
        return { promise: Promise.resolve([]), unsubscribe: () => {} }
      }

      if (onProgress) {
        pageTextListenersRef.current.add(onProgress)
        if (partialPageTextsRef.current.length > 0) {
          onProgress(partialPageTextsRef.current)
        }
      }

      const unsubscribe = () => {
        if (onProgress) {
          pageTextListenersRef.current.delete(onProgress)
        }
      }

      if (textExtractPromiseRef.current) {
        return { promise: textExtractPromiseRef.current, unsubscribe }
      }

      const generation = docGenerationRef.current
      const signal = docAbortRef.current?.signal
      const isCurrent = () =>
        !signal?.aborted && docGenerationRef.current === generation && docRef.current === doc
      const promise = extractPdfPageTexts(doc, {
        signal,
        onProgress: (entries) => {
          if (!isCurrent()) return
          partialPageTextsRef.current = entries
          for (const listener of pageTextListenersRef.current) {
            listener(entries)
          }
        },
      }).then((entries) => {
        if (!isCurrent()) return []
        pageTextsRef.current = entries
        partialPageTextsRef.current = []
        if (textExtractPromiseRef.current === promise) {
          textExtractPromiseRef.current = null
        }
        return entries
      })

      textExtractPromiseRef.current = promise
      return { promise, unsubscribe }
    },
    [],
  )

  // Run cross-page Find whenever query changes
  useEffect(() => {
    const q = findQuery.trim()
    activeMatchRef.current = null
    if (!q || status !== "ready") {
      setMatches([])
      setActiveMatchIdx(-1)
      setSearching(false)
      onFindResult({ query: findQuery, current: 0, total: 0, page: null })
      return
    }
    let cancelled = false
    let hasScrolledInitial = false
    let unsubscribeProgress: (() => void) | null = null
    setSearching(true)

    const applyMatches = (entries: readonly PdfPageTextEntry[], isFinal: boolean) => {
      if (cancelled) return
      const found = findMatchesAcrossPages(entries, q)
      setMatches(found)
      if (isFinal) {
        setSearching(false)
      }
      if (found.length > 0) {
        const nextIdx = reconcileActiveMatchIndex(activeMatchRef.current, found)
        const nextMatch = found[nextIdx]!
        activeMatchRef.current = nextMatch
        setActiveMatchIdx(nextIdx)
        if (!hasScrolledInitial) {
          hasScrolledInitial = true
          scrollToPage(nextMatch.page)
        }
        onFindResult({
          query: findQuery,
          current: nextIdx + 1,
          total: found.length,
          page: nextMatch.page,
        })
      } else {
        activeMatchRef.current = null
        setActiveMatchIdx(-1)
        onFindResult({ query: findQuery, current: 0, total: 0, page: null })
      }
    }

    const timer = window.setTimeout(() => {
      const { promise, unsubscribe } = ensureAllPageTexts((partialEntries) => {
        applyMatches(partialEntries, false)
      })
      unsubscribeProgress = unsubscribe
      void promise.then((entries) => {
        unsubscribe()
        if (unsubscribeProgress === unsubscribe) {
          unsubscribeProgress = null
        }
        applyMatches(entries, true)
      })
    }, 150)

    return () => {
      cancelled = true
      window.clearTimeout(timer)
      if (unsubscribeProgress) {
        unsubscribeProgress()
        unsubscribeProgress = null
      }
    }
  }, [findQuery, status, ensureAllPageTexts])

  useEffect(() => {
    const q = findQuery.trim()
    if (!q || status !== "ready" || searching) return
    const message = matches.length > 0 ? `${activeMatchIdx + 1} / ${matches.length}` : t("findNoMatches")
    announcePolite(message, ANNOUNCE_DEBOUNCE_MS)
  }, [findQuery, status, searching, matches.length, activeMatchIdx])

  const stepFind = useCallback(
    (direction: "next" | "prev") => {
      if (matches.length === 0) return
      const nextIdx = stepMatchIndex(activeMatchIdx, matches.length, direction)
      if (nextIdx < 0) return
      const match = matches[nextIdx]
      activeMatchRef.current = match
      setActiveMatchIdx(nextIdx)
      scrollToPage(match.page)
      onFindResult({
        query: findQuery,
        current: nextIdx + 1,
        total: matches.length,
        page: match.page,
      })
    },
    [matches, activeMatchIdx, findQuery, scrollToPage, onFindResult],
  )

  useEffect(() => {
    if (!onRegisterFindStepper) return
    onRegisterFindStepper(stepFind)
    return () => onRegisterFindStepper(null)
  }, [onRegisterFindStepper, stepFind])

  const restoreTextLayerFocus = useCallback((pageNum: number) => {
    const slot = slotElementsRef.current.get(pageNum)
    const textLayer = slot?.querySelector<HTMLElement>(".pdf-js-text-layer")
    textLayer?.focus()
  }, [])

  const focusHighlightBar = useCallback((): boolean => {
    const firstBtn = highlightBarRef.current?.querySelector<HTMLButtonElement>("button:not(:disabled)")
    if (!firstBtn) return false
    firstBtn.focus()
    return true
  }, [])

  const dismissPendingSelection = useCallback(() => {
    const pageNum = pendingSelection?.pageNum
    setPendingSelection(null)
    try {
      window.getSelection?.()?.removeAllRanges?.()
    } catch {
      // Ignore selection API errors in non-DOM environments.
    }
    if (pageNum !== undefined) {
      restoreTextLayerFocus(pageNum)
    }
  }, [pendingSelection, restoreTextLayerFocus])

  const handleCreateHighlight = (colorOverride?: string) => {
    if (!pendingSelection) return
    const targetPageNum = pendingSelection.pageNum
    const focusWasInBar = isFocusInsideHighlightBar(highlightBarRef)
    const chosenColor = colorOverride || selectedColor
    if (colorOverride) setSelectedColor(colorOverride)
    void executeCreateHighlight({
      attachmentKey,
      parentItemKey,
      color: chosenColor,
      pendingSelection,
      onSelectRect,
      clearPendingSelection: () => setPendingSelection(null),
    })
    if (focusWasInBar) {
      restoreTextLayerFocus(targetPageNum)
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

  const getHighlightAnchorRect = useCallback((): AnchorRectLike | null => {
    if (!pendingSelection) return null
    const slotEl = slotElementsRef.current.get(pendingSelection.pageNum)
    if (!slotEl) return null
    const slotDomRect = slotEl.getBoundingClientRect()
    const slotRect: AnchorRectLike = {
      left: slotDomRect.left,
      top: slotDomRect.top,
      right: slotDomRect.right,
      bottom: slotDomRect.bottom,
      width: slotDomRect.width,
      height: slotDomRect.height,
    }
    const viewportEl = viewportRef.current
    const viewportRect: AnchorRectLike | null = viewportEl
      ? (() => {
          const r = viewportEl.getBoundingClientRect()
          return {
            left: r.left,
            top: r.top,
            right: r.right,
            bottom: r.bottom,
            width: r.width,
            height: r.height,
          }
        })()
      : null

    let liveRangeRect: AnchorRectLike | null = null
    if (typeof window !== "undefined" && typeof window.getSelection === "function") {
      const sel = window.getSelection()
      if (sel && !sel.isCollapsed && sel.rangeCount > 0) {
        const range = sel.getRangeAt(0)
        if (slotEl.contains(range.commonAncestorContainer)) {
          const r = range.getBoundingClientRect()
          if (r.width > 0 || r.height > 0) {
            liveRangeRect = {
              left: r.left,
              top: r.top,
              right: r.right,
              bottom: r.bottom,
              width: r.width,
              height: r.height,
            }
          }
        }
      }
    }

    return resolveSelectionAnchorRect({
      slotRect,
      viewportRect,
      anchorBox: pendingSelection.anchorBox,
      liveRangeRect,
    })
  }, [pendingSelection, scale, rotation])

  const getEditingAnchorRect = useCallback((): AnchorRectLike | null => {
    if (!editingTarget || !editingAnnotation) return null
    const slotEl = slotElementsRef.current.get(editingTarget.pageNum)
    if (!slotEl) return null
    const slotDomRect = slotEl.getBoundingClientRect()
    const slotRect: AnchorRectLike = {
      left: slotDomRect.left,
      top: slotDomRect.top,
      right: slotDomRect.right,
      bottom: slotDomRect.bottom,
      width: slotDomRect.width,
      height: slotDomRect.height,
    }
    const viewportEl = viewportRef.current
    const viewportRect: AnchorRectLike | null = viewportEl
      ? (() => {
          const r = viewportEl.getBoundingClientRect()
          return {
            left: r.left,
            top: r.top,
            right: r.right,
            bottom: r.bottom,
            width: r.width,
            height: r.height,
          }
        })()
      : null

    let liveDomRect: AnchorRectLike | null = null
    const highlightNodes = Array.from(slotEl.querySelectorAll<HTMLElement>("[data-annotation-key]")).filter(
      (node) => node.getAttribute("data-annotation-key") === editingAnnotation.key,
    )
    if (highlightNodes.length > 0) {
      let minLeft = Number.POSITIVE_INFINITY
      let minTop = Number.POSITIVE_INFINITY
      let maxRight = Number.NEGATIVE_INFINITY
      let maxBottom = Number.NEGATIVE_INFINITY
      for (const node of highlightNodes) {
        const r = node.getBoundingClientRect()
        if (r.width <= 0 && r.height <= 0) continue
        if (r.left < minLeft) minLeft = r.left
        if (r.top < minTop) minTop = r.top
        if (r.right > maxRight) maxRight = r.right
        if (r.bottom > maxBottom) maxBottom = r.bottom
      }
      if (Number.isFinite(minLeft) && Number.isFinite(minTop)) {
        liveDomRect = {
          left: minLeft,
          top: minTop,
          right: maxRight,
          bottom: maxBottom,
          width: Math.max(0, maxRight - minLeft),
          height: Math.max(0, maxBottom - minTop),
        }
      }
    }

    return resolveSelectionAnchorRect({
      slotRect,
      viewportRect,
      anchorBox: editingTarget.anchorBox,
      liveRangeRect: liveDomRect,
    })
  }, [editingTarget, editingAnnotation, scale, rotation])

  const handleQuoteEditingAnnotation = useCallback(() => {
    if (!editingAnnotation || !parentItemKey) return
    const snippet = MarkdownNoteDocument.formatAnnotation(editingAnnotation, parentItemKey)
    const targetItem = itemsSignal.value.find((entry) => entry.key === parentItemKey)
    const targetNoteKey = targetItem?.notes[0]?.key ?? null
    void appendExcerptToNote(parentItemKey, targetNoteKey, snippet).then((saved) => {
      if (saved) showEditToast(t("noteQuotedToast"))
    })
    closeEditingAnnotation()
  }, [editingAnnotation, parentItemKey, closeEditingAnnotation])

  const handleDeleteEditingAnnotation = useCallback(() => {
    if (!editingAnnotation) return
    const pageNum = editingTarget?.pageNum ?? editingAnnotation.pageIndex + 1
    const pageHeight = pageDimsRef.current.get(pageNum)?.pdfHeight ?? defaultDims.pdfHeight
    closeEditingAnnotation()
    void deleteAnnotationWithUndo(editingAnnotation, {
      attachmentKey,
      parentItemKey,
      pageHeight,
    })
  }, [editingAnnotation, editingTarget, defaultDims.pdfHeight, closeEditingAnnotation, attachmentKey, parentItemKey])

  const activeMatch = activeMatchIdx >= 0 && activeMatchIdx < matches.length ? matches[activeMatchIdx] : null

  return (
    <div
      className="pdf-js-stage"
      data-renderer="pdfjs"
      data-paper-tone={paperTone}
      data-display-mode={displayMode}
      data-auto-crop="false"
      data-area-select="false"
    >
      <AnchoredPopover
        open={Boolean(pendingSelection)}
        onClose={() => setPendingSelection(null)}
        getAnchorRect={getHighlightAnchorRect}
        side="top"
        align="center"
        offset={8}
        padding={8}
        className="pdf-js-highlight-bar-portal"
        role="presentation"
        autoFocusOnOpen={false}
        restoreFocusOnClose={false}
      >
        <PdfHighlightBar
          barRef={highlightBarRef}
          selectedColor={selectedColor}
          onSelectColor={(color) => handleCreateHighlight(color)}
          onCreateHighlight={() => handleCreateHighlight()}
          onDismiss={dismissPendingSelection}
        />
      </AnchoredPopover>

      <AnchoredPopover
        open={Boolean(editingAnnotation)}
        onClose={closeEditingAnnotation}
        getAnchorRect={getEditingAnchorRect}
        triggerRef={editingTriggerRef}
        side="top"
        align="center"
        offset={8}
        padding={8}
        className="pdf-js-highlight-edit-portal"
        role="dialog"
        ariaLabel={t("pdfEditHighlightAria")}
        autoFocusOnOpen={true}
        restoreFocusOnClose={true}
      >
        {editingAnnotation ? (
          <PdfHighlightEditPopover
            annotation={editingAnnotation}
            onChangeColor={(color) => {
              setSelectedColor(color)
              void updateAnnotation(editingAnnotation.key, { color })
            }}
            onSaveComment={(comment) => {
              void updateAnnotation(editingAnnotation.key, { comment })
            }}
            onQuote={parentItemKey ? handleQuoteEditingAnnotation : undefined}
            onDelete={handleDeleteEditingAnnotation}
            onClose={closeEditingAnnotation}
          />
        ) : null}
      </AnchoredPopover>

      {status === "error" ? (
        <div className="pdf-status-inline" role="alert" lang={errorMsg && locale.value === "zh" ? "en" : undefined}>{errorMsg || t("pdfRenderError")}</div>
      ) : (
        <div className="pdf-js-body">
          <PdfOutlinePanel
            open={outlineOpen}
            asDrawer={isNarrowViewport}
            onClose={() => setOutlineOpen(false)}
            attachmentKey={attachmentKey}
            items={outline}
            loading={outlineLoading}
            currentPage={currentPage}
            onGoToPage={(p) => {
              scrollToPage(p)
              triggerPageArrival(p)
            }}
          />

          <div ref={viewportRef} className="pdf-js-viewport">
            {status === "loading" ? (
              <PdfStageSkeleton label={t("openingPdf")} />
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
                  annotations={annotationsByPage.get(p) ?? EMPTY_ANNOTATIONS}
                  focusedAnnotationKey={focusedAnnotationKey}
                  editingAnnotationKey={editingAnnotation?.key ?? null}
                  findQuery={findQuery}
                  activeMatchIndexInPage={activeMatch?.page === p ? activeMatch.indexInPage : null}
                  isArriving={arrivingPage === p}
                  hasPendingSelection={pendingSelection?.pageNum === p}
                  highlightBarRef={highlightBarRef}
                  onMeasured={handleMeasured}
                  onAnnotationsRendered={handleAnnotationsRendered}
                  onSelectionCaptured={handleSelectionCaptured}
                  onSelectAnnotation={handleSelectAnnotation}
                  onFocusHighlightBar={focusHighlightBar}
                  onDismissSelection={dismissPendingSelection}
                  registerSlot={registerSlot}
                />
              ))
            )}
          </div>

          <div
            className={"pdf-js-zoom-hud" + (zoomHudVisible ? " is-visible" : "")}
            aria-hidden="true"
            data-zoom-mode={zoomMode}
          >
            <span className="pdf-js-zoom-hud-value">{formatZoomPercent(scale)}</span>
            {zoomMode === "fit-width" ? (
              <span className="pdf-js-zoom-hud-mode">{t("fitWidth")}</span>
            ) : zoomMode === "fit-page" ? (
              <span className="pdf-js-zoom-hud-mode">{t("fitPage")}</span>
            ) : null}
          </div>
        </div>
      )}
    </div>
  )
}
