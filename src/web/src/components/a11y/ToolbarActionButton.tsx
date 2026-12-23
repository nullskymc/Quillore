import type { ComponentChildren, JSX } from "preact"

export type ToolbarActionButtonProps = Omit<JSX.IntrinsicElements["button"], "aria-label" | "children"> & {
  label: string
  title?: string
  children: ComponentChildren
}

function extractVisibleText(node: ComponentChildren): string {
  if (typeof node === "string") return node
  if (typeof node === "number") return String(node)
  if (Array.isArray(node)) {
    return node.map((child) => extractVisibleText(child)).join("")
  }
  if (node && typeof node === "object" && "props" in node) {
    const props = (node as { props?: { children?: ComponentChildren; "aria-hidden"?: unknown } }).props
    if (props?.["aria-hidden"] === true || props?.["aria-hidden"] === "true") return ""
    return extractVisibleText(props?.children)
  }
  return ""
}

/**
 * Computes an accessible name that satisfies WCAG 2.2 SC 2.5.3 (Label in Name)
 * by preserving visible alphanumeric/CJK text labels (e.g. `H1`, `1.`, `p.3`)
 * in the button's `aria-label` when not already present in `label`.
 */
export function resolveToolbarAccessibleName(label: string, children: ComponentChildren): string {
  const visible = extractVisibleText(children).replace(/\s+/g, " ").trim()
  if (!visible || !/[A-Za-z0-9\u4e00-\u9fff]/.test(visible)) {
    return label
  }
  if (label.toLowerCase().includes(visible.toLowerCase())) {
    return label
  }
  const separator = visible.endsWith(".") ? " " : " — "
  return `${visible}${separator}${label}`
}

export function ToolbarActionButton({
  label,
  title,
  type = "button",
  children,
  ...rest
}: ToolbarActionButtonProps) {
  const accessibleName = resolveToolbarAccessibleName(label, children)
  return (
    <button type={type} aria-label={accessibleName} title={title ?? label} {...rest}>
      <span aria-hidden="true">{children}</span>
    </button>
  )
}
