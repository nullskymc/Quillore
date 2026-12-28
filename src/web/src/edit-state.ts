import { batch, computed, signal, type Signal } from "@preact/signals"
import { BridgeCallError, bridgeAvailable, callBridge } from "./bridge"
import { closeContextMenu } from "./components/ContextMenu"
import { intlLocale, t } from "./i18n"
import { isVirtualCollection } from "./library"
import { collectionsSignal, itemsSignal } from "./library-data"
import { announcePolite } from "./live-announcer"
import { applyLibraryDelta, loadNoteBody, notePreviewFromMarkdown } from "./load-library"
import { createDraftTargetId, noteSaveQueue, type NoteSaveOutcome } from "./lib/noteSaveQueue"
import { clearDeskSelection, deskActiveKey, focusChild, selectCollection, selectedCollectionKey, selectedTags, studioItemKey } from "./state"
import type { Attachment, Collection, LibraryItem, Note, ReadStatus } from "./types"

export const itemDragType = "application/x-quillore-item"
export const itemsDragType = "application/x-quillore-items"

export type EditToastState = {
  id: number
  message: string
  undo?: () => void
}

export const MAX_VISIBLE_TOASTS = 3

export const editToasts = signal<EditToastState[]>([])
export const editToast = computed<EditToastState | null>(() => {
  const list = editToasts.value
  return list.length > 0 ? (list[list.length - 1] ?? null) : null
})
export const activeUndoToast = computed<EditToastState | null>(() => {
  const list = editToasts.value
  for (let i = list.length - 1; i >= 0; i -= 1) {
    if (list[i]?.undo) return list[i]!
  }
  return null
})

type CollectionDrop = {
  key: string
  move: boolean
}

export const collectionDrop = signal<CollectionDrop | null>(null)
export const activeDragItemKeys = signal<string[]>([])
export const activeDragItemKeySet = computed<Set<string>>(() => new Set(activeDragItemKeys.value))

type CollectionModalState =
  | { mode: "create"; parentKey: string | null }
  | { mode: "rename"; collection: Collection }
  | null

export type ConfirmDialogOptions = {
  title: string
  message: string
  confirmLabel?: string
  cancelLabel?: string
  danger?: boolean
}

export type ConfirmDialogState = ConfirmDialogOptions & {
  id: number
}

export const addItemModalOpen = signal(false)
export const addItemDefaultCollection = signal<string | null>(null)
export const editItemTarget = signal<LibraryItem | null>(null)
export const collectionModalState = signal<CollectionModalState>(null)
export const tagModalState = signal<{ mode: "rename" | "merge"; tag: string } | null>(null)
export const batchTagModalKeys = signal<string[] | null>(null)
export const confirmDialogState = signal<ConfirmDialogState | null>(null)
export const lastEditError = signal<string | null>(null)

export const pendingPurgeKeys = signal<ReadonlySet<string>>(new Set())
export const pendingAttachFileItemKeys = signal<ReadonlySet<string>>(new Set())
export const pendingAttachPdfItemKeys = signal<ReadonlySet<string>>(new Set())

function addPendingKeys(sig: Signal<ReadonlySet<string>>, keys: Iterable<string>): void {
  const next = new Set(sig.value)
  let changed = false
  for (const key of keys) {
    if (!next.has(key)) {
      next.add(key)
      changed = true
    }
  }
  if (changed) sig.value = next
}

function removePendingKeys(sig: Signal<ReadonlySet<string>>, keys: Iterable<string>): void {
  const next = new Set(sig.value)
  let changed = false
  for (const key of keys) {
    if (next.delete(key)) changed = true
  }
  if (changed) sig.value = next
}

export function isPurgePending(itemKeys: Iterable<string>): boolean {
  const pending = pendingPurgeKeys.value
  if (pending.size === 0) return false
  for (const key of itemKeys) {
    if (pending.has(key)) return true
  }
  return false
}

export function isAttachFilePending(itemKey: string): boolean {
  return pendingAttachFileItemKeys.value.has(itemKey)
}

export function isAttachPdfPending(itemKey: string): boolean {
  return pendingAttachPdfItemKeys.value.has(itemKey)
}

export const editModalOpen = computed(
  () =>
    addItemModalOpen.value ||
    editItemTarget.value !== null ||
    collectionModalState.value !== null ||
    tagModalState.value !== null ||
    batchTagModalKeys.value !== null ||
    confirmDialogState.value !== null,
)

export function anyEditModalOpen(): boolean {
  return editModalOpen.value
}

function realCollectionOrNull(key?: string | null): string | null {
  if (!key || isVirtualCollection(key)) return null
  return collectionsSignal.value.some((collection) => collection.key === key) ? key : null
}

export function openAddItemModal(defaultCollectionKey?: string | null): void {
  closeContextMenu()
  lastEditError.value = null
  const candidate = defaultCollectionKey === undefined ? selectedCollectionKey.value : defaultCollectionKey
  addItemDefaultCollection.value = realCollectionOrNull(candidate)
  addItemModalOpen.value = true
}

export function closeAddItemModal(): void {
  addItemModalOpen.value = false
  lastEditError.value = null
}

export function openEditItemModal(item: LibraryItem): void {
  closeContextMenu()
  lastEditError.value = null
  editItemTarget.value = item
}

export function closeEditItemModal(): void {
  editItemTarget.value = null
  lastEditError.value = null
}

export function openCreateCollectionModal(parentKey: string | null = null): void {
  closeContextMenu()
  lastEditError.value = null
  collectionModalState.value = { mode: "create", parentKey: realCollectionOrNull(parentKey) }
}

export function openRenameCollectionModal(collection: Collection): void {
  closeContextMenu()
  lastEditError.value = null
  collectionModalState.value = { mode: "rename", collection }
}

export function closeCollectionModal(): void {
  collectionModalState.value = null
  lastEditError.value = null
}

export function openTagModal(mode: "rename" | "merge", tag: string): void {
  closeContextMenu()
  lastEditError.value = null
  tagModalState.value = { mode, tag }
}

export function closeTagModal(): void {
  tagModalState.value = null
  lastEditError.value = null
}

export function openBatchTagModal(itemKeys: string[]): void {
  const keys = [...new Set(itemKeys.filter(Boolean))]
  if (keys.length === 0) return
  closeContextMenu()
  lastEditError.value = null
  batchTagModalKeys.value = keys
}

export function closeBatchTagModal(): void {
  batchTagModalKeys.value = null
  lastEditError.value = null
}

let confirmDialogSeq = 0
let pendingConfirmResolver: ((confirmed: boolean) => void) | null = null

export function requestConfirm(options: ConfirmDialogOptions): Promise<boolean> {
  closeContextMenu()
  if (pendingConfirmResolver) {
    const previous = pendingConfirmResolver
    pendingConfirmResolver = null
    previous(false)
  }
  const id = ++confirmDialogSeq
  const promise = new Promise<boolean>((resolve) => {
    pendingConfirmResolver = resolve
  })
  confirmDialogState.value = { ...options, id }
  return promise
}

export function resolveConfirm(confirmed: boolean): void {
  const resolver = pendingConfirmResolver
  pendingConfirmResolver = null
  confirmDialogState.value = null
  if (resolver) {
    resolver(confirmed)
  }
}

type OrganizePatch = {
  addCollections?: string[]
  removeCollections?: string[]
  addTags?: string[]
  removeTags?: string[]
}

export type OptimisticSnapshot = {
  items: LibraryItem[]
  collections: Collection[]
  selectedCollectionKey: string
  selectedTags: string[]
  lastEditError: string | null
}

type OptimisticMutationOptions<TResult, TValue = void> = {
  applyOptimistic: (snapshot: OptimisticSnapshot) => void
  runBridge: () => Promise<TResult>
  extractDelta?: (result: TResult) => unknown
  onSuccess?: (result: TResult) => TValue
  rollback?: (snapshot: OptimisticSnapshot) => void
  offlineValue?: TValue
  onErrorValue?: TValue
  recordLastEditError?: boolean
}

function captureOptimisticSnapshot(): OptimisticSnapshot {
  return {
    items: itemsSignal.value,
    collections: collectionsSignal.value,
    selectedCollectionKey: selectedCollectionKey.value,
    selectedTags: selectedTags.value,
    lastEditError: lastEditError.value,
  }
}

