import { useCallback, useEffect, useRef, useState } from "preact/hooks"

export interface HoverFocusTooltipState<T> {
  data: T
  anchorEl: HTMLElement
}

export interface HoverFocusTooltipOptions {
  id: string
  closeDelayMs?: number
}

export interface HoverFocusTooltipController<T> {
  tooltipId: string
  active: HoverFocusTooltipState<T> | null
  show: (data: T, anchorEl: HTMLElement) => void
  scheduleClose: (anchorEl?: HTMLElement) => void
  cancelClose: () => void
  dismiss: () => void
}

export function addDescribedById(el: HTMLElement, id: string): void {
  const current = el.getAttribute("aria-describedby")?.trim() ?? ""
  const tokens = current ? current.split(/\s+/).filter(Boolean) : []
  if (!tokens.includes(id)) {
    tokens.push(id)
    el.setAttribute("aria-describedby", tokens.join(" "))
  }
}

export function removeDescribedById(el: HTMLElement, id: string): void {
  const current = el.getAttribute("aria-describedby")?.trim() ?? ""
  if (!current) return
  const remaining = current
    .split(/\s+/)
    .filter((token) => token && token !== id)
  if (remaining.length === 0) {
    el.removeAttribute("aria-describedby")
  } else {
    el.setAttribute("aria-describedby", remaining.join(" "))
  }
}

export interface TooltipControllerStore<T> {
  readonly tooltipId: string
  getActive: () => HoverFocusTooltipState<T> | null
  show: (data: T, anchorEl: HTMLElement) => void
  scheduleClose: (anchorEl?: HTMLElement) => void
  cancelClose: () => void
  dismiss: () => void
  handleKeyDown: (event: Pick<KeyboardEvent, "key" | "preventDefault" | "stopPropagation">) => boolean
  destroy: () => void
}

/**
 * Framework-agnostic hover-and-focus tooltip controller satisfying WCAG 2.2 SC 1.4.13
 * (Content on Hover or Focus): links the active anchor via `aria-describedby`,
 * supports a short close delay so pointer users can hover over the tooltip card,
 * and dismisses immediately on `Escape` without moving focus.
 */
export function createHoverFocusTooltipController<T>(
  options: HoverFocusTooltipOptions & {
    onChange?: (next: HoverFocusTooltipState<T> | null) => void
    setTimer?: (fn: () => void, ms: number) => number
    clearTimer?: (handle: number) => void
  },
): TooltipControllerStore<T> {
  const { id: tooltipId, closeDelayMs = 160, onChange } = options
  const setTimer = options.setTimer ?? ((fn, ms) => window.setTimeout(fn, ms))
  const clearTimer = options.clearTimer ?? ((handle) => window.clearTimeout(handle))

  let active: HoverFocusTooltipState<T> | null = null
  let closeTimer: number | null = null

  function clearPendingClose(): void {
    if (closeTimer !== null) {
      clearTimer(closeTimer)
      closeTimer = null
    }
  }

  function detachAnchor(el: HTMLElement | null | undefined): void {
    if (el) {
      removeDescribedById(el, tooltipId)
    }
  }

  function dismiss(): void {
    clearPendingClose()
    if (!active) return
    detachAnchor(active.anchorEl)
    active = null
    onChange?.(null)
  }

  function show(data: T, anchorEl: HTMLElement): void {
    clearPendingClose()
    if (active && active.anchorEl !== anchorEl) {
      detachAnchor(active.anchorEl)
    }
    addDescribedById(anchorEl, tooltipId)
    active = { data, anchorEl }
    onChange?.(active)
  }

  function scheduleClose(anchorEl?: HTMLElement): void {
    if (!active) return
    if (anchorEl && active.anchorEl !== anchorEl) return
    clearPendingClose()
    closeTimer = setTimer(() => {
      closeTimer = null
      dismiss()
    }, closeDelayMs)
  }

  function cancelClose(): void {
    clearPendingClose()
  }

  function handleKeyDown(event: Pick<KeyboardEvent, "key" | "preventDefault" | "stopPropagation">): boolean {
    if (event.key !== "Escape" || !active) return false
    event.preventDefault()
    event.stopPropagation()
    dismiss()
    return true
  }

  function destroy(): void {
    clearPendingClose()
    if (active) {
      detachAnchor(active.anchorEl)
      active = null
    }
  }

  return {
    tooltipId,
    getActive: () => active,
    show,
    scheduleClose,
    cancelClose,
    dismiss,
    handleKeyDown,
    destroy,
  }
}

export function useHoverFocusTooltip<T>(options: HoverFocusTooltipOptions): HoverFocusTooltipController<T> {
  const { id, closeDelayMs = 160 } = options
  const [active, setActive] = useState<HoverFocusTooltipState<T> | null>(null)
  const controllerRef = useRef<TooltipControllerStore<T> | null>(null)

  if (!controllerRef.current || controllerRef.current.tooltipId !== id) {
    controllerRef.current?.destroy()
    controllerRef.current = createHoverFocusTooltipController<T>({
      id,
      closeDelayMs,
      onChange: (next) => setActive(next ? { ...next } : null),
    })
  }

  useEffect(() => {
    const controller = controllerRef.current
    return () => {
      controller?.destroy()
    }
  }, [id])

  useEffect(() => {
    if (!active) return
    const onKeyDown = (event: KeyboardEvent) => {
      controllerRef.current?.handleKeyDown(event)
    }
    window.addEventListener("keydown", onKeyDown, true)
    return () => {
      window.removeEventListener("keydown", onKeyDown, true)
    }
  }, [active !== null])

  const show = useCallback((data: T, anchorEl: HTMLElement) => {
    controllerRef.current?.show(data, anchorEl)
  }, [])

  const scheduleClose = useCallback((anchorEl?: HTMLElement) => {
    controllerRef.current?.scheduleClose(anchorEl)
  }, [])

  const cancelClose = useCallback(() => {
    controllerRef.current?.cancelClose()
  }, [])

  const dismiss = useCallback(() => {
    controllerRef.current?.dismiss()
  }, [])

  return {
    tooltipId: id,
    active,
    show,
    scheduleClose,
    cancelClose,
    dismiss,
  }
}
