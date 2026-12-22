import type { ComponentChildren, JSX } from "preact"
import { useErrorBoundary } from "preact/hooks"
import { t } from "../i18n"

export type PaneErrorBoundaryVariant = "pane" | "root" | "modal"

export function formatErrorMessage(error: unknown): string {
  if (error instanceof Error) {
    const msg = error.message.trim()
    return msg || error.name || t("errorBoundaryUnknownError")
  }
  if (typeof error === "string") {
    const trimmed = error.trim()
    return trimmed || t("errorBoundaryUnknownError")
  }
  if (error && typeof error === "object" && "message" in error) {
    const msg = String((error as { message?: unknown }).message ?? "").trim()
    if (msg) return msg
  }
  if (error !== null && error !== undefined) {
    const text = String(error).trim()
    if (text) return text
  }
  return t("errorBoundaryUnknownError")
}

export function formatErrorDiagnostics(error: unknown): string {
  const message = formatErrorMessage(error)
  if (error instanceof Error && typeof error.stack === "string" && error.stack.trim()) {
    const stack = error.stack.trim()
    return stack.includes(message) ? stack : `${message}\n\n${stack}`
  }
  return message
}

export type PaneErrorFallbackProps = {
  paneName: string
  error: unknown
  onRetry: () => void
  onReload?: () => void
  onDismiss?: () => void
  title?: string
  description?: string
  variant?: PaneErrorBoundaryVariant
  className?: string
  style?: JSX.CSSProperties
}

export function PaneErrorFallback({
  paneName,
  error,
  onRetry,
  onReload,
  onDismiss,
  title,
  description,
  variant = "pane",
  className,
  style,
}: PaneErrorFallbackProps) {
  const isRoot = variant === "root"
  const heading = title ?? (isRoot ? t("errorBoundaryRootTitle") : t("errorBoundaryTitle"))
  const body = description ?? (isRoot ? t("errorBoundaryRootMessage") : t("errorBoundaryMessage"))
  const diagnostics = formatErrorDiagnostics(error)

  const containerClass = [
    "pane-error-boundary",
    `pane-error-boundary--${variant}`,
    className ?? "",
  ]
    .filter(Boolean)
    .join(" ")

  const card = (
    <div className="pane-error-card">
      <div className="pane-error-badge" aria-hidden="true">
        !
      </div>
      <div className="pane-error-copy">
        <h2 className="pane-error-title">{heading}</h2>
        <p className="pane-error-desc">{body}</p>
      </div>
      <div className="pane-error-actions">
        <button type="button" className="pane-error-btn pane-error-btn--primary" onClick={onRetry}>
          {t("retry")}
        </button>
        {onReload ? (
          <button type="button" className="pane-error-btn pane-error-btn--secondary" onClick={onReload}>
            {t("errorBoundaryReload")}
          </button>
        ) : null}
        {onDismiss ? (
          <button type="button" className="pane-error-btn pane-error-btn--secondary" onClick={onDismiss}>
            {t("close")}
          </button>
        ) : null}
      </div>
      <details className="pane-error-details">
        <summary className="pane-error-details-summary">{t("errorBoundaryDetails")}</summary>
        <pre className="pane-error-details-pre">{diagnostics}</pre>
      </details>
    </div>
  )

  return (
    <div
      className={containerClass}
      style={style}
      role="alert"
      aria-live="assertive"
      data-error-pane={paneName}
      onClick={
        variant === "modal" && onDismiss
          ? (event) => {
              if (event.target === event.currentTarget) onDismiss()
            }
          : undefined
      }
    >
      {card}
    </div>
  )
}

export type PaneErrorBoundaryProps = {
  paneName: string
  children: ComponentChildren
  title?: string
  description?: string
  variant?: PaneErrorBoundaryVariant
  showReload?: boolean
  onReload?: () => void
  onDismiss?: () => void
  className?: string
  style?: JSX.CSSProperties
}

export function PaneErrorBoundary({
  paneName,
  children,
  title,
  description,
  variant = "pane",
  showReload = false,
  onReload,
  onDismiss,
  className,
  style,
}: PaneErrorBoundaryProps) {
  const [error, resetError] = useErrorBoundary((caughtError, errorInfo) => {
    const stack = caughtError instanceof Error ? caughtError.stack : undefined
    console.error(`[Quillore ErrorBoundary:${paneName}]`, caughtError, {
      pane: paneName,
      stack,
      errorInfo,
    })
  })

  if (error) {
    const handleReload = showReload
      ? (onReload ??
        (() => {
          if (typeof window !== "undefined") window.location.reload()
        }))
      : undefined

    return (
      <PaneErrorFallback
        paneName={paneName}
        error={error}
        onRetry={resetError}
        onReload={handleReload}
        onDismiss={onDismiss}
        title={title}
        description={description}
        variant={variant}
        className={className}
        style={style}
      />
    )
  }

  return <>{children}</>
}
