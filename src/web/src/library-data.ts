import { batch, signal } from "@preact/signals"
import { bridgeAvailable } from "./bridge"
import { t } from "./i18n"
import type { Attachment, Collection, LibraryItem, LibrarySnapshot, LinkMode, LocalState, Note, PdfZoomMode, ReadStatus } from "./types"

const liveAtStart = bridgeAvailable() || __QUILLORE_DEV_PDF__

/** The collection tree the sidebar reads. Fixtures in the browser, the vault in the app. */
export const collectionsSignal = signal<Collection[]>([])

/** Top-level items, including every attachment and note. */
export const itemsSignal = signal<LibraryItem[]>([])

export type LibraryPhase = "sample" | "loading" | "ready" | "unconfigured" | "error"

export const libraryPhase = signal<LibraryPhase>(liveAtStart ? "loading" : "sample")

let sampleFixturesModulePromise: Promise<typeof import("./fixtures")> | null = null

/**
 * Dynamically loads sample browser fixtures when running without the native
 * bridge or dev vault. Desktop and dev-vault sessions never request this chunk.
 */
export function loadSampleFixtures(): Promise<void> {
  if (bridgeAvailable() || __QUILLORE_DEV_PDF__) {
    return Promise.resolve()
  }
  if (!sampleFixturesModulePromise) {
    sampleFixturesModulePromise = import("./fixtures").catch((error: unknown) => {
      sampleFixturesModulePromise = null
      throw error
    })
  }
  return sampleFixturesModulePromise
    .then(({ collections, libraryItems }) => {
      if (libraryPhase.value !== "sample") return
      batch(() => {
        if (collectionsSignal.value.length === 0) {
          collectionsSignal.value = collections
        }
        if (itemsSignal.value.length === 0) {
          itemsSignal.value = libraryItems
        }
      })
    })
    .catch((error: unknown) => {
      console.error("[Quillore] Failed to load sample fixtures", error)
    })
}

/** Last transient error message from a failed library snapshot refresh. */
export const libraryError = signal<string | null>(null)

/** Last path component of the connected vault. */
export const vaultName = signal("")

const linkModes = new Set<LinkMode>(["imported_file", "imported_url", "linked_file", "linked_url"])
const localStates = new Set<LocalState>(["present", "missing", "downloading", "dirty"])

const namedEntities: Record<string, string> = {
  amp: "&",
  lt: "<",
  gt: ">",
  quot: '"',
  apos: "'",
  nbsp: " ",
}

/** Decode common HTML entities and numeric character references in Zotero metadata strings. */
function decodeHtmlEntities(input: string): string {
  if (!input.includes("&")) return input
  return input.replace(/&(#x[0-9a-fA-F]+|#\d+|amp|lt|gt|quot|apos|nbsp);/gi, (full, entity: string) => {
    if (entity.startsWith("#x") || entity.startsWith("#X")) {
      const code = Number.parseInt(entity.slice(2), 16)
      if (Number.isFinite(code) && code > 0 && code <= 0x10ffff && (code < 0xd800 || code > 0xdfff)) {
        return String.fromCodePoint(code)
      }
      return full
    }
    if (entity.startsWith("#")) {
      const code = Number.parseInt(entity.slice(1), 10)
      if (Number.isFinite(code) && code > 0 && code <= 0x10ffff && (code < 0xd800 || code > 0xdfff)) {
        return String.fromCodePoint(code)
      }
      return full
    }
    return namedEntities[entity.toLowerCase()] ?? full
  })
}

function text(value: unknown, fallback = ""): string {
  return typeof value === "string" ? value : fallback
}

function decodedText(value: unknown, fallback = ""): string {
  return decodeHtmlEntities(text(value, fallback))
}

function nullableText(value: unknown): string | null {
  if (typeof value !== "string") return null
  const trimmed = value.trim()
  return trimmed ? trimmed : null
}