function restoreItemsSlice(
  snapshotItems: LibraryItem[],
  keys: Iterable<string>,
  merge: (current: LibraryItem, previous: LibraryItem) => LibraryItem,
): void {
  const keySet = new Set(keys)
  if (keySet.size === 0) return
  const previousByKey = new Map<string, LibraryItem>()
  for (const item of snapshotItems) {
    if (keySet.has(item.key)) previousByKey.set(item.key, item)
  }
  if (previousByKey.size === 0) return
  itemsSignal.value = itemsSignal.value.map((current) => {
    const previous = previousByKey.get(current.key)
    return previous ? merge(current, previous) : current
  })
}

function restoreDeletedItems(snapshotItems: LibraryItem[], removedKeys: Set<string>): void {
  const currentByKey = new Map(itemsSignal.value.map((item) => [item.key, item]))
  const restored: LibraryItem[] = []
  const seen = new Set<string>()
  for (const previous of snapshotItems) {
    const current = currentByKey.get(previous.key)
    if (current) {
      restored.push(current)
      seen.add(previous.key)
    } else if (removedKeys.has(previous.key)) {
      restored.push(previous)
      seen.add(previous.key)
    }
  }
  for (const current of itemsSignal.value) {
    if (!seen.has(current.key)) restored.push(current)
  }
  itemsSignal.value = restored
}

function restoreDeletedCollections(snapshotCollections: Collection[], removedKeys: Set<string>): void {
  const currentByKey = new Map(collectionsSignal.value.map((col) => [col.key, col]))
  const restored: Collection[] = []
  const seen = new Set<string>()
  for (const previous of snapshotCollections) {
    const current = currentByKey.get(previous.key)
    if (current) {
      restored.push(current)
      seen.add(previous.key)
    } else if (removedKeys.has(previous.key)) {
      restored.push(previous)
      seen.add(previous.key)
    }
  }
  for (const current of collectionsSignal.value) {
    if (!seen.has(current.key)) restored.push(current)
  }
  collectionsSignal.value = restored
}

export async function runOptimisticMutation<TResult, TValue = void>(
  options: OptimisticMutationOptions<TResult, TValue>,
): Promise<TValue> {
  const snapshot = captureOptimisticSnapshot()
  const undoIdBefore = activeUndoToast.peek()?.id ?? null
  batch(() => {
    if (options.recordLastEditError) {
      lastEditError.value = null
    }
    options.applyOptimistic(snapshot)
  })
  const undoIdAfter = activeUndoToast.peek()?.id ?? null
  const mutationUndoToastId = undoIdAfter !== null && undoIdAfter !== undoIdBefore ? undoIdAfter : null
  if (!bridgeAvailable()) {
    return options.offlineValue as TValue
  }
  try {
    const result = await options.runBridge()
    const delta = options.extractDelta
      ? options.extractDelta(result)
      : (result as { delta?: unknown } | null | undefined)?.delta
    if (delta !== undefined && delta !== null) {
      applyLibraryDelta(delta)
    }
    if (options.onSuccess) {
      return options.onSuccess(result)
    }
    return options.offlineValue as TValue
  } catch (error) {
    const message = errorText(error)
    batch(() => {
      if (options.rollback) {
        options.rollback(snapshot)
      } else {
        itemsSignal.value = snapshot.items
        collectionsSignal.value = snapshot.collections
        selectedCollectionKey.value = snapshot.selectedCollectionKey
        selectedTags.value = snapshot.selectedTags
      }
      lastEditError.value = options.recordLastEditError ? message : snapshot.lastEditError
    })
    if (mutationUndoToastId !== null) {
      dismissEditToast(mutationUndoToastId)
    }
    showEditToast(message, undefined, 3600)
    return options.onErrorValue as TValue
  }
}

export function formatAppendedExcerpt(baseMarkdown: string, snippet: string): string | null {
  const clean = snippet.trim()
  if (!clean) return null
  return baseMarkdown.trimEnd() ? `${baseMarkdown.trimEnd()}\n\n${clean}` : `${clean}\n`
}

export function saveLocalNoteFallback(
  itemKey: string,
  targetNoteKey: string | null,
  markdown: string,
): Note | null {
  const item = itemsSignal.value.find((entry) => entry.key === itemKey)
  if (!item) return null
  const existing = targetNoteKey ? item.notes.find((note) => note.key === targetNoteKey) ?? null : null
  const nextNote: Note = {
    key: existing?.key ?? targetNoteKey ?? localNoteKey(),
    title: noteTitle(markdown),
    markdown,
    preview: notePreviewFromMarkdown(markdown),
    updatedAt: today(),
  }
  writeNote(item, existing?.key ?? null, nextNote)
  return nextNote
}

/**
 * Appends a PDF excerpt or figure snippet to a note. `targetNoteKey` names the
 * note; null creates a new one. `baseMarkdown` is the editor's current text for
 * that target, so keystrokes that have not been auto-saved yet are kept.
 */
export async function appendExcerptToNote(
  itemKey: string,
  targetNoteKey: string | null,
  snippet: string,
  baseMarkdown?: string,
): Promise<Note | null> {
  const clean = snippet.trim()
  if (!clean) return null
  const item = itemsSignal.value.find((entry) => entry.key === itemKey)
  if (!item) return null

  const existing = targetNoteKey ? item.notes.find((note) => note.key === targetNoteKey) ?? null : null
  let baseBody = baseMarkdown ?? existing?.markdown
  if (baseBody === undefined && existing && bridgeAvailable()) {
    try {
      const loaded = await loadNoteBody(itemKey, existing.key)
      if (!loaded || typeof loaded.markdown !== "string") {
        throw new BridgeCallError(t("operationFailed"))
      }
      baseBody = loaded.markdown
    } catch (error) {
      showEditToast(errorText(error), undefined, 3600)
      return null
    }
  }
  const nextMarkdown = formatAppendedExcerpt(baseBody ?? "", clean)
  if (!nextMarkdown) return null

  const tempKey = existing?.key ?? localNoteKey()
  const optimisticNote: Note = {
    key: tempKey,
    title: noteTitle(nextMarkdown),
    markdown: nextMarkdown,
    preview: notePreviewFromMarkdown(nextMarkdown),
    updatedAt: today(),
  }

  const resolvedNoteKey = existing?.key ?? null
  const logicalId = resolvedNoteKey ?? createDraftTargetId()

  const rollbackNote = (snapshot: OptimisticSnapshot) => {
    restoreItemsSlice(snapshot.items, [itemKey], (current) => {
      if (existing) {
        const hasExisting = current.notes.some((note) => note.key === existing.key)
        return {
          ...current,
          notes: hasExisting
            ? current.notes.map((note) => (note.key === existing.key ? existing : note))
            : [...current.notes, existing],
        }
      }
      return {
        ...current,
        notes: current.notes.filter((note) => note.key !== tempKey),
      }
    })
  }

  let capturedSnapshot: OptimisticSnapshot | null = null

  return runOptimisticMutation<NoteSaveOutcome, Note | null>({
    applyOptimistic: (snapshot) => {
      capturedSnapshot = snapshot
      const current = itemsSignal.value.find((entry) => entry.key === itemKey) ?? item
      writeNote(current, existing?.key ?? null, optimisticNote)
    },
    offlineValue: optimisticNote,
    runBridge: async () => {
      const outcome = await noteSaveQueue.enqueue({
        itemKey,
        logicalId,
        noteKey: resolvedNoteKey,
        markdown: nextMarkdown,
      })
      if (!outcome.ok) {
        throw outcome.error
      }
      if (!outcome.skipped && !outcome.note) {
        throw new BridgeCallError(t("noteMissingKey"))
      }
      return outcome
    },
    onSuccess: (outcome) => {
      if (!outcome.ok || outcome.skipped || !outcome.note) {
        if (capturedSnapshot) {
          rollbackNote(capturedSnapshot)
        }
        return null
      }
      const fresh = itemsSignal.value.find((entry) => entry.key === itemKey) ?? item
      reconcileNote(fresh, tempKey, outcome.note)
      return outcome.note
    },
    rollback: rollbackNote,
    onErrorValue: null,
  })
}

export const DEFAULT_TOAST_DURATION_MS = 2000

type ToastTimerEntry = {
  timer?: ReturnType<typeof globalThis.setTimeout>
  remainingMs: number
  startedAt: number
  paused: boolean
}

let nextToastId = 0
const toastTimers = new Map<number, ToastTimerEntry>()

