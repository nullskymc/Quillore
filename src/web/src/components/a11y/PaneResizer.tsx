import type { JSX } from "preact"
import { clampPaneValue, computePaneResizerKeyAction } from "./pane-resizer-math"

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
  const effectiveMax = Math.max(min, max)
  const valueNow = Math.round(clampPaneValue(value, min, effectiveMax))

  function handleKeyDown(event: KeyboardEvent): void {
    if (event.metaKey || event.ctrlKey || event.altKey) return
    const resolvedMax = getMax ? Math.max(min, getMax()) : effectiveMax
    const action = computePaneResizerKeyAction({
      key: event.key,
      shiftKey: event.shiftKey,
      value,
      min,
      max: resolvedMax,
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

  return (
    <div
      className={active ? `${className} active` : className}
      role="separator"
      tabIndex={0}
      aria-orientation="vertical"
      aria-label={label}
      aria-valuemin={Math.round(min)}
      aria-valuemax={Math.round(effectiveMax)}
      aria-valuenow={valueNow}
      aria-valuetext={valueText}
      title={title}
      onPointerDown={onPointerDown}
      onDblClick={onDblClick ?? (() => onReset())}
      onKeyDown={handleKeyDown}
    />
  )
}
