import { StatusRegion } from "./a11y/StatusRegion"

export function LibraryBootSkeleton({ label }: { label: string }) {
  return (
    <div className="boot-skeleton-shell" role="status" aria-live="polite">
      <span className="sr-only">{label}</span>
      <aside className="boot-skeleton-sidebar" aria-hidden="true">
        <div className="boot-skeleton-brand">
          <span className="skeleton skeleton-circle boot-skeleton-brand-dot" />
          <span className="skeleton skeleton-line sk-w-45" />
        </div>
        <div className="boot-skeleton-nav-group">
          <span className="skeleton skeleton-pill boot-skeleton-nav-item" />
          <span className="skeleton skeleton-pill boot-skeleton-nav-item" />
          <span className="skeleton skeleton-pill boot-skeleton-nav-item" />
          <span className="skeleton skeleton-pill boot-skeleton-nav-item sk-w-75" />
        </div>
        <div className="boot-skeleton-nav-group">
          <span className="skeleton skeleton-line boot-skeleton-section-label sk-w-40" />
          <span className="skeleton skeleton-pill boot-skeleton-nav-item sk-w-85" />
          <span className="skeleton skeleton-pill boot-skeleton-nav-item sk-w-70" />
          <span className="skeleton skeleton-pill boot-skeleton-nav-item sk-w-80" />
        </div>
      </aside>
      <div className="boot-skeleton-main" aria-hidden="true">
        <div className="boot-skeleton-topbar">
          <span className="skeleton skeleton-line boot-skeleton-heading sk-w-30" />
          <span className="skeleton skeleton-pill boot-skeleton-search" />
        </div>
        <div className="boot-skeleton-list">
          {[0, 1, 2, 3, 4, 5].map((idx) => (
            <div key={idx} className="desk-skeleton-row">
              <span className="skeleton skeleton-circle desk-skeleton-dot" />
              <div className="desk-skeleton-row-body">
                <span className={`skeleton skeleton-line desk-skeleton-title ${idx % 2 === 0 ? "sk-w-70" : "sk-w-85"}`} />
                <span className={`skeleton skeleton-line desk-skeleton-meta ${idx % 2 === 0 ? "sk-w-45" : "sk-w-55"}`} />
              </div>
              <span className="skeleton skeleton-pill desk-skeleton-chip" />
            </div>
          ))}
        </div>
      </div>
    </div>
  )
}

export function StandaloneReaderSkeleton({ label }: { label: string }) {
  return (
    <div className="reader-skeleton-shell" role="status" aria-live="polite">
      <span className="sr-only">{label}</span>
      <div className="reader-skeleton-toolbar" aria-hidden="true">
        <span className="skeleton skeleton-pill reader-skeleton-btn" />
        <span className="skeleton skeleton-line reader-skeleton-title sk-w-35" />
        <div className="reader-skeleton-toolbar-right">
          <span className="skeleton skeleton-pill reader-skeleton-btn" />
          <span className="skeleton skeleton-pill reader-skeleton-btn" />
        </div>
      </div>
      <div className="reader-skeleton-body" aria-hidden="true">
        <div className="reader-skeleton-stage">
          <div className="reader-skeleton-page">
            <span className="skeleton skeleton-line reader-skeleton-page-title sk-w-65" />
            <span className="skeleton skeleton-line sk-w-45" />
            <div className="reader-skeleton-paragraph">
              <span className="skeleton skeleton-line sk-w-100" />
              <span className="skeleton skeleton-line sk-w-95" />
              <span className="skeleton skeleton-line sk-w-90" />
              <span className="skeleton skeleton-line sk-w-80" />
            </div>
            <div className="reader-skeleton-paragraph">
              <span className="skeleton skeleton-line sk-w-100" />
              <span className="skeleton skeleton-line sk-w-90" />
              <span className="skeleton skeleton-line sk-w-85" />
              <span className="skeleton skeleton-line sk-w-60" />
            </div>
          </div>
        </div>
        <aside className="reader-skeleton-companion">
          <div className="reader-skeleton-companion-head">
            <span className="skeleton skeleton-pill reader-skeleton-tab" />
            <span className="skeleton skeleton-pill reader-skeleton-tab" />
          </div>
          <div className="reader-skeleton-companion-lines">
            <span className="skeleton skeleton-line note-skeleton-title sk-w-60" />
            <span className="skeleton skeleton-line sk-w-95" />
            <span className="skeleton skeleton-line sk-w-85" />
            <span className="skeleton skeleton-line sk-w-75" />
          </div>
        </aside>
      </div>
    </div>
  )
}

export function NoteEditorSkeleton({ label, description }: { label: string; description: string }) {
  return (
    <div className="notion-loading-state" role="status" aria-live="polite">
      <span className="sr-only">
        {label} — {description}
      </span>
      <div className="note-skeleton-body" aria-hidden="true">
        <span className="skeleton skeleton-line note-skeleton-title sk-w-55" />
        <div className="note-skeleton-group">
          <span className="skeleton skeleton-line sk-w-95" />
          <span className="skeleton skeleton-line sk-w-90" />
          <span className="skeleton skeleton-line sk-w-80" />
        </div>
        <div className="note-skeleton-group">
          <span className="skeleton skeleton-line sk-w-100" />
          <span className="skeleton skeleton-line sk-w-85" />
          <span className="skeleton skeleton-line sk-w-70" />
          <span className="skeleton skeleton-line sk-w-45" />
        </div>
      </div>
    </div>
  )
}

