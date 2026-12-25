import { useCallback, useLayoutEffect, useRef } from "preact/hooks"
import { modalStack as defaultModalStack } from "./modal-focus"

export interface PopoverFocusableLike {
  focus: () => void
  isConnected?: boolean
  closest?: (selector: string) => unknown
}

export interface PopoverDocumentLike {
  activeElement: PopoverFocusableLike | null
}

export interface PopoverModalStackLike {
  getStackSize: () => number
  getTopBlockingDialog?: () => { contains: (node: unknown) => boolean } | null
  hasBlockingLayer?: () => boolean
}

export interface RestorePopoverFocusOptions {
  trigger?: PopoverFocusableLike | null
  fallback?: PopoverFocusableLike | null
  closingSurface?: unknown
  doc?: PopoverDocumentLike | null
  modalStack?: PopoverModalStackLike | null
}

export interface UsePopoverFocusRestoreOptions {
  open: boolean
  triggerRef: { readonly current: PopoverFocusableLike | null }
  doc?: PopoverDocumentLike | null
  modalStack?: PopoverModalStackLike | null
}

export interface UsePopoverFocusRestoreResult {
  suppressNextRestore: () => void
}

function resolveDocument(doc?: PopoverDocumentLike | null): PopoverDocumentLike | null {
  if (doc !== undefined) return doc
  return typeof document !== "undefined" ? (document as unknown as PopoverDocumentLike) : null
}

function resolveModalStack(stack?: PopoverModalStackLike | null): PopoverModalStackLike | null {
  if (stack !== undefined) return stack
  return defaultModalStack
}

function isFocusableCandidate(el: PopoverFocusableLike | null | undefined): el is PopoverFocusableLike {
  return Boolean(el && typeof el.focus === "function" && el.isConnected !== false)
}

export function capturePopoverPreviousFocus(doc?: PopoverDocumentLike | null): PopoverFocusableLike | null {
  const resolvedDoc = resolveDocument(doc)
  const active = resolvedDoc?.activeElement ?? null
  return active && typeof active.focus === "function" ? active : null
}

export function restorePopoverFocus(options: RestorePopoverFocusOptions): boolean {
  const target = isFocusableCandidate(options.trigger)
    ? options.trigger
    : isFocusableCandidate(options.fallback)
      ? options.fallback
      : null

  if (!target) {
    return false
  }

  const stack = resolveModalStack(options.modalStack)
  if (stack && stack.getStackSize() > 0) {
    if (typeof stack.getTopBlockingDialog === "function") {
      const topBlockingDialog = stack.getTopBlockingDialog()
      if (topBlockingDialog && !topBlockingDialog.contains(target)) {
        return false
      }
    } else if (typeof stack.hasBlockingLayer === "function") {
      if (stack.hasBlockingLayer()) {
        return false
      }
    } else {
      return false
    }
  }

  const resolvedDoc = resolveDocument(options.doc)
  const active = resolvedDoc?.activeElement ?? null
  if (active && active.isConnected !== false && typeof active.closest === "function") {
    const activeDialog = active.closest('[role="dialog"]') as {
      contains?: (node: unknown) => boolean
      getAttribute?: (name: string) => string | null
    } | null
    const isClosingDialog =
      activeDialog !== null &&
      (activeDialog === options.closingSurface ||
        activeDialog.getAttribute?.("data-state") === "closing" ||
        activeDialog.getAttribute?.("aria-hidden") === "true")
    if (activeDialog && !isClosingDialog && (!activeDialog.contains || !activeDialog.contains(target))) {
      return false
    }
  }

  target.focus()
  return true
}

export function usePopoverFocusRestore({
  open,
  triggerRef,
  doc,
  modalStack,
}: UsePopoverFocusRestoreOptions): UsePopoverFocusRestoreResult {
  const wasOpenRef = useRef(false)
  const suppressedRef = useRef(false)
  const previousFocusRef = useRef<PopoverFocusableLike | null>(null)

  if (open && !wasOpenRef.current) {
    suppressedRef.current = false
    previousFocusRef.current = capturePopoverPreviousFocus(doc)
  }

  const suppressNextRestore = useCallback(() => {
    suppressedRef.current = true
  }, [])

  useLayoutEffect(() => {
    const wasOpen = wasOpenRef.current
    wasOpenRef.current = open

    if (open) {
      return
    }

    if (wasOpen) {
      const suppressed = suppressedRef.current
      const fallback = previousFocusRef.current
      suppressedRef.current = false
      previousFocusRef.current = null
      if (!suppressed) {
        restorePopoverFocus({
          trigger: triggerRef.current,
          fallback,
          doc,
          modalStack,
        })
      }
    }
  }, [open, triggerRef, doc, modalStack])

  return { suppressNextRestore }
}
