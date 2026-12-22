import type { ComponentChildren, JSX } from "preact"

export type ToolbarActionButtonProps = Omit<JSX.IntrinsicElements["button"], "aria-label" | "children"> & {
  label: string
  title?: string
  children: ComponentChildren
}

export function ToolbarActionButton({
  label,
  title,
  type = "button",
  children,
  ...rest
}: ToolbarActionButtonProps) {
  return (
    <button type={type} aria-label={label} title={title ?? label} {...rest}>
      <span aria-hidden="true">{children}</span>
    </button>
  )
}
