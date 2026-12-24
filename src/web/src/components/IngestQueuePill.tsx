import { useEffect, useRef, useState } from "preact/hooks"
import { t } from "../i18n"
import { announceAssertive, announcePolite, type AnnouncePoliteness } from "../live-announcer"
import { enterStudio, ingestJobs } from "../state"
import type { IngestJob } from "../types"
import { AnchoredPopover } from "./AnchoredPopover"
import { DisclosureButton } from "./AriaPrimitives"
import { CheckIcon, CloseIcon, SyncIcon } from "./Icons"

function statusLabel(status: IngestJob["status"]): string {
  switch (status) {
    case "queued":
      return t("ingestStatusQueued")
    case "running":
      return t("ingestStatusRunning")
    case "done":
      return t("ingestStatusDone")
    case "failed":
      return t("ingestStatusFailed")
  }
}

export interface IngestAnnouncement {
  message: string
  politeness: AnnouncePoliteness
}

export function collectIngestAnnouncements(
  prevStatuses: Map<string, IngestJob["status"]>,
  jobs: readonly IngestJob[],
): { announcements: IngestAnnouncement[]; nextStatuses: Map<string, IngestJob["status"]> } {
  const announcements: IngestAnnouncement[] = []
  const nextStatuses = new Map<string, IngestJob["status"]>()

  for (const job of jobs) {
    nextStatuses.set(job.jobId, job.status)
    if (prevStatuses.get(job.jobId) === job.status) continue
    const subject = (job.title || job.source || t("ingestQueueTitle")).trim()
    const detail = job.error ? `${statusLabel(job.status)} — ${job.error}` : statusLabel(job.status)
    announcements.push({
      message: `${subject}: ${detail}`,
      politeness: job.status === "failed" ? "assertive" : "polite",
    })
  }

  return { announcements, nextStatuses }
}

export function IngestQueuePill() {
  const jobs = ingestJobs.value
  const [expanded, setExpanded] = useState(false)
  const prevStatusesRef = useRef<Map<string, IngestJob["status"]>>(new Map())
  const triggerRef = useRef<HTMLButtonElement>(null)

  const activeCount = jobs.filter((j) => j.status === "queued" || j.status === "running").length
  const failedCount = jobs.filter((j) => j.status === "failed").length
  const doneCount = jobs.filter((j) => j.status === "done").length

  useEffect(() => {
    const { announcements, nextStatuses } = collectIngestAnnouncements(prevStatusesRef.current, jobs)
    prevStatusesRef.current = nextStatuses
    for (const entry of announcements) {
      if (entry.politeness === "assertive") {
        announceAssertive(entry.message)
      } else {
        announcePolite(entry.message)
      }
    }
  }, [jobs])

  if (jobs.length === 0) return null

  const latest = jobs[jobs.length - 1]
  const clearFinishedJobs = () => {
    ingestJobs.value = []
    setExpanded(false)
  }

  return (
    <div className="ingest-pill-wrap">
      <AnchoredPopover
        open={expanded}
        onClose={() => setExpanded(false)}
        anchorRef={triggerRef}
        triggerRef={triggerRef}
        side="top"
        align="end"
        offset={8}
        padding={12}
        id="ingest-queue-drawer"
        className="ingest-drawer"
        role="region"
        ariaLabel={t("ingestQueueTitle")}
      >
        <header className="ingest-drawer-head">
          <span>{t("ingestQueueTitle")}</span>
          <div className="ingest-drawer-actions">
            {activeCount === 0 ? (
              <button
                type="button"
                className="text-btn"
                onClick={clearFinishedJobs}
              >
                {t("close")}
              </button>
            ) : (
              <button type="button" className="icon-btn" onClick={() => setExpanded(false)} aria-label={t("close")}>
                <CloseIcon size={12} />
              </button>
            )}
          </div>
        </header>
        <ul className="ingest-job-list">
          {jobs.map((job) => (
            <li key={job.jobId} className={`ingest-job-row status-${job.status}`}>
              <div className="ingest-job-copy">
                <span className="ingest-job-title" title={job.source}>
                  {job.title || job.source}
                </span>
                <span className="ingest-job-meta">
                  {statusLabel(job.status)}
                  {job.error ? ` · ${job.error}` : ""}
                </span>
              </div>
              {job.status === "done" && job.itemKey ? (
                <button
                  type="button"
                  className="text-btn"
                  onClick={() => {
                    enterStudio(job.itemKey!)
                    setExpanded(false)
                  }}
                >
                  {t("openNow")}
                </button>
              ) : null}
            </li>
          ))}
        </ul>
      </AnchoredPopover>

      <div className="ingest-pill-bar">
        <DisclosureButton
          ref={triggerRef}
          className="ingest-pill"
          expanded={expanded}
          controls="ingest-queue-drawer"
          onClick={() => setExpanded((v) => !v)}
        >
          {activeCount > 0 ? (
            <SyncIcon size={13} className="spin" />
          ) : (
            <CheckIcon size={13} />
          )}
          <span className="ingest-pill-text">
            {activeCount > 0
              ? `${t("ingestQueueTitle")} · ${activeCount}`
              : failedCount > 0
                ? `${t("ingestStatusDone")} ${doneCount} / ${t("ingestStatusFailed")} ${failedCount}`
                : latest?.title || `${t("ingestStatusDone")} (${doneCount})`}
          </span>
        </DisclosureButton>
        {activeCount === 0 && !expanded ? (
          <button
            type="button"
            className="icon-btn ingest-pill-dismiss"
            aria-label={t("dismissIngestQueue")}
            title={t("dismissIngestQueue")}
            onClick={clearFinishedJobs}
          >
            <CloseIcon size={12} />
          </button>
        ) : null}
      </div>
    </div>
  )
}
