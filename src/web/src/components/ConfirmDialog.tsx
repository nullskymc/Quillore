import type { JSX } from "preact"
import { useEffect, useRef } from "preact/hooks"
import { confirmDialogState, resolveConfirmDialog } from "../edit-state"
import { t } from "../i18n"
import { CloseIcon } from "./Icons"
import { ModalDialog } from "./ModalDialog"
import "./menus-modals.css"

export function ConfirmDialog(): JSX.Element | null {
  const state = confirmDialogState.value
  const cancelBtnRef = useRef<HTMLButtonElement>(null)

  useEffect(() => {
    return () => {
      if (confirmDialogState.value) {
        resolveConfirmDialog(false)
      }
    }
  }, [])

  if (!state) return null

  return (
    <ModalDialog
      key={state.id}
      open
      backdropClassName="modal-backdrop"
      dialogClassName="modal-window compact confirm-dialog"
      ariaLabelledBy="confirm-dialog-title"
      initialFocusRef={cancelBtnRef}
      onClose={() => resolveConfirmDialog(false)}
    >
      <header className="modal-head">
        <h2 id="confirm-dialog-title" className="modal-title">
          {state.title}
        </h2>
        <button
          type="button"
          className="icon-btn"
          title={t("close")}
          aria-label={t("close")}
          onClick={() => resolveConfirmDialog(false)}
        >
          <CloseIcon size={14} />
        </button>
      </header>
      <div className="modal-body">
        <p className="confirm-dialog-message">{state.message}</p>
      </div>
      <footer className="modal-foot">
        <button
          ref={cancelBtnRef}
          type="button"
          className="modal-btn secondary"
          onClick={() => resolveConfirmDialog(false)}
        >
          {state.cancelLabel}
        </button>
        <button
          type="button"
          className={state.danger ? "modal-btn danger" : "modal-btn primary"}
          onClick={() => resolveConfirmDialog(true)}
        >
          {state.confirmLabel}
        </button>
      </footer>
    </ModalDialog>
  )
}
