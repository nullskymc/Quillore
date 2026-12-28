import type { JSX } from "preact"
import { useCallback, useEffect, useLayoutEffect, useRef, useState } from "preact/hooks"
import {
  dismissEditToast,
  editToasts,
  pauseEditToast,
  resumeEditToast,
  triggerEditToastUndo,
  type EditToastState,
} from "../edit-state"
import { t } from "../i18n"
import { formatShortcut } from "../lib/platform"
import { CloseIcon, UndoIcon } from "./Icons"
import { prefersReducedMotion, useAnimatedPresence, type PresenceState } from "./useAnimatedPresence"
import "./editing.css"

function isInsidePreactRender(): boolean {
  try {
    useRef<null>(null)
    return true
  } catch {
    return false
  }
}

function renderToastMarkup(
  toast: EditToastState,
  state: PresenceState,
  onAnimationEnd: (event: AnimationEvent) => void,
  handlers: {
    onMouseEnter: () => void
    onMouseLeave: () => void
    onFocusIn: () => void
    onFocusOut: (event: FocusEvent) => void
  },
): JSX.Element {
  const isClosing = state === "closing"

  return (
    <div
      key={toast.id}
      className="edit-toast"
      data-toast-id={toast.id}
      data-state={state}
      aria-hidden={isClosing ? "true" : undefined}
      onAnimationEnd={onAnimationEnd}
      onMouseEnter={handlers.onMouseEnter}
      onMouseLeave={handlers.onMouseLeave}
      onFocusIn={handlers.onFocusIn}
      onFocusOut={handlers.onFocusOut}
    >
      <span className="edit-toast-text">{toast.message}</span>
      {toast.undo ? (
        <button
          type="button"
          className="text-btn edit-toast-undo"
          aria-keyshortcuts="Control+Z Meta+Z"
          title={t("undoShortcut")}
          onClick={() => {
            if (isClosing) return
            triggerEditToastUndo(toast.id)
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
        onClick={() => {
          if (isClosing) return
          dismissEditToast(toast.id)
        }}
      >
        <CloseIcon size={12} />
      </button>
    </div>
  )
}

function EditToastItem({
  toast,
  open,
  onExited,
}: {
  toast: EditToastState
  open: boolean
  onExited: (id: number) => void
}): JSX.Element | null {
  const { mounted, state, onAnimationEnd } = useAnimatedPresence(open)
  const hoveredRef = useRef(false)
  const focusedRef = useRef(false)

  useEffect(() => {
    if (!open) {
      hoveredRef.current = false
      focusedRef.current = false
    }
  }, [open])

  useEffect(() => {
    if (!mounted && !open) {
      onExited(toast.id)
    }
  }, [mounted, open, onExited, toast.id])

  if (!mounted) {
    return null
  }

  const isClosing = state === "closing"

  return renderToastMarkup(toast, state, onAnimationEnd, {
    onMouseEnter: () => {
      if (isClosing) return
      hoveredRef.current = true
      pauseEditToast(toast.id)
    },
    onMouseLeave: () => {
      if (isClosing) return
      hoveredRef.current = false
      if (!focusedRef.current) {
        resumeEditToast(toast.id)
      }
    },
    onFocusIn: () => {
      if (isClosing) return
      focusedRef.current = true
      pauseEditToast(toast.id)
    },
    onFocusOut: (event) => {
      if (isClosing) return
      const nextTarget = event.relatedTarget as Node | null
      if (nextTarget && (event.currentTarget as HTMLElement | null)?.contains(nextTarget)) return
      focusedRef.current = false
      if (!hoveredRef.current) {
        resumeEditToast(toast.id)
      }
    },
  })
}

function mergeVisibleToasts(
  previous: readonly EditToastState[],
  active: readonly EditToastState[],
  reducedMotion: boolean,
): EditToastState[] {
  const newestFirstActive = [...active].reverse()
  if (reducedMotion) {
    return newestFirstActive
  }
  const activeIds = new Set(active.map((item) => item.id))
  const closing = previous.filter((item) => !activeIds.has(item.id))
  return [...newestFirstActive, ...closing]
}

function toastListsEqual(left: readonly EditToastState[], right: readonly EditToastState[]): boolean {
  if (left.length !== right.length) return false
  for (let i = 0; i < left.length; i += 1) {
    if (left[i]?.id !== right[i]?.id || left[i]?.message !== right[i]?.message || left[i]?.undo !== right[i]?.undo) {
      return false
    }
  }
  return true
}

export function EditToast(): JSX.Element | null {
  const activeToasts = editToasts.value

  if (!isInsidePreactRender()) {
    if (activeToasts.length === 0) return null
    const renderStatic = (toast: EditToastState) => {
      let hovered = false
      let focused = false
      return renderToastMarkup(toast, "open", () => {}, {
        onMouseEnter: () => {
          hovered = true
          pauseEditToast(toast.id)
        },
        onMouseLeave: () => {
          hovered = false
          if (!focused) resumeEditToast(toast.id)
        },
        onFocusIn: () => {
          focused = true
          pauseEditToast(toast.id)
        },
        onFocusOut: (event) => {
          const nextTarget = event.relatedTarget as Node | null
          if (nextTarget && (event.currentTarget as HTMLElement | null)?.contains(nextTarget)) return
          focused = false
          if (!hovered) resumeEditToast(toast.id)
        },
      })
    }
    if (activeToasts.length === 1) {
      return renderStatic(activeToasts[0]!)
    }
    return <>{activeToasts.map(renderStatic)}</>
  }

  const reducedMotion = prefersReducedMotion()
  const [renderedToasts, setRenderedToasts] = useState<EditToastState[]>(() => [...activeToasts])
  const visibleToasts = mergeVisibleToasts(renderedToasts, activeToasts, reducedMotion)

  useLayoutEffect(() => {
    setRenderedToasts((prev) => {
      const next = mergeVisibleToasts(prev, activeToasts, reducedMotion)
      return toastListsEqual(prev, next) ? prev : next
    })
  }, [activeToasts, reducedMotion])

  const handleExited = useCallback((id: number) => {
    setRenderedToasts((prev) => {
      if (editToasts.peek().some((item) => item.id === id)) return prev
      const next = prev.filter((item) => item.id !== id)
      return next.length === prev.length ? prev : next
    })
  }, [])

  if (visibleToasts.length === 0) {
    return null
  }

  const activeIds = new Set(activeToasts.map((item) => item.id))

  return (
    <>
      {visibleToasts.map((toast) => (
        <EditToastItem
          key={toast.id}
          toast={toast}
          open={activeIds.has(toast.id)}
          onExited={handleExited}
        />
      ))}
    </>
  )
}
