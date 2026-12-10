import { signal } from "@preact/signals"
import { BridgeCallError, bridgeAvailable, callBridge } from "./bridge"
import { collectionsSignal, itemsSignal } from "./library-data"
import { selectedCollectionKey } from "./state"
import type { LibraryItem, Note } from "./types"

export const itemDragType = "application/x-quillore-item"

const virtualCollections = new Set(["all", "recent", "unfiled"])

export type NoteDraft = {
  itemKey: string
  noteKey: string | null
  original: string
  draft: string
}

export const noteDraft = signal<NoteDraft | null>(null)
export const noteSaving = signal(false)
export const savedNoteKeys = signal<Record<string, true>>({})
export const deletePromptKey = signal<string | null>(null)

export type EditToastState = {
  message: string
  undo?: () => void
}

export const editToast = signal<EditToastState | null>(null)

export type CollectionDrop = {
  key: string
  move: boolean
}

export const collectionDrop = signal<CollectionDrop | null>(null)

type OrganizePatch = {
  addCollections?: string[]
  removeCollections?: string[]
  addTags?: string[]
  removeTags?: string[]
}

export function noteDraftDirty(): boolean {
  const current = noteDraft.value
  return current !== null && current.draft !== current.original
}

export function discardNoteDraft(): void {
  noteDraft.value = null
  deletePromptKey.value = null
}

/** Closes a clean draft. A dirty draft asks before it is discarded. */
export function approveNoteLeave(): boolean {
  if (!noteDraft.value) return true
  if (!noteDraftDirty()) {
    discardNoteDraft()
    return true
  }
  const ok = window.confirm("这条笔记还有未保存的修改。离开后会丢弃这些修改。")
  if (!ok) return false
  discardNoteDraft()
  return true
}

let toastTimer = 0

export function dismissEditToast(): void {
  window.clearTimeout(toastTimer)
  editToast.value = null
}

export function showEditToast(message: string, undo?: () => void, duration = 2000): void {
  editToast.value = undo ? { message, undo } : { message }
  window.clearTimeout(toastTimer)
  toastTimer = window.setTimeout(() => {
    editToast.value = null
  }, duration)
}

export function knownTags(): string[] {
  const tags = new Set<string>()
  for (const item of itemsSignal.value) {
    for (const tag of item.tags) tags.add(tag)
  }
  return [...tags].sort((left, right) => left.localeCompare(right, "zh"))
}

export function canDropOnCollection(key: string): boolean {
  return !virtualCollections.has(key) && collectionsSignal.value.some((collection) => collection.key === key)
}

export function dragCarriesItem(transfer: DataTransfer | null): boolean {
  if (!transfer) return false
  return Array.from(transfer.types).includes(itemDragType)
}

export function beginNoteEdit(itemKey: string, note: Note | null): void {
  const nextKey = note?.key ?? null
  const current = noteDraft.value
  if (current && (current.itemKey !== itemKey || current.noteKey !== nextKey)) {
    if (!approveNoteLeave()) return
  }
  noteDraft.value = {
    itemKey,
    noteKey: nextKey,
    original: note?.markdown ?? "",
    draft: note?.markdown ?? "",
  }
  deletePromptKey.value = null
}

export function updateNoteDraft(text: string): void {
  const current = noteDraft.value
  if (!current || noteSaving.value) return
  noteDraft.value = { ...current, draft: text }
}

export async function saveNoteDraft(): Promise<void> {
  const current = noteDraft.value
  if (!current || noteSaving.value) return
  const markdown = current.draft
  const item = itemsSignal.value.find((entry) => entry.key === current.itemKey)
  if (!item) return
  noteSaving.value = true
  try {
    if (!bridgeAvailable()) {
      const key = current.noteKey ?? localNoteKey()
      writeNote(item, current.noteKey, {
        key,
        title: noteTitle(markdown),
        markdown,
        updatedAt: today(),
      })
      savedNoteKeys.value = { ...savedNoteKeys.value, [key]: true }
      noteDraft.value = null
      return
    }
    const params: Record<string, unknown> = { itemKey: current.itemKey, markdown }
    if (current.noteKey) params.noteKey = current.noteKey
    const result = (await callBridge("notes.save", params, 20000)) as { noteKey?: unknown; updatedAt?: unknown }
    const key = typeof result.noteKey === "string" && result.noteKey ? result.noteKey : current.noteKey
    if (!key) throw new BridgeCallError("没有返回笔记标识")
    const fresh = itemsSignal.value.find((entry) => entry.key === current.itemKey) ?? item
    writeNote(fresh, current.noteKey, {
      key,
      title: noteTitle(markdown),
      markdown,
      updatedAt: typeof result.updatedAt === "string" && result.updatedAt ? result.updatedAt : today(),
    })
    savedNoteKeys.value = { ...savedNoteKeys.value, [key]: true }
    if (noteDraft.value?.itemKey === current.itemKey && noteDraft.value.noteKey === current.noteKey) {
      noteDraft.value = null
    }
  } catch (error) {
    showEditToast(errorText(error), undefined, 3600)
  } finally {
    noteSaving.value = false
  }
}

