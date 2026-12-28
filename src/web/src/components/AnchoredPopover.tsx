import type { ComponentChildren, JSX } from "preact"
import { createPortal } from "preact/compat"
import { useEffect, useLayoutEffect, useRef } from "preact/hooks"
import {
  useAnchoredPosition,
  type AnchoredAlign,
  type AnchoredSide,
  type AnchorRectLike,
  type ElementRefLike,
} from "./anchored-position"
import {
  canFocusElement,
  getFocusableElements,
  modalStack,
  type ModalDocumentLike,
  type ModalElementLike,
  type ModalHandle,
} from "./modal-focus"
import { restorePopoverFocus } from "./popover-focus"
import { useAnimatedPresence, usePresenceSnapshot } from "./useAnimatedPresence"

export interface AnchoredPopoverProps {
  open: boolean
  onClose: () => void
  anchorRef?: ElementRefLike
  /** Optional virtual anchor rect callback (takes precedence over anchorRef when provided). */
  getAnchorRect?: () => AnchorRectLike | null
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
  /** Changing this key re-measures the anchor position (e.g. when a split-pane divider moves). */
  repositionKey?: unknown
  id?: string
  className?: string
  role?: JSX.AriaRole
  ariaLabel?: string
  ariaLabelledBy?: string
  /** Optional element inside the popover to focus when opened. */
  initialFocusRef?: ElementRefLike
  /** Automatically move focus into the popover when opened. Defaults to true. */
  autoFocusOnOpen?: boolean
  /** Restore focus to trigger on Escape or internal close actions. Defaults to true. */
  restoreFocusOnClose?: boolean
  /** Register with modalStack and attach outside-click/Escape/Tab listeners. Defaults to true. */
  registerInModalStack?: boolean
  /** Exempt portal root from sibling inerting when a drawer or modal is open. */
  inertExempt?: boolean
  onMouseEnter?: () => void
  onMouseLeave?: () => void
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

function resolveTriggerElement(
  trigger: HTMLElement | null | undefined,
  anchor: HTMLElement | null | undefined,
  recorded: HTMLElement | null | undefined,
): HTMLElement | null {
  const candidates = [trigger, anchor, recorded]
  for (const el of candidates) {
    if (el && typeof el.focus === "function" && el.isConnected !== false) {
      return el
    }
  }
  return null
}

function findNextFocusableAfterTrigger(
  triggerEl: HTMLElement,
  popoverEl: HTMLElement,
  doc: ModalDocumentLike | null,
): ModalElementLike | null {
  const docRoot =
    typeof document !== "undefined"
      ? ((document.body ?? document.documentElement) as unknown as ModalElementLike | null)
      : null
  const topBlockingDialog = modalStack.getTopBlockingDialog()
  const searchRoot =
    topBlockingDialog && topBlockingDialog.contains(triggerEl) ? topBlockingDialog : docRoot
  if (!searchRoot || typeof searchRoot.querySelectorAll !== "function") return null

  const allFocusables = getFocusableElements(searchRoot, doc)
  const triggerLike = triggerEl as unknown as ModalElementLike
  const triggerIdx = allFocusables.indexOf(triggerLike)

  if (triggerIdx >= 0) {
    for (let i = triggerIdx + 1; i < allFocusables.length; i += 1) {
      const candidate = allFocusables[i]
      const candidateNode = candidate as unknown as Node
      if (!popoverEl.contains(candidateNode) && !triggerEl.contains(candidateNode)) {
        return candidate
      }
    }
    return null
  }

  if (typeof triggerEl.compareDocumentPosition === "function") {
    const DOCUMENT_POSITION_FOLLOWING = 4
    for (const candidate of allFocusables) {
      const candidateNode = candidate as unknown as Node
      if (popoverEl.contains(candidateNode) || triggerEl.contains(candidateNode)) continue
      if ((triggerEl.compareDocumentPosition(candidateNode) & DOCUMENT_POSITION_FOLLOWING) !== 0) {
        return candidate
      }
    }
  }

  return null
}

export function AnchoredPopover({
  open,
  onClose,
  anchorRef,
  getAnchorRect,
  triggerRef,
  ignoreOutsideRefs,
  ignoreOutsideSelectors,
  side = "bottom",
  align = "start",
  offset = 6,
  padding = 8,
  repositionKey,
  id,
  className,
  role = "dialog",
  ariaLabel,
  ariaLabelledBy,
  initialFocusRef,
  autoFocusOnOpen = true,
  restoreFocusOnClose = true,
  registerInModalStack = true,
  inertExempt = false,
  onMouseEnter,
  onMouseLeave,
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
  const dismissReasonRef = useRef<"none" | "escape" | "outside" | "tab-exit">("none")
  const recordedTriggerRef = useRef<HTMLElement | null>(null)
  const overlayHandleRef = useRef<ModalHandle | null>(null)

  const { mounted, state, onAnimationEnd } = useAnimatedPresence(open)

  const position = useAnchoredPosition({
    open,
    anchorRef,
    getAnchorRect,
    popoverRef,
    side,
    align,
    offset,
    padding,
    repositionKey,
  })
  const closingPosition = usePresenceSnapshot(position, !open && mounted)
  const activePosition = open ? position : closingPosition

  useLayoutEffect(() => {
    if (open && !wasOpenRef.current) {
      dismissReasonRef.current = "none"
      focusedOnOpenRef.current = false
      const active =
        typeof document !== "undefined" && document.activeElement && typeof (document.activeElement as HTMLElement).focus === "function"
          ? (document.activeElement as HTMLElement)
          : null
      recordedTriggerRef.current = triggerRef?.current ?? anchorRef?.current ?? active
    } else if (!open && wasOpenRef.current) {
      const reason = dismissReasonRef.current
      dismissReasonRef.current = "none"
      focusedOnOpenRef.current = false
      if (restoreFocusOnClose && reason !== "outside" && reason !== "tab-exit") {
        restorePopoverFocus({
          trigger: triggerRef?.current ?? anchorRef?.current,
          fallback: recordedTriggerRef.current,
          closingSurface: popoverRef.current,
          modalStack,
        })
      }
      recordedTriggerRef.current = null
    }
    wasOpenRef.current = open
  }, [open, anchorRef, triggerRef, restoreFocusOnClose])

  useLayoutEffect(() => {
    if (!open || !position || !autoFocusOnOpen || focusedOnOpenRef.current) return
    const popoverEl = popoverRef.current
    if (!popoverEl) return
    focusedOnOpenRef.current = true
    const doc = typeof document !== "undefined" ? (document as unknown as ModalDocumentLike) : null
    const popoverLike = popoverEl as unknown as ModalElementLike
    const explicit = initialFocusRef?.current as unknown as ModalElementLike | null | undefined
    if (canFocusElement(explicit, popoverLike, doc)) {
      explicit.focus()
      return
    }
    const focusables = getFocusableElements(popoverLike, doc)
    if (focusables.length > 0) {
      focusables[0].focus()
      return
    }
    if (typeof popoverEl.focus === "function") {
      popoverEl.focus()
    }
  }, [open, position, autoFocusOnOpen, initialFocusRef])

  useLayoutEffect(() => {
    if (!open || !registerInModalStack) return
    const popoverEl = popoverRef.current
    if (!popoverEl) return

    const handle = modalStack.register({
      kind: "popover",
      rootEl: popoverEl as unknown as ModalElementLike,
      dialogEl: popoverEl as unknown as ModalElementLike,
      onClose: () => {
        dismissReasonRef.current = "escape"
        onCloseRef.current()
      },
      trapFocus: false,
      inertSiblings: false,
      autoFocus: false,
      restoreFocusOnUnregister: false,
    })
    overlayHandleRef.current = handle

    return () => {
      handle.unregister()
      if (overlayHandleRef.current === handle) {
        overlayHandleRef.current = null
      }
    }
  }, [open, registerInModalStack])

  useEffect(() => {
    if (!open || !registerInModalStack || typeof document === "undefined") return

    const isTopmostOverlay = () => {
      const handle = overlayHandleRef.current
      return handle ? handle.isTopmost() : modalStack.getStackSize() === 0
    }

    const handlePointerDown = (event: PointerEvent) => {
      if (!isTopmostOverlay()) return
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
      if (!isTopmostOverlay()) return

      if (event.key === "Escape") {
        event.preventDefault()
        event.stopPropagation()
        dismissReasonRef.current = "escape"
        onCloseRef.current()
        return
      }

      if (event.key !== "Tab" || event.ctrlKey || event.metaKey || event.altKey) return

      const popoverEl = popoverRef.current
      if (!popoverEl) return
      const active = document.activeElement as HTMLElement | null
      if (!active || !popoverEl.contains(active)) return

      const doc = document as unknown as ModalDocumentLike
      const popoverLike = popoverEl as unknown as ModalElementLike
      const focusables = getFocusableElements(popoverLike, doc)
      const first = focusables[0] ?? null
      const last = focusables.length > 0 ? focusables[focusables.length - 1] : null

      if (event.shiftKey) {
        if (!first || active === popoverEl || active === (first as unknown as HTMLElement)) {
          event.preventDefault()
          event.stopPropagation()
          const triggerEl = resolveTriggerElement(triggerRef?.current, anchorRef?.current, recordedTriggerRef.current)
          dismissReasonRef.current = "tab-exit"
          if (triggerEl) {
            triggerEl.focus()
          }
          onCloseRef.current()
        }
        return
      }

      if (!last || active === (last as unknown as HTMLElement)) {
        event.preventDefault()
        event.stopPropagation()
        const triggerEl = resolveTriggerElement(triggerRef?.current, anchorRef?.current, recordedTriggerRef.current)
        const nextEl = triggerEl ? findNextFocusableAfterTrigger(triggerEl, popoverEl, doc) : null
        dismissReasonRef.current = "tab-exit"
        if (nextEl) {
          nextEl.focus()
        } else if (triggerEl) {
          triggerEl.focus()
        }
        onCloseRef.current()
      }
    }

    document.addEventListener("pointerdown", handlePointerDown, true)
    document.addEventListener("keydown", handleKeyDown, false)
    return () => {
      document.removeEventListener("pointerdown", handlePointerDown, true)
      document.removeEventListener("keydown", handleKeyDown, false)
    }
  }, [open, registerInModalStack, anchorRef, triggerRef])

  if (!mounted) return null

  const zIndex = modalStack.getTopBlockingKind() === "modal" ? "var(--z-modal-popover)" : "var(--z-popover)"

  const style: JSX.CSSProperties = activePosition
    ? {
        position: "fixed",
        zIndex,
        left: "0px",
        top: "0px",
        transform: `translate3d(${activePosition.left}px, ${activePosition.top}px, 0)`,
        ...(state === "closing" ? { pointerEvents: "none" } : null),
      }
    : {
        position: "fixed",
        zIndex,
        left: "0px",
        top: "0px",
        transform: "translate3d(0px, 0px, 0)",
        visibility: "hidden",
        pointerEvents: "none",
      }

  const surfaceClassName = className ? `anchored-popover-surface ${className}` : "anchored-popover-surface"
  const activeSide = activePosition?.side ?? side

  const content = (
    <div
      ref={popoverRef}
      id={id}
      className="anchored-popover"
      role={role}
      aria-label={ariaLabel}
      aria-labelledby={ariaLabelledBy}
      aria-hidden={state === "closing" ? "true" : undefined}
      tabIndex={-1}
      data-side={activeSide}
      data-state={state}
      data-inert-exempt={inertExempt ? "" : undefined}
      style={style}
      onMouseEnter={onMouseEnter}
      onMouseLeave={onMouseLeave}
    >
      <div
        className={surfaceClassName}
        data-side={activeSide}
        data-state={state}
        onAnimationEnd={onAnimationEnd}
      >
        {children}
      </div>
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
