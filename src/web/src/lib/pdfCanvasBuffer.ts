export const MAX_PDF_CANVAS_DPR = 3

export type Canvas2DContextLike<TImage = unknown> = {
  drawImage: (image: TImage, dx: number, dy: number) => void
}

export type CanvasBufferLike<TImage = any> = {
  width: number
  height: number
  getContext: (contextId: "2d") => Canvas2DContextLike<TImage> | null
}

export function getCappedDevicePixelRatio(rawDpr: number | undefined): number {
  const safe = typeof rawDpr === "number" && Number.isFinite(rawDpr) && rawDpr > 0 ? rawDpr : 1
  return Math.min(safe, MAX_PDF_CANVAS_DPR)
}

export function computeBufferDimensions(
  viewportWidth: number,
  viewportHeight: number,
  dpr: number,
): { width: number; height: number } {
  const safeDpr = getCappedDevicePixelRatio(dpr)
  return {
    width: Math.max(1, Math.floor(viewportWidth * safeDpr)),
    height: Math.max(1, Math.floor(viewportHeight * safeDpr)),
  }
}

export function releaseCanvasBuffer(canvas: { width: number; height: number } | null | undefined): void {
  if (!canvas) return
  canvas.width = 0
  canvas.height = 0
}

export function commitOffscreenToLiveCanvas(
  offscreen: CanvasBufferLike,
  liveCanvas: CanvasBufferLike,
): boolean {
  const ctx = liveCanvas.getContext("2d")
  if (!ctx) {
    releaseCanvasBuffer(offscreen)
    return false
  }
  const targetWidth = Math.max(1, offscreen.width)
  const targetHeight = Math.max(1, offscreen.height)
  liveCanvas.width = targetWidth
  liveCanvas.height = targetHeight
  if (typeof ctx.drawImage === "function") {
    ctx.drawImage(offscreen, 0, 0)
  }
  releaseCanvasBuffer(offscreen)
  return true
}
