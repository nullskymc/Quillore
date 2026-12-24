import { useLayoutEffect, useState } from "preact/hooks"

export type AnchoredSide = "top" | "bottom" | "left" | "right"
export type AnchoredAlign = "start" | "center" | "end"

export interface AnchorRectLike {
  left: number
  top: number
  right: number
  bottom: number
  width: number
  height: number
}

export interface OverlaySize {
  width: number
  height: number
}

export interface ViewportSize {
  width: number
  height: number
}

export interface AnchoredPositionOptions {
  anchor: AnchorRectLike
  overlay: OverlaySize
  viewport: ViewportSize
  side?: AnchoredSide
  align?: AnchoredAlign
  offset?: number
  padding?: number
}

export interface AnchoredPositionResult {
  left: number
  top: number
  side: AnchoredSide
  flipped: boolean
}

export interface ElementRefLike {
  readonly current: HTMLElement | null
}

function oppositeSide(side: AnchoredSide): AnchoredSide {
  switch (side) {
    case "top":
      return "bottom"
    case "bottom":
      return "top"
    case "left":
      return "right"
    case "right":
      return "left"
  }
}

function availableSpace(side: AnchoredSide, anchor: AnchorRectLike, viewport: ViewportSize, offset: number, padding: number): number {
  switch (side) {
    case "bottom":
      return viewport.height - padding - (anchor.bottom + offset)
    case "top":
      return anchor.top - offset - padding
    case "right":
      return viewport.width - padding - (anchor.right + offset)
    case "left":
      return anchor.left - offset - padding
  }
}

function clampCoord(value: number, overlaySpan: number, viewportSpan: number, padding: number): number {
  const max = Math.max(padding, viewportSpan - overlaySpan - padding)
  return Math.min(Math.max(padding, value), max)
}

/**
 * Pure viewport-aware positioning helper for fixed-layer anchored overlays.
 * Flips to the opposite side when the preferred side overflows and the opposite side
 * fits or offers more available space, then clamps both axes inside all four viewport edges.
 */
export function computeAnchoredPosition(options: AnchoredPositionOptions): AnchoredPositionResult {
  const {
    anchor,
    overlay,
    viewport,
    side: preferredSide = "bottom",
    align = "start",
    offset = 6,
    padding = 8,
  } = options

  const isVertical = preferredSide === "top" || preferredSide === "bottom"
  const requiredMain = isVertical ? overlay.height : overlay.width
  const oppSide = oppositeSide(preferredSide)
  const preferredSpace = availableSpace(preferredSide, anchor, viewport, offset, padding)
  const oppositeSpace = availableSpace(oppSide, anchor, viewport, offset, padding)

  let chosenSide: AnchoredSide = preferredSide
  let flipped = false
  if (preferredSpace < requiredMain && (oppositeSpace >= requiredMain || oppositeSpace > preferredSpace)) {
    chosenSide = oppSide
    flipped = true
  }

  let rawLeft: number
  let rawTop: number

  if (chosenSide === "bottom" || chosenSide === "top") {
    rawTop = chosenSide === "bottom" ? anchor.bottom + offset : anchor.top - offset - overlay.height
    if (align === "center") {
      rawLeft = anchor.left + (anchor.width - overlay.width) / 2
    } else if (align === "end") {
      rawLeft = anchor.right - overlay.width
    } else {
      rawLeft = anchor.left
    }
  } else {
    rawLeft = chosenSide === "right" ? anchor.right + offset : anchor.left - offset - overlay.width
    if (align === "center") {
      rawTop = anchor.top + (anchor.height - overlay.height) / 2
    } else if (align === "end") {
      rawTop = anchor.bottom - overlay.height
    } else {
      rawTop = anchor.top
    }
  }

  const left = clampCoord(rawLeft, overlay.width, viewport.width, padding)
  const top = clampCoord(rawTop, overlay.height, viewport.height, padding)

  return { left, top, side: chosenSide, flipped }
}

export interface UseAnchoredPositionOptions {
  open: boolean
  anchorRef: ElementRefLike
  popoverRef: ElementRefLike
  side?: AnchoredSide
  align?: AnchoredAlign
  offset?: number
  padding?: number
}

export function useAnchoredPosition({
  open,
  anchorRef,
  popoverRef,
  side = "bottom",
  align = "start",
  offset = 6,
  padding = 8,
}: UseAnchoredPositionOptions): AnchoredPositionResult | null {
  const [position, setPosition] = useState<AnchoredPositionResult | null>(null)

  useLayoutEffect(() => {
    if (!open) {
      setPosition(null)
      return
    }
    if (typeof window === "undefined") return

    const update = () => {
      const anchorEl = anchorRef.current
      const popoverEl = popoverRef.current
      if (!anchorEl || !popoverEl) return
      const anchorRect = anchorEl.getBoundingClientRect()
      const overlayRect = popoverEl.getBoundingClientRect()
      const width = overlayRect.width || popoverEl.offsetWidth || 0
      const height = overlayRect.height || popoverEl.offsetHeight || 0
      const next = computeAnchoredPosition({
        anchor: {
          left: anchorRect.left,
          top: anchorRect.top,
          right: anchorRect.right,
          bottom: anchorRect.bottom,
          width: anchorRect.width,
          height: anchorRect.height,
        },
        overlay: { width, height },
        viewport: { width: window.innerWidth, height: window.innerHeight },
        side,
        align,
        offset,
        padding,
      })
      setPosition((prev) => {
        if (
          prev &&
          prev.left === next.left &&
          prev.top === next.top &&
          prev.side === next.side &&
          prev.flipped === next.flipped
        ) {
          return prev
        }
        return next
      })
    }

    update()
    window.addEventListener("resize", update)
    window.addEventListener("scroll", update, true)

    let resizeObserver: ResizeObserver | null = null
    if (typeof ResizeObserver !== "undefined" && popoverRef.current) {
      resizeObserver = new ResizeObserver(update)
      resizeObserver.observe(popoverRef.current)
    }

    return () => {
      window.removeEventListener("resize", update)
      window.removeEventListener("scroll", update, true)
      resizeObserver?.disconnect()
    }
  }, [open, anchorRef, popoverRef, side, align, offset, padding])

  return position
}
