import type { ComponentChildren, JSX } from "preact"
import { createPortal } from "preact/compat"
import { useEffect, useLayoutEffect, useRef } from "preact/hooks"
import {
  useAnchoredPosition,
  type AnchoredAlign,
  type AnchoredSide,
  type ElementRefLike,
} from "./anchored-position"
import { modalStack } from "./modal-focus"

export interface AnchoredPopoverProps {
  open: boolean
  onClose: () => void
  anchorRef: ElementRefLike
  /** Trigger element to restore focus to on close; defaults to anchorRef or activeElement on open. */
  triggerRef?: ElementRefLike
  /** Additional containers treated as inside the popover for outside-click detection. */
  ignoreOutsideRefs?: ReadonlyArray<ElementRefLike>
  /** CSS selectors whose descendants should not trigger outside-click dismissal (e.g. [".ctx-menu"]). */
  ignoreOutsideSelectors?: ReadonlyArray<string>
  side?: AnchoredSide
  align?: AnchoredAlign
  offset?: number
  padding?: number
  id?: string
  className?: string
  role?: JSX.AriaRole
  ariaLabel?: string
  ariaLabelledBy?: string
  /** Optional element inside the popover to focus when opened. */
  initialFocusRef?: ElementRefLike
  /** Restore focus to trigger on Escape or internal close actions. Defaults to true. */
  restoreFocusOnClose?: boolean
  children: ComponentChildren
}

function isNodeInsideRef(ref: ElementRefLike | undefined, target: Node): boolean {
  const el = ref?.current
  return Boolean(el && typeof el.contains === "function" && el.contains(target))
}

function matchesAnySelector(target: EventTarget | null, selectors: ReadonlyArray<string> | undefined): boolean {
  if (!target || !selectors || selectors.length === 0) return false
  const maybeEl = target as { closest?: (selector: string) => Element | null }
  if (typeof maybeEl.closest !== "function") return false
  for (const selector of selectors) {
    if (maybeEl.closest(selector)) return true
  }
  return false
}

export function AnchoredPopover({
  open,
  onClose,
  anchorRef,
  triggerRef,
  ignoreOutsideRefs,
  ignoreOutsideSelectors,
  side = "bottom",
  align = "start",
  offset = 6,
  padding = 8,
  id,
  className,
  role = "dialog",
  ariaLabel,
  ariaLabelledBy,
  initialFocusRef,
  restoreFocusOnClose = true,
  children,
}: AnchoredPopoverProps): JSX.Element | null {
  const popoverRef = useRef<HTMLDivElement>(null)
  const onCloseRef = useRef(onClose)
  onCloseRef.current = onClose
  const ignoreOutsideRefsRef = useRef(ignoreOutsideRefs)
  ignoreOutsideRefsRef.current = ignoreOutsideRefs
  const ignoreOutsideSelectorsRef = useRef(ignoreOutsideSelectors)
  ignoreOutsideSelectorsRef.current = ignoreOutsideSelectors

  const wasOpenRef = useRef(false)
  const focusedOnOpenRef = useRef(false)
  const dismissReasonRef = useRef<"none" | "escape" | "outside">("none")
  const recordedTriggerRef = useRef<HTMLElement | null>(null)

  const position = useAnchoredPosition({
    open,
    anchorRef,
    popoverRef,
    side,
    align,
    offset,
    padding,
  })

  useLayoutEffect(() => {
    if (open && !wasOpenRef.current) {
      dismissReasonRef.current = "none"
      focusedOnOpenRef.current = false
      const active =
        typeof document !== "undefined" && document.activeElement && typeof (document.activeElement as HTMLElement).focus === "function"
          ? (document.activeElement as HTMLElement)
          : null
      recordedTriggerRef.current = triggerRef?.current ?? anchorRef.current ?? active
    } else if (!open && wasOpenRef.current) {
      const reason = dismissReasonRef.current
      dismissReasonRef.current = "none"
      focusedOnOpenRef.current = false
      if (restoreFocusOnClose && reason !== "outside" && modalStack.getStackSize() === 0) {
        const target = triggerRef?.current ?? recordedTriggerRef.current ?? anchorRef.current
        if (target && target.isConnected !== false && typeof target.focus === "function") {
          target.focus()
        }
      }
      recordedTriggerRef.current = null
    }
    wasOpenRef.current = open
  }, [open, anchorRef, triggerRef, restoreFocusOnClose])

  useLayoutEffect(() => {
    if (!open || !position || focusedOnOpenRef.current) return
    focusedOnOpenRef.current = true
    if (initialFocusRef?.current && typeof initialFocusRef.current.focus === "function") {
      initialFocusRef.current.focus()
    }
  }, [open, position, initialFocusRef])

  useEffect(() => {
    if (!open || typeof document === "undefined") return

    const handlePointerDown = (event: PointerEvent) => {
      if (modalStack.getStackSize() > 0) return
      const target = event.target as Node | null
      if (!target) return
      if (isNodeInsideRef(popoverRef, target)) return
      if (isNodeInsideRef(anchorRef, target)) return
      if (isNodeInsideRef(triggerRef, target)) return
      const extraRefs = ignoreOutsideRefsRef.current
      if (extraRefs) {
        for (const ref of extraRefs) {
          if (isNodeInsideRef(ref, target)) return
        }
      }
      if (matchesAnySelector(target, ignoreOutsideSelectorsRef.current)) return
      dismissReasonRef.current = "outside"
      onCloseRef.current()
    }

    // Listen in bubble phase on document so inner controls (e.g. search inputs)
    // can handle Escape first and stop propagation, while still consuming Escape
    // before window-level bubble listeners in app.tsx clear desk selection.
    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.isComposing || event.defaultPrevented) return
      if (event.key !== "Escape") return
      if (modalStack.getStackSize() > 0) return
      event.preventDefault()
      event.stopPropagation()
      dismissReasonRef.current = "escape"
      onCloseRef.current()
    }

    document.addEventListener("pointerdown", handlePointerDown, true)
    document.addEventListener("keydown", handleKeyDown, false)
    return () => {
      document.removeEventListener("pointerdown", handlePointerDown, true)
      document.removeEventListener("keydown", handleKeyDown, false)
    }
  }, [open, anchorRef, triggerRef])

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
      ref={popoverRef}
      id={id}
      className={className}
      role={role}
      aria-label={ariaLabel}
      aria-labelledby={ariaLabelledBy}
      data-side={position?.side ?? side}
      style={style}
    >
      {children}
    </div>
  )

  const portalTarget =
    typeof document !== "undefined"
      ? (typeof document.querySelector === "function" ? document.querySelector(".radix-themes") : null) ?? document.body
      : null

  if (portalTarget) {
    return createPortal(content, portalTarget)
  }

  return content
}
