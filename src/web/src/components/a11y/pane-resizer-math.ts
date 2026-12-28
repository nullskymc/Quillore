export type PaneResizerKeyInput = {
  key: string
  shiftKey?: boolean
  value: number
  min: number
  max: number
  step: number
  largeStep?: number
  invertHorizontal?: boolean
}

export type PaneResizerKeyAction =
  | { kind: "change"; value: number }
  | { kind: "reset" }
  | null

export type PaneResizerStepDirection = "narrower" | "wider"

export type PaneResizerStepInput = {
  direction: PaneResizerStepDirection
  large?: boolean
  value: number
  min: number
  max: number
  step: number
  largeStep?: number
  invertHorizontal?: boolean
}

export function clampPaneValue(value: number, min: number, max: number): number {
  const effectiveMax = Math.max(min, max)
  if (!Number.isFinite(value)) return min
  return Math.min(effectiveMax, Math.max(min, value))
}

export function computePaneResizerKeyAction(input: PaneResizerKeyInput): PaneResizerKeyAction {
  const effectiveMax = Math.max(input.min, input.max)
  const current = clampPaneValue(input.value, input.min, effectiveMax)
  const deltaStep = input.shiftKey ? (input.largeStep ?? input.step * 4) : input.step
  const sign = input.invertHorizontal ? -1 : 1

  switch (input.key) {
    case "ArrowRight":
      return {
        kind: "change",
        value: clampPaneValue(current + deltaStep * sign, input.min, effectiveMax),
      }
    case "ArrowLeft":
      return {
        kind: "change",
        value: clampPaneValue(current - deltaStep * sign, input.min, effectiveMax),
      }
    case "Home":
      return { kind: "change", value: input.min }
    case "End":
      return { kind: "change", value: effectiveMax }
    case "Enter":
      return { kind: "reset" }
    default:
      return null
  }
}

export function computePaneResizerStepValue(input: PaneResizerStepInput): number {
  const key =
    input.direction === "wider"
      ? input.invertHorizontal
        ? "ArrowLeft"
        : "ArrowRight"
      : input.invertHorizontal
        ? "ArrowRight"
        : "ArrowLeft"

  const action = computePaneResizerKeyAction({
    key,
    shiftKey: input.large,
    value: input.value,
    min: input.min,
    max: input.max,
    step: input.step,
    largeStep: input.largeStep,
    invertHorizontal: input.invertHorizontal,
  })

  if (action && action.kind === "change") {
    return action.value
  }

  return clampPaneValue(input.value, input.min, input.max)
}