function clearToastTimerById(id: number): void {
  const entry = toastTimers.get(id)
  if (entry?.timer !== undefined) {
    globalThis.clearTimeout(entry.timer)
    entry.timer = undefined
  }
  toastTimers.delete(id)
}

function clearAllToastTimers(): void {
  for (const entry of toastTimers.values()) {
    if (entry.timer !== undefined) {
      globalThis.clearTimeout(entry.timer)
    }
  }
  toastTimers.clear()
}

function startToastTimerById(id: number, remainingMs: number): void {
  const existing = toastTimers.get(id)
  if (existing?.timer !== undefined) {
    globalThis.clearTimeout(existing.timer)
  }
  const delay = Math.max(0, remainingMs)
  const entry: ToastTimerEntry = {
    remainingMs: delay,
    startedAt: Date.now(),
    paused: false,
  }
  entry.timer = globalThis.setTimeout(() => {
    toastTimers.delete(id)
    editToasts.value = editToasts.value.filter((item) => item.id !== id)
  }, delay)
  toastTimers.set(id, entry)
}

export function dismissEditToast(id?: number): void {
  if (id === undefined) {
    clearAllToastTimers()
    if (editToasts.value.length > 0) {
      editToasts.value = []
    }
    return
  }
  clearToastTimerById(id)
  const current = editToasts.value
  if (current.some((item) => item.id === id)) {
    editToasts.value = current.filter((item) => item.id !== id)
  }
}

export function triggerEditToastUndo(id?: number): boolean {
  const target =
    id !== undefined
      ? editToasts.value.find((item) => item.id === id && Boolean(item.undo)) ?? null
      : activeUndoToast.value
  if (!target?.undo) return false
  const undo = target.undo
  dismissEditToast(target.id)
  undo()
  return true
}

export function pauseEditToast(id?: number): void {
  const targetId = id ?? editToast.value?.id
  if (targetId === undefined) return
  const entry = toastTimers.get(targetId)
  if (!entry || entry.paused || entry.timer === undefined) return
  globalThis.clearTimeout(entry.timer)
  entry.timer = undefined
  const elapsed = Date.now() - entry.startedAt
  entry.remainingMs = Math.max(0, entry.remainingMs - elapsed)
  entry.paused = true
}

export function resumeEditToast(id?: number): void {
  const targetId = id ?? editToast.value?.id
  if (targetId === undefined) return
  const entry = toastTimers.get(targetId)
  if (!entry || !entry.paused) return
  entry.paused = false
  if (entry.remainingMs <= 0) {
    dismissEditToast(targetId)
    return
  }
  startToastTimerById(targetId, entry.remainingMs)
}

export function showEditToast(message: string, undo?: () => void, duration?: number): void {
  nextToastId += 1
  const nextToast: EditToastState = undo ? { id: nextToastId, message, undo } : { id: nextToastId, message }
  let nextList = [...editToasts.value]

  if (undo) {
    for (const existing of nextList) {
      if (existing.undo) {
        clearToastTimerById(existing.id)
      }
    }
    nextList = nextList.filter((item) => !item.undo)
  }

  nextList.push(nextToast)

  while (nextList.length > MAX_VISIBLE_TOASTS) {
    const evictIdx = nextList.findIndex((item) => !item.undo)
    const idx = evictIdx >= 0 ? evictIdx : 0
    const [evicted] = nextList.splice(idx, 1)
    if (evicted) {
      clearToastTimerById(evicted.id)
    }
  }

  editToasts.value = nextList
  announcePolite(undo ? `${message} — ${t("undoShortcut")}` : message)

  if (!undo) {
    const effectiveDuration = duration ?? DEFAULT_TOAST_DURATION_MS
    startToastTimerById(nextToast.id, effectiveDuration)
  }
}

export function knownTags(): string[] {
  const tags = new Set<string>()
  for (const item of itemsSignal.value) {
    for (const tag of item.tags) tags.add(tag)
  }
  return [...tags].sort((left, right) => left.localeCompare(right, intlLocale()))
}

export function canDropOnCollection(key: string): boolean {
  return !isVirtualCollection(key) && collectionsSignal.value.some((collection) => collection.key === key)
}

export function canMoveToCollection(collectionKey: string, move: boolean): boolean {
  const source = selectedCollectionKey.value
  return move && canDropOnCollection(source) && canDropOnCollection(collectionKey) && source !== collectionKey
}

export function dragCarriesItem(transfer: DataTransfer | null): boolean {
  if (!transfer) return false
  const types = Array.from(transfer.types)
  return types.includes(itemsDragType) || types.includes(itemDragType)
}

export function resolveDraggedItemKeys(
  itemKey: string,
  visibleSelectedKeys: readonly string[],
  selectedKeySet: ReadonlySet<string>,
): string[] {
  const nonTrashedKeys = new Set<string>()
  for (const item of itemsSignal.value) {
    if (item.trashedAt == null) nonTrashedKeys.add(item.key)
  }
  if (!itemKey || !nonTrashedKeys.has(itemKey)) return []
  if (!selectedKeySet.has(itemKey)) return [itemKey]

  const result: string[] = []
  const seen = new Set<string>()
  for (const key of visibleSelectedKeys) {
    if (!seen.has(key) && nonTrashedKeys.has(key)) {
      seen.add(key)
      result.push(key)
    }
  }
  if (!seen.has(itemKey)) {
    result.push(itemKey)
  }
  return result
}

export function readDraggedItemKeys(transfer: DataTransfer | null): string[] {
  if (!transfer) return []
  const rawMulti = transfer.getData(itemsDragType)
  if (rawMulti) {
    try {
      const parsed: unknown = JSON.parse(rawMulti)
      if (Array.isArray(parsed)) {
        const seen = new Set<string>()
        const keys: string[] = []
        for (const entry of parsed) {
          if (typeof entry === "string" && entry && !seen.has(entry)) {
            seen.add(entry)
            keys.push(entry)
          }
        }
        if (keys.length > 0) return keys
      }
    } catch {
      // Fall back to single-item MIME payload when JSON parsing fails.
    }
  }
  const single = transfer.getData(itemDragType)
  return single ? [single] : []
}

let activeDragPreviewEl: HTMLElement | null = null
let activeDragPreviewCleanup: (() => void) | null = null

function clearDragPreview(): void {
  if (activeDragPreviewCleanup) {
    activeDragPreviewCleanup()
    activeDragPreviewCleanup = null
  }
  if (activeDragPreviewEl) {
    activeDragPreviewEl.remove()
    activeDragPreviewEl = null
  }
}

export function startPaperDrag(
  event: DragEvent,
  item: LibraryItem,
  visibleSelectedKeys: readonly string[],
  selectedKeySet: ReadonlySet<string>,
): string[] {
  if (item.trashedAt != null || !event.dataTransfer) return []
  const keys = resolveDraggedItemKeys(item.key, visibleSelectedKeys, selectedKeySet)
  if (keys.length === 0) return []

  clearDragPreview()

  event.dataTransfer.setData(itemsDragType, JSON.stringify(keys))
  event.dataTransfer.setData(itemDragType, item.key)
  event.dataTransfer.effectAllowed = "copyMove"
  activeDragItemKeys.value = keys

  if (typeof document !== "undefined" && document.body && typeof event.dataTransfer.setDragImage === "function") {
    const badge = document.createElement("div")
    badge.className = keys.length > 1 ? "drag-preview-badge multi" : "drag-preview-badge"
    badge.textContent = keys.length > 1 ? t("dragPapersCount", keys.length) : (item.title.trim() || t("paperFallback"))
    document.body.appendChild(badge)
    activeDragPreviewEl = badge
    event.dataTransfer.setDragImage(badge, 16, 16)

    const removeBadge = () => {
      if (activeDragPreviewEl === badge) {
        activeDragPreviewEl = null
      }
      activeDragPreviewCleanup = null
      badge.remove()
    }
    if (typeof globalThis.requestAnimationFrame === "function") {
      const frameId = globalThis.requestAnimationFrame(removeBadge)
      activeDragPreviewCleanup = () => globalThis.cancelAnimationFrame(frameId)
    } else {
      const timerId = globalThis.setTimeout(removeBadge, 0)
      activeDragPreviewCleanup = () => globalThis.clearTimeout(timerId)
    }
  }

  return keys
}

