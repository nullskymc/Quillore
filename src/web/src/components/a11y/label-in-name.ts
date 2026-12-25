import type { ComponentChildren } from "preact"

const VISIBLE_TEXT_RE = /[A-Za-z0-9\u3400-\u9fff]/
const DECORATIVE_EDGE_RE = /^[\s↗↘↖↙←→↑↓•·☑✓✔❝❞]+|[\s↗↘↖↙←→↑↓•·☑✓✔❝❞]+$/gu

export function extractVisibleTextFromChildren(children: ComponentChildren): string {
  if (children == null || typeof children === "boolean") return ""
  if (typeof children === "string" || typeof children === "number") return String(children)
  if (Array.isArray(children)) return children.map(extractVisibleTextFromChildren).join("")
  if (typeof children === "object" && "props" in children) {
    const props = (children as { props?: { children?: ComponentChildren; "aria-hidden"?: boolean | string } }).props
    if (props?.["aria-hidden"] === true || props?.["aria-hidden"] === "true") {
      return ""
    }
    return props?.children !== undefined ? extractVisibleTextFromChildren(props.children) : ""
  }
  return ""
}

export function normalizeVisibleLabel(text: string): string {
  return text
    .replace(/\s+/g, " ")
    .trim()
    .replace(DECORATIVE_EDGE_RE, "")
    .trim()
}

/**
 * Checks WCAG 2.2 SC 2.5.3 Label in Name compliance:
 * when a control has visible alphanumeric/CJK text, the accessible name must contain
 * that normalized visible text contiguously (case-insensitive).
 */
export function hasVisibleLabelInName(visibleLabel: string, accessibleName: string): boolean {
  const rawVisible = normalizeVisibleLabel(visibleLabel)
  if (!rawVisible || !VISIBLE_TEXT_RE.test(rawVisible)) {
    return true
  }
  const normalizedName = accessibleName.replace(/\s+/g, " ").trim()
  return normalizedName.toLowerCase().includes(rawVisible.toLowerCase())
}

/**
 * Computes an accessible name that preserves any visible alphanumeric/CJK text label
 * (WCAG 2.2 SC 2.5.3 Label in Name, W3C Techniques G208/G211) while keeping pure
 * symbol/icon controls descriptive and avoiding W3C Failure F96.
 */
export function resolveLabelInName(
  label: string,
  children: ComponentChildren,
  visibleLabel?: string,
): string {
  const rawVisible = normalizeVisibleLabel(visibleLabel ?? extractVisibleTextFromChildren(children))
  if (!rawVisible || !VISIBLE_TEXT_RE.test(rawVisible)) {
    return label
  }
  const normalizedLabel = label.replace(/\s+/g, " ").trim()
  if (!normalizedLabel) {
    return rawVisible
  }
  if (normalizedLabel.toLowerCase().includes(rawVisible.toLowerCase())) {
    return normalizedLabel
  }
  return `${rawVisible} — ${normalizedLabel}`
}
