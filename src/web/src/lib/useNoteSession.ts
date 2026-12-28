import { useEffect, useMemo, useRef, useState } from "preact/hooks"
import { bridgeAvailable } from "../bridge"
import {
  deleteNote,
  formatAppendedExcerpt,
  requestConfirm,
  saveLocalNoteFallback,
  showEditToast,
} from "../edit-state"
import { locale, t } from "../i18n"
import { itemsSignal } from "../library-data"
import { loadNoteBody } from "../load-library"
import { unicodeMathToLatex } from "../markdown/unicode-math"
import {
  focusedChildKey,
  peekPendingPdfExcerpt,
  pendingPdfExcerpts,
  removePendingPdfExcerpt,
  type PdfExcerptPayload,
} from "../state"
import type { LibraryItem, Note } from "../types"
import { createDraftTargetId, noteSaveQueue, type NoteSaveQueue } from "./noteSaveQueue"

export type AutoSaveState = "idle" | "saving" | "saved"
export type NoteLoadState = "ready" | "loading" | "error"

export type NoteSessionTarget = {
  itemKey: string
  noteKey: string | null
  logicalId: string
}

function formatSessionKey(target: Pick<NoteSessionTarget, "itemKey" | "logicalId">): string {
  return `${target.itemKey}:${target.logicalId}`
}

export function resolveFocusedNote(notes: Note[], key: string | null | undefined): Note | null {
  if (!key) return null
  return notes.find((note) => note.key === key) ?? null
}

export function formatPdfExcerptSnippet(itemKey: string, payload: PdfExcerptPayload): string {
  const link = `quillore://open?item=${itemKey}&page=${encodeURIComponent(payload.pageLabel)}&annotation=${payload.annotationKey}`
  if (payload.type === "image") {
    return `![Figure p.${payload.pageLabel}](quillore://figure/${payload.annotationKey}) ([p.${payload.pageLabel}](${link}))`
  }
  if (payload.asFormula) {
    return `$$\n${unicodeMathToLatex(payload.text)}\n$$\n\n*— [p.${payload.pageLabel}](${link})*`
  }
  return `> “${payload.text}” ([p.${payload.pageLabel}](${link}))`
}

export type UsePendingPdfExcerptsOptions = {
  item: LibraryItem
  noteLoadState: NoteLoadState
  activeTargetKey?: string | null
  applyExcerptToActiveNote: (snippet: string) => Promise<Note | null>
  onBeforeApply?: () => void
}

/**
 * Drains buffered `pdf.excerptToNote` payloads in FIFO order once the note
 * editor is mounted and `useNoteSession` reaches `"ready"`. Surfaces a toast
 * if the target note failed to load while keeping excerpts buffered for retry
 * or a new note.
 */
export function usePendingPdfExcerpts({
  item,
  noteLoadState,
  activeTargetKey,
  applyExcerptToActiveNote,
  onBeforeApply,
}: UsePendingPdfExcerptsOptions): void {
  const queued = pendingPdfExcerpts.value
  const itemRef = useRef(item)
  itemRef.current = item
  const loadStateRef = useRef(noteLoadState)
  loadStateRef.current = noteLoadState
  const applyRef = useRef(applyExcerptToActiveNote)
  applyRef.current = applyExcerptToActiveNote
  const onBeforeApplyRef = useRef(onBeforeApply)
  onBeforeApplyRef.current = onBeforeApply
  const drainingRef = useRef(false)
  const mountedRef = useRef(true)
  const lastErrorToastCountRef = useRef(0)

  useEffect(() => {
    mountedRef.current = true
    return () => {
      mountedRef.current = false
    }
  }, [])

  useEffect(() => {
    const matchesItem = (entry: PdfExcerptPayload): boolean =>
      !entry.attachmentKey || itemRef.current.attachments.some((a) => a.key === entry.attachmentKey)
    const matchingCount = queued.filter(matchesItem).length

    if (noteLoadState !== "error") {
      lastErrorToastCountRef.current = 0
    }

    if (matchingCount === 0) return

    if (noteLoadState === "error") {
      if (lastErrorToastCountRef.current !== matchingCount) {
        lastErrorToastCountRef.current = matchingCount
        const isZh = locale.value === "zh"
        showEditToast(
          isZh
            ? "笔记加载失败，摘录未能写入，请重试或新建笔记"
            : "Couldn't append excerpt because the target note failed to load. Retry or start a new note.",
          undefined,
          3600,
        )
      }
      return
    }

    if (noteLoadState !== "ready" || drainingRef.current) return

    drainingRef.current = true
    void (async () => {
      try {
        while (mountedRef.current && loadStateRef.current === "ready") {
          const next = peekPendingPdfExcerpt(matchesItem)
          if (!next) break
          onBeforeApplyRef.current?.()
          const snippet = formatPdfExcerptSnippet(itemRef.current.key, next)
          const saved = await applyRef.current(snippet)
          if (!saved) break
          removePendingPdfExcerpt(next)
        }
      } finally {
        drainingRef.current = false
      }
    })()
  }, [queued, noteLoadState, item.key, item.attachments, activeTargetKey])
}

