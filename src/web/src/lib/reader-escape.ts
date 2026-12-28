import { contextMenuOpen } from "../components/ContextMenu"
import { modalStack } from "../components/modal-focus"
import { hasBlockingOverlay } from "./blocking-overlay"

export type ReaderEscapeTarget = "page-edit" | "find" | "notice"

export interface ReaderEscapeHandlers {
  isEditingPage: () => boolean
  cancelPageEdit: () => void
  isFindOpen: () => boolean
  closeFind: () => void
  hasNotice: () => boolean
  dismissNotice: () => void
}

/**
 * Returns true when a higher-priority overlay (blocking modal, drawer,
 * context menu, or popover) is active and must receive Escape before
 * inline reader controls.
 */
export function isReaderEscapeBlocked(): boolean {
  return hasBlockingOverlay() || contextMenuOpen.value || modalStack.getStackSize() > 0
}

/**
 * Returns true when `el` is a connected, visible, enabled, programmatically
 * focusable HTMLElement (excluding document.body and document.documentElement).
 */
export function isFocusableElement(el: unknown): el is HTMLElement {
  if (!el || typeof el !== "object") return false
  const node = el as HTMLElement & {
    disabled?: boolean
    inert?: boolean
    isConnected?: boolean
    hasAttribute?: (name: string) => boolean
    getAttribute?: (name: string) => string | null
    closest?: (selector: string) => Element | null
    getClientRects?: () => ArrayLike<unknown>
  }
  if (typeof node.focus !== "function") return false
  if (typeof document !== "undefined") {
    if (node === document.body || node === document.documentElement) return false
  }
  if (node.isConnected === false) return false
  if (node.disabled === true || node.hasAttribute?.("disabled")) return false
  if (node.inert === true || node.hasAttribute?.("inert")) return false
  if (node.hasAttribute?.("hidden")) return false
  if (node.closest?.("[hidden],[inert],fieldset[disabled]")) {
    const disabledFieldset = node.closest("fieldset[disabled]")
    if (!disabledFieldset) return false
    const legend = node.closest("legend")
    if (!legend || disabledFieldset.children?.[0] !== legend) return false
  }
  if (
    node.style?.display === "none" ||
    node.style?.visibility === "hidden" ||
    node.style?.visibility === "collapse"
  ) {
    return false
  }
  if (
    typeof globalThis.getComputedStyle === "function" &&
    typeof Element !== "undefined" &&
    node instanceof Element
  ) {
    const computed = globalThis.getComputedStyle(node)
    if (
      computed.display === "none" ||
      computed.visibility === "hidden" ||
      computed.visibility === "collapse"
    ) {
      return false
    }
  }
  if (typeof node.getClientRects === "function" && node.getClientRects().length === 0) {
    return false
  }

  const rawTabIndex = node.getAttribute?.("tabindex") ?? null
  if (rawTabIndex !== null) {
    return !Number.isNaN(Number.parseInt(rawTabIndex, 10))
  }
  if (typeof node.tabIndex === "number" && node.tabIndex >= 0) {
    return true
  }
  const tag = typeof node.tagName === "string" ? node.tagName.toUpperCase() : ""
  if (tag === "BUTTON" || tag === "INPUT" || tag === "SELECT" || tag === "TEXTAREA" || tag === "IFRAME") {
    return true
  }
  if ((tag === "A" || tag === "AREA") && node.hasAttribute?.("href")) {
    return true
  }
  if (node.isContentEditable) {
    return true
  }
  return false
}

/**
 * Captures `document.activeElement` for later focus restoration if it is a
 * valid focusable element outside `excludeContainer`.
 */
export function captureReturnFocus(excludeContainer?: HTMLElement | null): HTMLElement | null {
  if (typeof document === "undefined") return null
  const active = document.activeElement
  if (!isFocusableElement(active)) return null
  if (excludeContainer && typeof excludeContainer.contains === "function" && excludeContainer.contains(active)) {
    return null
  }
  return active
}

/**
 * Moves focus to `preferred` if it is still connected and focusable; otherwise
 * focuses the first connected, focusable target in `fallbacks`.
 */
export function restoreReaderFocus(
  preferred: HTMLElement | null | undefined,
  fallbacks: Array<HTMLElement | null | undefined> = [],
): HTMLElement | null {
  if (isFocusableElement(preferred)) {
    preferred.focus()
    return preferred
  }
  for (const fallback of fallbacks) {
    if (isFocusableElement(fallback)) {
      fallback.focus()
      return fallback
    }
  }
  return null
}

/**
 * Unified Escape dismissal order for inline PDF Reader controls:
 *   1. Active inline page jump input
 *   2. Open PDF find bar
 *   3. Visible `.pdf-inline-notice` banner
 *
 * Yields to IME composition, already-handled events, blocking overlays,
 * context menus, and popovers. Stops propagation whenever a reader control
 * consumes Escape so window-level handlers (e.g. editToast) do not fire.
 */
export function handleReaderEscape(
  event: KeyboardEvent,
  handlers: ReaderEscapeHandlers,
): ReaderEscapeTarget | null {
  if (event.key !== "Escape") return null
  if (event.isComposing || event.defaultPrevented) return null
  if (isReaderEscapeBlocked()) return null

  if (handlers.isEditingPage()) {
    event.preventDefault()
    event.stopPropagation()
    handlers.cancelPageEdit()
    return "page-edit"
  }
  if (handlers.isFindOpen()) {
    event.preventDefault()
    event.stopPropagation()
    handlers.closeFind()
    return "find"
  }
  if (handlers.hasNotice()) {
    event.preventDefault()
    event.stopPropagation()
    handlers.dismissNotice()
    return "notice"
  }
  return null
}
