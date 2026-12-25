import type { ComponentChildren, JSX } from "preact"
import { resolveLabelInName } from "./label-in-name"

export type ToolbarActionButtonProps = Omit<JSX.IntrinsicElements["button"], "aria-label" | "children"> & {
  label: string
  title?: string
  visibleLabel?: string
  children: ComponentChildren
}

/**
 * Computes an accessible name that preserves any visible alphanumeric/CJK text label
 * (WCAG 2.2 SC 2.5.3 Label in Name, G208/G211) while keeping pure symbol glyphs descriptive.
 */
export function resolveToolbarAriaLabel(
  label: string,
  children: ComponentChildren,
  visibleLabel?: string,
): string {
  return resolveLabelInName(label, children, visibleLabel)
}

export function ToolbarActionButton({
  label,
  title,
  visibleLabel,
  type = "button",
  children,
  ...rest
}: ToolbarActionButtonProps) {
  const ariaLabel = resolveToolbarAriaLabel(label, children, visibleLabel)
  return (
    <button type={type} aria-label={ariaLabel} title={title ?? label} {...rest}>
      <span aria-hidden="true">{children}</span>
    </button>
  )
}
