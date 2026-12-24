import type { ComponentChildren, JSX } from "preact"

export type ToolbarActionButtonProps = Omit<JSX.IntrinsicElements["button"], "aria-label" | "children"> & {
  label: string
  title?: string
  visibleLabel?: string
  children: ComponentChildren
}

const VISIBLE_TEXT_RE = /[A-Za-z0-9\u3400-\u9fff]/
const DECORATIVE_EDGE_RE = /^[\s↗↘↖↙←→↑↓•·☑✓✔❝❞]+|[\s↗↘↖↙←→↑↓•·☑✓✔❝❞]+$/gu

function extractTextFromChildren(children: ComponentChildren): string {
  if (children == null || typeof children === "boolean") return ""
  if (typeof children === "string" || typeof children === "number") return String(children)
  if (Array.isArray(children)) return children.map(extractTextFromChildren).join("")
  if (typeof children === "object" && "props" in children) {
    const props = (children as { props?: { children?: ComponentChildren } }).props
    return props?.children !== undefined ? extractTextFromChildren(props.children) : ""
  }
  return ""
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
  const rawVisible = (visibleLabel ?? extractTextFromChildren(children))
    .replace(/\s+/g, " ")
    .trim()
    .replace(DECORATIVE_EDGE_RE, "")
    .trim()
  if (!rawVisible || !VISIBLE_TEXT_RE.test(rawVisible)) {
    return label
  }
  const normalizedLabel = label.replace(/\s+/g, " ").trim()
  if (normalizedLabel.toLowerCase().includes(rawVisible.toLowerCase())) {
    return normalizedLabel
  }
  return `${rawVisible} — ${normalizedLabel}`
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
