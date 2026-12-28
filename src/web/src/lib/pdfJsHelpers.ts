import { getScrollBehavior } from "./motion"
import { viewportPxToPdfPointRect, type ViewportBox } from "./pdfMode"

export const MIN_PDF_SCALE = 0.5
export const MAX_PDF_SCALE = 3.0
export const PDF_ZOOM_STEP = 0.15
export const FIT_RESIZE_DEBOUNCE_MS = 150
export const FIT_SCALE_EPSILON = 0.005
export const WHEEL_ZOOM_SENSITIVITY = 0.0025
export const WHEEL_ZOOM_MAX_DELTA = 240

export type PdfPageTextEntry = {
  page: number
  text: string
}

export type PdfSearchMatch = {
  page: number
  indexInPage: number
  start: number
  end: number
  matchIndex: number
}

export type PdfOutlineItem = {
  title: string
  page: number | null
  children: PdfOutlineItem[]
}

export function clampScale(scale: number): number {
  if (!Number.isFinite(scale)) return 1
  return Math.round(Math.min(MAX_PDF_SCALE, Math.max(MIN_PDF_SCALE, scale)) * 1000) / 1000
}

export function stepScale(scale: number, direction: "in" | "out"): number {
  const delta = direction === "in" ? PDF_ZOOM_STEP : -PDF_ZOOM_STEP
  return clampScale(scale + delta)
}

export function isZoomWheelEvent(event: { ctrlKey?: boolean; metaKey?: boolean }): boolean {
  return Boolean(event.ctrlKey || event.metaKey)
}

export function normalizeWheelDeltaY(deltaY: number, deltaMode = 0): number {
  if (!Number.isFinite(deltaY)) return 0
  if (deltaMode === 1) return deltaY * 16
  if (deltaMode === 2) return deltaY * 240
  return deltaY
}

export function computeWheelZoomScale(
  currentScale: number,
  deltaY: number,
  deltaMode = 0,
): number {
  const baseScale = clampScale(currentScale)
  const normalized = normalizeWheelDeltaY(deltaY, deltaMode)
  if (normalized === 0) return baseScale
  const clampedDelta = Math.max(-WHEEL_ZOOM_MAX_DELTA, Math.min(WHEEL_ZOOM_MAX_DELTA, normalized))
  const factor = Math.exp(-clampedDelta * WHEEL_ZOOM_SENSITIVITY)
  return clampScale(baseScale * factor)
}

export function computeAnchoredScrollOffset(params: {
  scrollLeft: number
  scrollTop: number
  pointerX: number
  pointerY: number
  prevScale: number
  nextScale: number
}): { scrollLeft: number; scrollTop: number } {
  const { scrollLeft, scrollTop, pointerX, pointerY, prevScale, nextScale } = params
  if (
    !Number.isFinite(prevScale) ||
    !Number.isFinite(nextScale) ||
    prevScale <= 0 ||
    nextScale <= 0
  ) {
    return {
      scrollLeft: Math.max(0, Number.isFinite(scrollLeft) ? scrollLeft : 0),
      scrollTop: Math.max(0, Number.isFinite(scrollTop) ? scrollTop : 0),
    }
  }
  const ratio = nextScale / prevScale
  const safeLeft = Number.isFinite(scrollLeft) ? scrollLeft : 0
  const safeTop = Number.isFinite(scrollTop) ? scrollTop : 0
  const safeX = Number.isFinite(pointerX) ? pointerX : 0
  const safeY = Number.isFinite(pointerY) ? pointerY : 0
  return {
    scrollLeft: Math.max(0, (safeLeft + safeX) * ratio - safeX),
    scrollTop: Math.max(0, (safeTop + safeY) * ratio - safeY),
  }
}

export function computeFitWidthScale(
  containerWidth: number,
  pdfPageWidth: number,
  horizontalPadding = 48,
): number {
  if (!Number.isFinite(containerWidth) || !Number.isFinite(pdfPageWidth) || pdfPageWidth <= 0) {
    return 1
  }
  const available = Math.max(120, containerWidth - horizontalPadding)
  return clampScale(available / pdfPageWidth)
}

export function computeFitPageScale(
  containerWidth: number,
  containerHeight: number,
  pdfPageWidth: number,
  pdfPageHeight: number,
  padding = 48,
): number {
  if (
    !Number.isFinite(containerWidth) ||
    !Number.isFinite(containerHeight) ||
    !Number.isFinite(pdfPageWidth) ||
    !Number.isFinite(pdfPageHeight) ||
    pdfPageWidth <= 0 ||
    pdfPageHeight <= 0
  ) {
    return 1
  }
  const availableW = Math.max(120, containerWidth - padding)
  const availableH = Math.max(120, containerHeight - padding)
  return clampScale(Math.min(availableW / pdfPageWidth, availableH / pdfPageHeight))
}

