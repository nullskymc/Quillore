import { viewportPxToPdfPointRect, type ViewportBox } from "./pdfMode"

export const MIN_PDF_SCALE = 0.5
export const MAX_PDF_SCALE = 3.0
export const PDF_ZOOM_STEP = 0.15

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
