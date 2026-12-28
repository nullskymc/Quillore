import type { RefObject } from "preact"
import { useCallback, useLayoutEffect, useRef } from "preact/hooks"

export type PaneResizeDragSession<TState = void> = {
  initialValue: number
  state: TState
}

export type PaneResizeMoveContext<TState = void> = {
  startX: number
  initialValue: number
  state: TState
}

export const DEFAULT_PANE_RESIZE_DRAG_THRESHOLD = 4

export type UsePaneResizeDragOptions<TState = void> = {
  containerRef: RefObject<HTMLElement>
  cssVar: string
  disabled?: boolean
  canStart?: (event: PointerEvent) => boolean
  initDrag: (event: PointerEvent, container: HTMLElement) => PaneResizeDragSession<TState> | null
  computeValue: (moveEvent: PointerEvent, context: PaneResizeMoveContext<TState>) => number
  formatValue: (value: number) => string
  onCommit: (value: number) => void
  onClickWithoutDrag?: (event: PointerEvent) => void
  dragThreshold?: number
  resizingClassName?: string
  activeClassName?: string
  cursor?: string
}

export type UsePaneResizeDragResult = {
  onPointerDown: (event: PointerEvent) => void
  cancel: () => void
}

function tryCapturePointer(target: HTMLElement | null, pointerId: number | undefined): void {
  if (!target || typeof pointerId !== "number" || typeof target.setPointerCapture !== "function") return
  try {
    target.setPointerCapture(pointerId)
  } catch {
    // Ignore synthetic pointer events or detached targets.
  }
}

function tryReleasePointer(target: HTMLElement | null, pointerId: number | undefined): void {
  if (!target || typeof pointerId !== "number" || typeof target.releasePointerCapture !== "function") return
  try {
    if (typeof target.hasPointerCapture === "function" && !target.hasPointerCapture(pointerId)) {
      return
    }
    target.releasePointerCapture(pointerId)
  } catch {
    // Ignore release errors when pointer capture was already lost.
  }
}