export function shouldCommitFitScale(
  currentScale: number,
  nextScale: number,
  epsilon = FIT_SCALE_EPSILON,
): boolean {
  if (!Number.isFinite(nextScale)) return false
  if (!Number.isFinite(currentScale)) return true
  const curr = clampScale(currentScale)
  const next = clampScale(nextScale)
  if (next === curr) return false
  const safeEpsilon = Number.isFinite(epsilon) ? Math.max(0, epsilon) : FIT_SCALE_EPSILON
  return Math.abs(next - curr) + 1e-9 >= safeEpsilon
}

export function normalizeRotation(degrees: number): 0 | 90 | 180 | 270 {
  if (!Number.isFinite(degrees)) return 0
  const snapped = Math.round(degrees / 90) * 90
  const mod = ((snapped % 360) + 360) % 360
  if (mod === 90 || mod === 180 || mod === 270) return mod
  return 0
}

export function computeEffectiveRotation(
  intrinsicRotation: number | undefined,
  userRotation: number,
): 0 | 90 | 180 | 270 {
  const base = Number.isFinite(intrinsicRotation) ? intrinsicRotation! : 0
  const delta = Number.isFinite(userRotation) ? userRotation : 0
  return normalizeRotation(base + delta)
}

export function computeDisplayDimensions(
  pdfWidth: number,
  pdfHeight: number,
  effectiveRotation: 0 | 90 | 180 | 270,
): { width: number; height: number } {
  return effectiveRotation === 90 || effectiveRotation === 270
    ? { width: pdfHeight, height: pdfWidth }
    : { width: pdfWidth, height: pdfHeight }
}

export type PdfJsViewportLike = {
  width: number
  height: number
  convertToViewportRectangle?: (rect: [number, number, number, number]) => readonly number[]
  convertToViewportPoint?: (x: number, y: number) => readonly number[]
  convertToPdfPoint: (x: number, y: number) => readonly number[]
}

function round3(v: number): number {
  const rounded = Math.round(v * 1000) / 1000
  return rounded === 0 ? 0 : rounded
}

/**
 * Projects a stored PDF user-space rect [x1, y1, x2, y2] onto CSS viewport pixels
 * using the active PDF.js PageViewport transform, normalizing corners for any rotation
 * or CropBox offset.
 */
export function projectPdfRectToViewportBox(
  rect: readonly number[],
  viewport: PdfJsViewportLike,
): ViewportBox | null {
  if (rect.length < 4) return null
  const [x1, y1, x2, y2] = rect
  if (![x1, y1, x2, y2].every(Number.isFinite)) return null

  let vx1: number
  let vy1: number
  let vx2: number
  let vy2: number

  if (typeof viewport.convertToViewportRectangle === "function") {
    const projected = viewport.convertToViewportRectangle([x1, y1, x2, y2])
    if (!projected || projected.length < 4) return null
    ;[vx1, vy1, vx2, vy2] = projected
  } else if (typeof viewport.convertToViewportPoint === "function") {
    const p1 = viewport.convertToViewportPoint(x1, y1)
    const p2 = viewport.convertToViewportPoint(x2, y2)
    if (!p1 || p1.length < 2 || !p2 || p2.length < 2) return null
    ;[vx1, vy1] = p1
    ;[vx2, vy2] = p2
  } else {
    return null
  }

  if (![vx1, vy1, vx2, vy2].every(Number.isFinite)) return null
  const left = Math.min(vx1, vx2)
  const top = Math.min(vy1, vy2)
  const width = Math.abs(vx2 - vx1)
  const height = Math.abs(vy2 - vy1)
  return { left, top, width, height }
}

/**
 * Converts CSS pixel selection boxes (relative to a page wrapper) back into stored
 * unrotated PDF user-space point rects [minX, minY, maxX, maxY] rounded to 3 decimals
 * using the active PDF.js PageViewport inverse transform.
 */