export function endPaperDrag(): void {
  clearDragPreview()
  if (collectionDrop.value !== null) collectionDrop.value = null
  if (activeDragItemKeys.value.length > 0) activeDragItemKeys.value = []
}

export async function deleteNote(itemKey: string, noteKey: string): Promise<void> {
  const item = itemsSignal.value.find((entry) => entry.key === itemKey)
  if (!item) return
  const removed = item.notes.find((note) => note.key === noteKey)
  if (!removed) return
  await runOptimisticMutation<{ delta?: unknown }>({
    applyOptimistic: () => {
      replaceItem(itemKey, { ...item, notes: item.notes.filter((note) => note.key !== noteKey) })
    },
    runBridge: async () => (await callBridge("notes.delete", { noteKey }, 20000)) as { delta?: unknown },
    rollback: (snapshot) => {
      restoreItemsSlice(snapshot.items, [itemKey], (current) =>
        current.notes.some((note) => note.key === noteKey) ? current : { ...current, notes: [...current.notes, removed] },
      )
    },
  })
}

export function addItemTag(itemKey: string, raw: string): void {
  const tag = raw.trim()
  if (!tag) return
  const item = itemsSignal.value.find((entry) => entry.key === itemKey)
  if (!item || item.tags.includes(tag)) return
  void changeMembership(itemKey, { addTags: [tag] }, { removeTags: [tag] })
}

export function removeItemTag(itemKey: string, tag: string): void {
  void changeMembership(itemKey, { removeTags: [tag] }, { addTags: [tag] })
}

export function addItemCollection(itemKey: string, collectionKey: string): void {
  const item = itemsSignal.value.find((entry) => entry.key === itemKey)
  if (!item || item.collectionKeys.includes(collectionKey)) return
  void changeMembership(itemKey, { addCollections: [collectionKey] }, { removeCollections: [collectionKey] })
}

export function removeItemCollection(itemKey: string, collectionKey: string): void {
  void changeMembership(itemKey, { removeCollections: [collectionKey] }, { addCollections: [collectionKey] })
}

export function dropItemsOnCollection(itemKeys: string[], collectionKey: string, move: boolean): void {
  if (!canDropOnCollection(collectionKey)) return
  const itemByKey = new Map<string, LibraryItem>()
  for (const item of itemsSignal.value) {
    if (item.trashedAt == null) itemByKey.set(item.key, item)
  }
  const seen = new Set<string>()
  const validItems: LibraryItem[] = []
  for (const key of itemKeys) {
    if (!key || seen.has(key)) continue
    const item = itemByKey.get(key)
    if (!item) continue
    seen.add(key)
    validItems.push(item)
  }
  if (validItems.length === 0) return

  const source = selectedCollectionKey.value
  const canMove = canMoveToCollection(collectionKey, move)
  const name = collectionsSignal.value.find((collection) => collection.key === collectionKey)?.name ?? t("collectionFallback")

  if (validItems.length === 1) {
    const item = validItems[0]!
    const remove = canMove ? [source] : []
    const add = item.collectionKeys.includes(collectionKey) ? [] : [collectionKey]
    if (add.length === 0 && remove.length === 0) {
      showEditToast(item.collectionKeys.includes(collectionKey) ? t("alreadyInCollection") : t("noCollectionChange"))
      return
    }
    const message = remove.length > 0 ? t("movedToCollection", name) : t("addedToCollection", name)
    void changeMembership(
      item.key,
      { addCollections: add, removeCollections: remove },
      { addCollections: remove, removeCollections: add },
      message,
    )
    return
  }

  const remove = canMove ? [source] : []
  const anyAdd = validItems.some((item) => !item.collectionKeys.includes(collectionKey))
  const anyRemove = canMove && validItems.some((item) => item.collectionKeys.includes(source))
  if (!anyAdd && !anyRemove) {
    showEditToast(
      validItems.every((item) => item.collectionKeys.includes(collectionKey))
        ? t("alreadyInCollection")
        : t("noCollectionChange"),
    )
    return
  }
  const add = anyAdd ? [collectionKey] : []
  const message = remove.length > 0 ? t("movedToCollection", name) : t("addedToCollection", name)
  void batchOrganizeItems(
    validItems.map((item) => item.key),
    { addCollections: add, removeCollections: remove },
    message,
  )
}

export function dropItemOnCollection(itemKey: string, collectionKey: string, move: boolean): void {
  if (!itemKey) return
  dropItemsOnCollection([itemKey], collectionKey, move)
}

export async function createItem(payload: Record<string, unknown>): Promise<string | null> {
  lastEditError.value = null
  const title = typeof payload.title === "string" ? payload.title.trim() : ""
  if (!title) {
    const message = t("enterItemTitle")
    lastEditError.value = message
    showEditToast(message, undefined, 3000)
    return null
  }
  if (!bridgeAvailable()) {
    const key = localNoteKey()
    const now = Date.now()
    const rawYear = typeof payload.year === "number" && Number.isFinite(payload.year) ? payload.year : Number.parseInt(String(payload.dateRaw ?? ""), 10)
    const created: LibraryItem = {
      key,
      title,
      authors: Array.isArray(payload.authors) ? payload.authors.filter((a): a is string => typeof a === "string") : [],
      year: Number.isFinite(rawYear) ? rawYear : 0,
      venue: typeof payload.venue === "string" ? payload.venue.trim() : "",
      kind: typeof payload.itemType === "string" && payload.itemType.trim() ? payload.itemType.trim() : "journalArticle",
      doi: typeof payload.doi === "string" && payload.doi.trim() ? payload.doi.trim() : null,
      arxiv: typeof payload.arxiv === "string" && payload.arxiv.trim() ? payload.arxiv.trim() : null,
      abstract: typeof payload.abstract === "string" ? payload.abstract.trim() : "",
      tags: Array.isArray(payload.tags) ? payload.tags.filter((t): t is string => typeof t === "string") : [],
      collectionKeys: Array.isArray(payload.collectionKeys) ? payload.collectionKeys.filter((c): c is string => typeof c === "string") : [],
      attachments: [],
      notes: [],
      recent: false,
      url: typeof payload.url === "string" && payload.url.trim() ? payload.url.trim() : null,
      dateRaw: typeof payload.dateRaw === "string" && payload.dateRaw.trim() ? payload.dateRaw.trim() : null,
      publisher: typeof payload.publisher === "string" && payload.publisher.trim() ? payload.publisher.trim() : null,
      pages: typeof payload.pages === "string" && payload.pages.trim() ? payload.pages.trim() : null,
      volume: typeof payload.volume === "string" && payload.volume.trim() ? payload.volume.trim() : null,
      issue: typeof payload.issue === "string" && payload.issue.trim() ? payload.issue.trim() : null,
      place: typeof payload.place === "string" && payload.place.trim() ? payload.place.trim() : null,
      createdAt: now,
      updatedAt: now,
    }
    itemsSignal.value = [created, ...itemsSignal.value]
    deskActiveKey.value = key
    showEditToast(t("itemAdded"))
    return key
  }
  try {
    const result = (await callBridge("items.create", payload, 20000)) as {
      itemKey?: unknown
      key?: unknown
      delta?: unknown
    }
    const itemKey =
      typeof result?.itemKey === "string" && result.itemKey
        ? result.itemKey
        : typeof result?.key === "string" && result.key
          ? result.key
          : null
    if (!itemKey) throw new BridgeCallError(t("itemMissingKey"))
    applyLibraryDelta(result?.delta)
    deskActiveKey.value = itemKey
    showEditToast(t("itemAdded"))
    return itemKey
  } catch (error) {
    const message = errorText(error)
    lastEditError.value = message
    showEditToast(message, undefined, 3600)
    return null
  }
}

