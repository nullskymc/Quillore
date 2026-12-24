import { dismissEditToast, editToast, pauseEditToast, resumeEditToast } from "../edit-state"
import { t } from "../i18n"
import { CloseIcon, UndoIcon } from "./Icons"
import "./editing.css"

let toastHovered = false
let toastFocused = false

export function EditToast() {
  const toast = editToast.value
  if (!toast) {
    toastHovered = false
    toastFocused = false
    return null
  }

  return (
    <div
      className="edit-toast"
      onMouseEnter={() => {
        toastHovered = true
        pauseEditToast()
      }}
      onMouseLeave={() => {
        toastHovered = false
        if (!toastFocused) {
          resumeEditToast()
        }
      }}
      onFocusIn={() => {
        toastFocused = true
        pauseEditToast()
      }}
      onFocusOut={(event) => {
        const nextTarget = event.relatedTarget as Node | null
        if (nextTarget && event.currentTarget.contains(nextTarget)) return
        toastFocused = false
        if (!toastHovered) {
          resumeEditToast()
        }
      }}
    >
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
          <UndoIcon size={13} />
          {t("undo")}
        </button>
      ) : null}
      <button
        type="button"
        className="icon-btn edit-toast-close"
        aria-label={t("close")}
        title={t("close")}
        onClick={dismissEditToast}
      >
        <CloseIcon size={12} />
      </button>
    </div>
  )
}