export function TopicDeskSearchSkeleton({
  view,
  label,
}: {
  view: "cards" | "list" | string
  label: string
}) {
  const isCards = view === "cards"
  return (
    <div className="desk-skeleton-container" role="status" aria-live="polite">
      <span className="sr-only">{label}</span>
      {isCards ? (
        <div className="desk-skeleton-grid" aria-hidden="true">
          {[0, 1, 2, 3, 4, 5].map((idx) => (
            <div key={idx} className="desk-skeleton-card">
              <div className="desk-skeleton-card-head">
                <span className="skeleton skeleton-pill desk-skeleton-chip" />
                <span className="skeleton skeleton-line desk-skeleton-year sk-w-20" />
              </div>
              <span className={`skeleton skeleton-line desk-skeleton-title ${idx % 2 === 0 ? "sk-w-90" : "sk-w-80"}`} />
              <span className="skeleton skeleton-line desk-skeleton-title sk-w-65" />
              <span className="skeleton skeleton-line desk-skeleton-meta sk-w-55" />
            </div>
          ))}
        </div>
      ) : (
        <div className="desk-skeleton-list" aria-hidden="true">
          {[0, 1, 2, 3, 4, 5].map((idx) => (
            <div key={idx} className="desk-skeleton-row">
              <span className="skeleton skeleton-circle desk-skeleton-dot" />
              <div className="desk-skeleton-row-body">
                <span className={`skeleton skeleton-line desk-skeleton-title ${idx % 2 === 0 ? "sk-w-75" : "sk-w-65"}`} />
                <span className={`skeleton skeleton-line desk-skeleton-meta ${idx % 2 === 0 ? "sk-w-45" : "sk-w-55"}`} />
              </div>
              <span className="skeleton skeleton-pill desk-skeleton-chip" />
            </div>
          ))}
        </div>
      )}
    </div>
  )
}

export function CommandPaletteSearchSkeleton({ label }: { label: string }) {
  return (
    <div className="palette-skeleton-list" role="status" aria-live="polite">
      <span className="sr-only">{label}</span>
      <div aria-hidden="true">
        {[0, 1, 2, 3].map((idx) => (
          <div key={idx} className="palette-skeleton-row">
            <span className="skeleton skeleton-circle palette-skeleton-icon" />
            <div className="palette-skeleton-body">
              <span className={`skeleton skeleton-line palette-skeleton-title ${idx % 2 === 0 ? "sk-w-70" : "sk-w-80"}`} />
              <span className={`skeleton skeleton-line palette-skeleton-meta ${idx % 2 === 0 ? "sk-w-45" : "sk-w-55"}`} />
            </div>
          </div>
        ))}
      </div>
    </div>
  )
}

export function PdfStageSkeleton({ label }: { label: string }) {
  return (
    <div className="pdf-stage-skeleton reader-skeleton-stage" role="status" aria-live="polite">
      <span className="sr-only">{label}</span>
      <div className="reader-skeleton-page" aria-hidden="true">
        <span className="skeleton skeleton-line reader-skeleton-page-title sk-w-65" />
        <span className="skeleton skeleton-line sk-w-45" />
        <div className="reader-skeleton-paragraph">
          <span className="skeleton skeleton-line sk-w-100" />
          <span className="skeleton skeleton-line sk-w-95" />
          <span className="skeleton skeleton-line sk-w-90" />
          <span className="skeleton skeleton-line sk-w-80" />
        </div>
        <div className="reader-skeleton-paragraph">
          <span className="skeleton skeleton-line sk-w-100" />
          <span className="skeleton skeleton-line sk-w-90" />
          <span className="skeleton skeleton-line sk-w-85" />
          <span className="skeleton skeleton-line sk-w-60" />
        </div>
      </div>
    </div>
  )
}

export function OnboardingSkeleton({ label }: { label: string }) {
  return (
    <div className="ob-shell">
      <StatusRegion visuallyHidden>{label}</StatusRegion>
      <div className="ob-card ob-skeleton-card" aria-hidden="true">
        <div className="ob-step">
          <span className="skeleton skeleton-line note-skeleton-title sk-w-45" />
          <div className="note-skeleton-group">
            <span className="skeleton skeleton-line sk-w-100" />
            <span className="skeleton skeleton-line sk-w-85" />
          </div>
          <div className="ob-actions">
            <span className="skeleton skeleton-pill lazy-shell-btn" />
            <span className="skeleton skeleton-pill lazy-shell-btn" />
          </div>
        </div>
      </div>
    </div>
  )
}

export function ModalOverlaySkeleton({ label }: { label: string }) {
  return (
    <div className="ob-card lazy-shell-card" role="status" aria-live="polite">
      <span className="sr-only">{label}</span>
      <div className="desk-skeleton-card-head" aria-hidden="true">
        <span className="skeleton skeleton-line boot-skeleton-heading sk-w-45" />
        <span className="skeleton skeleton-circle boot-skeleton-brand-dot" />
      </div>
      <div className="note-skeleton-group" aria-hidden="true">
        <span className="skeleton skeleton-line sk-w-100" />
        <span className="skeleton skeleton-line sk-w-85" />
        <span className="skeleton skeleton-line sk-w-90" />
        <span className="skeleton skeleton-line sk-w-65" />
      </div>
      <div className="ob-actions" aria-hidden="true">
        <span className="skeleton skeleton-pill lazy-shell-btn" />
        <span className="skeleton skeleton-pill lazy-shell-btn" />
      </div>
    </div>
  )
}
