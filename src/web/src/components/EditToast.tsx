import { dismissEditToast, editToast, pauseEditToast, resumeEditToast, triggerEditToastUndo } from "../edit-state"
import { t } from "../i18n"
import { formatShortcut } from "../lib/platform"
import { CloseIcon, UndoIcon } from "./Icons"
import { useAnimatedPresence, usePresenceSnapshot } from "./useAnimatedPresence"
import "./editing.css"

let toastHovered = false
let toastFocused = false

export function EditToast() {
  const toast = editToast.value
  const { mounted, state, onAnimationEnd } = useAnimatedPresence(Boolean(toast))
  const activeToast = usePresenceSnapshot(toast, mounted)

  if (!toast) {
    toastHovered = false
    toastFocused = false
  }
  if (!mounted || !activeToast) {
    return null
  }

  const isClosing = state === "closing"

  return (
    <div
      className="edit-toast"
      data-state={state}
      aria-hidden={isClosing ? "true" : undefined}
      onAnimationEnd={onAnimationEnd}
      onMouseEnter={() => {
        if (isClosing) return
        toastHovered = true
        pauseEditToast()
      }}
      onMouseLeave={() => {
        if (isClosing) return
        toastHovered = false
        if (!toastFocused) {
          resumeEditToast()
        }
      }}
      onFocusIn={() => {
        if (isClosing) return
        toastFocused = true
        pauseEditToast()
      }}
      onFocusOut={(event) => {
        if (isClosing) return
        const nextTarget = event.relatedTarget as Node | null
        if (nextTarget && event.currentTarget.contains(nextTarget)) return
        toastFocused = false
        if (!toastHovered) {
          resumeEditToast()
        }
      }}
    >
      <span className="edit-toast-text">{activeToast.message}</span>
      {activeToast.undo ? (
        <button
          type="button"
          className="text-btn edit-toast-undo"
          aria-keyshortcuts="Control+Z Meta+Z"
          title={t("undoShortcut")}
          onClick={() => {
            if (isClosing) return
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
