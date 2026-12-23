import type { RefObject } from "preact"
import { useCallback, useLayoutEffect, useRef } from "preact/hooks"
import { modalStack } from "./modal-focus"

export interface PopoverFocusElementLike {
  focus(): void
  isConnected?: boolean
  closest?: (selector: string) => unknown
}

export interface PopoverDocumentLike {
  activeElement: PopoverFocusElementLike | null
}

export interface PopoverModalStackLike {
  getStackSize(): number
}

export interface RestorePopoverFocusOptions {
  trigger: PopoverFocusElementLike | null
  previousFocus?: PopoverFocusElementLike | null
  suppressed?: boolean
  doc?: PopoverDocumentLike | null
  stack?: PopoverModalStackLike | null
}

export interface PopoverFocusGuardOptions {
  doc?: PopoverDocumentLike | null
  stack?: PopoverModalStackLike | null
}

function defaultDocument(): PopoverDocumentLike | null {
  return typeof document !== "undefined" ? (document as unknown as PopoverDocumentLike) : null
}

function isFocusableConnected(el: PopoverFocusElementLike | null | undefined): el is PopoverFocusElementLike {
  return Boolean(el && el.isConnected !== false && typeof el.focus === "function")
}

export function capturePopoverPreviousFocus(
  doc: PopoverDocumentLike | null = defaultDocument(),
): PopoverFocusElementLike | null {
  const active = doc?.activeElement ?? null
  return active && typeof active.focus === "function" ? active : null
}

export function restorePopoverFocus(options: RestorePopoverFocusOptions): boolean {
  if (options.suppressed) return false

  const stack = options.stack === undefined ? modalStack : options.stack
  if (stack && stack.getStackSize() > 0) return false

  const doc = options.doc === undefined ? defaultDocument() : options.doc
  const active = doc?.activeElement ?? null
  if (active && typeof active.closest === "function" && active.closest('[role="dialog"]')) {
    return false
  }

  const candidate = isFocusableConnected(options.trigger)
    ? options.trigger
    : isFocusableConnected(options.previousFocus)
      ? options.previousFocus
      : null

  if (!candidate) return false
  candidate.focus()
  return true
}

export interface PopoverFocusController {
  onOpen(): void
  suppressNextRestore(): void
  onClose(trigger: PopoverFocusElementLike | null): boolean
}

export function createPopoverFocusController(options?: PopoverFocusGuardOptions): PopoverFocusController {
  let previousFocus: PopoverFocusElementLike | null = null
  let suppressed = false

  return {
    onOpen() {
      suppressed = false
      const doc = options?.doc === undefined ? defaultDocument() : options.doc
      previousFocus = capturePopoverPreviousFocus(doc)
    },
    suppressNextRestore() {
      suppressed = true
    },
    onClose(trigger: PopoverFocusElementLike | null): boolean {
      const shouldSuppress = suppressed
      const fallback = previousFocus
      suppressed = false
      previousFocus = null
      return restorePopoverFocus({
        trigger,
        previousFocus: fallback,
        suppressed: shouldSuppress,
        doc: options?.doc,
        stack: options?.stack,
      })
    },
  }
}

export function usePopoverFocusRestore<T extends PopoverFocusElementLike>(
  open: boolean,
  triggerRef: RefObject<T>,
  options?: PopoverFocusGuardOptions,
): { suppressNextRestore: () => void } {
  const wasOpenRef = useRef(false)
  const optionsRef = useRef(options)
  optionsRef.current = options

  const controllerRef = useRef<PopoverFocusController | null>(null)
  if (!controllerRef.current) {
    controllerRef.current = createPopoverFocusController({
      get doc() {
        return optionsRef.current?.doc
      },
      get stack() {
        return optionsRef.current?.stack
      },
    })
  }

  useLayoutEffect(() => {
    const controller = controllerRef.current!
    if (open && !wasOpenRef.current) {
      wasOpenRef.current = true
      controller.onOpen()
      return
    }
    if (!open && wasOpenRef.current) {
      wasOpenRef.current = false
      controller.onClose(triggerRef.current)
    }
  }, [open, triggerRef])

  const suppressNextRestore = useCallback(() => {
    controllerRef.current?.suppressNextRestore()
  }, [])

  return { suppressNextRestore }
}
