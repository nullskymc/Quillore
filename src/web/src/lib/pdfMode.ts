/**
 * PDF renderer selection & normalized [0,1] annotation overlay math.
 *
 * macOS keeps the native PDFKit host (.pdf-native-stage) 100% untouched.
 * Windows, Linux, mobile, and headless/mock hosts use PDF.js (pdfjs-dist).
 */

export type PdfRenderMode = "native-pdfkit" | "pdfjs"

export type UnitRect = [number, number, number, number] // [x1, y1, x2, y2] in [0,1], top-left origin

export type ViewportBox = {
  left: number
  top: number
  width: number
  height: number
}

export function selectPdfRenderMode(opts?: {
  platform?: string
  nativeBridgeAvailable?: boolean
}): PdfRenderMode {
  const platform = (
    opts?.platform ??
    (typeof document !== "undefined" ? document.documentElement?.dataset?.platform : undefined) ??
    "macos"
  ).toLowerCase()
  const hasBridge = opts?.nativeBridgeAvailable ?? false
  if (platform === "macos" && hasBridge) {
    return "native-pdfkit"
  }
  return "pdfjs"
}

function round3(v: number): number {
  return Math.round(v * 1000) / 1000
}

function round6(v: number): number {
  return Math.round(v * 1_000_000) / 1_000_000
}

/**
 * Converts stored PDF user-space point rects [x1, y1, x2, y2] (bottom-left origin)
 * to normalized [0,1] top-left origin rects matching protocol/fixtures/annotations-normalized.json.
 */
export function pdfPointsToUnitRects(
  rects: readonly (readonly number[])[],
  pageWidth: number,
  pageHeight: number,
): UnitRect[] {
  if (pageWidth <= 0 || pageHeight <= 0) return []
  return rects
    .filter((r) => r.length >= 4)
    .map((r) => [
      round6(r[0] / pageWidth),
      round6((pageHeight - r[3]) / pageHeight),
      round6(r[2] / pageWidth),
      round6((pageHeight - r[1]) / pageHeight),
    ])
}

/**
 * Projects a normalized [0,1] top-left rect onto a rendered PDF.js canvas viewport in CSS pixels.
 */
export function unitRectToViewportPx(
  unit: UnitRect,
  viewportWidth: number,
  viewportHeight: number,
): ViewportBox {
  const left = unit[0] * viewportWidth
  const top = unit[1] * viewportHeight
  const width = Math.max(0, (unit[2] - unit[0]) * viewportWidth)
  const height = Math.max(0, (unit[3] - unit[1]) * viewportHeight)
  return { left, top, width, height }
}

/**
 * Converts a CSS pixel selection box on a PDF.js canvas back to stored PDF user-space points
 * (bottom-left origin, rounded to 3 decimals).
 */
export function viewportPxToPdfPointRect(
  box: ViewportBox,
  viewportWidth: number,
  viewportHeight: number,
  pageWidth: number,
  pageHeight: number,
): [number, number, number, number] {
  const u0 = box.left / viewportWidth
  const u1 = box.top / viewportHeight
  const u2 = (box.left + box.width) / viewportWidth
  const u3 = (box.top + box.height) / viewportHeight
  const x1 = u0 * pageWidth
  const x2 = u2 * pageWidth
  const y2 = pageHeight - u1 * pageHeight
  const y1 = pageHeight - u3 * pageHeight
  return [round3(x1), round3(y1), round3(x2), round3(y2)]
}