export async function updateItem(itemKey: string, payload: Record<string, unknown>): Promise<boolean> {
  lastEditError.value = null
  const existing = itemsSignal.value.find((entry) => entry.key === itemKey)
  if (!existing) {
    const message = t("itemNotFound")
    lastEditError.value = message
    showEditToast(message, undefined, 3000)
    return false
  }
  const dateRaw = typeof payload.dateRaw === "string" ? payload.dateRaw.trim() : existing.dateRaw
  const parsedYear =
    typeof payload.year === "number" && Number.isFinite(payload.year)
      ? payload.year
      : dateRaw
        ? Number.parseInt(dateRaw, 10)
        : existing.year
  const optimisticPatch: Partial<LibraryItem> = {
    title: typeof payload.title === "string" ? payload.title.trim() || existing.title : existing.title,
    kind: typeof payload.itemType === "string" ? payload.itemType.trim() || existing.kind : existing.kind,
    authors: Array.isArray(payload.authors) ? payload.authors.filter((a): a is string => typeof a === "string") : existing.authors,
    dateRaw: dateRaw ?? null,
    year: Number.isFinite(parsedYear) ? parsedYear : existing.year,
    venue: typeof payload.venue === "string" ? payload.venue.trim() : existing.venue,
    publisher: typeof payload.publisher === "string" ? payload.publisher.trim() || null : existing.publisher,
    volume: typeof payload.volume === "string" ? payload.volume.trim() || null : existing.volume,
    issue: typeof payload.issue === "string" ? payload.issue.trim() || null : existing.issue,
    pages: typeof payload.pages === "string" ? payload.pages.trim() || null : existing.pages,
    place: typeof payload.place === "string" ? payload.place.trim() || null : existing.place,
    doi: typeof payload.doi === "string" ? payload.doi.trim() || null : existing.doi,
    arxiv: typeof payload.arxiv === "string" ? payload.arxiv.trim() || null : existing.arxiv,
    url: typeof payload.url === "string" ? payload.url.trim() || null : existing.url,
    abstract: typeof payload.abstract === "string" ? payload.abstract.trim() : existing.abstract,
    updatedAt: Date.now(),
  }

  return runOptimisticMutation<{ delta?: unknown }, boolean>({
    recordLastEditError: true,
    offlineValue: true,
    onErrorValue: false,
    applyOptimistic: () => {
      const current = itemsSignal.value.find((entry) => entry.key === itemKey) ?? existing
      replaceItem(itemKey, { ...current, ...optimisticPatch })
      showEditToast(t("itemUpdated"))
    },
    runBridge: async () => (await callBridge("items.update", { itemKey, ...payload }, 20000)) as { delta?: unknown },
    rollback: (snapshot) => {
      restoreItemsSlice(snapshot.items, [itemKey], (current, previous) => ({
        ...current,
        title: previous.title,
        kind: previous.kind,
        authors: previous.authors,
        dateRaw: previous.dateRaw,
        year: previous.year,
        venue: previous.venue,
        publisher: previous.publisher,
        volume: previous.volume,
        issue: previous.issue,
        pages: previous.pages,
        place: previous.place,
        doi: previous.doi,
        arxiv: previous.arxiv,
        url: previous.url,
        abstract: previous.abstract,
        updatedAt: previous.updatedAt,
      }))
    },
  })
}

export async function updateItemState(
  itemKey: string,
  patch: {
    starred?: boolean
    readStatus?: ReadStatus | null
    coverAnnotationKey?: string | null
  },
): Promise<boolean> {
  const existing = itemsSignal.value.find((entry) => entry.key === itemKey)
  if (!existing) return false

  const nextStarred = patch.starred !== undefined ? patch.starred : (existing.starred ?? false)
  const nextReadStatus = patch.readStatus !== undefined ? patch.readStatus : (existing.readStatus ?? null)
  const nextCover =
    patch.coverAnnotationKey !== undefined ? patch.coverAnnotationKey : (existing.coverAnnotationKey ?? null)

  return runOptimisticMutation<{ delta?: unknown }, boolean>({
    applyOptimistic: () => {
      replaceItem(itemKey, {
        ...existing,
        starred: nextStarred,
        readStatus: nextReadStatus,
        effectiveReadStatus: nextReadStatus ?? existing.effectiveReadStatus,
        coverAnnotationKey: nextCover,
      })
    },
    offlineValue: true,
    onErrorValue: false,
    runBridge: async () => {
      const params: Record<string, unknown> = { itemKey }
      if (patch.starred !== undefined) params.starred = patch.starred
      if (patch.readStatus !== undefined) params.readStatus = patch.readStatus
      if (patch.coverAnnotationKey !== undefined) params.coverAnnotationKey = patch.coverAnnotationKey
      return (await callBridge("items.updateState", params, 20000)) as { delta?: unknown }
    },
    rollback: (snapshot) => {
      restoreItemsSlice(snapshot.items, [itemKey], (current, previous) => ({
        ...current,
        starred: previous.starred,
        readStatus: previous.readStatus,
        effectiveReadStatus: previous.effectiveReadStatus,
        coverAnnotationKey: previous.coverAnnotationKey,
      }))
    },
  })
}

export async function trashItems(itemKeys: string[]): Promise<void> {
  const itemByKey = new Map(itemsSignal.value.map((item) => [item.key, item]))
  const keys = [...new Set(itemKeys.filter(Boolean))].filter((key) => {
    const item = itemByKey.get(key)
    return item === undefined || item.trashedAt == null
  })
  if (keys.length === 0) return
  const keySet = new Set(keys)
  const now = Date.now()
  await runOptimisticMutation<{ delta?: unknown }>({
    applyOptimistic: () => {
      itemsSignal.value = itemsSignal.value.map((item) => (keySet.has(item.key) ? { ...item, trashedAt: now } : item))
      clearDeskSelection()
      showEditToast(t("movedToTrashCount", keys.length), () => {
        void restoreItems(keys)
      })
    },
    runBridge: async () => (await callBridge("items.trash", { itemKeys: keys }, 20000)) as { delta?: unknown },
    rollback: (snapshot) => {
      restoreItemsSlice(snapshot.items, keys, (current, previous) => ({
        ...current,
        trashedAt: previous.trashedAt,
      }))
    },
  })
}

export async function restoreItems(itemKeys: string[]): Promise<void> {
  const keySet = new Set(itemKeys.filter(Boolean))
  if (keySet.size === 0) return
  const keys = [...keySet]
  await runOptimisticMutation<{ delta?: unknown }>({
    applyOptimistic: () => {
      itemsSignal.value = itemsSignal.value.map((item) => (keySet.has(item.key) ? { ...item, trashedAt: null } : item))
      clearDeskSelection()
      showEditToast(t("restoredCount", keys.length))
    },
    runBridge: async () => (await callBridge("items.restore", { itemKeys: keys }, 20000)) as { delta?: unknown },
    rollback: (snapshot) => {
      restoreItemsSlice(snapshot.items, keys, (current, previous) => ({
        ...current,
        trashedAt: previous.trashedAt,
      }))
    },
  })
}

export async function purgeItems(itemKeys: string[], skipConfirm = false): Promise<void> {
  const initialKeys = [...new Set(itemKeys.filter(Boolean))].filter((key) => !pendingPurgeKeys.value.has(key))
  if (initialKeys.length === 0) return
  if (
    !skipConfirm &&
    !(await requestConfirm({
      title: t("purgeForever"),
      message: t("confirmPurgeItems", initialKeys.length),
      confirmLabel: t("purgeForever"),
      danger: true,
    }))
  ) {
    return
  }
  const activeKeys = initialKeys.filter((key) => !pendingPurgeKeys.value.has(key))
  if (activeKeys.length === 0) return
  const removedKeySet = new Set(activeKeys)
  addPendingKeys(pendingPurgeKeys, activeKeys)
  try {
    await runOptimisticMutation<{ delta?: unknown }>({
      applyOptimistic: () => {
        itemsSignal.value = itemsSignal.value.filter((entry) => !removedKeySet.has(entry.key))
        clearDeskSelection()
        showEditToast(t("purgedCount", activeKeys.length))
      },
      runBridge: async () => (await callBridge("items.purge", { itemKeys: activeKeys }, 30000)) as { delta?: unknown },
      rollback: (snapshot) => {
        restoreDeletedItems(snapshot.items, removedKeySet)
      },
    })
  } finally {
    removePendingKeys(pendingPurgeKeys, activeKeys)
  }
}

export async function batchOrganizeItems(
  itemKeys: string[],
  patch: OrganizePatch,
  successMessage?: string,
): Promise<void> {
  const keySet = new Set(itemKeys.filter(Boolean))
  if (keySet.size === 0) return
  const keys = [...keySet]
  await runOptimisticMutation<{ delta?: unknown }>({
    applyOptimistic: () => {
      itemsSignal.value = itemsSignal.value.map((item) => (keySet.has(item.key) ? applyMembership(item, patch) : item))
      if (successMessage) showEditToast(successMessage)
    },
    runBridge: async () =>
      (await callBridge(
        "items.batchOrganize",
        {
          itemKeys: keys,
          addCollections: patch.addCollections ?? [],
          removeCollections: patch.removeCollections ?? [],
          addTags: patch.addTags ?? [],
          removeTags: patch.removeTags ?? [],
        },
        30000,
      )) as { delta?: unknown },
    rollback: (snapshot) => {
      restoreItemsSlice(snapshot.items, keys, (current, previous) => ({
        ...current,
        tags: previous.tags,
        collectionKeys: previous.collectionKeys,
      }))
    },
  })
}

