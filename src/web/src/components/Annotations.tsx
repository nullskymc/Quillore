import { useId } from "preact/hooks"
import { t } from "../i18n"
import { SyncIcon } from "./Icons"
import "./annotations.css"

export async function copyToClipboard(text: string): Promise<void> {
  try {
    await navigator.clipboard.writeText(text)
  } catch {
    const area = document.createElement("textarea")
    area.value = text
    area.style.position = "fixed"
    area.style.opacity = "0"
    document.body.append(area)
    area.select()
    document.execCommand("copy")
    area.remove()
  }
}

export function safeExternalUrl(url?: string | null): string | null {
  const trimmed = url?.trim()
  if (!trimmed) return null
  return /^https?:\/\//i.test(trimmed) ? trimmed : null
}

export function DownloadPanel({
  title,
  phase,
  completed,
  total,
  message,
  onRetry,
}: {
  title: string
  phase: "downloading" | "failed"
  completed: number
  total: number
  message?: string
  onRetry?: () => void
}) {
  const percent = total > 0 ? Math.max(0, Math.min(100, Math.round((completed / total) * 100))) : 0
  const kickerId = useId()
  const titleId = useId()
  return (
    <div className="pdf-dl">
      <div className="pdf-dl-card">
        <div id={kickerId} className="pdf-dl-kicker">
          {phase === "failed" ? t("downloadIncomplete") : t("downloadingFromCloud")}
        </div>
        <p id={titleId} className="pdf-dl-title">
          {title || "PDF"}
        </p>
        {phase === "failed" ? (
          <p className="pdf-dl-copy warn">{message || t("downloadFailed")}</p>
        ) : (
          <p className="pdf-dl-copy">{t("downloadSaveHint")}</p>
        )}
        {phase === "downloading" ? (
          <>
            <div
              className={total > 0 ? "ann-progress" : "ann-progress indeterminate"}
              role="progressbar"
              aria-labelledby={`${kickerId} ${titleId}`}
              aria-valuemin={0}
              aria-valuemax={100}
              aria-valuenow={percent}
            >
              <span style={total > 0 ? { width: `${percent}%` } : undefined} />
            </div>
            <div className="pdf-dl-meta">
              <span>{total > 0 ? `${percent}%` : t("connecting")}</span>
              <span>
                {formatMB(completed)} / {total > 0 ? formatMB(total) : "—"}
              </span>
            </div>
          </>
        ) : (
          <div className="pdf-dl-actions">
            <button type="button" className="tool-btn active" onClick={onRetry}>
              <SyncIcon size={13} />
              {t("retry")}
            </button>
          </div>
        )}
      </div>
    </div>
  )
}

function formatMB(bytes: number): string {
  const mb = bytes / (1024 * 1024)
  if (!Number.isFinite(mb) || mb <= 0) return "0 MB"
  return `${mb.toFixed(1)} MB`
}
