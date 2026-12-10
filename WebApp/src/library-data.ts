import { signal } from "@preact/signals"
import { bridgeAvailable } from "./bridge"
import { collections as sampleCollections, libraryItems as sampleItems } from "./fixtures"
import type { Attachment, Collection, LibraryItem, LibrarySnapshot, LinkMode, LocalState, Note } from "./types"

const liveAtStart = bridgeAvailable() || __QUILLORE_DEV_PDF__

/** The collection tree the sidebar reads. Fixtures in the browser, the vault in the app. */
export const collectionsSignal = signal<Collection[]>(liveAtStart ? [] : sampleCollections)

/** Top-level items, including every attachment and note. */
export const itemsSignal = signal<LibraryItem[]>(liveAtStart ? [] : sampleItems)

export type LibraryPhase = "sample" | "loading" | "ready" | "unconfigured"

export const libraryPhase = signal<LibraryPhase>(liveAtStart ? "loading" : "sample")

/** Last path component of the connected vault. */
export const vaultName = signal("")

const linkModes = new Set<LinkMode>(["imported_file", "imported_url", "linked_file", "linked_url"])
const localStates = new Set<LocalState>(["present", "missing", "downloading", "dirty"])

function text(value: unknown, fallback = ""): string {
  return typeof value === "string" ? value : fallback
}

function nullableText(value: unknown): string | null {
  if (typeof value !== "string") return null
  const trimmed = value.trim()
  return trimmed ? trimmed : null
}

function numberOrNull(value: unknown): number | null {
  return typeof value === "number" && Number.isFinite(value) ? value : null
}

function linkMode(value: unknown): LinkMode {
  return typeof value === "string" && linkModes.has(value as LinkMode) ? (value as LinkMode) : "linked_url"
}

function localState(value: unknown): LocalState {
  return typeof value === "string" && localStates.has(value as LocalState) ? (value as LocalState) : "missing"
}

function parseAttachment(value: unknown): Attachment | null {
  if (!value || typeof value !== "object") return null
  const row = value as Record<string, unknown>
  const key = text(row.key)
  if (!key) return null
  return {
    key,
    title: text(row.title),
    filename: nullableText(row.filename),
    contentType: text(row.contentType, "application/octet-stream"),
    linkMode: linkMode(row.linkMode),
    localState: localState(row.localState),
    remoteBackend: nullableText(row.remoteBackend),
    url: nullableText(row.url),
    sizeBytes: numberOrNull(row.sizeBytes),
    pageCount: numberOrNull(row.pageCount),
    annotationCount: numberOrNull(row.annotationCount) ?? 0,
  }
}

function parseNote(value: unknown): Note | null {
  if (!value || typeof value !== "object") return null
  const row = value as Record<string, unknown>
  const key = text(row.key)
  if (!key) return null
  return {
    key,
    title: text(row.title, "笔记"),
    markdown: text(row.markdown),
    updatedAt: text(row.updatedAt),
  }
}

function parseItem(value: unknown): LibraryItem | null {
  if (!value || typeof value !== "object") return null
  const row = value as Record<string, unknown>
  const key = text(row.key)
  if (!key) return null
  const authors = Array.isArray(row.authors) ? row.authors.filter((author): author is string => typeof author === "string") : []
  const tags = Array.isArray(row.tags) ? row.tags.filter((tag): tag is string => typeof tag === "string") : []
  const collectionKeys = Array.isArray(row.collectionKeys)
    ? row.collectionKeys.filter((item): item is string => typeof item === "string")
    : []
  const attachments = Array.isArray(row.attachments)
    ? row.attachments.map(parseAttachment).filter((item): item is Attachment => item !== null)
    : []
  const notes = Array.isArray(row.notes) ? row.notes.map(parseNote).filter((item): item is Note => item !== null) : []
  return {
    key,
    title: text(row.title),
    authors,
    year: numberOrNull(row.year) ?? 0,
    venue: text(row.venue),
    kind: text(row.kind, "document"),
    doi: nullableText(row.doi),
    arxiv: nullableText(row.arxiv),
    abstract: text(row.abstract),
    tags,
    collectionKeys,
    attachments,
    notes,
    recent: row.recent === true,
    lastOpenedAt: numberOrNull(row.lastOpenedAt),
  }
}

export function parseLibrarySnapshot(value: unknown): LibrarySnapshot {
  const row = value && typeof value === "object" ? (value as Record<string, unknown>) : {}
  const collections = Array.isArray(row.collections)
    ? row.collections.flatMap((item) => {
        if (!item || typeof item !== "object") return []
        const collection = item as Record<string, unknown>
        const key = text(collection.key)
        if (!key) return []
        const parent = collection.parentKey
        return [{ key, name: text(collection.name), parentKey: typeof parent === "string" && parent ? parent : null }]
      })
    : []
  const items = Array.isArray(row.items) ? row.items.map(parseItem).filter((item): item is LibraryItem => item !== null) : []
  return { vaultRoot: text(row.vaultRoot), collections, items }
}

export function vaultFolderName(vaultRoot: string): string {
  const trimmed = vaultRoot.replace(/\/+$/, "")
  const name = trimmed.split("/").pop()
  return name || "文献库"
}