export function clientRectsToPdfPointRectsWithViewport(
  boxes: readonly ViewportBox[],
  viewport: PdfJsViewportLike,
  hostWidth?: number,
  hostHeight?: number,
): [number, number, number, number][] {
  const vpW = viewport.width
  const vpH = viewport.height
  if (!Number.isFinite(vpW) || !Number.isFinite(vpH) || vpW <= 0 || vpH <= 0) {
    return []
  }
  const clampW = hostWidth && Number.isFinite(hostWidth) && hostWidth > 0 ? hostWidth : vpW
  const clampH = hostHeight && Number.isFinite(hostHeight) && hostHeight > 0 ? hostHeight : vpH
  const scaleX = vpW / clampW
  const scaleY = vpH / clampH

  const out: [number, number, number, number][] = []
  for (const raw of boxes) {
    const left = Math.max(0, Math.min(clampW, raw.left))
    const top = Math.max(0, Math.min(clampH, raw.top))
    const right = Math.max(0, Math.min(clampW, raw.left + raw.width))
    const bottom = Math.max(0, Math.min(clampH, raw.top + raw.height))
    const width = right - left
    const height = bottom - top
    if (width < 1 || height < 1) continue

    const p1 = viewport.convertToPdfPoint(left * scaleX, top * scaleY)
    const p2 = viewport.convertToPdfPoint(right * scaleX, bottom * scaleY)
    if (!p1 || p1.length < 2 || !p2 || p2.length < 2) continue
    const [x1, y1] = p1
    const [x2, y2] = p2
    if (![x1, y1, x2, y2].every(Number.isFinite)) continue
    out.push([
      round3(Math.min(x1, x2)),
      round3(Math.min(y1, y2)),
      round3(Math.max(x1, x2)),
      round3(Math.max(y1, y2)),
    ])
  }
  return out
}

/**
 * Joins non-empty PDF text-content items into a searchable string matching
 * rendered PDF.js TextLayer leaf spans (omitting empty str items and avoiding
 * duplicate spaces around whitespace-only spans such as `" "`).
 */
export function joinPageTextItems(parts: readonly (string | null | undefined)[]): string {
  let out = ""
  for (const part of parts) {
    if (!part || part.length === 0) continue
    if (out.length === 0) {
      out = part
      continue
    }
    const prevEndsWithWs = /\s$/.test(out)
    const currStartsWithWs = /^\s/.test(part)
    if (prevEndsWithWs && /^\s+$/.test(part)) {
      continue
    }
    if (!prevEndsWithWs && !currStartsWithWs) {
      out += " "
    }
    out += part
  }
  return out
}

export type TextLayerSpanMatchResult = {
  joinedText: string
  matchCount: number
  matchedSpanIndices: number[]
  activeSpanIndices: number[]
}

/**
 * Maps case-insensitive Find matches across a joined sequence of text-layer spans
 * back to every overlapping span index, preserving exact indexInPage parity with
 * `findMatchesAcrossPages`.
 */
export function findSpanMatchesInTextLayer(
  spanTexts: readonly string[],
  query: string,
  activeIndexInPage: number | null,
): TextLayerSpanMatchResult {
  const ranges: { spanIndex: number; start: number; end: number }[] = []
  let joinedText = ""

  for (let i = 0; i < spanTexts.length; i += 1) {
    const text = spanTexts[i] ?? ""
    if (text.length === 0) continue
    if (joinedText.length > 0) {
      const prevEndsWithWs = /\s$/.test(joinedText)
      const currStartsWithWs = /^\s/.test(text)
      if (prevEndsWithWs && /^\s+$/.test(text)) {
        continue
      }
      if (!prevEndsWithWs && !currStartsWithWs) {
        joinedText += " "
      }
    }
    const start = joinedText.length
    joinedText += text
    const end = joinedText.length
    ranges.push({ spanIndex: i, start, end })
  }

  const q = query.trim().toLowerCase()
  if (!q || !joinedText) {
    return {
      joinedText,
      matchCount: 0,
      matchedSpanIndices: [],
      activeSpanIndices: [],
    }
  }

  const lower = joinedText.toLowerCase()
  const matchedSet = new Set<number>()
  const activeSet = new Set<number>()
  let matchCount = 0
  let pos = 0

  while ((pos = lower.indexOf(q, pos)) !== -1) {
    const matchStart = pos
    const matchEnd = pos + q.length
    const isActive = activeIndexInPage !== null && matchCount === activeIndexInPage

    for (const r of ranges) {
      if (r.end <= matchStart) continue
      if (r.start >= matchEnd) break
      matchedSet.add(r.spanIndex)
      if (isActive) {
        activeSet.add(r.spanIndex)
      }
    }

    matchCount += 1
    pos += q.length
  }

  return {
    joinedText,
    matchCount,
    matchedSpanIndices: [...matchedSet].sort((a, b) => a - b),
    activeSpanIndices: [...activeSet].sort((a, b) => a - b),
  }
}

