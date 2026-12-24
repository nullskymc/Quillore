import { BridgeCallError, bridgeAvailable, callBridge } from "./bridge"
import { t } from "./i18n"
import {
  collectionsSignal,
  itemsSignal,
  libraryError,
  libraryPhase,
  parseCollection,
  parseItem,
  parseLibrarySnapshot,
  parseNote,
  vaultFolderName,
  vaultName,
} from "./library-data"
import { pruneDeskSelection } from "./state"
import type { Collection, LibraryDelta, LibraryItem, Note } from "./types"

let librarySnapshotSeq = 0

export async function refreshLibrary(): Promise<void> {
  const seq = ++librarySnapshotSeq
  try {
    const raw = bridgeAvailable()
      ? await callBridge("library.snapshot", undefined, 30000)
      : await fetchDevSnapshot()
    if (seq !== librarySnapshotSeq) return
    const snapshot = parseLibrarySnapshot(raw)
    collectionsSignal.value = snapshot.collections
    itemsSignal.value = snapshot.items
    pruneDeskSelection(snapshot.items.map((item) => item.key))
    vaultName.value = vaultFolderName(snapshot.vaultRoot)
    libraryError.value = null
    libraryPhase.value = "ready"
  } catch (error) {
    if (seq !== librarySnapshotSeq) return
    const vaultError = error instanceof BridgeCallError && error.category === "vault"
    if (vaultError || !bridgeAvailable()) {
      collectionsSignal.value = []
      itemsSignal.value = []
      pruneDeskSelection([])
      vaultName.value = ""
      libraryError.value = null
      libraryPhase.value = "unconfigured"
      return
    }
    libraryError.value = error instanceof Error && error.message ? error.message : t("operationFailed")
    libraryPhase.value = "error"
  }
}

