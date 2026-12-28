import type { JSX } from "preact"
import { t } from "../../i18n"

export const MAIN_CONTENT_ID = "main-content"

export interface SkipLinkProps {
  targetId?: string
  label?: string
}

/**
 * Visually hidden keyboard skip link revealed on focus to satisfy
 * WCAG 2.2 SC 2.4.1 Bypass Blocks (Level A).
 *
 * Prevents default hash navigation and transfers focus programmatically to the
 * target `<main tabIndex={-1}>` landmark to work around Safari / macOS WKWebView
 * quirks where bare fragment links fail to move keyboard focus.
 */
export function SkipLink({ targetId = MAIN_CONTENT_ID, label }: SkipLinkProps) {
  const handleClick = (event: JSX.TargetedMouseEvent<HTMLAnchorElement>) => {
    event.preventDefault()
    if (typeof document === "undefined") return
    const target = document.getElementById(targetId)
    if (target && typeof target.focus === "function") {
      target.focus()
    }
  }

  return (
    <a className="skip-link" href={`#${targetId}`} onClick={handleClick}>
      {label ?? t("skipToMainContent")}
    </a>
  )
}
