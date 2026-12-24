import { useEffect, useMemo, useRef, useState } from "preact/hooks"
import { bridgeAvailable } from "../bridge"
import { appendExcerptToNote, deleteNote, requestConfirm, showEditToast } from "../edit-state"
import { t } from "../i18n"
import { loadNoteBody } from "../load-library"
import { focusedChildKey } from "../state"
import type { LibraryItem, Note } from "../types"
import { createDraftTargetId, noteSaveQueue, type NoteSaveQueue } from "./noteSaveQueue"

export type AutoSaveState = "idle" | "saving" | "saved"

export type NoteSessionTarget = {
  itemKey: string
  noteKey: string | null
  logicalId: string
}

export function resolveFocusedNote(notes: Note[], key: string | null | undefined): Note | null {
  if (!key) return null
  return notes.find((note) => note.key === key) ?? null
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
  const [noteLoading, setNoteLoading] = useState(
    () => Boolean(bridgeAvailable() && activeNote && activeNote.markdown === undefined),
  )
  const [autoSaveState, setAutoSaveState] = useState<AutoSaveState>("idle")

  const draftRef = useRef(noteDraft)
  draftRef.current = noteDraft
  const noteLoadingRef = useRef(noteLoading)
  noteLoadingRef.current = noteLoading
  function setLoadingSync(next: boolean): void {
    noteLoadingRef.current = next
    setNoteLoading(next)
  }
  const noteLoadSeqRef = useRef(0)
  const saveTimerRef = useRef<number>(0)
  const mountedRef = useRef(true)
  const prevItemKeyRef = useRef(item.key)
  const lastCommittedRef = useRef<string>(activeNote?.markdown ?? "")
  const activeTargetRef = useRef<NoteSessionTarget>({
    itemKey: item.key,
    noteKey: activeNote?.key ?? null,
    logicalId: activeNote?.key ?? createDraftTargetId(),
  })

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
      setAutoSaveState("saving")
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
          if (outcome.savedKey) {
            activeTargetRef.current = {
              itemKey: targetItemKey,
              noteKey: outcome.savedKey,
              logicalId,
            }
            setCreatingNew(false)
            setActiveNoteKey(outcome.savedKey)
          }
          lastCommittedRef.current = outcome.markdown
          if (!queue.hasPending(targetItemKey, logicalId) && draftRef.current === outcome.markdown) {
            setAutoSaveState("saved")
            window.setTimeout(() => {
              if (!mountedRef.current) return
              setAutoSaveState((prev) => (prev === "saved" ? "idle" : prev))
            }, 1800)
          }
        } else {
          setAutoSaveState("idle")
        }
      })
  }

  function flushCurrentTarget(): void {
    window.clearTimeout(saveTimerRef.current)
    if (noteLoadingRef.current) return
    const draft = draftRef.current
    if (draft === lastCommittedRef.current) return
    const { itemKey: targetItemKey, noteKey: targetNoteKey, logicalId } = activeTargetRef.current
    commitNote(targetItemKey, targetNoteKey, logicalId, draft)
  }

  function scheduleSave(nextMarkdown: string): void {
    if (noteLoadingRef.current) return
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
    activeTargetRef.current = { itemKey: item.key, noteKey: note.key, logicalId: note.key }
    if (typeof note.markdown === "string") {
      lastCommittedRef.current = note.markdown
      draftRef.current = note.markdown
      setNoteDraft(note.markdown)
      setLoadingSync(false)
    } else {
      lastCommittedRef.current = ""
      draftRef.current = ""
      setNoteDraft("")
      setLoadingSync(bridgeAvailable())
    }
    setAutoSaveState("idle")
    onResetTransientUi?.()
  }

  function selectNotePill(note: Note): void {
    if (!viewingAnnotations && activeNote?.key === note.key && !creatingNew) return
    switchToNote(note)
  }

  function startNewNote(): void {
    flushCurrentTarget()
    onStartNewNoteUi?.()
    setCreatingNew(true)
    setActiveNoteKey(null)
    activeTargetRef.current = { itemKey: item.key, noteKey: null, logicalId: createDraftTargetId() }
    lastCommittedRef.current = ""
    draftRef.current = ""
    setNoteDraft("")
    setAutoSaveState("idle")
    onResetTransientUi?.()
  }

  async function applyExcerptToActiveNote(snippet: string): Promise<Note | null> {
    const baseForAppend = noteLoadingRef.current ? undefined : draftRef.current
    const snapTarget = { ...activeTargetRef.current }
    const targetNoteKey = queue.resolveNoteKey(snapTarget.itemKey, snapTarget.logicalId) ?? snapTarget.noteKey
    const saved = await appendExcerptToNote(snapTarget.itemKey, targetNoteKey, snippet, baseForAppend)
    if (saved && isTargetActive(snapTarget.itemKey, snapTarget.logicalId)) {
      window.clearTimeout(saveTimerRef.current)
      setCreatingNew(false)
      setActiveNoteKey(saved.key)
      activeTargetRef.current = {
        itemKey: snapTarget.itemKey,
        noteKey: saved.key,
        logicalId: snapTarget.logicalId,
      }
      const savedMarkdown = saved.markdown ?? ""
      lastCommittedRef.current = savedMarkdown
      draftRef.current = savedMarkdown
      setNoteDraft(savedMarkdown)
      setLoadingSync(false)
      setAutoSaveState("saved")
    }
    return saved
  }

  async function removeActiveNote(): Promise<void> {
    if (!activeNote) return
    const confirmed = await requestConfirm({
      title: t("deleteNoteTitle"),
      message: t("confirmDeleteNotePrompt"),
      confirmLabel: t("deleteNoteTitle"),
      danger: true,
    })
    if (!confirmed) return
    window.clearTimeout(saveTimerRef.current)
    const deletedKey = activeNote.key
    await deleteNote(item.key, deletedKey)
    if (!mountedRef.current || activeTargetRef.current.itemKey !== item.key) return
    const remaining = item.notes.filter((n) => n.key !== deletedKey)
    const next = remaining[0] ?? null
    setCreatingNew(false)
    setActiveNoteKey(next?.key ?? null)
    activeTargetRef.current = {
      itemKey: item.key,
      noteKey: next?.key ?? null,
      logicalId: next?.key ?? createDraftTargetId(),
    }
    if (next && typeof next.markdown === "string") {
      lastCommittedRef.current = next.markdown
      draftRef.current = next.markdown
      setNoteDraft(next.markdown)
      setLoadingSync(false)
    } else {
      lastCommittedRef.current = ""
      draftRef.current = ""
      setNoteDraft("")
      setLoadingSync(Boolean(next && bridgeAvailable()))
    }
    setAutoSaveState("idle")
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
    activeTargetRef.current = {
      itemKey: item.key,
      noteKey: nextNote?.key ?? null,
      logicalId: nextNote?.key ?? createDraftTargetId(),
    }
    const initialBody = nextNote?.markdown ?? ""
    lastCommittedRef.current = initialBody
    draftRef.current = initialBody
    setNoteDraft(initialBody)
    setLoadingSync(Boolean(bridgeAvailable() && nextNote && nextNote.markdown === undefined))
    setAutoSaveState("idle")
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
      setLoadingSync(false)
      return
    }
    const resolvedKey = activeNote?.key ?? null
    if (!resolvedKey) {
      setLoadingSync(false)
      return
    }
    const hasLoadedMarkdown = typeof activeNote?.markdown === "string"
    if (!hasLoadedMarkdown && bridgeAvailable()) {
      const seq = (noteLoadSeqRef.current += 1)
      activeTargetRef.current = { itemKey: item.key, noteKey: resolvedKey, logicalId: resolvedKey }
      lastCommittedRef.current = ""
      draftRef.current = ""
      setNoteDraft("")
      setLoadingSync(true)
      setAutoSaveState("idle")
      onResetTransientUi?.()
      void loadNoteBody(item.key, resolvedKey)
        .then((loaded) => {
          if (!mountedRef.current || noteLoadSeqRef.current !== seq) return
          if (activeTargetRef.current.itemKey !== item.key || activeTargetRef.current.noteKey !== resolvedKey) return
          const fullBody = loaded?.markdown ?? ""
          lastCommittedRef.current = fullBody
          draftRef.current = fullBody
          setNoteDraft(fullBody)
          setLoadingSync(false)
        })
        .catch((error) => {
          if (!mountedRef.current || noteLoadSeqRef.current !== seq) return
          setLoadingSync(false)
          showEditToast(error instanceof Error ? error.message : t("operationFailed"), undefined, 3200)
        })
      return
    }

    const incoming = activeNote?.markdown ?? ""
    setLoadingSync(false)
    if (activeTargetRef.current.itemKey === item.key && activeTargetRef.current.noteKey !== resolvedKey) {
      if (queue.resolveNoteKey(item.key, activeTargetRef.current.logicalId) === resolvedKey) {
        activeTargetRef.current = {
          itemKey: item.key,
          noteKey: resolvedKey,
          logicalId: activeTargetRef.current.logicalId,
        }
        return
      }
      activeTargetRef.current = { itemKey: item.key, noteKey: resolvedKey, logicalId: resolvedKey }
      lastCommittedRef.current = incoming
      draftRef.current = incoming
      setNoteDraft(incoming)
      setAutoSaveState("idle")
      onResetTransientUi?.()
      return
    }
    if (incoming !== lastCommittedRef.current && draftRef.current === lastCommittedRef.current) {
      lastCommittedRef.current = incoming
      draftRef.current = incoming
      setNoteDraft(incoming)
    }
  }, [item.key, activeNote?.key, activeNote?.markdown, creatingNew])

  // Flush dirty draft before unmounting
  useEffect(() => {
    mountedRef.current = true
    return () => {
      mountedRef.current = false
      flushCurrentTarget()
      window.clearTimeout(saveTimerRef.current)
    }
  }, [])

  return {
    activeNoteKey,
    creatingNew,
    setCreatingNew,
    activeNote,
    noteDraft,
    noteLoading,
    autoSaveState,
    scheduleSave,
    flushNoteNow: flushCurrentTarget,
    selectNotePill,
    startNewNote,
    applyExcerptToActiveNote,
    removeActiveNote,
  }
}