export async function renameTagGlobal(fromTag: string, toTag: string): Promise<boolean> {
  const from = fromTag.trim()
  const to = toTag.trim()
  if (!from || !to) return false
  if (from === to) return true
  let affectedKeys: string[] = []
  return runOptimisticMutation<{ delta?: unknown }, boolean>({
    recordLastEditError: true,
    offlineValue: true,
    onErrorValue: false,
    applyOptimistic: (snapshot) => {
      affectedKeys = snapshot.items.filter((item) => item.tags.includes(from)).map((item) => item.key)
      itemsSignal.value = itemsSignal.value.map((item) =>
        item.tags.includes(from)
          ? {
              ...item,
              tags: [...new Set(item.tags.map((entry) => (entry === from ? to : entry)))].sort((a, b) =>
                a.localeCompare(b, intlLocale()),
              ),
            }
          : item,
      )
      selectedTags.value = [...new Set(selectedTags.value.map((entry) => (entry === from ? to : entry)))]
      showEditToast(t("tagRenamed"))
    },
    runBridge: async () => (await callBridge("tags.rename", { from, to }, 20000)) as { delta?: unknown },
    rollback: (snapshot) => {
      restoreItemsSlice(snapshot.items, affectedKeys, (current, previous) => ({
        ...current,
        tags: previous.tags,
      }))
      selectedTags.value = snapshot.selectedTags
    },
  })
}

export async function deleteTagGlobal(tag: string): Promise<void> {
  const trimmed = tag.trim()
  if (!trimmed) return
  if (
    !(await requestConfirm({
      title: t("deleteTagAction"),
      message: t("confirmDeleteTag", trimmed),
      confirmLabel: t("deleteTagAction"),
      danger: true,
    }))
  ) {
    return
  }
  let affectedKeys: string[] = []
  await runOptimisticMutation<{ delta?: unknown }>({
    applyOptimistic: (snapshot) => {
      affectedKeys = snapshot.items.filter((item) => item.tags.includes(trimmed)).map((item) => item.key)
      itemsSignal.value = itemsSignal.value.map((item) =>
        item.tags.includes(trimmed) ? { ...item, tags: item.tags.filter((entry) => entry !== trimmed) } : item,
      )
      selectedTags.value = selectedTags.value.filter((entry) => entry !== trimmed)
      showEditToast(t("tagDeleted"))
    },
    runBridge: async () => (await callBridge("tags.delete", { tag: trimmed }, 20000)) as { delta?: unknown },
    rollback: (snapshot) => {
      restoreItemsSlice(snapshot.items, affectedKeys, (current, previous) => ({
        ...current,
        tags: previous.tags,
      }))
      selectedTags.value = snapshot.selectedTags
    },
  })
}

export async function ingestItem(
  source: string,
  collectionKeys: string[],
  tags: string[],
): Promise<{ itemKey: string; title: string; duplicate?: boolean } | null> {
  lastEditError.value = null
  const trimmed = source.trim()
  if (!trimmed) {
    const message = t("enterIdentifier")
    lastEditError.value = message
    showEditToast(message, undefined, 3000)
    return null
  }
  if (!bridgeAvailable()) {
    const message = t("ingestNeedsApp")
    lastEditError.value = message
    showEditToast(message, undefined, 3200)
    return null
  }
  try {
    const result = (await callBridge(
      "items.ingest",
      { source: trimmed, collectionKeys, tags },
      120000,
    )) as { itemKey?: unknown; title?: unknown; duplicate?: unknown; delta?: unknown }
    const itemKey = typeof result?.itemKey === "string" ? result.itemKey : ""
    if (!itemKey) throw new BridgeCallError(t("ingestMissingKey"))
    const title = typeof result?.title === "string" && result.title.trim() ? result.title.trim() : t("paperFallback")
    const duplicate = result?.duplicate === true
    applyLibraryDelta(result?.delta)
    deskActiveKey.value = itemKey
    showEditToast(duplicate ? t("itemAlreadyInLibrary", title) : t("itemImported", title), undefined, 2600)
    return { itemKey, title, duplicate }
  } catch (error) {
    const message = errorText(error)
    lastEditError.value = message
    showEditToast(message, undefined, 3800)
    return null
  }
}

export async function importLocalPdf(collectionKeys: string[] = [], tags: string[] = []): Promise<string | null> {
  lastEditError.value = null
  if (!bridgeAvailable()) {
    const message = t("importPdfNeedsApp")
    lastEditError.value = message
    showEditToast(message, undefined, 3200)
    return null
  }
  try {
    const result = (await callBridge("items.importPDF", { collectionKeys, tags }, 0)) as {
      cancelled?: unknown
      itemKey?: unknown
      title?: unknown
      duplicate?: unknown
      delta?: unknown
    }
    if (result?.cancelled === true) return null
    const itemKey = typeof result?.itemKey === "string" ? result.itemKey : ""
    if (!itemKey) throw new BridgeCallError(t("ingestMissingKey"))
    applyLibraryDelta(result?.delta)
    deskActiveKey.value = itemKey
    const title = typeof result?.title === "string" && result.title.trim() ? result.title.trim() : "PDF"
    showEditToast(result?.duplicate === true ? t("itemAlreadyInLibrary", title) : t("itemImported", title), undefined, 2600)
    return itemKey
  } catch (error) {
    const message = errorText(error)
    lastEditError.value = message
    showEditToast(message, undefined, 3800)
    return null
  }
}

export async function attachPdfToItem(itemKey: string): Promise<void> {
  if (!itemKey || pendingAttachPdfItemKeys.value.has(itemKey)) return
  if (!bridgeAvailable()) {
    showEditToast(t("attachPdfNeedsApp"), undefined, 3200)
    return
  }
  addPendingKeys(pendingAttachPdfItemKeys, [itemKey])
  try {
    const result = (await callBridge("attachments.attachPDF", { itemKey }, 0)) as {
      cancelled?: unknown
      attachmentKey?: unknown
      delta?: unknown
    }
    if (result?.cancelled === true) return
    applyLibraryDelta(result?.delta)
    if (typeof result?.attachmentKey === "string" && result.attachmentKey && studioItemKey.value === itemKey) {
      focusChild(result.attachmentKey)
    }
    showEditToast(t("attachedPdf"))
  } catch (error) {
    showEditToast(errorText(error), undefined, 3600)
  } finally {
    removePendingKeys(pendingAttachPdfItemKeys, [itemKey])
  }
}

export async function attachFileToItem(itemKey: string): Promise<void> {
  if (!itemKey || pendingAttachFileItemKeys.value.has(itemKey)) return
  if (!bridgeAvailable()) {
    showEditToast(t("runInApp"), undefined, 3200)
    return
  }
  addPendingKeys(pendingAttachFileItemKeys, [itemKey])
  try {
    const result = (await callBridge("attachments.addFile", { itemKey }, 0)) as {
      cancelled?: unknown
      attachmentKey?: unknown
      attachmentKeys?: unknown
      delta?: unknown
    }
    if (result?.cancelled === true) return
    applyLibraryDelta(result?.delta)
    const count = Array.isArray(result?.attachmentKeys) ? result.attachmentKeys.length : 1
    showEditToast(t("attachedFilesCount", count))
  } catch (error) {
    showEditToast(errorText(error), undefined, 3600)
  } finally {
    removePendingKeys(pendingAttachFileItemKeys, [itemKey])
  }
}

