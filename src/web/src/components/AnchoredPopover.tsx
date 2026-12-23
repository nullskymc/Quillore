import type { ComponentChildren, JSX, RefObject } from "preact"
import { createPortal } from "preact/compat"
import { useEffect, useLayoutEffect, useRef, useState } from "preact/hooks"
import {
  computeAnchoredPosition,
  handlePopoverKeyDown,
  handlePopoverPointerDown,
  restorePopoverTriggerFocus,
  type AnchoredAlign,
  type AnchoredPositionResult,
  type AnchoredSide,
  type PopoverCloseReason,
  type PopoverElementLike,
} from "./anchored-position"
import { contextMenuOpen } from "./ContextMenu"
import { modalStack } from "./modal-focus"

export {
  computeAnchoredPosition,
  type AnchoredAlign,
  type AnchoredPositionOptions,
  type AnchoredPositionResult,
  type AnchoredSide,
  type AnchorRectLike,
  type OverlaySize,
  type PopoverCloseReason,
  type ViewportSize,
} from "./anchored-position"

export interface UseAnchoredPositionOptions {
  open: boolean
  anchorRef: RefObject<HTMLElement>
  overlayRef: RefObject<HTMLElement>
  preferredSide?: AnchoredSide
  align?: AnchoredAlign
  offset?: number
  padding?: number
  fallbackSides?: ReadonlyArray<AnchoredSide>
}

export function useAnchoredPosition({
  open,
  anchorRef,
  overlayRef,
  preferredSide = "bottom",
  align = "start",
  offset = 6,
  padding = 12,
  fallbackSides,
}: UseAnchoredPositionOptions): AnchoredPositionResult | null {
  const [position, setPosition] = useState<AnchoredPositionResult | null>(null)
  const fallbackKey = fallbackSides ? fallbackSides.join(",") : ""

  useLayoutEffect(() => {
    if (!open) {
      setPosition(null)
      return
    }

    const updatePosition = () => {
      const anchorEl = anchorRef.current
      const overlayEl = overlayRef.current
      if (!anchorEl || !overlayEl) return
      const anchorRect = anchorEl.getBoundingClientRect()
      const overlayRect = overlayEl.getBoundingClientRect()
      const next = computeAnchoredPosition({
        anchorRect,
        overlaySize: { width: overlayRect.width, height: overlayRect.height },
        viewport: { width: window.innerWidth, height: window.innerHeight },
        preferredSide,
        align,
        offset,
        padding,
        fallbackSides,
      })
      setPosition((prev) =>
        prev &&
        prev.left === next.left &&
        prev.top === next.top &&
        prev.side === next.side &&
        prev.flipped === next.flipped
          ? prev
          : next,
      )
    }

    updatePosition()

    window.addEventListener("resize", updatePosition)
    window.addEventListener("scroll", updatePosition, true)

    let resizeObserver: ResizeObserver | null = null
    if (typeof ResizeObserver !== "undefined") {
      resizeObserver = new ResizeObserver(updatePosition)
      if (overlayRef.current) resizeObserver.observe(overlayRef.current)
      if (anchorRef.current) resizeObserver.observe(anchorRef.current)
    }

    return () => {
      window.removeEventListener("resize", updatePosition)
      window.removeEventListener("scroll", updatePosition, true)
      resizeObserver?.disconnect()
    }
  }, [open, anchorRef, overlayRef, preferredSide, align, offset, padding, fallbackKey])

  return position
}

export interface AnchoredPopoverProps {
  open: boolean
  onClose: () => void
  anchorRef: RefObject<HTMLElement>
  triggerRef?: RefObject<HTMLElement>
  initialFocusRef?: RefObject<HTMLElement>
  popoverRef?: RefObject<HTMLDivElement>
  preferredSide?: AnchoredSide
  align?: AnchoredAlign
  offset?: number
  padding?: number
  fallbackSides?: ReadonlyArray<AnchoredSide>
  ignoreOutsideSelectors?: ReadonlyArray<string>
  restoreFocusOnClose?: boolean
  id?: string
  className?: string
  role?: JSX.AriaRole
  ariaLabel?: string
  ariaLabelledBy?: string
  children: ComponentChildren
}

