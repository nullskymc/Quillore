import { dismissEditToast, editToast, pauseEditToast, resumeEditToast, triggerEditToastUndo } from "../edit-state"
import { t } from "../i18n"
import { formatShortcut } from "../lib/platform"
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
          className="text-btn edit-toast-undo"
          aria-keyshortcuts="Control+Z Meta+Z"
          title={t("undoShortcut")}
          onClick={() => {
            triggerEditToastUndo()
          }}
        >
          <UndoIcon size={13} />
          <span>{t("undo")}</span>
          <kbd className="edit-toast-kbd" aria-hidden="true">
            {formatShortcut(["mod", "Z"])}
          </kbd>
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
