import type { ComponentChildren } from "preact"
import { useEffect, useId, useRef, useState } from "preact/hooks"
import { t } from "../../i18n"
import { CheckIcon, ChevronRightIcon, CopyIcon } from "../Icons"

export function composeDescribedBy(...ids: Array<string | null | undefined | false>): string | undefined {
  const tokens = ids
    .filter((id): id is string => typeof id === "string" && id.trim().length > 0)
    .map((id) => id.trim())
  return tokens.length > 0 ? tokens.join(" ") : undefined
}

export interface FormFieldControlProps {
  id: string
  "aria-describedby"?: string
  "aria-invalid"?: "true"
}

export interface FormFieldProps {
  label: ComponentChildren
  id?: string
  className?: string
  hint?: ComponentChildren
  hintClassName?: string
  error?: ComponentChildren
  invalid?: boolean
  describedBy?: string
  children: (controlProps: FormFieldControlProps) => ComponentChildren
}

export function FormField({
  label,
  id,
  className,
  hint,
  hintClassName,
  error,
  invalid = false,
  describedBy,
  children,
}: FormFieldProps) {
  const generatedId = useId()
  const inputId = id ?? `${generatedId}-input`
  const hintId = `${inputId}-hint`
  const errorId = `${inputId}-error`

  const hasHint = Boolean(hint)
  const hasInlineError = Boolean(error)
  const hasError = Boolean(invalid || hasInlineError)
  const ariaDescribedBy = composeDescribedBy(
    hasHint ? hintId : null,
    hasInlineError ? errorId : null,
    describedBy,
  )

  const controlProps: FormFieldControlProps = {
    id: inputId,
    "aria-describedby": ariaDescribedBy,
    "aria-invalid": hasError ? "true" : undefined,
  }

  return (
    <div className={className ? `s-field ${className}` : "s-field"}>
      <label htmlFor={inputId} className="s-field-label">
        {label}
      </label>
      {children(controlProps)}
      {hasHint ? (
        <div id={hintId} className={hintClassName ?? "s-field-hint"}>
          {hint}
        </div>
      ) : null}
      {hasInlineError ? (
        <div id={errorId} className="s-field-error" role="alert">
          {error}
        </div>
      ) : null}
    </div>
  )
}

export function presentError(error: unknown): string {
  if (error instanceof Error && error.message.trim()) return error.message
  return t("operationFailed")
}

export function displayText(value: string | null | undefined): string {
  const text = value?.trim()
  return text ? text : "—"
}

export function formatMiB(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes <= 0) return "0 MB"
  return `${(bytes / 1_048_576).toFixed(1)} MiB`
}

export type PillTone = "ok" | "accent" | "warn" | "danger" | "neutral"

export function StatusPill({
  tone = "neutral",
  children,
  dot = true,
  live,
}: {
  tone?: PillTone
  children: ComponentChildren
  dot?: boolean
  live?: "polite" | "assertive"
}) {
  const liveProps =
    live === "assertive"
      ? { role: "alert" as const, "aria-live": "assertive" as const, "aria-atomic": "true" as const }
      : live === "polite"
        ? { role: "status" as const, "aria-live": "polite" as const, "aria-atomic": "true" as const }
        : {}
  return (
    <span className={`s-pill ${tone}`} {...liveProps}>
      {dot ? <span className="s-pill-dot" aria-hidden="true" /> : null}
      {children}
    </span>
  )
}

export function SettingsGroup({
  title,
  actions,
  children,
}: {
  title?: string
  actions?: ComponentChildren
  children: ComponentChildren
}) {
  return (
    <section className="s-group">
      {title || actions ? (
        <div className="s-group-head">
          {title ? <h3 className="s-group-title">{title}</h3> : <span />}
          {actions ? <div className="s-group-actions">{actions}</div> : null}
        </div>
      ) : null}
      {children}
    </section>
  )
}

export function SettingRow({
  title,
  description,
  htmlFor,
  children,
}: {
  title: string
  description?: ComponentChildren
  htmlFor?: string
  children: ComponentChildren
}) {
  return (
    <div className="s-row">
      <div className="s-row-info">
        {htmlFor ? (
          <label htmlFor={htmlFor} className="s-row-title">
            {title}
          </label>
        ) : (
          <div className="s-row-title">{title}</div>
        )}
        {description ? <div className="s-row-desc">{description}</div> : null}
      </div>
      <div className="s-row-control">{children}</div>
    </div>
  )
}

export function FactRow({
  label,
  value,
  mono = false,
  action,
  muted = false,
}: {
  label: string
  value: ComponentChildren
  mono?: boolean
  action?: ComponentChildren
  muted?: boolean
}) {
  return (
    <div className="s-fact">
      <dt>{label}</dt>
      <dd className={[mono ? "mono" : "", muted ? "s-fact-muted" : ""].filter(Boolean).join(" ") || undefined}>{value}</dd>
      <dd className="s-fact-action">{action}</dd>
    </div>
  )
}