export function AnchoredPopover({
  open,
  onClose,
  anchorRef,
  triggerRef,
  initialFocusRef,
  popoverRef,
  preferredSide = "bottom",
  align = "start",
  offset = 6,
  padding = 12,
  fallbackSides,
  ignoreOutsideSelectors,
  restoreFocusOnClose = true,
  id,
  className,
  role = "dialog",
  ariaLabel,
  ariaLabelledBy,
  children,
}: AnchoredPopoverProps): JSX.Element | null {
  const internalRef = useRef<HTMLDivElement>(null)
  const activePopoverRef = popoverRef ?? internalRef
  const onCloseRef = useRef(onClose)
  onCloseRef.current = onClose

  const recordedTriggerRef = useRef<PopoverElementLike | null>(null)
  const closeReasonRef = useRef<PopoverCloseReason>("programmatic")
  const hasFocusedInitialRef = useRef(false)
  const ignoreKey = ignoreOutsideSelectors ? ignoreOutsideSelectors.join(",") : ""

  const position = useAnchoredPosition({
    open,
    anchorRef,
    overlayRef: activePopoverRef,
    preferredSide,
    align,
    offset,
    padding,
    fallbackSides,
  })

  useEffect(() => {
    if (!open) {
      hasFocusedInitialRef.current = false
      return
    }
    if (!position || hasFocusedInitialRef.current) return
    hasFocusedInitialRef.current = true
    initialFocusRef?.current?.focus()
  }, [open, position, initialFocusRef])

  useEffect(() => {
    if (!open) return

    closeReasonRef.current = "programmatic"
    const activeEl = typeof document !== "undefined" ? (document.activeElement as PopoverElementLike | null) : null
    recordedTriggerRef.current =
      (triggerRef?.current as PopoverElementLike | null) ??
      (activeEl && typeof activeEl.focus === "function" ? activeEl : null) ??
      (anchorRef.current as PopoverElementLike | null)

    const isModalOpen = () => modalStack.getStackSize() > 0
    const isContextMenuOpen = () => contextMenuOpen.value

    const onKeyDown = (event: KeyboardEvent) => {
      handlePopoverKeyDown(event, {
        isModalOpen,
        isContextMenuOpen,
        onDismiss: () => {
          closeReasonRef.current = "escape"
          onCloseRef.current()
        },
      })
    }

    const onPointerDown = (event: PointerEvent) => {
      handlePopoverPointerDown(event.target as PopoverElementLike | null, {
        popoverEl: activePopoverRef.current as PopoverElementLike | null,
        anchorEl: anchorRef.current as PopoverElementLike | null,
        triggerEl: triggerRef?.current as PopoverElementLike | null,
        ignoreOutsideSelectors,
        isModalOpen,
        onDismiss: () => {
          closeReasonRef.current = "outside-pointer"
          onCloseRef.current()
        },
      })
    }

    document.addEventListener("keydown", onKeyDown, false)
    document.addEventListener("pointerdown", onPointerDown, true)

    return () => {
      document.removeEventListener("keydown", onKeyDown, false)
      document.removeEventListener("pointerdown", onPointerDown, true)

      const targetTrigger =
        (triggerRef?.current as PopoverElementLike | null) ?? recordedTriggerRef.current
      restorePopoverTriggerFocus(targetTrigger, {
        reason: closeReasonRef.current,
        restoreFocusOnClose,
        isModalOpen,
      })
      recordedTriggerRef.current = null
      closeReasonRef.current = "programmatic"
    }
  }, [open, anchorRef, triggerRef, activePopoverRef, restoreFocusOnClose, ignoreKey])

  if (!open) return null

  const style: JSX.CSSProperties = position
    ? {
        position: "fixed",
        zIndex: "var(--z-popover)",
        left: `${position.left}px`,
        top: `${position.top}px`,
      }
    : {
        position: "fixed",
        zIndex: "var(--z-popover)",
        left: "0px",
        top: "0px",
        visibility: "hidden",
      }

  const content = (
    <div
      ref={activePopoverRef}
      id={id}
      className={className}
      role={role}
      aria-label={ariaLabel}
      aria-labelledby={ariaLabelledBy}
      data-side={position?.side ?? preferredSide}
      style={style}
    >
      {children}
    </div>
  )

  if (typeof document !== "undefined" && document.body) {
    return createPortal(content, document.body)
  }
  return content
}
