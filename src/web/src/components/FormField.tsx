import type { ComponentChildren } from "preact"
import { useId } from "preact/hooks"

export function composeDescribedBy(...ids: Array<string | null | undefined | false>): string | undefined {
  const tokens = ids
    .filter((id): id is string => typeof id === "string" && id.trim().length > 0)
    .map((id) => id.trim())
  return tokens.length > 0 ? tokens.join(" ") : undefined
}

export type FormFieldVariant = "settings" | "modal"

export interface FormFieldControlProps {
  id: string
  "aria-describedby"?: string
  "aria-invalid"?: "true"
  required?: boolean
  "aria-required"?: "true"
}

export interface FormFieldProps {
  label: ComponentChildren
  id?: string
  variant?: FormFieldVariant
  className?: string
  labelClassName?: string
  hint?: ComponentChildren
  hintClassName?: string
  error?: ComponentChildren
  errorClassName?: string
  invalid?: boolean
  required?: boolean
  describedBy?: string
  children: (controlProps: FormFieldControlProps) => ComponentChildren
}

const VARIANT_CLASSES: Record<
  FormFieldVariant,
  { field: string; label: string; req: string; hint: string; error: string }
> = {
  settings: {
    field: "s-field",
    label: "s-field-label",
    req: "s-field-req",
    hint: "s-field-hint",
    error: "s-field-error",
  },
  modal: {
    field: "modal-field",
    label: "modal-label",
    req: "modal-label-req",
    hint: "modal-hint",
    error: "modal-error",
  },
}

export function FormField({
  label,
  id,
  variant = "settings",
  className,
  labelClassName,
  hint,
  hintClassName,
  error,
  errorClassName,
  invalid = false,
  required = false,
  describedBy,
  children,
}: FormFieldProps) {
  const generatedId = useId()
  const inputId = id ?? `${generatedId}-input`
  const hintId = `${inputId}-hint`
  const errorId = `${inputId}-error`

  const classes = VARIANT_CLASSES[variant]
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
    ...(required ? { required: true, "aria-required": "true" as const } : {}),
  }

  return (
    <div className={className ? `${classes.field} ${className}` : classes.field}>
      <label htmlFor={inputId} className={labelClassName ?? classes.label}>
        {label}
        {required ? (
          <span className={classes.req} aria-hidden="true">
            *
          </span>
        ) : null}
      </label>
      {children(controlProps)}
      {hasHint ? (
        <div id={hintId} className={hintClassName ?? classes.hint}>
          {hint}
        </div>
      ) : null}
      {hasInlineError ? (
        <div id={errorId} className={errorClassName ?? classes.error} role="alert">
          {error}
        </div>
      ) : null}
    </div>
  )
}
