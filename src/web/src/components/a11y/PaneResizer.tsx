import type { JSX } from "preact"
import { useEffect, useRef, useState } from "preact/hooks"
import { t } from "../../i18n"
import { AnchoredPopover } from "../AnchoredPopover"
import {
  clampPaneValue,
  computePaneResizerKeyAction,
  computePaneResizerStepValue,
  type PaneResizerStepDirection,
} from "./pane-resizer-math"
import { DEFAULT_PANE_RESIZE_DRAG_THRESHOLD } from "./usePaneResizeDrag"

export type PaneResizerProps = {
  className: string
  active?: boolean
  label: string
  title?: string
  value: number
  min: number
  max: number
  getMax?: () => number
  step?: number
  largeStep?: number
  invertHorizontal?: boolean
  valueText?: string
  onChange: (next: number) => void
  onReset: () => void
  onPointerDown?: (event: PointerEvent) => void
  onDblClick?: (event: MouseEvent) => void
}

export function PaneResizer({
  className,
  active = false,
  label,
  title,
  value,
  min,
  max,
  getMax,
  step = 16,
  largeStep,
  invertHorizontal = false,
  valueText,
  onChange,
  onReset,
  onPointerDown,
  onDblClick,
}: PaneResizerProps): JSX.Element {
  const resizerRef = useRef<HTMLDivElement>(null)
  const pointerCleanupRef = useRef<(() => void) | null>(null)
  const [popoverOpen, setPopoverOpen] = useState(false)

  const effectiveMax = Math.max(min, max)
  const resolvedMax = getMax ? Math.max(min, getMax()) : effectiveMax
  const clampedValue = clampPaneValue(value, min, resolvedMax)
  const valueNow = Math.round(clampedValue)
  const displayValue = valueText ?? `${valueNow}px`
  const atMin = clampedValue <= min
  const atMax = clampedValue >= resolvedMax

  useEffect(() => () => pointerCleanupRef.current?.(), [])

  function handleKeyDown(event: KeyboardEvent): void {
    if (event.metaKey || event.ctrlKey || event.altKey) return
    const currentMax = getMax ? Math.max(min, getMax()) : effectiveMax
    const action = computePaneResizerKeyAction({
      key: event.key,
      shiftKey: event.shiftKey,
      value,
      min,
      max: currentMax,
      step,
      largeStep,
      invertHorizontal,
    })
    if (!action) return
    event.preventDefault()
    if (action.kind === "reset") {
      onReset()
    } else {
      onChange(action.value)
    }
  }

  function handleStep(direction: PaneResizerStepDirection, large = false): void {
    const currentMax = getMax ? Math.max(min, getMax()) : effectiveMax
    const next = computePaneResizerStepValue({
      direction,
      large,
      value,
      min,
      max: currentMax,
      step,
      largeStep,
      invertHorizontal,
    })
    if (next !== clampedValue) {
      onChange(next)
    }
  }

  function handleReset(): void {
    onReset()
  }

  function handlePointerDown(event: PointerEvent): void {
    if (event.button === 0 && typeof window !== "undefined") {
      pointerCleanupRef.current?.()

      const resizerEl = event.currentTarget as HTMLElement | null
      const pointerId = typeof event.pointerId === "number" ? event.pointerId : undefined
      const startX = event.clientX
      const startY = Number.isFinite(event.clientY) ? event.clientY : 0
      let moved = false
      let gestureActive = true

      const isMatchingPointer = (pointerEvent: PointerEvent): boolean => {
        if (pointerId === undefined || typeof pointerEvent.pointerId !== "number") return true
        return pointerEvent.pointerId === pointerId
      }

      const detach = () => {
        if (!gestureActive) return
        gestureActive = false
        window.removeEventListener("pointermove", onMove)
        window.removeEventListener("pointerup", onUp)
        window.removeEventListener("pointercancel", onCancelPointer)
        window.removeEventListener("blur", onCancel)
        window.removeEventListener("keydown", onEscapeKeyDown, true)
        resizerEl?.removeEventListener?.("lostpointercapture", onCancelPointer)
        if (pointerCleanupRef.current === detach) {
          pointerCleanupRef.current = null
        }
      }

      const onMove = (moveEvent: PointerEvent) => {
        if (!gestureActive || !isMatchingPointer(moveEvent)) return
        if (moved) return
        const moveY = Number.isFinite(moveEvent.clientY) ? moveEvent.clientY : startY
        if (Math.hypot(moveEvent.clientX - startX, moveY - startY) >= DEFAULT_PANE_RESIZE_DRAG_THRESHOLD) {
          moved = true
          setPopoverOpen(false)
        }
      }

      const onUp = (upEvent: PointerEvent) => {
        if (!gestureActive || !isMatchingPointer(upEvent)) return
        detach()
        if (!moved) {
          setPopoverOpen((prev) => !prev)
        }
      }

      const onCancel = () => {
        detach()
      }

      const onCancelPointer = (cancelEvent: PointerEvent) => {
        if (!gestureActive || !isMatchingPointer(cancelEvent)) return
        detach()
      }

      const onEscapeKeyDown = (keyEvent: KeyboardEvent) => {
        if (!gestureActive || keyEvent.key !== "Escape") return
        detach()
      }

      pointerCleanupRef.current = detach
      window.addEventListener("pointermove", onMove)
      window.addEventListener("pointerup", onUp)
      window.addEventListener("pointercancel", onCancelPointer)
      window.addEventListener("blur", onCancel)
      window.addEventListener("keydown", onEscapeKeyDown, true)
      resizerEl?.addEventListener?.("lostpointercapture", onCancelPointer)
    }

    onPointerDown?.(event)
  }

  function handleDblClick(event: MouseEvent): void {
    pointerCleanupRef.current?.()
    setPopoverOpen(false)
    if (onDblClick) {
      onDblClick(event)
    } else {
      onReset()
    }
  }

  return (
    <>
      <div
        ref={resizerRef}
        className={active || popoverOpen ? `${className} active` : className}
        role="separator"
        tabIndex={0}
        aria-orientation="vertical"
        aria-label={label}
        aria-valuemin={Math.round(min)}
        aria-valuemax={Math.round(resolvedMax)}
        aria-valuenow={valueNow}
        aria-valuetext={valueText}
        title={title}
        onPointerDown={handlePointerDown}
        onDblClick={handleDblClick}
        onKeyDown={handleKeyDown}
      />
      <AnchoredPopover
        open={popoverOpen}
        onClose={() => setPopoverOpen(false)}
        anchorRef={resizerRef}
        triggerRef={resizerRef}
        side={invertHorizontal ? "left" : "right"}
        align="center"
        offset={8}
        repositionKey={value}
        className="pane-resizer-popover pr-pop"
        ariaLabel={label}
      >
        <div className="pane-resizer-popover-header">
          <span>{label}</span>
          <output className="pane-resizer-popover-value">{displayValue}</output>
        </div>
        <div className="pane-resizer-popover-actions">
          <button
            type="button"
            className="pane-resizer-popover-btn"
            disabled={atMin}
            onClick={(event) => handleStep("narrower", event.shiftKey)}
          >
            {t("resizeNarrower")}
          </button>
          <button
            type="button"
            className="pane-resizer-popover-btn"
            onClick={handleReset}
          >
            {t("resizeReset")}
          </button>
          <button
            type="button"
            className="pane-resizer-popover-btn"
            disabled={atMax}
            onClick={(event) => handleStep("wider", event.shiftKey)}
          >
            {t("resizeWider")}
          </button>
        </div>
      </AnchoredPopover>
    </>
  )
}