export async function addLinkAttachmentToItem(itemKey: string, url: string, title?: string): Promise<boolean> {
  const trimmedUrl = url.trim()
  if (!trimmedUrl) {
    showEditToast(t("attachLinkInvalidUrl"), undefined, 3000)
    return false
  }
  const existing = itemsSignal.value.find((entry) => entry.key === itemKey)
  if (!existing) {
    showEditToast(t("itemNotFound"), undefined, 3000)
    return false
  }
  const trimmedTitle = title?.trim() || ""
  const tempKey = localNoteKey()
  const optimisticAttachment: Attachment = {
    key: tempKey,
    title: trimmedTitle || trimmedUrl,
    filename: null,
    contentType: "text/html",
    linkMode: "linked_url",
    localState: "present",
    remoteBackend: null,
    url: trimmedUrl,
    sizeBytes: null,
    pageCount: null,
    annotationCount: 0,
  }

  return runOptimisticMutation<{ attachmentKey?: unknown; delta?: unknown }, boolean>({
    offlineValue: true,
    onErrorValue: false,
    applyOptimistic: () => {
      const current = itemsSignal.value.find((entry) => entry.key === itemKey) ?? existing
      replaceItem(itemKey, { ...current, attachments: [...current.attachments, optimisticAttachment] })
      showEditToast(t("attachLinkAdded"))
    },
    runBridge: async () =>
      (await callBridge("attachments.addLink", {
        itemKey,
        url: trimmedUrl,
        title: trimmedTitle || undefined,
      })) as { attachmentKey?: unknown; delta?: unknown },
    onSuccess: (result) => {
      const serverKey =
        typeof result?.attachmentKey === "string" && result.attachmentKey ? result.attachmentKey : null
      if (serverKey) {
        const current = itemsSignal.value.find((entry) => entry.key === itemKey)
        if (current && current.attachments.some((att) => att.key === tempKey)) {
          const hasServer = current.attachments.some((att) => att.key === serverKey)
          const nextAttachments = hasServer
            ? current.attachments.filter((att) => att.key !== tempKey)
            : current.attachments.map((att) => (att.key === tempKey ? { ...att, key: serverKey } : att))
          replaceItem(itemKey, { ...current, attachments: nextAttachments })
        }
      }
      return true
    },
    rollback: (snapshot) => {
      restoreItemsSlice(snapshot.items, [itemKey], (current) => ({
        ...current,
        attachments: current.attachments.filter((att) => att.key !== tempKey),
      }))
    },
  })
}

export async function renameAttachmentItem(attachmentKey: string, title: string): Promise<boolean> {
  const trimmed = title.trim()
  if (!trimmed) return false
  if (!bridgeAvailable()) {
    showEditToast(t("runInApp"), undefined, 3200)
    return false
  }
  let affectedKeys: string[] = []
  return runOptimisticMutation<{ delta?: unknown }, boolean>({
    offlineValue: true,
    onErrorValue: false,
    applyOptimistic: (snapshot) => {
      affectedKeys = snapshot.items
        .filter((item) => item.attachments.some((att) => att.key === attachmentKey))
        .map((item) => item.key)
      itemsSignal.value = itemsSignal.value.map((item) =>
        item.attachments.some((att) => att.key === attachmentKey)
          ? {
              ...item,
              attachments: item.attachments.map((att) => (att.key === attachmentKey ? { ...att, title: trimmed } : att)),
            }
          : item,
      )
      showEditToast(t("attachRenamed"))
    },
    runBridge: async () =>
      (await callBridge("attachments.rename", { attachmentKey, title: trimmed })) as { delta?: unknown },
    rollback: (snapshot) => {
      restoreItemsSlice(snapshot.items, affectedKeys, (current, previous) => ({
        ...current,
        attachments: previous.attachments,
      }))
    },
  })
}

export async function setPrimaryAttachmentItem(itemKey: string, attachmentKey: string): Promise<void> {
  if (!bridgeAvailable()) {
    showEditToast(t("runInApp"), undefined, 3200)
    return
  }
  await runOptimisticMutation<{ delta?: unknown }>({
    applyOptimistic: () => {
      const existing = itemsSignal.value.find((entry) => entry.key === itemKey)
      if (existing) replaceItem(itemKey, { ...existing, primaryAttachmentKey: attachmentKey })
      if (studioItemKey.value === itemKey) {
        focusChild(attachmentKey)
      }
      showEditToast(t("attachPrimaryUpdated"))
    },
    runBridge: async () =>
      (await callBridge("attachments.setPrimary", { itemKey, attachmentKey })) as { delta?: unknown },
    rollback: (snapshot) => {
      restoreItemsSlice(snapshot.items, [itemKey], (current, previous) => ({
        ...current,
        primaryAttachmentKey: previous.primaryAttachmentKey,
      }))
    },
  })
}

export async function deleteAttachmentItem(attachmentKey: string): Promise<void> {
  if (!bridgeAvailable()) {
    showEditToast(t("runInApp"), undefined, 3200)
    return
  }
  let affectedKeys: string[] = []
  await runOptimisticMutation<{ delta?: unknown }>({
    applyOptimistic: (snapshot) => {
      affectedKeys = snapshot.items
        .filter((item) => item.attachments.some((att) => att.key === attachmentKey))
        .map((item) => item.key)
      itemsSignal.value = itemsSignal.value.map((item) =>
        item.attachments.some((att) => att.key === attachmentKey)
          ? {
              ...item,
              attachments: item.attachments.filter((att) => att.key !== attachmentKey),
              primaryAttachmentKey: item.primaryAttachmentKey === attachmentKey ? null : item.primaryAttachmentKey,
            }
          : item,
      )
      showEditToast(t("attachDeleted"))
    },
    runBridge: async () => (await callBridge("attachments.delete", { attachmentKey })) as { delta?: unknown },
    rollback: (snapshot) => {
      restoreItemsSlice(snapshot.items, affectedKeys, (current, previous) => ({
        ...current,
        attachments: previous.attachments,
        primaryAttachmentKey: previous.primaryAttachmentKey,
      }))
    },
  })
}

export async function openAttachmentItem(attachmentKey: string): Promise<void> {
  if (!bridgeAvailable()) {
    showEditToast(t("runInApp"), undefined, 3200)
    return
  }
  try {
    await callBridge("attachments.open", { attachmentKey }, 0)
  } catch (error) {
    showEditToast(errorText(error), undefined, 3600)
  }
}

export async function revealAttachmentItem(attachmentKey: string): Promise<void> {
  if (!bridgeAvailable()) {
    showEditToast(t("runInApp"), undefined, 3200)
    return
  }
  try {
    await callBridge("attachments.reveal", { attachmentKey })
  } catch (error) {
    showEditToast(errorText(error), undefined, 3600)
  }
}

export async function createCollection(name: string, parentKey: string | null): Promise<string | null> {
  lastEditError.value = null
  const trimmed = name.trim()
  if (!trimmed) {
    const message = t("enterCollectionName")
    lastEditError.value = message
    showEditToast(message, undefined, 3000)
    return null
  }
  const normalizedParent = realCollectionOrNull(parentKey)
  const tempKey = localNoteKey()

  return runOptimisticMutation<{ key: string; delta?: unknown }, string | null>({
    recordLastEditError: true,
    offlineValue: tempKey,
    onErrorValue: null,
    applyOptimistic: () => {
      const optimisticCollection: Collection = { key: tempKey, name: trimmed, parentKey: normalizedParent }
      collectionsSignal.value = [...collectionsSignal.value, optimisticCollection].sort(
        (left, right) => left.name.localeCompare(right.name) || left.key.localeCompare(right.key),
      )
      selectCollection(tempKey)
      showEditToast(t("collectionCreated", trimmed))
    },
    runBridge: async () => {
      const result = (await callBridge(
        "collections.create",
        { name: trimmed, parentKey: normalizedParent },
        20000,
      )) as { key?: unknown; collectionKey?: unknown; delta?: unknown }
      const key =
        typeof result?.key === "string" && result.key
          ? result.key
          : typeof result?.collectionKey === "string" && result.collectionKey
            ? result.collectionKey
            : null
      if (!key) throw new BridgeCallError(t("collectionMissingKey"))
      return { key, delta: result?.delta }
    },
    onSuccess: ({ key }) => {
      batch(() => {
        const hasServerKey = collectionsSignal.value.some((entry) => entry.key === key)
        if (hasServerKey) {
          collectionsSignal.value = collectionsSignal.value.filter((entry) => entry.key !== tempKey)
        } else {
          const hasTemp = collectionsSignal.value.some((entry) => entry.key === tempKey)
          const next = hasTemp
            ? collectionsSignal.value.map((entry) => (entry.key === tempKey ? { ...entry, key } : entry))
            : [...collectionsSignal.value, { key, name: trimmed, parentKey: normalizedParent }]
          collectionsSignal.value = next.sort(
            (left, right) => left.name.localeCompare(right.name) || left.key.localeCompare(right.key),
          )
        }
        if (selectedCollectionKey.value === tempKey) {
          selectedCollectionKey.value = key
        }
      })
      return key
    },
    rollback: (snapshot) => {
      collectionsSignal.value = collectionsSignal.value.filter((entry) => entry.key !== tempKey)
      if (selectedCollectionKey.value === tempKey) {
        const previousStillValid =
          isVirtualCollection(snapshot.selectedCollectionKey) ||
          collectionsSignal.value.some((entry) => entry.key === snapshot.selectedCollectionKey)
        selectedCollectionKey.value = previousStillValid ? snapshot.selectedCollectionKey : "all"
      }
    },
  })
}