export type TextLayerSpanLike = {
  textContent: string | null
  classList: {
    contains: (token: string) => boolean
    add: (...tokens: string[]) => void
    remove: (...tokens: string[]) => void
  }
  querySelector?: (selectors: string) => unknown
  scrollIntoView?: (arg?: ScrollIntoViewOptions) => void
}

export type TextLayerContainerLike = {
  querySelectorAll: (selectors: string) => Iterable<TextLayerSpanLike> | ArrayLike<TextLayerSpanLike>
}

export function applyTextLayerFindHighlights(
  container: TextLayerContainerLike,
  query: string,
  activeIndexInPage: number | null,
): TextLayerSpanMatchResult {
  const allSpans = Array.from(container.querySelectorAll("span"))
  for (const span of allSpans) {
    span.classList.remove("pdf-js-find-match", "pdf-js-find-match-active")
  }

  const leafSpans = allSpans.filter(
    (span) =>
      !span.classList.contains("markedContent") &&
      (typeof span.querySelector !== "function" || span.querySelector("span") === null),
  )

  const result = findSpanMatchesInTextLayer(
    leafSpans.map((span) => span.textContent ?? ""),
    query,
    activeIndexInPage,
  )

  for (const idx of result.matchedSpanIndices) {
    leafSpans[idx]?.classList.add("pdf-js-find-match")
  }
  for (const idx of result.activeSpanIndices) {
    leafSpans[idx]?.classList.add("pdf-js-find-match-active")
  }

  if (result.activeSpanIndices.length > 0) {
    const firstActive = leafSpans[result.activeSpanIndices[0]!]
    firstActive?.scrollIntoView?.({
      block: "center",
      inline: "nearest",
      behavior: getScrollBehavior("smooth"),
    })
  }

  return result
}

export type PdfNavigationHistory = {
  back: number[]
  forward: number[]
}

const MAX_NAV_HISTORY = 100

export function createNavigationHistory(): PdfNavigationHistory {
  return { back: [], forward: [] }
}

export function recordHistoryJump(
  history: PdfNavigationHistory,
  fromPage: number,
  toPage: number,
): PdfNavigationHistory {
  if (fromPage === toPage || fromPage < 1 || toPage < 1) return history
  const nextBack = [...history.back, fromPage]
  if (nextBack.length > MAX_NAV_HISTORY) nextBack.splice(0, nextBack.length - MAX_NAV_HISTORY)
  return { back: nextBack, forward: [] }
}

export function stepHistoryBack(
  history: PdfNavigationHistory,
  currentPage: number,
): { targetPage: number | null; history: PdfNavigationHistory } {
  if (history.back.length === 0) return { targetPage: null, history }
  const nextBack = history.back.slice(0, -1)
  const targetPage = history.back[history.back.length - 1]!
  const nextForward = [...history.forward, currentPage]
  return { targetPage, history: { back: nextBack, forward: nextForward } }
}

export function stepHistoryForward(
  history: PdfNavigationHistory,
  currentPage: number,
): { targetPage: number | null; history: PdfNavigationHistory } {
  if (history.forward.length === 0) return { targetPage: null, history }
  const nextForward = history.forward.slice(0, -1)
  const targetPage = history.forward[history.forward.length - 1]!
  const nextBack = [...history.back, currentPage]
  return { targetPage, history: { back: nextBack, forward: nextForward } }
}

export function formatZoomPercent(scale: number): string {
  return `${Math.round(clampScale(scale) * 100)}%`
}

/**
 * Returns the set of 1-based page numbers to render: every currently visible page
 * plus `buffer` pages above and below, clamped to [1, totalPages].
 */
export function computeRenderWindow(
  visiblePages: Iterable<number>,
  totalPages: number,
  buffer = 1,
): Set<number> {
  const result = new Set<number>()
  if (totalPages <= 0) return result
  const safeBuffer = Math.max(0, Math.floor(buffer))
  for (const raw of visiblePages) {
    const page = Math.floor(raw)
    if (page < 1 || page > totalPages) continue
    const lo = Math.max(1, page - safeBuffer)
    const hi = Math.min(totalPages, page + safeBuffer)
    for (let p = lo; p <= hi; p += 1) {
      result.add(p)
    }
  }
  return result
}

/**
 * Returns true when two sets of page numbers contain the exact same elements.
 */
export function arePageSetsEqual(
  a: ReadonlySet<number>,
  b: ReadonlySet<number>,
): boolean {
  if (a === b) return true
  if (a.size !== b.size) return false
  for (const page of b) {
    if (!a.has(page)) return false
  }
  return true
}