export function usePaneResizeDrag<TState = void>(
  options: UsePaneResizeDragOptions<TState>,
): UsePaneResizeDragResult {
  const optionsRef = useRef(options)
  optionsRef.current = options

  const cleanupRef = useRef<(() => void) | null>(null)

  const cancel = useCallback((): void => {
    cleanupRef.current?.()
  }, [])

  useLayoutEffect(() => {
    if (options.disabled) {
      cleanupRef.current?.()
    }
  }, [options.disabled])

  useLayoutEffect(() => () => cleanupRef.current?.(), [])

  const onPointerDown = useCallback((event: PointerEvent): void => {
    const opts = optionsRef.current
    if (event.button !== 0 || opts.disabled) return
    if (opts.canStart && !opts.canStart(event)) return

    cleanupRef.current?.()

    const container = opts.containerRef.current
    if (!container) return

    const session = opts.initDrag(event, container)
    if (!session) return

    event.preventDefault()

    const resizerEl = event.currentTarget as HTMLElement | null
    const pointerId = typeof event.pointerId === "number" ? event.pointerId : undefined
    const startX = event.clientX
    const startY = Number.isFinite(event.clientY) ? event.clientY : 0
    const dragThreshold =
      typeof opts.dragThreshold === "number" && Number.isFinite(opts.dragThreshold) && opts.dragThreshold >= 0
        ? opts.dragThreshold
        : DEFAULT_PANE_RESIZE_DRAG_THRESHOLD
    const resizingClass = opts.resizingClassName ?? "resizing"
    const activeClass = opts.activeClassName ?? "active"
    const cursor = opts.cursor ?? "col-resize"
    const cssVar = opts.cssVar

    const prevInlineValue =
      typeof container.style.getPropertyValue === "function"
        ? container.style.getPropertyValue(cssVar)
        : ""

    let latestValue = session.initialValue
    let moved = false
    let rafId = 0
    let active = true

    const applyCssValue = (value: number) => {
      container.style.setProperty(cssVar, optionsRef.current.formatValue(value))
    }

    const restoreInitialCssValue = () => {
      if (prevInlineValue) {
        container.style.setProperty(cssVar, prevInlineValue)
      } else if (typeof container.style.removeProperty === "function") {
        container.style.removeProperty(cssVar)
      } else {
        applyCssValue(session.initialValue)
      }
    }

    tryCapturePointer(resizerEl, pointerId)
    container.classList?.add(resizingClass)
    resizerEl?.classList?.add(activeClass)
    if (typeof document !== "undefined" && document.body) {
      document.body.style.cursor = cursor
    }

    const isMatchingPointer = (pointerEvent: PointerEvent): boolean => {
      if (pointerId === undefined || typeof pointerEvent.pointerId !== "number") return true
      return pointerEvent.pointerId === pointerId
    }

    const detach = () => {
      if (!active) return
      active = false
      if (rafId) {
        window.cancelAnimationFrame(rafId)
        rafId = 0
      }
      window.removeEventListener("pointermove", onMove)
      window.removeEventListener("pointerup", onUp)
      window.removeEventListener("pointercancel", onCancelPointer)
      window.removeEventListener("lostpointercapture", onCancelPointer)
      window.removeEventListener("blur", onCancel)
      window.removeEventListener("keydown", onKeyDown, true)
      resizerEl?.removeEventListener?.("lostpointercapture", onCancelPointer)
      if (typeof document !== "undefined" && document.body) {
        document.body.style.cursor = ""
      }
      container.classList?.remove(resizingClass)
      resizerEl?.classList?.remove(activeClass)
      tryReleasePointer(resizerEl, pointerId)
      if (cleanupRef.current === onCancel) {
        cleanupRef.current = null
      }
    }

    const onMove = (moveEvent: PointerEvent) => {
      if (!active || !isMatchingPointer(moveEvent)) return
      if (!moved && dragThreshold > 0) {
        const moveY = Number.isFinite(moveEvent.clientY) ? moveEvent.clientY : startY
        const distance = Math.hypot(moveEvent.clientX - startX, moveY - startY)
        if (distance < dragThreshold) return
      }
      latestValue = optionsRef.current.computeValue(moveEvent, {
        startX,
        initialValue: session.initialValue,
        state: session.state,
      })
      moved = true
      if (!rafId) {
        rafId = window.requestAnimationFrame(() => {
          rafId = 0
          if (!active) return
          applyCssValue(latestValue)
        })
      }
    }

    const onUp = (upEvent: PointerEvent) => {
      if (!active || !isMatchingPointer(upEvent)) return
      detach()
      if (moved) {
        applyCssValue(latestValue)
        optionsRef.current.onCommit(latestValue)
      } else {
        optionsRef.current.onClickWithoutDrag?.(upEvent)
      }
    }

    const onCancel = () => {
      if (!active) return
      detach()
      restoreInitialCssValue()
    }

    const onCancelPointer = (cancelEvent: PointerEvent) => {
      if (!active || !isMatchingPointer(cancelEvent)) return
      onCancel()
    }

    const onKeyDown = (keyEvent: KeyboardEvent) => {
      if (!active || keyEvent.key !== "Escape") return
      keyEvent.preventDefault()
      keyEvent.stopPropagation()
      onCancel()
    }

    cleanupRef.current = onCancel
    window.addEventListener("pointermove", onMove)
    window.addEventListener("pointerup", onUp)
    window.addEventListener("pointercancel", onCancelPointer)
    window.addEventListener("lostpointercapture", onCancelPointer)
    window.addEventListener("blur", onCancel)
    window.addEventListener("keydown", onKeyDown, true)
    resizerEl?.addEventListener?.("lostpointercapture", onCancelPointer)
  }, [])

  return { onPointerDown, cancel }
}
