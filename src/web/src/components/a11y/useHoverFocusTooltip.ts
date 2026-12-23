import { useCallback, useEffect, useRef, useState } from "preact/hooks"

export interface DescribedByTarget {
  getAttribute(name: string): string | null
  setAttribute(name: string, value: string): void
  removeAttribute(name: string): void
}

export function attachDescribedBy(el: DescribedByTarget | null | undefined, tooltipId: string): void {
  if (!el || !tooltipId) return
  const existing = (el.getAttribute("aria-describedby") ?? "")
    .split(/\s+/)
    .map((token) => token.trim())
    .filter(Boolean)
  if (!existing.includes(tooltipId)) {
    existing.push(tooltipId)
    el.setAttribute("aria-describedby", existing.join(" "))
  }
}

export function detachDescribedBy(el: DescribedByTarget | null | undefined, tooltipId: string): void {
  if (!el || !tooltipId) return
  const existing = (el.getAttribute("aria-describedby") ?? "")
    .split(/\s+/)
    .map((token) => token.trim())
    .filter((token) => token.length > 0 && token !== tooltipId)
  if (existing.length > 0) {
    el.setAttribute("aria-describedby", existing.join(" "))
  } else {
    el.removeAttribute("aria-describedby")
  }
}

export interface HoverFocusTooltipControllerOptions<T> {
  id: string
  closeDelayMs?: number
  onChange: (next: T | null) => void
  setTimer?: (fn: () => void, ms: number) => ReturnType<typeof setTimeout>
  clearTimer?: (handle: ReturnType<typeof setTimeout>) => void
}

export interface HoverFocusTooltipController<T> {
  readonly id: string
  open: (data: T, anchorEl?: DescribedByTarget | null) => void
  scheduleClose: (anchorEl?: DescribedByTarget | null) => void
  cancelClose: () => void
  dismiss: () => void
  handleEscapeKey: (event: Pick<KeyboardEvent, "key" | "preventDefault" | "stopPropagation">) => boolean
  getActiveAnchor: () => DescribedByTarget | null
  destroy: () => void
}

/**
 * Stateful controller for WCAG 2.2 SC 1.4.13 hover-and-focus tooltips:
 * - Links active anchor via `aria-describedby`
 * - Delays closing on leave/blur so pointer users can hover onto the tooltip card
 * - Dismisses immediately on Escape without moving focus
 */
export function createHoverFocusTooltipController<T>({
  id,
  closeDelayMs = 160,
  onChange,
  setTimer = (fn, ms) => setTimeout(fn, ms),
  clearTimer = (handle) => clearTimeout(handle),
}: HoverFocusTooltipControllerOptions<T>): HoverFocusTooltipController<T> {
  let currentData: T | null = null
  let activeAnchor: DescribedByTarget | null = null
  let closeHandle: ReturnType<typeof setTimeout> | null = null

  function cancelClose() {
    if (closeHandle !== null) {
      clearTimer(closeHandle)
      closeHandle = null
    }
  }

  function clearAnchor() {
    if (activeAnchor) {
      detachDescribedBy(activeAnchor, id)
      activeAnchor = null
    }
  }

  function dismiss() {
    cancelClose()
    clearAnchor()
    if (currentData !== null) {
      currentData = null
      onChange(null)
    }
  }

  function open(data: T, anchorEl?: DescribedByTarget | null) {
    cancelClose()
    if (activeAnchor && activeAnchor !== anchorEl) {
      detachDescribedBy(activeAnchor, id)
    }
    activeAnchor = anchorEl ?? null
    if (activeAnchor) {
      attachDescribedBy(activeAnchor, id)
    }
    currentData = data
    onChange(data)
  }

  function scheduleClose(anchorEl?: DescribedByTarget | null) {
    if (anchorEl && activeAnchor && anchorEl !== activeAnchor) {
      return
    }
    cancelClose()
    closeHandle = setTimer(() => {
      closeHandle = null
      dismiss()
    }, closeDelayMs)
  }

  function handleEscapeKey(event: Pick<KeyboardEvent, "key" | "preventDefault" | "stopPropagation">): boolean {
    if (currentData === null || event.key !== "Escape") return false
    event.preventDefault()
    event.stopPropagation()
    dismiss()
    return true
  }

  function destroy() {
    cancelClose()
    clearAnchor()
    currentData = null
  }

  return {
    id,
    open,
    scheduleClose,
    cancelClose,
    dismiss,
    handleEscapeKey,
    getActiveAnchor: () => activeAnchor,
    destroy,
  }
}

export interface UseHoverFocusTooltipOptions {
  id: string
  closeDelayMs?: number
}

export function useHoverFocusTooltip<T>({ id, closeDelayMs = 160 }: UseHoverFocusTooltipOptions) {
  const [tooltip, setTooltip] = useState<T | null>(null)
  const controllerRef = useRef<HoverFocusTooltipController<T> | null>(null)

  if (!controllerRef.current) {
    controllerRef.current = createHoverFocusTooltipController<T>({
      id,
      closeDelayMs,
      onChange: (next) => setTooltip(next),
    })
  }

  useEffect(() => {
    return () => {
      controllerRef.current?.destroy()
    }
  }, [])

  useEffect(() => {
    if (!tooltip) return
    const onKeyDown = (event: KeyboardEvent) => {
      controllerRef.current?.handleEscapeKey(event)
    }
    window.addEventListener("keydown", onKeyDown, true)
    return () => {
      window.removeEventListener("keydown", onKeyDown, true)
    }
  }, [tooltip !== null])

  const open = useCallback((data: T, anchorEl?: HTMLElement | null) => {
    controllerRef.current?.open(data, anchorEl)
  }, [])

  const scheduleClose = useCallback((anchorEl?: HTMLElement | null) => {
    controllerRef.current?.scheduleClose(anchorEl)
  }, [])

  const cancelClose = useCallback(() => {
    controllerRef.current?.cancelClose()
  }, [])

  const dismiss = useCallback(() => {
    controllerRef.current?.dismiss()
  }, [])

  return {
    tooltip,
    tooltipId: id,
    open,
    scheduleClose,
    cancelClose,
    dismiss,
  }
}