/**
 * Picks the active 1-based page from IntersectionObserver ratios.
 * Highest ratio wins; ties break toward the lower page number.
 */
export function pickActivePage(
  ratios: ReadonlyMap<number, number>,
  fallbackPage: number,
): number {
  let bestPage = fallbackPage
  let bestRatio = 0
  for (const [page, ratio] of ratios.entries()) {
    if (ratio <= 0) continue
    if (ratio > bestRatio || (ratio === bestRatio && page < bestPage)) {
      bestRatio = ratio
      bestPage = page
    }
  }
  return bestPage
}

/**
 * Case-insensitive search across all extracted page texts in ascending page order.
 */
export function findMatchesAcrossPages(
  pages: readonly PdfPageTextEntry[],
  query: string,
): PdfSearchMatch[] {
  const q = query.trim().toLowerCase()
  if (!q) return []
  const sorted = [...pages].sort((a, b) => a.page - b.page)
  const matches: PdfSearchMatch[] = []
  let globalIdx = 0
  for (const entry of sorted) {
    if (!entry.text) continue
    const lower = entry.text.toLowerCase()
    let pos = 0
    let indexInPage = 0
    while ((pos = lower.indexOf(q, pos)) !== -1) {
      matches.push({
        page: entry.page,
        indexInPage,
        start: pos,
        end: pos + q.length,
        matchIndex: globalIdx,
      })
      globalIdx += 1
      indexInPage += 1
      pos += q.length
    }
  }
  return matches
}

export function stepMatchIndex(
  currentIndex: number,
  total: number,
  direction: "next" | "prev",
): number {
  if (total <= 0) return -1
  if (currentIndex < 0 || currentIndex >= total) {
    return direction === "next" ? 0 : total - 1
  }
  if (direction === "next") {
    return (currentIndex + 1) % total
  }
  return (currentIndex - 1 + total) % total
}

/**
 * Converts one or more CSS pixel selection rects (relative to a page wrapper)
 * into stored PDF user-space point rects [x1, y1, x2, y2], filtering out degenerate
 * zero-area boxes and clamping within the viewport.
 */
export function clientRectsToPdfPointRects(
  boxes: readonly ViewportBox[],
  viewportWidth: number,
  viewportHeight: number,
  pageWidth: number,
  pageHeight: number,
): [number, number, number, number][] {
  if (viewportWidth <= 0 || viewportHeight <= 0 || pageWidth <= 0 || pageHeight <= 0) {
    return []
  }
  const out: [number, number, number, number][] = []
  for (const raw of boxes) {
    const left = Math.max(0, Math.min(viewportWidth, raw.left))
    const top = Math.max(0, Math.min(viewportHeight, raw.top))
    const right = Math.max(0, Math.min(viewportWidth, raw.left + raw.width))
    const bottom = Math.max(0, Math.min(viewportHeight, raw.top + raw.height))
    const width = right - left
    const height = bottom - top
    if (width < 1 || height < 1) continue
    out.push(
      viewportPxToPdfPointRect(
        { left, top, width, height },
        viewportWidth,
        viewportHeight,
        pageWidth,
        pageHeight,
      ),
    )
  }
  return out
}

export const DEFAULT_PDF_WORKER_CONCURRENCY = 8

export type BoundedPool = {
  run: <T>(task: () => Promise<T>) => Promise<T>
}

function createAbortError(): Error {
  const err = new Error("Aborted")
  err.name = "AbortError"
  return err
}

/**
 * Creates a bounded concurrency pool that limits active async tasks to `concurrency`
 * (default 8) and cancels queued tasks when `signal` aborts.
 */
