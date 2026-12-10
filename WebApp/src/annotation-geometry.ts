/** PDF user space is points, origin at the bottom left, y upward. Viewport space is CSS pixels, origin at the top left, y downward. */

export const ZOTERO_COLORS = ["#ffd400", "#ff6666", "#5fb236", "#2ea8e5", "#a28ae5"] as const

export type ViewportBox = {
  left: number
  top: number
  right: number
  bottom: number
}

export type PdfRect = [number, number, number, number]

/** Same rounding as JavaScript `Math.round` / Swift `floor(x + 0.5)`. */
export function roundHalfUp(value: number): number {
  if (!Number.isFinite(value)) return 0
  return Math.floor(value + 0.5)
}

export function round3(value: number): number {
  return roundHalfUp(value * 1000) / 1000
}

/**
 * Viewport rectangle (relative to the page element) → PDF user-space rect `[x1,y1,x2,y2]`
 * with `x1 < x2` and `y1 < y2`.
 *
 * `pageHeight` is the unscaled page height in PDF points. `scale` is the pdf.js viewport scale.
 * `y1 = pageHeight - bottom / scale`, `y2 = pageHeight - top / scale`.
 */
export function viewportRectToPdf(rect: ViewportBox, pageHeight: number, scale: number): PdfRect {
  const factor = scale === 0 ? 1 : scale
  return normalizePdfRect(rect.left / factor, pageHeight - rect.bottom / factor, rect.right / factor, pageHeight - rect.top / factor)
}

export function normalizePdfRect(x1: number, y1: number, x2: number, y2: number): PdfRect {
  const left = Math.min(x1, x2)
  const right = Math.max(x1, x2)
  const bottom = Math.min(y1, y2)
  const top = Math.max(y1, y2)
  return [round3(left), round3(bottom), round3(right), round3(top)]
}

/** Inverse of `viewportRectToPdf` for an unrotated page. Matches pdf.js `convertToViewportPoint` on both corners. */
export function pdfRectToViewport(rect: number[], pageHeight: number, scale: number): ViewportBox {
  const x1 = rect[0] ?? 0
  const y1 = rect[1] ?? 0
  const x2 = rect[2] ?? 0
  const y2 = rect[3] ?? 0
  const left = Math.min(x1, x2) * scale
  const right = Math.max(x1, x2) * scale
  const top = (pageHeight - Math.max(y1, y2)) * scale
  const bottom = (pageHeight - Math.min(y1, y2)) * scale
  return { left, top, right, bottom }
}

/**
 * Merge selection rectangles that sit on the same text line.
 * Two boxes share a line when their vertical overlap is at least half of the shorter box.
 */
export function mergeLineRects(rects: ViewportBox[], slop = 1): ViewportBox[] {
  const sorted = rects
    .filter((rect) => rect.right - rect.left > 0.4 && rect.bottom - rect.top > 0.4)
    .map((rect) => ({ ...rect }))
    .sort((left, right) => left.top - right.top || left.left - right.left)
  const lines: ViewportBox[] = []
  for (const rect of sorted) {
    const last = lines[lines.length - 1]
    if (last && sameLine(last, rect, slop)) {
      last.left = Math.min(last.left, rect.left)
      last.right = Math.max(last.right, rect.right)
      last.top = Math.min(last.top, rect.top)
      last.bottom = Math.max(last.bottom, rect.bottom)
    } else {
      lines.push({ ...rect })
    }
  }
  return lines
}

function sameLine(left: ViewportBox, right: ViewportBox, slop: number): boolean {
  const overlap = Math.min(left.bottom, right.bottom) - Math.max(left.top, right.top)
  const shorter = Math.min(left.bottom - left.top, right.bottom - right.top)
  if (shorter <= 0) return false
  return overlap >= shorter * 0.5 - slop
}

/**
 * Zotero `annotationSortIndex`: `PPPPP|OOOOOO|TTTTT`.
 * `top` is `round(pageHeight - max(y2))`, the distance from the top of the page.
 */
export function annotationSortIndex(pageIndex: number, textOffset: number, pageHeight: number, rects: number[][]): string {
  const maxY = rects.reduce((max, rect) => Math.max(max, rect[3] ?? 0), 0)
  const top = roundHalfUp(pageHeight - maxY)
  return `${pad(pageIndex, 5)}|${pad(textOffset, 6)}|${pad(top, 5)}`
}

function pad(value: number, width: number): string {
  const limit = 10 ** width - 1
  const clamped = Math.max(0, Math.min(limit, Math.trunc(value)))
  return String(clamped).padStart(width, "0")
}

type PointViewport = {
  convertToViewportPoint(x: number, y: number): number[]
  convertToViewportRectangle?(rect: number[]): number[]
}

/** pdf.js 6 exposes `convertToViewportPoint`. Older builds also had `convertToViewportRectangle`. */
export function viewportRectangle(viewport: PointViewport, rect: number[]): ViewportBox {
  if (typeof viewport.convertToViewportRectangle === "function") {
    const converted = viewport.convertToViewportRectangle(rect)
    const x1 = converted[0] ?? 0
    const y1 = converted[1] ?? 0
    const x2 = converted[2] ?? 0
    const y2 = converted[3] ?? 0
    return { left: Math.min(x1, x2), top: Math.min(y1, y2), right: Math.max(x1, x2), bottom: Math.max(y1, y2) }
  }
  const first = viewport.convertToViewportPoint(rect[0] ?? 0, rect[1] ?? 0)
  const second = viewport.convertToViewportPoint(rect[2] ?? 0, rect[3] ?? 0)
  const x1 = first[0] ?? 0
  const y1 = first[1] ?? 0
  const x2 = second[0] ?? 0
  const y2 = second[1] ?? 0
  return { left: Math.min(x1, x2), top: Math.min(y1, y2), right: Math.max(x1, x2), bottom: Math.max(y1, y2) }
}