export function ToggleSwitch({
  checked,
  disabled = false,
  label,
  onChange,
}: {
  checked: boolean
  disabled?: boolean
  label: string
  onChange: (next: boolean) => void
}) {
  return (
    <button
      type="button"
      role="switch"
      aria-checked={checked}
      aria-label={label}
      className={checked ? "s-switch on" : "s-switch"}
      disabled={disabled}
      onClick={() => onChange(!checked)}
    >
      <span className="s-switch-knob" aria-hidden="true" />
    </button>
  )
}

export function InlineBanner({
  id,
  tone = "info",
  action,
  children,
}: {
  id?: string
  tone?: "info" | "ok" | "warn" | "error"
  action?: ComponentChildren
  children: ComponentChildren
}) {
  return (
    <div id={id} className={`s-banner ${tone}`} role={tone === "error" ? "alert" : "status"}>
      <div className="s-banner-body">{children}</div>
      {action ? <div className="s-row-control">{action}</div> : null}
    </div>
  )
}

export function ConfirmBox({
  message,
  confirmLabel,
  busyLabel,
  busy = false,
  danger = false,
  disabled = false,
  onCancel,
  onConfirm,
}: {
  message: string
  confirmLabel: string
  busyLabel?: string
  busy?: boolean
  danger?: boolean
  disabled?: boolean
  onCancel: () => void
  onConfirm: () => void
}) {
  return (
    <div className="s-confirm">
      <p>{message}</p>
      <div className="settings-actions">
        <button type="button" className="tool-btn" onClick={onCancel} disabled={busy}>
          {t("cancel")}
        </button>
        <button
          type="button"
          className={danger ? "s-danger-primary" : "settings-primary"}
          onClick={onConfirm}
          disabled={disabled || busy}
        >
          {busy && busyLabel ? busyLabel : confirmLabel}
        </button>
      </div>
    </div>
  )
}

export function CopyField({
  value,
  onError,
  ariaLabel,
  codeLabel,
}: {
  value: string
  onError?: (message: string) => void
  ariaLabel?: string
  codeLabel?: string
}) {
  const [copied, setCopied] = useState(false)
  const timerRef = useRef<number | null>(null)

  useEffect(() => {
    return () => {
      if (timerRef.current !== null) window.clearTimeout(timerRef.current)
    }
  }, [])

  async function copy() {
    try {
      await navigator.clipboard.writeText(value)
      setCopied(true)
      if (timerRef.current !== null) window.clearTimeout(timerRef.current)
      timerRef.current = window.setTimeout(() => setCopied(false), 2000)
    } catch {
      setCopied(false)
      onError?.(t("clipboardFailed"))
    }
  }

  return (
    <div className="s-copy-field">
      <code tabIndex={0} role="region" aria-label={codeLabel ?? t("codeSnippet")}>
        {value}
      </code>
      <button
        type="button"
        className={copied ? "icon-btn copied" : "icon-btn"}
        title={copied ? t("copied") : t("copy")}
        aria-label={ariaLabel ?? (copied ? t("copied") : t("copy"))}
        onClick={() => void copy()}
      >
        {copied ? <CheckIcon size={14} /> : <CopyIcon size={14} />}
      </button>
    </div>
  )
}

export function CopyIconButton({
  value,
  onError,
}: {
  value: string
  onError?: (message: string) => void
}) {
  const [copied, setCopied] = useState(false)
  const timerRef = useRef<number | null>(null)

  useEffect(() => {
    return () => {
      if (timerRef.current !== null) window.clearTimeout(timerRef.current)
    }
  }, [])

  async function copy() {
    try {
      await navigator.clipboard.writeText(value)
      setCopied(true)
      if (timerRef.current !== null) window.clearTimeout(timerRef.current)
      timerRef.current = window.setTimeout(() => setCopied(false), 2000)
    } catch {
      setCopied(false)
      onError?.(t("clipboardFailed"))
    }
  }

  return (
    <button
      type="button"
      className={copied ? "icon-btn copied" : "icon-btn"}
      title={copied ? t("copied") : t("copy")}
      aria-label={copied ? t("copied") : t("copy")}
      onClick={() => void copy()}
    >
      {copied ? <CheckIcon size={13} /> : <CopyIcon size={13} />}
    </button>
  )
}

export function Disclosure({
  summary,
  open,
  onToggle,
  children,
}: {
  summary: string
  open: boolean
  onToggle: (open: boolean) => void
  children: ComponentChildren
}) {
  return (
    <details
      className="s-disclosure"
      open={open}
      onToggle={(event) => onToggle((event.currentTarget as HTMLDetailsElement).open)}
    >
      <summary>
        <ChevronRightIcon size={13} className="s-disclosure-chev" />
        <span>{summary}</span>
      </summary>
      <div className="s-disclosure-body">{children}</div>
    </details>
  )
}