function decodedNullableText(value: unknown): string | null {
  const raw = nullableText(value)
  if (raw === null) return null
  const decoded = decodeHtmlEntities(raw).trim()
  return decoded ? decoded : null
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

function zoomModeOrNull(value: unknown): PdfZoomMode | null {
  return value === "fit-width" || value === "fit-page" || value === "manual" ? value : null
}

function readStatusOrNull(value: unknown): ReadStatus | null {
  return value === "inbox" || value === "reading" || value === "read" ? value : null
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
    lastReadPage: numberOrNull(row.lastReadPage),
    lastReadScale: numberOrNull(row.lastReadScale),
    lastReadZoomMode: zoomModeOrNull(row.lastReadZoomMode),
    lastReadDestY: numberOrNull(row.lastReadDestY),
    autoCrop: typeof row.autoCrop === "boolean" ? row.autoCrop : null,
  }
}

export function parseNote(value: unknown): Note | null {
  if (!value || typeof value !== "object") return null
  const row = value as Record<string, unknown>
  const key = text(row.key)
  if (!key) return null
  const markdown = typeof row.markdown === "string" ? row.markdown : undefined
  const preview = typeof row.preview === "string" ? row.preview : undefined
  return {
    key,
    title: text(row.title, t("noteFallback")),
    ...(markdown !== undefined ? { markdown } : {}),
    ...(preview !== undefined ? { preview } : {}),
    updatedAt: text(row.updatedAt),
  }
}

export function parseCollection(value: unknown): Collection | null {
  if (!value || typeof value !== "object") return null
  const collection = value as Record<string, unknown>
  const key = text(collection.key)
  if (!key) return null
  const parent = collection.parentKey
  return { key, name: text(collection.name), parentKey: typeof parent === "string" && parent ? parent : null }
}

export function parseItem(value: unknown): LibraryItem | null {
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
    title: decodedText(row.title),
    authors,
    year: numberOrNull(row.year) ?? 0,
    venue: decodedText(row.venue),
    kind: text(row.kind, "document"),
    doi: nullableText(row.doi),
    arxiv: nullableText(row.arxiv),
    abstract: decodedText(row.abstract),
    tags,
    collectionKeys,
    attachments,
    notes,
    recent: row.recent === true,
    lastOpenedAt: numberOrNull(row.lastOpenedAt),
    url: nullableText(row.url),
    dateRaw: nullableText(row.dateRaw),
    publisher: decodedNullableText(row.publisher),
    pages: nullableText(row.pages),
    volume: nullableText(row.volume),
    issue: nullableText(row.issue),
    proceedingsTitle: decodedNullableText(row.proceedingsTitle),
    conferenceName: decodedNullableText(row.conferenceName),
    place: nullableText(row.place),
    createdAt: numberOrNull(row.createdAt),
    updatedAt: numberOrNull(row.updatedAt),
    starred: row.starred === true,
    readStatus: readStatusOrNull(row.readStatus),
    effectiveReadStatus: readStatusOrNull(row.effectiveReadStatus) ?? undefined,
    trashedAt: numberOrNull(row.trashedAt),
    coverAnnotationKey: nullableText(row.coverAnnotationKey),
    primaryAttachmentKey: nullableText(row.primaryAttachmentKey),
  }
}

export function parseLibrarySnapshot(value: unknown): LibrarySnapshot {
  const row = value && typeof value === "object" ? (value as Record<string, unknown>) : {}
  const collections = Array.isArray(row.collections)
    ? row.collections.map(parseCollection).filter((item): item is Collection => item !== null)
    : []
  const items = Array.isArray(row.items) ? row.items.map(parseItem).filter((item): item is LibraryItem => item !== null) : []
  return { vaultRoot: text(row.vaultRoot), collections, items }
}

export function vaultFolderName(vaultRoot: string): string {
  const trimmed = vaultRoot.replace(/\/+$/, "")
  const name = trimmed.split("/").pop()
  return name || t("libraryDefaultName")
}
