import { dismissEditToast, editToast } from "../edit-state"
import { t } from "../i18n"
import "./editing.css"

export function EditToast() {
  const toast = editToast.value
  if (!toast) return null
  return (
    <div className="edit-toast" role="status">
      <span className="edit-toast-text">{toast.message}</span>
      {toast.undo ? (
        <button
          type="button"
          className="text-btn"
          onClick={() => {
            const undo = toast.undo
            dismissEditToast()
            undo?.()
          }}
        >
          {t("undo")}
        </button>
      ) : null}
    </div>
  )
}
