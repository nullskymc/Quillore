import type { ComponentChildren, JSX } from "preact"
import { forwardRef } from "preact/compat"
import { useRef } from "preact/hooks"
import { CloseIcon } from "./Icons"

export type RovingOrientation = "horizontal" | "vertical" | "both"

export interface RovingIndexOptions {
  disabled?: ReadonlyArray<boolean>
  orientation?: RovingOrientation
  /** Whether arrow navigation wraps around at boundaries. Defaults to true. */
  loop?: boolean
  /** Step size for PageUp / PageDown keys when provided. */
  pageSize?: number
}

/**
 * Computes the next focusable index for roving-tabindex widgets (tabs, radio groups, menus, grids).
 * Returns `null` when the key is not a navigation key for the given orientation or when no
 * enabled target exists.
 */
export function computeRovingIndex(
  currentIndex: number,
  count: number,
  key: string,
  options: RovingIndexOptions = {},
): number | null {
  if (count <= 0) return null
  const { disabled, orientation = "both", loop = true, pageSize } = options
  const isDisabled = (idx: number) => Boolean(disabled?.[idx])

  const allowHorizontal = orientation === "horizontal" || orientation === "both"
  const allowVertical = orientation === "vertical" || orientation === "both"

  const findNextEnabled = (start: number, step: 1 | -1): number | null => {
    if (loop) {
      for (let offset = 1; offset <= count; offset += 1) {
        const candidate = (start + step * offset + count * 2) % count
        if (!isDisabled(candidate)) return candidate
      }
      return null
    }
    for (let candidate = start + step; candidate >= 0 && candidate < count; candidate += step) {
      if (!isDisabled(candidate)) return candidate
    }
    return !isDisabled(start) ? start : null
  }

  const findNearestEnabled = (target: number, fallbackStep: 1 | -1): number | null => {
    const clamped = Math.max(0, Math.min(count - 1, target))
    if (!isDisabled(clamped)) return clamped
    for (let candidate = clamped + fallbackStep; candidate >= 0 && candidate < count; candidate += fallbackStep) {
      if (!isDisabled(candidate)) return candidate
    }
    for (let candidate = clamped - fallbackStep; candidate >= 0 && candidate < count; candidate -= fallbackStep) {
      if (!isDisabled(candidate)) return candidate
    }
    return null
  }

  const findEdgeEnabled = (fromEnd: boolean): number | null => {
    for (let offset = 0; offset < count; offset += 1) {
      const candidate = fromEnd ? count - 1 - offset : offset
      if (!isDisabled(candidate)) return candidate
    }
    return null
  }

  const safeCurrent = currentIndex >= 0 && currentIndex < count ? currentIndex : 0

  if ((allowHorizontal && key === "ArrowRight") || (allowVertical && key === "ArrowDown")) {
    return findNextEnabled(safeCurrent, 1)
  }
  if ((allowHorizontal && key === "ArrowLeft") || (allowVertical && key === "ArrowUp")) {
    return findNextEnabled(safeCurrent, -1)
  }
  if (allowVertical && pageSize !== undefined && pageSize > 0) {
    const step = Math.max(1, Math.floor(pageSize))
    if (key === "PageDown") {
      return findNearestEnabled(safeCurrent + step, 1)
    }
    if (key === "PageUp") {
      return findNearestEnabled(safeCurrent - step, -1)
    }
  }
  if (key === "Home") {
    return findEdgeEnabled(false)
  }
  if (key === "End") {
    return findEdgeEnabled(true)
  }
  return null
}

function resolveTabStopIndex<T extends string>(
  options: ReadonlyArray<{ id: T; disabled?: boolean }>,
  activeValue: T,
  groupDisabled: boolean,
): number {
  const activeIdx = options.findIndex((opt) => opt.id === activeValue && !(groupDisabled || opt.disabled))
  if (activeIdx >= 0) return activeIdx
  const firstEnabled = options.findIndex((opt) => !(groupDisabled || opt.disabled))
  return firstEnabled >= 0 ? firstEnabled : 0
}

export interface TabOption<T extends string> {
  id: T
  content: ComponentChildren
  disabled?: boolean
}

export interface TabListProps<T extends string> {
  idPrefix: string
  label: string
  value: T
  options: ReadonlyArray<TabOption<T>>
  onChange: (next: T) => void
  className?: string
  tabClassName?: string
  activeTabClassName?: string
  disabled?: boolean
}

