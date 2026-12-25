import { viewportPxToPdfPointRect, type ViewportBox } from "./pdfMode"

export const MIN_PDF_SCALE = 0.5
export const MAX_PDF_SCALE = 3.0
export const PDF_ZOOM_STEP = 0.15
export const FIT_RESIZE_DEBOUNCE_MS = 150
export const FIT_SCALE_EPSILON = 0.005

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
    firstActive?.scrollIntoView?.({ block: "nearest", inline: "nearest" })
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

export async function normalizePdfOutline(
  nodes: readonly unknown[] | null | undefined,
  resolvePage: (dest: unknown) => Promise<number | null>,
): Promise<PdfOutlineItem[]> {
  if (!Array.isArray(nodes) || nodes.length === 0) return []
  const result: PdfOutlineItem[] = []
  for (const raw of nodes) {
    if (!raw || typeof raw !== "object") continue
    const node = raw as RawOutlineNode
    const title = typeof node.title === "string" && node.title.trim() ? node.title.trim() : "Untitled"
    let page: number | null = null
    if (node.dest !== undefined && node.dest !== null) {
      try {
        page = await resolvePage(node.dest)
      } catch {
        page = null
      }
    }
    const children = Array.isArray(node.items)
      ? await normalizePdfOutline(node.items, resolvePage)
      : []
    result.push({ title, page, children })
  }
  return result
}
