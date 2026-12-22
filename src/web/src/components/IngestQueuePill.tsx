import { useEffect, useState } from "preact/hooks"
import { t } from "../i18n"
import { enterStudio, ingestJobs } from "../state"
import type { IngestJob } from "../types"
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

export function IngestQueuePill() {
  const jobs = ingestJobs.value
  const [expanded, setExpanded] = useState(false)

  const activeCount = jobs.filter((j) => j.status === "queued" || j.status === "running").length
  const failedCount = jobs.filter((j) => j.status === "failed").length
  const doneCount = jobs.filter((j) => j.status === "done").length

  useEffect(() => {
    if (jobs.length === 0 || activeCount > 0 || expanded) return
    const timer = window.setTimeout(() => {
      ingestJobs.value = ingestJobs.value.filter((j) => j.status === "queued" || j.status === "running")
    }, 8000)
    return () => window.clearTimeout(timer)
  }, [jobs, activeCount, expanded])

  if (jobs.length === 0) return null

  const latest = jobs[jobs.length - 1]

  return (
    <div className="ingest-pill-wrap" aria-live="polite">
      {expanded ? (
        <div id="ingest-queue-drawer" className="ingest-drawer" role="region" aria-label={t("ingestQueueTitle")}>
          <header className="ingest-drawer-head">
            <span>{t("ingestQueueTitle")}</span>
            <div className="ingest-drawer-actions">
              {activeCount === 0 ? (
                <button
                  type="button"
                  className="text-btn"
                  onClick={() => {
                    ingestJobs.value = []
                    setExpanded(false)
                  }}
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
        </div>
      ) : null}

      <DisclosureButton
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
    </div>
  )
}