export async function renameCollection(collectionKey: string, name: string): Promise<boolean> {
  lastEditError.value = null
  const trimmed = name.trim()
  if (!trimmed) {
    const message = t("enterCollectionName")
    lastEditError.value = message
    showEditToast(message, undefined, 3000)
    return false
  }
  return runOptimisticMutation<{ delta?: unknown }, boolean>({
    recordLastEditError: true,
    offlineValue: true,
    onErrorValue: false,
    applyOptimistic: () => {
      collectionsSignal.value = collectionsSignal.value.map((entry) =>
        entry.key === collectionKey ? { ...entry, name: trimmed } : entry,
      )
      showEditToast(t("collectionRenamed"))
    },
    runBridge: async () =>
      (await callBridge("collections.rename", { collectionKey, name: trimmed }, 20000)) as { delta?: unknown },
    rollback: (snapshot) => {
      const previous = snapshot.collections.find((entry) => entry.key === collectionKey)
      if (!previous) return
      collectionsSignal.value = collectionsSignal.value.map((entry) =>
        entry.key === collectionKey ? previous : entry,
      )
    },
  })
}

export async function deleteCollection(collectionKey: string): Promise<void> {
  const collection = collectionsSignal.value.find((entry) => entry.key === collectionKey)
  const name = collection?.name || t("thisCollection")
  if (
    !(await requestConfirm({
      title: t("deleteCollectionTitle"),
      message: t("confirmDeleteCollection", name),
      confirmLabel: t("deleteCollectionTitle"),
      danger: true,
    }))
  ) {
    return
  }

  let removedKeys = new Set<string>()
  let shouldResetSelection = false
  let affectedItemKeys: string[] = []

  await runOptimisticMutation<{ delta?: unknown }>({
    applyOptimistic: (snapshot) => {
      removedKeys = collectDescendantKeys(collectionKey, snapshot.collections)
      shouldResetSelection = removedKeys.has(snapshot.selectedCollectionKey)
      affectedItemKeys = snapshot.items
        .filter((item) => item.collectionKeys.some((key) => removedKeys.has(key)))
        .map((item) => item.key)
      collectionsSignal.value = collectionsSignal.value.filter((entry) => !removedKeys.has(entry.key))
      itemsSignal.value = itemsSignal.value.map((item) =>
        item.collectionKeys.some((key) => removedKeys.has(key))
          ? { ...item, collectionKeys: item.collectionKeys.filter((key) => !removedKeys.has(key)) }
          : item,
      )
      if (shouldResetSelection) selectCollection("all")
      showEditToast(t("collectionDeleted"))
    },
    runBridge: async () => (await callBridge("collections.delete", { collectionKey }, 20000)) as { delta?: unknown },
    rollback: (snapshot) => {
      restoreDeletedCollections(snapshot.collections, removedKeys)
      restoreItemsSlice(snapshot.items, affectedItemKeys, (current, previous) => ({
        ...current,
        collectionKeys: previous.collectionKeys,
      }))
      if (shouldResetSelection && selectedCollectionKey.value === "all") {
        selectedCollectionKey.value = snapshot.selectedCollectionKey
      }
    },
  })
}

function collectDescendantKeys(rootKey: string, collections: Collection[]): Set<string> {
  const keys = new Set<string>([rootKey])
  let grew = true
  while (grew) {
    grew = false
    for (const collection of collections) {
      if (collection.parentKey && keys.has(collection.parentKey) && !keys.has(collection.key)) {
        keys.add(collection.key)
        grew = true
      }
    }
  }
  return keys
}

async function changeMembership(itemKey: string, patch: OrganizePatch, undo: OrganizePatch, success?: string): Promise<void> {
  const before = itemsSignal.value.find((item) => item.key === itemKey)
  if (!before) return
  const addCollections = patch.addCollections ?? []
  const removeCollections = patch.removeCollections ?? []
  const addTags = patch.addTags ?? []
  const removeTags = patch.removeTags ?? []
  if (addCollections.length + removeCollections.length + addTags.length + removeTags.length === 0) return

  await runOptimisticMutation<{ delta?: unknown }>({
    applyOptimistic: () => {
      replaceItem(itemKey, applyMembership(before, patch))
      if (success) {
        if (!bridgeAvailable()) {
          showEditToast(success, () => {
            const current = itemsSignal.value.find((item) => item.key === itemKey)
            if (current) replaceItem(itemKey, applyMembership(current, undo))
          })
        } else {
          showEditToast(success, () => {
            void changeMembership(itemKey, undo, patch, t("undone"))
          })
        }
      }
    },
    runBridge: async () =>
      (await callBridge(
        "items.organize",
        { itemKey, addCollections, removeCollections, addTags, removeTags },
        20000,
      )) as { delta?: unknown },
    rollback: (snapshot) => {
      restoreItemsSlice(snapshot.items, [itemKey], (current, previous) => ({
        ...current,
        tags: previous.tags,
        collectionKeys: previous.collectionKeys,
      }))
    },
  })
}

function applyMembership(item: LibraryItem, patch: OrganizePatch): LibraryItem {
  const collections = new Set(item.collectionKeys)
  for (const key of patch.removeCollections ?? []) collections.delete(key)
  for (const key of patch.addCollections ?? []) collections.add(key)
  const tags = new Set(item.tags)
  for (const tag of patch.removeTags ?? []) tags.delete(tag)
  for (const tag of patch.addTags ?? []) tags.add(tag)
  return {
    ...item,
    collectionKeys: [...collections].sort((left, right) => left.localeCompare(right)),
    tags: [...tags].sort((left, right) => left.localeCompare(right, intlLocale())),
  }
}

function writeNote(item: LibraryItem, previousKey: string | null, note: Note): void {
  const notes = previousKey
    ? item.notes.map((entry) => (entry.key === previousKey ? note : entry))
    : [...item.notes.filter((entry) => entry.key !== note.key), note]
  replaceItem(item.key, { ...item, notes })
}

function reconcileNote(item: LibraryItem, tempKey: string, note: Note): void {
  const targetIndex = item.notes.findIndex((entry) => entry.key === tempKey || entry.key === note.key)
  if (targetIndex < 0) {
    replaceItem(item.key, { ...item, notes: [...item.notes, note] })
    return
  }
  const notes: Note[] = []
  for (let i = 0; i < item.notes.length; i += 1) {
    const entry = item.notes[i]!
    if (i === targetIndex) {
      notes.push(note)
    } else if (entry.key !== tempKey && entry.key !== note.key) {
      notes.push(entry)
    }
  }
  replaceItem(item.key, { ...item, notes })
}

function replaceItem(key: string, next: LibraryItem): void {
  itemsSignal.value = itemsSignal.value.map((item) => (item.key === key ? next : item))
}

function errorText(error: unknown): string {
  if (error instanceof BridgeCallError && error.message.trim()) return error.message
  if (error instanceof Error && error.message.trim()) return error.message
  return t("operationFailed")
}

function localNoteKey(): string {
  const alphabet = "23456789ABCDEFGHIJKLMNPQRSTUVWXZ"
  let key = ""
  for (let index = 0; index < 8; index += 1) {
    key += alphabet[Math.floor(Math.random() * alphabet.length)]
  }
  return key
}

function noteTitle(markdown: string): string {
  for (const raw of markdown.split("\n")) {
    let line = raw.trim()
    if (!line || line.startsWith("<!--")) continue
    while (line.startsWith("#")) line = line.slice(1)
    if (line.startsWith("- ") || line.startsWith("* ")) line = line.slice(2)
    line = line.trim()
    if (line) return line
  }
  return t("noteFallback")
}

function today(): string {
  return new Date().toISOString().slice(0, 10)
}
