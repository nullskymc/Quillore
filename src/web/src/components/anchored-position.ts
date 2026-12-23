export type AnchoredSide = "top" | "bottom" | "left" | "right"
export type AnchoredAlign = "start" | "center" | "end"
export type PopoverCloseReason = "escape" | "outside-pointer" | "programmatic"

export interface AnchorRectLike {
  left: number
  top: number
  right: number
  bottom: number
  width?: number
  height?: number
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
  anchorRect: AnchorRectLike
  overlaySize: OverlaySize
  viewport: ViewportSize
  preferredSide?: AnchoredSide
  align?: AnchoredAlign
  offset?: number
  padding?: number
  fallbackSides?: ReadonlyArray<AnchoredSide>
}

export interface AnchoredPositionResult {
  left: number
  top: number
  side: AnchoredSide
  flipped: boolean
}

export interface PopoverElementLike {
  isConnected?: boolean
  focus?: (options?: FocusOptions) => void
  contains?: (node: unknown) => boolean
  closest?: (selector: string) => unknown
}

export interface PopoverKeyEventLike {
  key: string
  isComposing?: boolean
  defaultPrevented?: boolean
  preventDefault: () => void
  stopPropagation: () => void
}

export function oppositeSide(side: AnchoredSide): AnchoredSide {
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

function availableSpaceForSide(
  side: AnchoredSide,
  anchorRect: AnchorRectLike,
  viewport: ViewportSize,
  offset: number,
  padding: number,
): number {
  switch (side) {
    case "bottom":
      return viewport.height - padding - (anchorRect.bottom + offset)
    case "top":
      return anchorRect.top - offset - padding
    case "right":
      return viewport.width - padding - (anchorRect.right + offset)
    case "left":
      return anchorRect.left - offset - padding
  }
}

function sideFits(
  side: AnchoredSide,
  anchorRect: AnchorRectLike,
  overlaySize: OverlaySize,
  viewport: ViewportSize,
  offset: number,
  padding: number,
): boolean {
  const space = availableSpaceForSide(side, anchorRect, viewport, offset, padding)
  const required = side === "top" || side === "bottom" ? overlaySize.height : overlaySize.width
  return space >= required
}

function computeRawCoordinates(
  side: AnchoredSide,
  align: AnchoredAlign,
  anchorRect: AnchorRectLike,
  overlaySize: OverlaySize,
  offset: number,
): { left: number; top: number } {
  const anchorWidth = anchorRect.width ?? anchorRect.right - anchorRect.left
  const anchorHeight = anchorRect.height ?? anchorRect.bottom - anchorRect.top

  if (side === "top" || side === "bottom") {
    const top = side === "bottom" ? anchorRect.bottom + offset : anchorRect.top - offset - overlaySize.height
    let left: number
    if (align === "start") {
      left = anchorRect.left
    } else if (align === "end") {
      left = anchorRect.right - overlaySize.width
    } else {
      left = anchorRect.left + (anchorWidth - overlaySize.width) / 2
    }
    return { left, top }
  }

  const left = side === "right" ? anchorRect.right + offset : anchorRect.left - offset - overlaySize.width
  let top: number
  if (align === "start") {
    top = anchorRect.top
  } else if (align === "end") {
    top = anchorRect.bottom - overlaySize.height
  } else {
    top = anchorRect.top + (anchorHeight - overlaySize.height) / 2
  }
  return { left, top }
}

/**
 * Pure positioning helper for anchored popovers and hover cards.
 * Flips to a fallback side (opposite side by default) when the preferred side overflows,
 * and clamps both axes within [padding, viewport - overlaySize - padding].
 */
export function computeAnchoredPosition({
  anchorRect,
  overlaySize,
  viewport,
  preferredSide = "bottom",
  align = "start",
  offset = 6,
  padding = 12,
  fallbackSides,
}: AnchoredPositionOptions): AnchoredPositionResult {
  const candidates: AnchoredSide[] = [preferredSide]
  const fallbacks = fallbackSides ?? [oppositeSide(preferredSide)]
  for (const side of fallbacks) {
    if (!candidates.includes(side)) {
      candidates.push(side)
    }
  }

  let chosenSide: AnchoredSide = preferredSide
  if (!sideFits(preferredSide, anchorRect, overlaySize, viewport, offset, padding)) {
    const fitting = candidates.find((candidate) =>
      sideFits(candidate, anchorRect, overlaySize, viewport, offset, padding),
    )
    if (fitting) {
      chosenSide = fitting
    } else {
      let bestSide = preferredSide
      let bestSpace = availableSpaceForSide(preferredSide, anchorRect, viewport, offset, padding)
      for (let i = 1; i < candidates.length; i += 1) {
        const candidate = candidates[i]!
        const space = availableSpaceForSide(candidate, anchorRect, viewport, offset, padding)
        if (space > bestSpace) {
          bestSpace = space
          bestSide = candidate
        }
      }
      chosenSide = bestSide
    }
  }

  const raw = computeRawCoordinates(chosenSide, align, anchorRect, overlaySize, offset)
  const maxLeft = Math.max(padding, viewport.width - overlaySize.width - padding)
  const maxTop = Math.max(padding, viewport.height - overlaySize.height - padding)

  const left = Math.round(Math.min(Math.max(padding, raw.left), maxLeft))
  const top = Math.round(Math.min(Math.max(padding, raw.top), maxTop))

  return {
    left,
    top,
    side: chosenSide,
    flipped: chosenSide !== preferredSide,
  }
}

export interface PopoverKeyDownOptions {
  isModalOpen?: () => boolean
  isContextMenuOpen?: () => boolean
  onDismiss: () => void
}

/**
 * Bubble-phase Escape handler for non-modal popovers.
 * Inner controls run first and may stop propagation or prevent default (e.g. clearing a search input).
 */
export function handlePopoverKeyDown(event: PopoverKeyEventLike, options: PopoverKeyDownOptions): boolean {
  if (event.isComposing) return false
  if (event.defaultPrevented) return false
  if (event.key !== "Escape") return false
  if (options.isModalOpen?.()) return false
  if (options.isContextMenuOpen?.()) return false

  event.preventDefault()
  event.stopPropagation()
  options.onDismiss()
  return true
}

export interface PopoverPointerDownOptions {
  popoverEl: PopoverElementLike | null
  anchorEl?: PopoverElementLike | null
  triggerEl?: PopoverElementLike | null
  ignoreOutsideSelectors?: ReadonlyArray<string>
  isModalOpen?: () => boolean
  onDismiss: () => void
}

/**
 * Outside pointerdown dismissal check for non-modal popovers.
 */
export function handlePopoverPointerDown(
  target: PopoverElementLike | null,
  options: PopoverPointerDownOptions,
): boolean {
  if (!target) return false
  if (options.isModalOpen?.()) return false
  if (options.popoverEl?.contains?.(target)) return false
  if (options.anchorEl?.contains?.(target)) return false
  if (options.triggerEl?.contains?.(target)) return false

  if (options.ignoreOutsideSelectors && typeof target.closest === "function") {
    for (const selector of options.ignoreOutsideSelectors) {
      if (target.closest(selector)) return false
    }
  }

  options.onDismiss()
  return true
}

export interface RestorePopoverFocusOptions {
  reason: PopoverCloseReason
  restoreFocusOnClose?: boolean
  isModalOpen?: () => boolean
}

/**
 * Restores focus to the recorded trigger element when a popover closes via Escape
 * or an internal close action, provided the trigger is still connected and no modal is open.
 */
export function restorePopoverTriggerFocus(
  triggerEl: PopoverElementLike | null | undefined,
  options: RestorePopoverFocusOptions,
): boolean {
  if (options.restoreFocusOnClose === false) return false
  if (options.reason === "outside-pointer") return false
  if (options.isModalOpen?.()) return false
  if (!triggerEl || typeof triggerEl.focus !== "function") return false
  if (triggerEl.isConnected === false) return false

  triggerEl.focus()
  return true
}
