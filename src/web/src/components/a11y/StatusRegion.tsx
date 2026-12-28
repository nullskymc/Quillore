import type { ComponentChildren, JSX } from "preact"

export interface StatusRegionProps {
  id?: string
  as?: "div" | "span" | "p"
  className?: string
  visuallyHidden?: boolean
  children?: ComponentChildren
}

/**
 * Always-mounted polite status live region per W3C Technique ARIA22.
 * Keeps the DOM container mounted even when empty so macOS WKWebView VoiceOver
 * registers the region before text transitions occur.
 */
export function StatusRegion({
  id,
  as = "div",
  className,
  visuallyHidden = false,
  children,
}: StatusRegionProps): JSX.Element {
  const classes = [visuallyHidden ? "sr-only" : "", className ?? ""].filter(Boolean).join(" ") || undefined
  const props = {
    id,
    className: classes,
    role: "status" as const,
    "aria-live": "polite" as const,
    "aria-atomic": "true" as const,
  }

  if (as === "span") {
    return <span {...props}>{children}</span>
  }
  if (as === "p") {
    return <p {...props}>{children}</p>
  }
  return <div {...props}>{children}</div>
}
