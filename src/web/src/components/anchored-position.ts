import { useLayoutEffect, useRef, useState } from "preact/hooks"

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

/**
 * Returns true when an anchor rect overlaps the visible bounds of its scroll container.
 * Used to hide virtual-rect popovers when the caret or text selection scrolls out of view.
 */
export function isRectVisibleInContainer(rect: AnchorRectLike, container: AnchorRectLike): boolean {
  if (container.width <= 0 || container.height <= 0) return true
  if (rect.bottom <= container.top || rect.top >= container.bottom) return false
  if (rect.right <= container.left || rect.left >= container.right) return false
  return true
}

export interface UseAnchoredPositionOptions {
  open: boolean
  anchorRef?: ElementRefLike
  getAnchorRect?: () => AnchorRectLike | null
  popoverRef: ElementRefLike
  side?: AnchoredSide
  align?: AnchoredAlign
  offset?: number
  padding?: number
  /** Changing this key triggers re-measurement when the anchor moves without resizing. */
  repositionKey?: unknown
}

export function useAnchoredPosition({
  open,
  anchorRef,
  getAnchorRect,
  popoverRef,
  side = "bottom",
  align = "start",
  offset = 6,
  padding = 8,
  repositionKey,
}: UseAnchoredPositionOptions): AnchoredPositionResult | null {
  const [position, setPosition] = useState<AnchoredPositionResult | null>(null)
  const getAnchorRectRef = useRef(getAnchorRect)
  getAnchorRectRef.current = getAnchorRect
  const updateRef = useRef<(() => void) | null>(null)

  useLayoutEffect(() => {
    if (!open) {
      updateRef.current = null
      setPosition(null)
      return
    }
    if (typeof window === "undefined") return

    let rafId: number | null = null
    let cancelled = false

    const cancelScheduled = () => {
      if (rafId === null) return
      if (typeof window.cancelAnimationFrame === "function") {
        window.cancelAnimationFrame(rafId)
      } else if (typeof cancelAnimationFrame === "function") {
        cancelAnimationFrame(rafId)
      }
      rafId = null
    }

    const update = () => {
      if (cancelled) return
      const popoverEl = popoverRef.current
      if (!popoverEl) return

      let anchor: AnchorRectLike | null = null
      const resolver = getAnchorRectRef.current
      if (resolver) {
        anchor = resolver()
      } else if (anchorRef?.current) {
        const anchorRect = anchorRef.current.getBoundingClientRect()
        anchor = {
          left: anchorRect.left,
          top: anchorRect.top,
          right: anchorRect.right,
          bottom: anchorRect.bottom,
          width: anchorRect.width,
          height: anchorRect.height,
        }
      }

      if (!anchor) {
        setPosition((prev) => (prev === null ? prev : null))
        return
      }

      const overlayRect = popoverEl.getBoundingClientRect()
      const width = overlayRect.width || popoverEl.offsetWidth || 0
      const height = overlayRect.height || popoverEl.offsetHeight || 0
      const next = computeAnchoredPosition({
        anchor,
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

    const scheduleUpdate = () => {
      if (cancelled || rafId !== null) return
      const raf =
        typeof window.requestAnimationFrame === "function"
          ? window.requestAnimationFrame.bind(window)
          : typeof requestAnimationFrame === "function"
            ? requestAnimationFrame
            : null
      if (!raf) {
        update()
        return
      }
      let ranSynchronously = false
      const id = raf(() => {
        ranSynchronously = true
        rafId = null
        update()
      })
      if (!ranSynchronously) {
        rafId = id
      }
    }

    updateRef.current = update
    update()
    window.addEventListener("resize", scheduleUpdate, { passive: true })
    window.addEventListener("scroll", scheduleUpdate, { capture: true, passive: true })

    let resizeObserver: ResizeObserver | null = null
    if (typeof ResizeObserver !== "undefined" && popoverRef.current) {
      resizeObserver = new ResizeObserver(update)
      resizeObserver.observe(popoverRef.current)
    }

    return () => {
      cancelled = true
      cancelScheduled()
      updateRef.current = null
      window.removeEventListener("resize", scheduleUpdate)
      window.removeEventListener("scroll", scheduleUpdate, { capture: true })
      resizeObserver?.disconnect()
    }
  }, [open, anchorRef, popoverRef, side, align, offset, padding])

  useLayoutEffect(() => {
    if (!open) return
    if (getAnchorRect || repositionKey !== undefined) {
      updateRef.current?.()
    }
    if (repositionKey !== undefined && typeof window !== "undefined" && typeof window.requestAnimationFrame === "function") {
      const rafId = window.requestAnimationFrame(() => {
        updateRef.current?.()
      })
      return () => window.cancelAnimationFrame(rafId)
    }
  }, [open, getAnchorRect, repositionKey])

  return position
}