export function createBoundedPool(
  concurrency = DEFAULT_PDF_WORKER_CONCURRENCY,
  signal?: AbortSignal,
): BoundedPool {
  const limit = Number.isFinite(concurrency)
    ? Math.max(1, Math.floor(concurrency))
    : DEFAULT_PDF_WORKER_CONCURRENCY
  let active = 0
  const queue: Array<{ start: () => void; abort: () => void }> = []
  let listening = false

  const detachAbortListener = () => {
    if (listening && signal) {
      signal.removeEventListener("abort", onAbort)
      listening = false
    }
  }

  const onAbort = () => {
    detachAbortListener()
    while (queue.length > 0) {
      const item = queue.shift()!
      item.abort()
    }
  }

  const ensureAbortListener = () => {
    if (!listening && signal && queue.length > 0) {
      signal.addEventListener("abort", onAbort, { once: true })
      listening = true
    }
  }

  const pump = () => {
    if (signal?.aborted) {
      onAbort()
      return
    }
    while (active < limit && queue.length > 0) {
      const next = queue.shift()!
      next.start()
    }
    if (queue.length === 0) {
      detachAbortListener()
    }
  }

  return {
    run<T>(task: () => Promise<T>): Promise<T> {
      if (signal?.aborted) {
        return Promise.reject(createAbortError())
      }

      return new Promise<T>((resolve, reject) => {
        const execute = () => {
          if (signal?.aborted) {
            reject(createAbortError())
            return
          }
          active += 1
          let resultPromise: Promise<T>
          try {
            resultPromise = Promise.resolve(task())
          } catch (err) {
            active -= 1
            pump()
            reject(err)
            return
          }
          resultPromise.then(
            (value) => {
              active -= 1
              pump()
              resolve(value)
            },
            (err) => {
              active -= 1
              pump()
              reject(err)
            },
          )
        }

        if (active < limit) {
          execute()
        } else {
          queue.push({
            start: execute,
            abort: () => reject(createAbortError()),
          })
          ensureAbortListener()
        }
      })
    },
  }
}

/**
 * Reconciles the active Find match index when progressive batches add new matches,
 * preserving the user's stepped match identity `(page, indexInPage, start)` when present.
 */
export function reconcileActiveMatchIndex(
  previousActiveMatch: PdfSearchMatch | null,
  nextMatches: readonly PdfSearchMatch[],
): number {
  if (nextMatches.length === 0) return -1
  if (previousActiveMatch) {
    const preservedIdx = nextMatches.findIndex(
      (m) =>
        m.page === previousActiveMatch.page &&
        m.indexInPage === previousActiveMatch.indexInPage &&
        m.start === previousActiveMatch.start,
    )
    if (preservedIdx !== -1) return preservedIdx
  }
  return 0
}

export type PdfDocumentTextSource = {
  numPages: number
  getPage: (pageNumber: number) => Promise<{
    getTextContent: () => Promise<{ items: Array<{ str?: string }> }>
  }>
}

export type ExtractPdfPageTextsOptions = {
  concurrency?: number
  signal?: AbortSignal
  batchSize?: number
  onProgress?: (entries: PdfPageTextEntry[], completedCount: number, totalPages: number) => void
}

/**
 * Extracts searchable text for every page of a PDF.js document using a shared bounded
 * concurrency pool, emitting incremental ascending snapshots as batches complete.
 */
export async function extractPdfPageTexts(
  doc: PdfDocumentTextSource,
  options?: ExtractPdfPageTextsOptions,
): Promise<PdfPageTextEntry[]> {
  const totalPages = Number.isFinite(doc.numPages) ? Math.max(0, Math.floor(doc.numPages)) : 0
  const signal = options?.signal
  if (totalPages === 0 || signal?.aborted) return []

  const concurrency = Number.isFinite(options?.concurrency)
    ? Math.max(1, Math.floor(options!.concurrency!))
    : DEFAULT_PDF_WORKER_CONCURRENCY
  const batchSize = Number.isFinite(options?.batchSize)
    ? Math.max(1, Math.floor(options!.batchSize!))
    : concurrency

  const pool = createBoundedPool(concurrency, signal)
  const slots: Array<PdfPageTextEntry | undefined> = new Array(totalPages)
  let completedCount = 0
  let sinceLastEmit = 0

  const snapshotAscending = (): PdfPageTextEntry[] => {
    const out: PdfPageTextEntry[] = []
    for (let i = 0; i < totalPages; i += 1) {
      const entry = slots[i]
      if (entry) out.push(entry)
    }
    return out
  }

  const tasks = Array.from({ length: totalPages }, (_, idx) => {
    const pageNum = idx + 1
    return pool
      .run(async () => {
        if (signal?.aborted) return
        let text = ""
        try {
          const page = await doc.getPage(pageNum)
          if (signal?.aborted) return
          const content = await page.getTextContent()
          if (signal?.aborted) return
          text = joinPageTextItems(
            (content.items as Array<{ str?: string }>).map((item) => item.str ?? ""),
          )
        } catch {
          text = ""
        }
        if (signal?.aborted) return
        slots[idx] = { page: pageNum, text }
        completedCount += 1
        sinceLastEmit += 1
        if (
          options?.onProgress &&
          (sinceLastEmit >= batchSize || completedCount === totalPages)
        ) {
          sinceLastEmit = 0
          options.onProgress(snapshotAscending(), completedCount, totalPages)
        }
      })
      .catch(() => {
        // Cancelled while queued in pool
      })
  })

  await Promise.all(tasks)
  if (signal?.aborted) return []
  return snapshotAscending()
}