export type UseNoteSessionOptions = {
  item: LibraryItem
  focusedNoteKey?: string | null
  viewingAnnotations: boolean
  onResetTransientUi?: () => void
  onSelectNoteUi?: () => void
  onStartNewNoteUi?: () => void
  onPaperResetUi?: () => void
  queue?: NoteSaveQueue
  debounceMs?: number
}

export function useNoteSession({
  item,
  focusedNoteKey,
  viewingAnnotations,
  onResetTransientUi,
  onSelectNoteUi,
  onStartNewNoteUi,
  onPaperResetUi,
  queue = noteSaveQueue,
  debounceMs = 700,
}: UseNoteSessionOptions) {
  const rawFocusedNoteKey = focusedNoteKey !== undefined ? focusedNoteKey : focusedChildKey.value

  const [activeNoteKey, setActiveNoteKey] = useState<string | null>(() => {
    const initialNote = resolveFocusedNote(item.notes, rawFocusedNoteKey) ?? item.notes[0] ?? null
    return initialNote?.key ?? null
  })
  const [creatingNew, setCreatingNew] = useState(false)

  const activeNote = useMemo(() => {
    if (creatingNew) return null
    if (activeNoteKey) {
      const found = item.notes.find((n) => n.key === activeNoteKey)
      if (found) return found
    }
    return item.notes[0] ?? null
  }, [item.notes, activeNoteKey, creatingNew])

  const [noteDraft, setNoteDraft] = useState(() => activeNote?.markdown ?? "")
  const [noteLoadState, setNoteLoadState] = useState<NoteLoadState>(() =>
    bridgeAvailable() && activeNote && activeNote.markdown === undefined ? "loading" : "ready",
  )
  const [noteLoadError, setNoteLoadError] = useState<string | null>(null)
  const [loadAttempt, setLoadAttempt] = useState(0)
  const [autoSaveState, setAutoSaveState] = useState<AutoSaveState>("idle")

  const draftRef = useRef(noteDraft)
  draftRef.current = noteDraft
  const noteLoadStateRef = useRef<NoteLoadState>(noteLoadState)
  noteLoadStateRef.current = noteLoadState
  function setLoadStateSync(next: NoteLoadState, errorMessage: string | null = null): void {
    noteLoadStateRef.current = next
    setNoteLoadState(next)
    setNoteLoadError(next === "error" ? errorMessage : null)
  }
  const noteLoadSeqRef = useRef(0)
  const saveTimerRef = useRef<number>(0)
  const savedResetTimerRef = useRef<number>(0)
  const mountedRef = useRef(true)

  function clearSavedResetTimer(): void {
    window.clearTimeout(savedResetTimerRef.current)
    savedResetTimerRef.current = 0
  }

  function setAutoSaveStateImmediate(next: AutoSaveState): void {
    clearSavedResetTimer()
    setAutoSaveState(next)
  }

  function markAutoSaved(): void {
    clearSavedResetTimer()
    setAutoSaveState("saved")
    savedResetTimerRef.current = window.setTimeout(() => {
      savedResetTimerRef.current = 0
      if (!mountedRef.current) return
      setAutoSaveState((prev) => (prev === "saved" ? "idle" : prev))
    }, 1800)
  }
  const prevItemKeyRef = useRef(item.key)
  const lastCommittedRef = useRef<string>(activeNote?.markdown ?? "")
  const activeTargetRef = useRef<NoteSessionTarget>({
    itemKey: item.key,
    noteKey: activeNote?.key ?? null,
    logicalId: activeNote?.key ?? createDraftTargetId(),
  })
  const [sessionKey, setSessionKey] = useState<string>(() => formatSessionKey(activeTargetRef.current))

  function setActiveTarget(next: NoteSessionTarget): void {
    activeTargetRef.current = next
    const nextSessionKey = formatSessionKey(next)
    setSessionKey((prev) => (prev === nextSessionKey ? prev : nextSessionKey))
  }

  function isTargetActive(targetItemKey: string, logicalId: string): boolean {
    return (
      mountedRef.current &&
      activeTargetRef.current.itemKey === targetItemKey &&
      activeTargetRef.current.logicalId === logicalId
    )
  }

  function commitNote(
    targetItemKey: string,
    targetNoteKey: string | null,
    logicalId: string,
    markdown: string,
  ): void {
    const resolvedKey = queue.resolveNoteKey(targetItemKey, logicalId) ?? targetNoteKey
    if (!resolvedKey && !markdown.trim()) return
    const currentlyActive = isTargetActive(targetItemKey, logicalId)
    if (currentlyActive && markdown === lastCommittedRef.current) return
    if (currentlyActive) {
      setAutoSaveStateImmediate("saving")
    }
    void queue
      .enqueue({
        itemKey: targetItemKey,
        logicalId,
        noteKey: resolvedKey,
        markdown,
      })
      .then((outcome) => {
        if (!isTargetActive(targetItemKey, logicalId)) return
        if (outcome.ok) {
          if (outcome.skipped) {
            if (!queue.hasPending(targetItemKey, logicalId)) {
              setAutoSaveStateImmediate("idle")
            }
            return
          }
          if (outcome.savedKey) {
            setActiveTarget({
              itemKey: targetItemKey,
              noteKey: outcome.savedKey,
              logicalId,
            })
            setCreatingNew(false)
            setActiveNoteKey(outcome.savedKey)
          }
          lastCommittedRef.current = outcome.markdown
          if (!queue.hasPending(targetItemKey, logicalId) && draftRef.current === outcome.markdown) {
            markAutoSaved()
          }
        } else {
          setAutoSaveStateImmediate("idle")
        }
      })
  }

  function flushCurrentTarget(): void {
    window.clearTimeout(saveTimerRef.current)
    if (noteLoadStateRef.current !== "ready") return
    const draft = draftRef.current
    if (draft === lastCommittedRef.current) return
    const { itemKey: targetItemKey, noteKey: targetNoteKey, logicalId } = activeTargetRef.current
    commitNote(targetItemKey, targetNoteKey, logicalId, draft)
  }

  function scheduleSave(nextMarkdown: string): void {
    if (noteLoadStateRef.current !== "ready") return
    draftRef.current = nextMarkdown
    setNoteDraft(nextMarkdown)
    window.clearTimeout(saveTimerRef.current)
    const { itemKey: snapItem, noteKey: snapNote, logicalId: snapLogicalId } = activeTargetRef.current
    saveTimerRef.current = window.setTimeout(() => {
      commitNote(snapItem, snapNote, snapLogicalId, nextMarkdown)
    }, debounceMs)
  }

  function switchToNote(note: Note): void {
    flushCurrentTarget()
    onSelectNoteUi?.()
    setCreatingNew(false)
    setActiveNoteKey(note.key)
    setActiveTarget({ itemKey: item.key, noteKey: note.key, logicalId: note.key })
    if (typeof note.markdown === "string") {
      lastCommittedRef.current = note.markdown
      draftRef.current = note.markdown
      setNoteDraft(note.markdown)
      setLoadStateSync("ready")
    } else {
      lastCommittedRef.current = ""
      draftRef.current = ""
      setNoteDraft("")
      setLoadStateSync(bridgeAvailable() ? "loading" : "ready")
    }
    setAutoSaveStateImmediate("idle")
    onResetTransientUi?.()
  }

  function selectNotePill(note: Note): void {
    if (!viewingAnnotations && activeNote?.key === note.key && !creatingNew) return
    switchToNote(note)
  }

  function startNewNote(): void {
    flushCurrentTarget()
    noteLoadSeqRef.current += 1
    onStartNewNoteUi?.()
    setCreatingNew(true)
    setActiveNoteKey(null)
    setActiveTarget({ itemKey: item.key, noteKey: null, logicalId: createDraftTargetId() })
    lastCommittedRef.current = ""
    draftRef.current = ""
    setNoteDraft("")
    setLoadStateSync("ready")
    setAutoSaveStateImmediate("idle")
    onResetTransientUi?.()
  }

  function retryLoad(): void {
    if (creatingNew || !activeNote?.key) return
    if (noteLoadStateRef.current === "loading") return
    if (typeof activeNote.markdown === "string") {
      lastCommittedRef.current = activeNote.markdown
      draftRef.current = activeNote.markdown
      setNoteDraft(activeNote.markdown)
      setLoadStateSync("ready")
      return
    }
    setLoadStateSync("loading")
    setLoadAttempt((attempt) => attempt + 1)
  }

  async function applyExcerptToActiveNote(snippet: string): Promise<Note | null> {
    if (noteLoadStateRef.current !== "ready") return null
    const baseForAppend = draftRef.current
    const nextMarkdown = formatAppendedExcerpt(baseForAppend, snippet)
    if (!nextMarkdown) return null

    const snapTarget = { ...activeTargetRef.current }
    const targetNoteKey = queue.resolveNoteKey(snapTarget.itemKey, snapTarget.logicalId) ?? snapTarget.noteKey

    window.clearTimeout(saveTimerRef.current)
    draftRef.current = nextMarkdown
    setNoteDraft(nextMarkdown)
    setAutoSaveStateImmediate("saving")

    const outcome = await queue.enqueue({
      itemKey: snapTarget.itemKey,
      logicalId: snapTarget.logicalId,
      noteKey: targetNoteKey,
      markdown: nextMarkdown,
    })

    const rollbackIfUntouched = () => {
      if (!isTargetActive(snapTarget.itemKey, snapTarget.logicalId)) return
      if (draftRef.current === nextMarkdown) {
        draftRef.current = baseForAppend
        setNoteDraft(baseForAppend)
      }
      if (!queue.hasPending(snapTarget.itemKey, snapTarget.logicalId)) {
        setAutoSaveStateImmediate("idle")
      }
    }

    if (!outcome.ok || outcome.skipped) {
      rollbackIfUntouched()
      return null
    }

    let savedNote = outcome.note
    if (!savedNote) {
      if (!bridgeAvailable()) {
        savedNote = saveLocalNoteFallback(
          snapTarget.itemKey,
          outcome.savedKey ?? targetNoteKey,
          outcome.markdown,
        )
      } else {
        showEditToast(t("noteMissingKey"), undefined, 3600)
        rollbackIfUntouched()
        return null
      }
    }

    if (!savedNote) {
      rollbackIfUntouched()
      return null
    }

    if (isTargetActive(snapTarget.itemKey, snapTarget.logicalId)) {
      setCreatingNew(false)
      setActiveNoteKey(savedNote.key)
      setActiveTarget({
        itemKey: snapTarget.itemKey,
        noteKey: savedNote.key,
        logicalId: snapTarget.logicalId,
      })
      lastCommittedRef.current = outcome.markdown
      if (!queue.hasPending(snapTarget.itemKey, snapTarget.logicalId) && draftRef.current === outcome.markdown) {
        markAutoSaved()
      }
    }
    return savedNote
  }

  async function removeActiveNote(): Promise<void> {
    if (!activeNote) return
    const deletedKey = activeNote.key
    const deletedItemKey = item.key
    const deletedLogicalId =
      activeTargetRef.current.itemKey === deletedItemKey && activeTargetRef.current.noteKey === deletedKey
        ? activeTargetRef.current.logicalId
        : deletedKey
    const confirmed = await requestConfirm({
      title: t("deleteNoteTitle"),
      message: t("confirmDeleteNotePrompt"),
      confirmLabel: t("deleteNoteTitle"),
      danger: true,
    })
    if (!confirmed) return
    window.clearTimeout(saveTimerRef.current)
    await queue.cancelAndDrainTarget(deletedItemKey, {
      logicalId: deletedLogicalId,
      noteKey: deletedKey,
    })
    await deleteNote(deletedItemKey, deletedKey)
    if (!mountedRef.current || activeTargetRef.current.itemKey !== deletedItemKey) return
    const freshItem = itemsSignal.value.find((entry) => entry.key === deletedItemKey)
    const remaining = (freshItem?.notes ?? item.notes).filter((n) => n.key !== deletedKey)
    const next = remaining[0] ?? null
    setCreatingNew(false)
    setActiveNoteKey(next?.key ?? null)
    setActiveTarget({
      itemKey: deletedItemKey,
      noteKey: next?.key ?? null,
      logicalId: next?.key ?? createDraftTargetId(),
    })
    if (next && typeof next.markdown === "string") {
      lastCommittedRef.current = next.markdown
      draftRef.current = next.markdown
      setNoteDraft(next.markdown)
      setLoadStateSync("ready")
    } else {
      lastCommittedRef.current = ""
      draftRef.current = ""
      setNoteDraft("")
      setLoadStateSync(next && bridgeAvailable() ? "loading" : "ready")
    }
    setAutoSaveStateImmediate("idle")
    onResetTransientUi?.()
  }

  // Flush dirty draft and reset when switching papers
  useEffect(() => {
    if (prevItemKeyRef.current === item.key) return
    flushCurrentTarget()
    window.clearTimeout(saveTimerRef.current)
    prevItemKeyRef.current = item.key
    noteLoadSeqRef.current += 1
    const nextNote = resolveFocusedNote(item.notes, rawFocusedNoteKey) ?? item.notes[0] ?? null
    onPaperResetUi?.()
    setCreatingNew(false)
    setActiveNoteKey(nextNote?.key ?? null)
    setActiveTarget({
      itemKey: item.key,
      noteKey: nextNote?.key ?? null,
      logicalId: nextNote?.key ?? createDraftTargetId(),
    })
    const initialBody = nextNote?.markdown ?? ""
    lastCommittedRef.current = initialBody
    draftRef.current = initialBody
    setNoteDraft(initialBody)
    setLoadStateSync(bridgeAvailable() && nextNote && nextNote.markdown === undefined ? "loading" : "ready")
    setAutoSaveStateImmediate("idle")
    onResetTransientUi?.()
  }, [item.key])

  // Select a note targeted by focusedChildKey on initial mount or deep-link updates
  useEffect(() => {
    const matched = resolveFocusedNote(item.notes, rawFocusedNoteKey)
    if (!matched) return
    const alreadyShowing =
      !viewingAnnotations &&
      !creatingNew &&
      activeTargetRef.current.itemKey === item.key &&
      activeTargetRef.current.noteKey === matched.key
    if (!alreadyShowing) {
      switchToNote(matched)
    }
    if (
      focusedChildKey.value === matched.key &&
      !item.attachments.some((attachment) => attachment.key === matched.key)
    ) {
      focusedChildKey.value = null
    }
  }, [item.key, item.notes, item.attachments, rawFocusedNoteKey])

  // Sync when switching notes or external sync updates markdown; lazy-load body via notes.get when omitted
  useEffect(() => {
    if (creatingNew) {
      setLoadStateSync("ready")
      return
    }
    const resolvedKey = activeNote?.key ?? null
    if (!resolvedKey) {
      setLoadStateSync("ready")
      return
    }
    const hasLoadedMarkdown = typeof activeNote?.markdown === "string"
    if (!hasLoadedMarkdown && bridgeAvailable()) {
      const seq = (noteLoadSeqRef.current += 1)
      setActiveTarget({ itemKey: item.key, noteKey: resolvedKey, logicalId: resolvedKey })
      lastCommittedRef.current = ""
      draftRef.current = ""
      setNoteDraft("")
      setLoadStateSync("loading")
      setAutoSaveStateImmediate("idle")
      onResetTransientUi?.()
      void loadNoteBody(item.key, resolvedKey)
        .then((loaded) => {
          if (!mountedRef.current || noteLoadSeqRef.current !== seq) return
          if (activeTargetRef.current.itemKey !== item.key || activeTargetRef.current.noteKey !== resolvedKey) return
          if (!loaded || typeof loaded.markdown !== "string") {
            const message = t("operationFailed")
            setLoadStateSync("error", message)
            showEditToast(message, undefined, 3200)
            return
          }
          const fullBody = loaded.markdown
          lastCommittedRef.current = fullBody
          draftRef.current = fullBody
          setNoteDraft(fullBody)
          setLoadStateSync("ready")
        })
        .catch((error) => {
          if (!mountedRef.current || noteLoadSeqRef.current !== seq) return
          if (activeTargetRef.current.itemKey !== item.key || activeTargetRef.current.noteKey !== resolvedKey) return
          const message = error instanceof Error && error.message.trim() ? error.message : t("operationFailed")
          setLoadStateSync("error", message)
          showEditToast(message, undefined, 3200)
        })
      return
    }

    const incoming = activeNote?.markdown ?? ""
    setLoadStateSync("ready")
    if (activeTargetRef.current.itemKey === item.key && activeTargetRef.current.noteKey !== resolvedKey) {
      if (queue.resolveNoteKey(item.key, activeTargetRef.current.logicalId) === resolvedKey) {
        setActiveTarget({
          itemKey: item.key,
          noteKey: resolvedKey,
          logicalId: activeTargetRef.current.logicalId,
        })
        return
      }
      setActiveTarget({ itemKey: item.key, noteKey: resolvedKey, logicalId: resolvedKey })
      lastCommittedRef.current = incoming
      draftRef.current = incoming
      setNoteDraft(incoming)
      setAutoSaveStateImmediate("idle")
      onResetTransientUi?.()
      return
    }
    if (incoming !== lastCommittedRef.current && draftRef.current === lastCommittedRef.current) {
      lastCommittedRef.current = incoming
      draftRef.current = incoming
      setNoteDraft(incoming)
    }
  }, [item.key, activeNote?.key, activeNote?.markdown, creatingNew, loadAttempt])

  // Flush dirty draft before unmounting
  useEffect(() => {
    mountedRef.current = true
    return () => {
      mountedRef.current = false
      flushCurrentTarget()
      window.clearTimeout(saveTimerRef.current)
      clearSavedResetTimer()
    }
  }, [])

  return {
    sessionKey,
    activeNoteKey,
    creatingNew,
    setCreatingNew,
    activeNote,
    noteDraft,
    noteLoadState,
    noteLoadError,
    noteLoading: noteLoadState === "loading",
    autoSaveState,
    scheduleSave,
    flushNoteNow: flushCurrentTarget,
    selectNotePill,
    startNewNote,
    retryLoad,
    applyExcerptToActiveNote,
    removeActiveNote,
  }
}