export function notePreviewFromMarkdown(markdown: string, maxLength = 200): string {
  const plain = markdown
    .replace(/^---[\s\S]*?---\s*/, "")
    .replace(/^#+\s+.*$/gm, "")
    .replace(/!\[[^\]]*\]\([^)]+\)/g, " ")
    .replace(/\[([^\]]+)\]\([^)]+\)/g, "$1")
    .replace(/[`*_>#|]/g, "")
    .replace(/\s+/g, " ")
    .trim()
  if (plain.length <= maxLength) return plain
  return `${plain.slice(0, maxLength - 1).trimEnd()}…`
}

function mergeCachedNoteBodies(existing: LibraryItem | undefined, incoming: LibraryItem): LibraryItem {
  if (!existing || existing.notes.length === 0 || incoming.notes.length === 0) return incoming
  const cachedByKey = new Map<string, Note>()
  for (const note of existing.notes) {
    if (typeof note.markdown === "string") cachedByKey.set(note.key, note)
  }
  if (cachedByKey.size === 0) return incoming
  let changed = false
  const mergedNotes = incoming.notes.map((note) => {
    if (typeof note.markdown === "string") return note
    const cached = cachedByKey.get(note.key)
    if (!cached) return note
    if (cached.updatedAt === note.updatedAt && (note.preview === undefined || cached.preview === note.preview)) {
      changed = true
      return { ...note, markdown: cached.markdown }
    }
    return note
  })
  return changed ? { ...incoming, notes: mergedNotes } : incoming
}

export function parseLibraryDelta(value: unknown): LibraryDelta | null {
  if (!value || typeof value !== "object") return null
  const row = value as Record<string, unknown>
  const upsertItems = Array.isArray(row.upsertItems)
    ? row.upsertItems.map(parseItem).filter((item): item is LibraryItem => item !== null)
    : undefined
  const removeItemKeys = Array.isArray(row.removeItemKeys)
    ? row.removeItemKeys.filter((key): key is string => typeof key === "string" && key.length > 0)
    : undefined
  const upsertCollections = Array.isArray(row.upsertCollections)
    ? row.upsertCollections.map(parseCollection).filter((col): col is Collection => col !== null)
    : undefined
  const removeCollectionKeys = Array.isArray(row.removeCollectionKeys)
    ? row.removeCollectionKeys.filter((key): key is string => typeof key === "string" && key.length > 0)
    : undefined
  if (
    upsertItems === undefined &&
    removeItemKeys === undefined &&
    upsertCollections === undefined &&
    removeCollectionKeys === undefined
  ) {
    return null
  }
  return { upsertItems, removeItemKeys, upsertCollections, removeCollectionKeys }
}

/**
 * Applies a targeted delta payload directly to `collectionsSignal` and `itemsSignal`
 * without calling `library.snapshot`. Returns true when a valid delta was applied.
 */
export function applyLibraryDelta(rawDelta: unknown): boolean {
  const delta = parseLibraryDelta(rawDelta)
  if (!delta) return false
  librarySnapshotSeq += 1

  const removedCollectionSet = new Set(delta.removeCollectionKeys ?? [])
  const upsertCols = delta.upsertCollections ?? []
  if (removedCollectionSet.size > 0 || upsertCols.length > 0) {
    const colMap = new Map<string, Collection>()
    for (const col of collectionsSignal.value) {
      if (!removedCollectionSet.has(col.key)) colMap.set(col.key, col)
    }
    for (const col of upsertCols) {
      colMap.set(col.key, col)
    }
    collectionsSignal.value = [...colMap.values()].sort(
      (left, right) => left.name.localeCompare(right.name) || left.key.localeCompare(right.key),
    )
  }

  const removedItemSet = new Set(delta.removeItemKeys ?? [])
  const upsertItems = delta.upsertItems ?? []
  if (removedItemSet.size > 0 || upsertItems.length > 0 || removedCollectionSet.size > 0) {
    const upsertMap = new Map<string, LibraryItem>()
    for (const item of upsertItems) upsertMap.set(item.key, item)

    const seen = new Set<string>()
    const nextItems: LibraryItem[] = []
    for (const current of itemsSignal.value) {
      if (removedItemSet.has(current.key)) continue
      const replacement = upsertMap.get(current.key)
      if (replacement) {
        seen.add(current.key)
        nextItems.push(mergeCachedNoteBodies(current, replacement))
      } else if (removedCollectionSet.size > 0 && current.collectionKeys.some((k) => removedCollectionSet.has(k))) {
        nextItems.push({
          ...current,
          collectionKeys: current.collectionKeys.filter((k) => !removedCollectionSet.has(k)),
        })
      } else {
        nextItems.push(current)
      }
    }

    const inserted: LibraryItem[] = []
    for (const item of upsertItems) {
      if (!seen.has(item.key)) inserted.push(item)
    }
    itemsSignal.value = inserted.length > 0 ? [...inserted, ...nextItems] : nextItems
    if (removedItemSet.size > 0) {
      pruneDeskSelection(itemsSignal.value.map((item) => item.key))
    }
  }

  return true
}

export function patchNoteInItem(itemKey: string, note: Note, previousKey?: string | null): void {
  const current = itemsSignal.value.find((entry) => entry.key === itemKey)
  if (!current) return
  const targetKey = previousKey ?? note.key
  const exists = current.notes.some((entry) => entry.key === targetKey)
  const notes = exists
    ? current.notes.map((entry) => (entry.key === targetKey ? note : entry))
    : [...current.notes.filter((entry) => entry.key !== note.key), note]
  itemsSignal.value = itemsSignal.value.map((entry) => (entry.key === itemKey ? { ...current, notes } : entry))
}

/**
 * Fetches the full `notes.markdown` body on demand via `notes.get` and caches it in `itemsSignal`.
 */
export async function loadNoteBody(itemKey: string, noteKey: string): Promise<Note | null> {
  const item = itemsSignal.value.find((entry) => entry.key === itemKey)
  const existing = item?.notes.find((note) => note.key === noteKey) ?? null
  if (!bridgeAvailable()) {
    return existing ? { ...existing, markdown: existing.markdown ?? "" } : null
  }
  const raw = await callBridge("notes.get", { noteKey }, 15000)
  const parsed = parseNote(raw)
  if (!parsed || typeof parsed.markdown !== "string") {
    throw new BridgeCallError(t("operationFailed"))
  }
  const fullNote: Note = {
    ...parsed,
    preview: parsed.preview ?? notePreviewFromMarkdown(parsed.markdown),
  }
  patchNoteInItem(itemKey, fullNote, noteKey)
  return fullNote
}

async function fetchDevSnapshot(): Promise<unknown> {
  const response = await fetch("/__quillore/snapshot")
  if (!response.ok) throw new Error(t("vaultNotConnected"))
  return response.json()
}