type RawOutlineNode = {
  title?: unknown
  dest?: unknown
  items?: unknown
}

export type PdfTextDocumentLike = {
  numPages: number
  getPage: (pageNumber: number) => Promise<{
    getTextContent: () => Promise<{ items: Array<{ str?: string }> }>
  }>
}

/**
 * Extracts text across all pages of a PDF document while checking `isCurrent()`
 * before each `doc.getPage(p)`, after `page.getTextContent()`, on errors, and
 * before returning. Returns `[]` immediately when superseded.
 */
export async function extractDocumentPageTexts(
  doc: PdfTextDocumentLike,
  isCurrent: () => boolean,
): Promise<PdfPageTextEntry[]> {
  const entries: PdfPageTextEntry[] = []
  for (let p = 1; p <= doc.numPages; p += 1) {
    if (!isCurrent()) return []
    try {
      const page = await doc.getPage(p)
      if (!isCurrent()) return []
      const content = await page.getTextContent()
      if (!isCurrent()) return []
      const text = joinPageTextItems(
        (content.items as Array<{ str?: string }>).map((item) => item.str ?? ""),
      )
      entries.push({ page: p, text })
    } catch {
      if (!isCurrent()) return []
      entries.push({ page: p, text: "" })
    }
  }
  if (!isCurrent()) return []
  return entries
}

export type NormalizePdfOutlineOptions = {
  concurrency?: number
  signal?: AbortSignal
}

export async function normalizePdfOutline(
  nodes: readonly unknown[] | null | undefined,
  resolvePage: (dest: unknown) => Promise<number | null>,
  options?: NormalizePdfOutlineOptions,
): Promise<PdfOutlineItem[]> {
  const signal = options?.signal
  if (!Array.isArray(nodes) || nodes.length === 0 || signal?.aborted) return []

  const pool = createBoundedPool(options?.concurrency, signal)

  const normalizeLevel = async (levelNodes: readonly unknown[]): Promise<PdfOutlineItem[]> => {
    if (signal?.aborted || levelNodes.length === 0) return []
    const validNodes: RawOutlineNode[] = []
    for (const raw of levelNodes) {
      if (raw && typeof raw === "object") {
        validNodes.push(raw as RawOutlineNode)
      }
    }
    if (validNodes.length === 0) return []

    const resolved = await Promise.all(
      validNodes.map(async (node): Promise<PdfOutlineItem> => {
        const title =
          typeof node.title === "string" && node.title.trim() ? node.title.trim() : "Untitled"

        const pagePromise: Promise<number | null> =
          node.dest !== undefined && node.dest !== null
            ? pool
                .run(async () => {
                  if (signal?.aborted) return null
                  try {
                    return await resolvePage(node.dest)
                  } catch {
                    return null
                  }
                })
                .catch(() => null)
            : Promise.resolve(null)

        const childrenPromise: Promise<PdfOutlineItem[]> =
          Array.isArray(node.items) && node.items.length > 0
            ? normalizeLevel(node.items)
            : Promise.resolve([])

        const [page, children] = await Promise.all([pagePromise, childrenPromise])
        return { title, page, children }
      }),
    )

    return signal?.aborted ? [] : resolved
  }

  return normalizeLevel(nodes)
}

export type SelectionAnchorBox = {
  left: number
  top: number
  right: number
  bottom: number
}

export type AnchorRectBounds = {
  left: number
  top: number
  right: number
  bottom: number
  width: number
  height: number
}

/**
 * Computes a normalized [0, 1] bounding box relative to the PDF page dimensions
 * from one or more page-relative client selection rects.
 */
export function computeSelectionAnchorBox(
  rawRects: ReadonlyArray<{ left: number; top: number; width: number; height: number }>,
  pageWidth: number,
  pageHeight: number,
): SelectionAnchorBox | null {
  if (pageWidth <= 0 || pageHeight <= 0 || rawRects.length === 0) return null
  let minLeft = Number.POSITIVE_INFINITY
  let minTop = Number.POSITIVE_INFINITY
  let maxRight = Number.NEGATIVE_INFINITY
  let maxBottom = Number.NEGATIVE_INFINITY
  for (const r of rawRects) {
    if (r.width <= 0 && r.height <= 0) continue
    const l = Math.max(0, Math.min(pageWidth, r.left))
    const t = Math.max(0, Math.min(pageHeight, r.top))
    const ri = Math.max(0, Math.min(pageWidth, r.left + r.width))
    const b = Math.max(0, Math.min(pageHeight, r.top + r.height))
    if (ri <= l && b <= t) continue
    if (l < minLeft) minLeft = l
    if (t < minTop) minTop = t
    if (ri > maxRight) maxRight = ri
    if (b > maxBottom) maxBottom = b
  }
  if (!Number.isFinite(minLeft) || !Number.isFinite(minTop)) return null
  return {
    left: minLeft / pageWidth,
    top: minTop / pageHeight,
    right: maxRight / pageWidth,
    bottom: maxBottom / pageHeight,
  }
}