export function TabList<T extends string>({
  idPrefix,
  label,
  value,
  options,
  onChange,
  className,
  tabClassName,
  activeTabClassName,
  disabled = false,
}: TabListProps<T>) {
  const buttonRefs = useRef<Array<HTMLButtonElement | null>>([])
  const disabledFlags = options.map((opt) => Boolean(disabled || opt.disabled))
  const tabStopIdx = resolveTabStopIndex(options, value, disabled)

  function handleKeyDown(index: number, event: JSX.TargetedKeyboardEvent<HTMLButtonElement>): void {
    if (event.isComposing || event.metaKey || event.ctrlKey || event.altKey) return
    const nextIdx = computeRovingIndex(index, options.length, event.key, {
      disabled: disabledFlags,
      orientation: "both",
    })
    if (nextIdx === null) return
    event.preventDefault()
    event.stopPropagation()
    const nextOption = options[nextIdx]
    if (!nextOption) return
    if (nextOption.id !== value) {
      onChange(nextOption.id)
    }
    buttonRefs.current[nextIdx]?.focus()
  }

  return (
    <div className={className} role="tablist" aria-label={label}>
      {options.map((opt, index) => {
        const selected = opt.id === value
        const isDisabled = disabledFlags[index]
        return (
          <button
            key={opt.id}
            ref={(el) => {
              buttonRefs.current[index] = el
            }}
            type="button"
            role="tab"
            id={`${idPrefix}-tab-${opt.id}`}
            aria-selected={selected}
            aria-controls={`${idPrefix}-panel-${opt.id}`}
            tabIndex={index === tabStopIdx ? 0 : -1}
            className={selected ? (activeTabClassName ?? tabClassName) : tabClassName}
            disabled={isDisabled}
            onClick={() => {
              if (!isDisabled) onChange(opt.id)
            }}
            onKeyDown={(event) => handleKeyDown(index, event)}
          >
            {opt.content}
          </button>
        )
      })}
    </div>
  )
}

export interface TabPanelProps {
  idPrefix: string
  tabId: string
  active: boolean
  className?: string
  children: ComponentChildren
}

export function TabPanel({ idPrefix, tabId, active, className, children }: TabPanelProps) {
  if (!active) return null
  return (
    <div
      role="tabpanel"
      id={`${idPrefix}-panel-${tabId}`}
      aria-labelledby={`${idPrefix}-tab-${tabId}`}
      className={className}
    >
      {children}
    </div>
  )
}

export type RadioSelectionSource = "keyboard" | "pointer"

export interface RadioOption<T extends string> {
  id: T
  content: ComponentChildren
  disabled?: boolean
}

export interface RadioGroupProps<T extends string> {
  label: string
  value: T
  options: ReadonlyArray<RadioOption<T>>
  onChange: (next: T, source: RadioSelectionSource) => void
  className?: string
  optionClassName?: string
  activeOptionClassName?: string
  disabled?: boolean
}

export function RadioGroup<T extends string>({
  label,
  value,
  options,
  onChange,
  className,
  optionClassName,
  activeOptionClassName,
  disabled = false,
}: RadioGroupProps<T>) {
  const buttonRefs = useRef<Array<HTMLButtonElement | null>>([])
  const disabledFlags = options.map((opt) => Boolean(disabled || opt.disabled))
  const tabStopIdx = resolveTabStopIndex(options, value, disabled)

  function handleKeyDown(index: number, event: JSX.TargetedKeyboardEvent<HTMLButtonElement>): void {
    if (event.isComposing || event.metaKey || event.ctrlKey || event.altKey) return
    const nextIdx = computeRovingIndex(index, options.length, event.key, {
      disabled: disabledFlags,
      orientation: "both",
    })
    if (nextIdx === null) return
    event.preventDefault()
    event.stopPropagation()
    const nextOption = options[nextIdx]
    if (!nextOption) return
    if (nextOption.id !== value) {
      onChange(nextOption.id, "keyboard")
    }
    buttonRefs.current[nextIdx]?.focus()
  }

  return (
    <div className={className} role="radiogroup" aria-label={label}>
      {options.map((opt, index) => {
        const checked = opt.id === value
        const isDisabled = disabledFlags[index]
        return (
          <button
            key={opt.id}
            ref={(el) => {
              buttonRefs.current[index] = el
            }}
            type="button"
            role="radio"
            aria-checked={checked}
            tabIndex={index === tabStopIdx ? 0 : -1}
            className={checked ? (activeOptionClassName ?? optionClassName) : optionClassName}
            disabled={isDisabled}
            onClick={(event) => {
              if (!isDisabled) {
                onChange(opt.id, event.detail > 0 ? "pointer" : "keyboard")
              }
            }}
            onKeyDown={(event) => handleKeyDown(index, event)}
          >
            {opt.content}
          </button>
        )
      })}
    </div>
  )
}

export interface DisclosureButtonProps extends Omit<JSX.HTMLAttributes<HTMLButtonElement>, "type" | "aria-expanded" | "aria-controls"> {
  expanded: boolean
  controls?: string
  disabled?: boolean
  children?: ComponentChildren
}

export const DisclosureButton = forwardRef<HTMLButtonElement, DisclosureButtonProps>(
  function DisclosureButton(
    {
      expanded,
      controls,
      disabled,
      children,
      ...rest
    },
    ref,
  ) {
    return (
      <button
        {...rest}
        ref={ref}
        type="button"
        disabled={disabled}
        aria-expanded={expanded}
        aria-controls={controls}
      >
        {children}
      </button>
    )
  },
)

export interface FilterChipProps
  extends Omit<JSX.HTMLAttributes<HTMLButtonElement>, "type" | "aria-label" | "children"> {
  /** Required localized remove action label for assistive technology (WCAG 4.1.2 / ARIA14). */
  removeLabel: string
  /** Compact visible label content (e.g., tag name or year). */
  children: ComponentChildren
  /** Size in pixels for the decorative close icon. Defaults to 10. */
  iconSize?: number
  disabled?: boolean
}

export function FilterChip({
  removeLabel,
  children,
  iconSize = 10,
  disabled,
  ...rest
}: FilterChipProps) {
  return (
    <button
      {...rest}
      type="button"
      disabled={disabled}
      aria-label={removeLabel}
    >
      {children}
      <CloseIcon size={iconSize} />
    </button>
  )
}
