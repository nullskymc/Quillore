import { assertiveAnnouncement, politeAnnouncement } from "../../live-announcer"

/**
 * Always-mounted visually hidden live regions for screen-reader announcements.
 * Mounted once at the root of App so macOS WKWebView VoiceOver registers both
 * containers before any message text is assigned.
 */
export function LiveAnnouncer() {
  return (
    <div className="sr-only" data-live-announcer="" data-inert-exempt="">
      <div role="status" aria-live="polite" aria-atomic="true">
        {politeAnnouncement.value}
      </div>
      <div role="alert" aria-live="assertive" aria-atomic="true">
        {assertiveAnnouncement.value}
      </div>
    </div>
  )
}
