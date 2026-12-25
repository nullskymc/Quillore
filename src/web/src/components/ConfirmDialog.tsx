import type { JSX } from "preact"
import { useEffect, useRef } from "preact/hooks"
import { confirmDialogState, resolveConfirm } from "../edit-state"
import { t } from "../i18n"
import { CloseIcon } from "./Icons"
import { ModalDialog } from "./ModalDialog"
import { usePresenceSnapshot } from "./useAnimatedPresence"
import "./menus-modals.css"

export function ConfirmDialog(): JSX.Element | null {
  const state = confirmDialogState.value
  const snapshot = usePresenceSnapshot(state)
  const cancelBtnRef = useRef<HTMLButtonElement>(null)

  useEffect(() => {
    return () => {
      if (confirmDialogState.value !== null) {
        resolveConfirm(false)
      }
    }
  }, [])

  if (!snapshot) return null

  const cancelLabel = snapshot.cancelLabel ?? t("cancel")
  const confirmLabel = snapshot.confirmLabel ?? t("confirmAction")

  return (
    <ModalDialog
      open={Boolean(state)}
      backdropClassName="modal-backdrop"
      dialogClassName="modal-window compact confirm-dialog"
      ariaLabelledBy="confirm-dialog-title"
      ariaDescribedBy="confirm-dialog-message"
      initialFocusRef={cancelBtnRef}
      onClose={() => resolveConfirm(false)}
    >
      <header className="modal-head">
        <h2 id="confirm-dialog-title" className="modal-title">
          {snapshot.title}
        </h2>
        <button
          type="button"
          className="icon-btn"
          aria-label={t("close")}
          title={`${t("close")} (Esc)`}
          onClick={() => resolveConfirm(false)}
        >
          <CloseIcon size={14} />
        </button>
      </header>
      <div className="modal-body">
        <p id="confirm-dialog-message" className="confirm-dialog-message">
          {snapshot.message}
        </p>
      </div>
      <footer className="modal-foot">
        <button
          ref={cancelBtnRef}
          type="button"
          className="modal-btn secondary"
          onClick={() => resolveConfirm(false)}
        >
          {cancelLabel}
        </button>
        <button
          type="button"
          className={snapshot.danger ? "modal-btn danger" : "modal-btn primary"}
          onClick={() => resolveConfirm(true)}
        >
          {confirmLabel}
        </button>
      </footer>
    </ModalDialog>
  )
}