/**
 * Resolves a live viewport AnchorRect for the PDF highlight toolbar from either the
 * active DOM Range rect or the normalized selection box projected onto the page slot,
 * returning null when the selection has scrolled outside the visible PDF viewport.
 */
export function resolveSelectionAnchorRect(options: {
  slotRect: AnchorRectBounds
  viewportRect: AnchorRectBounds | null
  anchorBox?: SelectionAnchorBox | null
  liveRangeRect?: AnchorRectBounds | null
}): AnchorRectBounds | null {
  const { slotRect, viewportRect, anchorBox, liveRangeRect } = options
  let candidate: AnchorRectBounds | null = null
  if (liveRangeRect && (liveRangeRect.width > 0 || liveRangeRect.height > 0)) {
    candidate = liveRangeRect
  } else if (anchorBox && slotRect.width > 0 && slotRect.height > 0) {
    const left = slotRect.left + anchorBox.left * slotRect.width
    const top = slotRect.top + anchorBox.top * slotRect.height
    const right = slotRect.left + anchorBox.right * slotRect.width
    const bottom = slotRect.top + anchorBox.bottom * slotRect.height
    candidate = {
      left,
      top,
      right,
      bottom,
      width: Math.max(0, right - left),
      height: Math.max(0, bottom - top),
    }
  }
  if (!candidate) return null
  if (viewportRect && viewportRect.width > 0 && viewportRect.height > 0) {
    if (candidate.bottom <= viewportRect.top || candidate.top >= viewportRect.bottom) return null
    if (candidate.right <= viewportRect.left || candidate.left >= viewportRect.right) return null
  }
  return candidate
}

export const HIGHLIGHT_CLICK_DRAG_THRESHOLD_PX = 4

export function shouldOpenHighlightOnClick(options: {
  button: number
  detail: number
  dragDistancePx: number
  selectionCollapsed: boolean
  selectionText: string
}): boolean {
  if (options.button !== 0) return false
  if (options.detail > 1) return false
  if (!Number.isFinite(options.dragDistancePx) || options.dragDistancePx > HIGHLIGHT_CLICK_DRAG_THRESHOLD_PX) {
    return false
  }
  if (!options.selectionCollapsed && options.selectionText.trim().length > 0) {
    return false
  }
  return true
}

export function computeAnnotationAnchorBox(
  rects: readonly (readonly number[])[],
  viewport: PdfJsViewportLike,
  pageWidth: number,
  pageHeight: number,
): SelectionAnchorBox | null {
  if (pageWidth <= 0 || pageHeight <= 0 || rects.length === 0) return null
  const projected: Array<{ left: number; top: number; width: number; height: number }> = []
  for (const rect of rects) {
    const box = projectPdfRectToViewportBox(rect, viewport)
    if (box) projected.push(box)
  }
  return computeSelectionAnchorBox(projected, pageWidth, pageHeight)
}

export function findHitAnnotationAtPoint<T extends { rects: readonly (readonly number[])[] }>(
  point: { x: number; y: number },
  pageAnnotations: readonly T[],
  viewport: PdfJsViewportLike | null,
  pageWidth: number,
  pageHeight: number,
): { annotation: T; anchorBox: SelectionAnchorBox | null } | null {
  if (!viewport || pageAnnotations.length === 0) return null
  if (!Number.isFinite(point.x) || !Number.isFinite(point.y)) return null

  let best: T | null = null
  let bestArea = Number.POSITIVE_INFINITY

  for (const ann of pageAnnotations) {
    for (const rect of ann.rects) {
      const box = projectPdfRectToViewportBox(rect, viewport)
      if (!box) continue
      const hit =
        point.x >= box.left &&
        point.x <= box.left + box.width &&
        point.y >= box.top &&
        point.y <= box.top + box.height
      if (!hit) continue
      const area = box.width * box.height
      if (area <= bestArea) {
        bestArea = area
        best = ann
      }
    }
  }

  if (!best) return null
  return {
    annotation: best,
    anchorBox: computeAnnotationAnchorBox(best.rects, viewport, pageWidth, pageHeight),
  }
}

