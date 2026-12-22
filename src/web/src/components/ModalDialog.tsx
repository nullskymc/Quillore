import type { ComponentChildren, JSX, RefObject } from "preact"
import { useRef } from "preact/hooks"
import { useFocusTrap } from "./useFocusTrap"

export type ModalDialogProps = {
  open?: boolean
  onClose: () => void
  closeDisabled?: boolean
  backdropClassName?: string
  backdropRole?: JSX.AriaRole
  dialogClassName: string
  ariaLabel?: string
  ariaLabelledBy?: string
  initialFocusRef?: RefObject<HTMLElement>
  selectInitialFocus?: boolean
  dialogRef?: RefObject<HTMLDivElement>
  onDialogKeyDown?: (event: KeyboardEvent) => void
  children: ComponentChildren
}

export function ModalDialog({
  open = true,
  onClose,
  closeDisabled = false,
  backdropClassName = "modal-backdrop",
  backdropRole,
  dialogClassName,
  ariaLabel,
  ariaLabelledBy,
  initialFocusRef,
  selectInitialFocus = false,
  dialogRef,
  onDialogKeyDown,
  children,
}: ModalDialogProps): JSX.Element | null {
  const internalRef = useRef<HTMLDivElement>(null)
  const resolvedRef = dialogRef ?? internalRef

  useFocusTrap({
    active: open,
    containerRef: resolvedRef,
    initialFocusRef,
    selectInitialFocus,
    onEscape: onClose,
    escapeDisabled: closeDisabled,
  })

  if (!open) return null

  return (
    <div
      className={backdropClassName}
      role={backdropRole}
      onMouseDown={(event) => {
        if (!closeDisabled && event.target === event.currentTarget) {
          onClose()
        }
      }}
    >
      <div
        ref={resolvedRef}
        className={dialogClassName}
        role="dialog"
        aria-modal="true"
        aria-label={ariaLabel}
        aria-labelledby={ariaLabelledBy}
        tabIndex={-1}
        onKeyDown={onDialogKeyDown}
      >
        {children}
      </div>
    </div>
  )
}