export function askDeleteNote(noteKey: string): void {
  deletePromptKey.value = deletePromptKey.value === noteKey ? null : noteKey
}

export async function deleteNote(itemKey: string, noteKey: string): Promise<void> {
  const item = itemsSignal.value.find((entry) => entry.key === itemKey)
  if (!item) return
  const removed = item.notes.find((note) => note.key === noteKey)
  if (!removed) return
  replaceItem(itemKey, { ...item, notes: item.notes.filter((note) => note.key !== noteKey) })
  if (noteDraft.value?.itemKey === itemKey && noteDraft.value.noteKey === noteKey) noteDraft.value = null
  deletePromptKey.value = null
  const saved = { ...savedNoteKeys.value }
  delete saved[noteKey]
  savedNoteKeys.value = saved
  if (!bridgeAvailable()) return
  try {
    await callBridge("notes.delete", { noteKey }, 20000)
  } catch (error) {
    const fresh = itemsSignal.value.find((entry) => entry.key === itemKey)
    if (fresh && !fresh.notes.some((note) => note.key === noteKey)) {
      replaceItem(itemKey, { ...fresh, notes: [...fresh.notes, removed] })
    }
    showEditToast(errorText(error), undefined, 3600)
  }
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

export function dropItemOnCollection(itemKey: string, collectionKey: string, move: boolean): void {
  if (!itemKey || !canDropOnCollection(collectionKey)) return
  const item = itemsSignal.value.find((entry) => entry.key === itemKey)
  if (!item) return
  const source = selectedCollectionKey.value
  const remove = move && canDropOnCollection(source) && source !== collectionKey ? [source] : []
  const add = item.collectionKeys.includes(collectionKey) ? [] : [collectionKey]
  if (add.length === 0 && remove.length === 0) {
    showEditToast(item.collectionKeys.includes(collectionKey) ? "已在这个分类中" : "没有需要更改的分类")
    return
  }
  const name = collectionsSignal.value.find((collection) => collection.key === collectionKey)?.name ?? "分类"
  const message = remove.length > 0 ? `已移到「${name}」` : `已加入「${name}」`
  void changeMembership(
    itemKey,
    { addCollections: add, removeCollections: remove },
    { addCollections: remove, removeCollections: add },
    message,
  )
}

async function changeMembership(itemKey: string, patch: OrganizePatch, undo: OrganizePatch, success?: string): Promise<void> {
  const before = itemsSignal.value.find((item) => item.key === itemKey)
  if (!before) return
  const addCollections = patch.addCollections ?? []
  const removeCollections = patch.removeCollections ?? []
  const addTags = patch.addTags ?? []
  const removeTags = patch.removeTags ?? []
  if (addCollections.length + removeCollections.length + addTags.length + removeTags.length === 0) return
  replaceItem(itemKey, applyMembership(before, patch))
  if (!bridgeAvailable()) {
    if (success) {
      showEditToast(success, () => {
        const current = itemsSignal.value.find((item) => item.key === itemKey)
        if (current) replaceItem(itemKey, applyMembership(current, undo))
      })
    }
    return
  }
  try {
    await callBridge(
      "items.organize",
      { itemKey, addCollections, removeCollections, addTags, removeTags },
      20000,
    )
    if (success) {
      showEditToast(success, () => {
        void changeMembership(itemKey, undo, patch, "已撤销")
      })
    }
  } catch (error) {
    const fresh = itemsSignal.value.find((item) => item.key === itemKey)
    if (fresh) {
      replaceItem(itemKey, {
        ...fresh,
        tags: before.tags,
        collectionKeys: before.collectionKeys,
      })
    }
    showEditToast(errorText(error), undefined, 3600)
  }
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
    tags: [...tags].sort((left, right) => left.localeCompare(right, "zh")),
  }
}

function writeNote(item: LibraryItem, previousKey: string | null, note: Note): void {
  const notes = previousKey
    ? item.notes.map((entry) => (entry.key === previousKey ? note : entry))
    : [...item.notes.filter((entry) => entry.key !== note.key), note]
  replaceItem(item.key, { ...item, notes })
}

function replaceItem(key: string, next: LibraryItem): void {
  itemsSignal.value = itemsSignal.value.map((item) => (item.key === key ? next : item))
}

function errorText(error: unknown): string {
  if (error instanceof BridgeCallError && error.message.trim()) return error.message
  if (error instanceof Error && error.message.trim()) return error.message
  return "操作失败"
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
  return "笔记"
}

function today(): string {
  return new Date().toISOString().slice(0, 10)
}
