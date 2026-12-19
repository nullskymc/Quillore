import { signal } from "@preact/signals"
import { intlLocale, t, type MessageKey } from "./i18n"
import { collectionsSignal, itemsSignal } from "./library-data"
import type { Attachment, Collection, ItemKind, LibraryItem } from "./types"
import { abbreviateVenue as abbreviateVenueBase, splitPaperTitle, visibleCardTags } from "./venue-tags"

export { splitPaperTitle, visibleCardTags }

export function escapeRegExp(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
}

export function primaryExternalEntry(item: LibraryItem): { label: string; href: string } | null {
  if (item.arxiv) {
    return { label: `arXiv:${item.arxiv}`, href: `https://arxiv.org/abs/${item.arxiv}` }
  }
  if (item.doi) {
    return { label: `DOI:${item.doi}`, href: `https://doi.org/${item.doi}` }
  }
  const trimmed = item.url?.trim()
  const url = trimmed && /^https?:\/\//i.test(trimmed) ? trimmed : null
  if (url) {
    const arxivMatch = /arxiv\.org\/(?:abs|pdf)\/([0-9]+\.[0-9]+(?:v\d+)?)/i.exec(url)
    if (arxivMatch) {
      return { label: `arXiv:${arxivMatch[1]}`, href: url }
    }
    return { label: t("openLink"), href: url }
  }
  return null
}

export function abbreviateVenue(
  item: Pick<LibraryItem, "venue" | "kind" | "year" | "arxiv" | "doi" | "url">,
): string {
  return abbreviateVenueBase(item, t("kindPreprint"))
}

export type SortBy = "added" | "year" | "title" | "author"
export type SortDir = "asc" | "desc"

const SUBCOLLECTIONS_STORAGE_KEY = "quillore.includeSubcollections"

function readIncludeSubcollections(): boolean {
  try {
    const saved = window.localStorage.getItem(SUBCOLLECTIONS_STORAGE_KEY)
    if (saved === "false") return false
    if (saved === "true") return true
  } catch {
    // Ignore storage access failures.
  }
  return true
}

export const includeSubcollections = signal<boolean>(readIncludeSubcollections())

export function toggleIncludeSubcollections(): void {
  const next = !includeSubcollections.value
  includeSubcollections.value = next
  try {
    window.localStorage.setItem(SUBCOLLECTIONS_STORAGE_KEY, String(next))
  } catch {
    // Ignore storage access failures.
  }
}

const VIRTUAL_COLLECTION_KEYS = ["all", "starred", "unfiled", "trash", "recent"] as const

const virtualSet = new Set<string>(VIRTUAL_COLLECTION_KEYS)

export function isVirtualCollection(key: string): boolean {
  return virtualSet.has(key)
}

const virtualCollections: { key: string; labelKey: MessageKey }[] = [
  { key: "all", labelKey: "allPapers" },
  { key: "recent", labelKey: "recentReads" },
  { key: "starred", labelKey: "queueStarred" },
  { key: "unfiled", labelKey: "unfiled" },
  { key: "trash", labelKey: "queueTrash" },
]

export function trashedCount(): number {
  return itemsSignal.value.filter((item) => item.trashedAt != null).length
}

export function childCollections(parentKey: string | null): Collection[] {
  return collectionsSignal.value.filter((collection) => collection.parentKey === parentKey)
}

export function collectionName(key: string): string {
  if (key === "recent") return t("recentReads")
  const virtual = virtualCollections.find((collection) => collection.key === key)
  if (virtual) return t(virtual.labelKey)
  return collectionsSignal.value.find((collection) => collection.key === key)?.name ?? t("paperFallback")
}

function descendantKeys(key: string): Set<string> {
  const keys = new Set<string>([key])
  let grew = true
  while (grew) {
    grew = false
    for (const collection of collectionsSignal.value) {
      if (collection.parentKey && keys.has(collection.parentKey) && !keys.has(collection.key)) {
        keys.add(collection.key)
        grew = true
      }
    }
  }
  return keys
}

function scope(collectionKey: string): LibraryItem[] {
  const allItems = itemsSignal.value
  if (collectionKey === "trash") {
    return allItems
      .filter((item) => item.trashedAt != null)
      .sort((left, right) => (right.trashedAt ?? 0) - (left.trashedAt ?? 0) || left.key.localeCompare(right.key))
  }
  const activeItems = allItems.filter((item) => item.trashedAt == null)
  if (collectionKey === "all") return activeItems
  if (collectionKey === "starred") {
    return activeItems.filter((item) => item.starred === true)
  }
  if (collectionKey === "recent") {
    return activeItems
      .filter((item) => item.recent || item.attachments.some((att) => (att.lastReadPage ?? 0) > 0))
      .sort(
        (left, right) =>
          (right.lastOpenedAt ?? right.updatedAt ?? 0) - (left.lastOpenedAt ?? left.updatedAt ?? 0) ||
          left.key.localeCompare(right.key),
      )
  }
  if (collectionKey === "unfiled") return activeItems.filter((item) => item.collectionKeys.length === 0)
  if (!includeSubcollections.value) {
    return activeItems.filter((item) => item.collectionKeys.includes(collectionKey))
  }
  const keys = descendantKeys(collectionKey)
  return activeItems.filter((item) => item.collectionKeys.some((key) => keys.has(key)))
}

type ScopedTag = {
  tag: string
  count: number
}

export function tagsInScope(collectionKey: string): ScopedTag[] {
  const counts = new Map<string, number>()
  for (const item of scope(collectionKey)) {
    for (const tag of item.tags) {
      counts.set(tag, (counts.get(tag) ?? 0) + 1)
    }
  }
  const loc = intlLocale()
  return [...counts.entries()]
    .map(([tag, count]) => ({ tag, count }))
    .sort((left, right) => right.count - left.count || left.tag.localeCompare(right.tag, loc))
}

function addedTimestamp(item: LibraryItem, collectionKey: string): number {
  if (collectionKey === "recent") {
    return item.lastOpenedAt ?? item.createdAt ?? item.updatedAt ?? 0
  }
  return item.createdAt ?? item.updatedAt ?? 0
}

export function sortLibraryItems(items: LibraryItem[], sortBy: SortBy, sortDir: SortDir, collectionKey: string): LibraryItem[] {
  const factor = sortDir === "asc" ? 1 : -1
  const loc = intlLocale()
  return [...items].sort((left, right) => {
    if (sortBy === "added") {
      const leftTs = addedTimestamp(left, collectionKey)
      const rightTs = addedTimestamp(right, collectionKey)
      if (leftTs !== rightTs) return (leftTs - rightTs) * factor
      if (left.year !== right.year) return (left.year - right.year) * factor
      return left.key.localeCompare(right.key) * factor
    }
    if (sortBy === "year") {
      const leftMissing = left.year <= 0
      const rightMissing = right.year <= 0
      if (leftMissing !== rightMissing) return leftMissing ? 1 : -1
      if (left.year !== right.year) return (left.year - right.year) * factor
      return left.title.localeCompare(right.title, loc)
    }
    if (sortBy === "title") {
      const cmp = left.title.localeCompare(right.title, loc, { sensitivity: "base" })
      if (cmp !== 0) return cmp * factor
      return left.key.localeCompare(right.key)
    }
    const leftAuthor = left.authors[0] ?? ""
    const rightAuthor = right.authors[0] ?? ""
    if (!leftAuthor && rightAuthor) return 1
    if (leftAuthor && !rightAuthor) return -1
    const cmp = leftAuthor.localeCompare(rightAuthor, loc, { sensitivity: "base" })
    if (cmp !== 0) return cmp * factor
    return (left.year - right.year) * -1 || left.title.localeCompare(right.title, loc)
  })
}

export function itemsFor(collectionKey: string, rawQuery: string): LibraryItem[] {
  const scoped = scope(collectionKey)
  const query = rawQuery.trim().toLowerCase()
  if (!query) return scoped
  return scoped.filter((item) => haystack(item).includes(query))
}

export function collectionCount(key: string): number {
  return itemsFor(key, "").length
}

export function findItem(key: string): LibraryItem | null {
  return itemsSignal.value.find((item) => item.key === key) ?? null
}

function haystack(item: LibraryItem): string {
  const parts = splitPaperTitle(item.title)
  return [
    parts.shortName ?? "",
    item.title,
    item.authors.join(" "),
    item.venue,
    item.tags.join(" "),
    String(item.year),
    ...item.attachments.map((attachment) => `${attachment.title} ${attachment.filename ?? ""}`),
    ...item.notes.map((note) => `${note.title} ${note.markdown}`),
  ]
    .join("\n")
    .toLowerCase()
}

type AttachmentKind = "pdf" | "snapshot" | "epub" | "link" | "file"

export function attachmentKind(attachment: Attachment): AttachmentKind {
  if (attachment.linkMode === "linked_url") return "link"
  const type = attachment.contentType.toLowerCase()
  if (type === "application/pdf") return "pdf"
  if (type === "application/epub+zip") return "epub"
  if (type.startsWith("text/html") || attachment.linkMode === "imported_url") return "snapshot"
  return "file"
}

type Availability = "local" | "cloud" | "downloading" | "missing" | "link"

/** Where the bytes are: on this Mac, fetchable from the blob store, or gone. */
export function availability(attachment: Attachment): Availability {
  if (attachment.linkMode === "linked_url") return "link"
  if (attachment.localState === "present" || attachment.localState === "dirty") return "local"
  if (attachment.localState === "downloading") return "downloading"
  return attachment.remoteBackend ? "cloud" : "missing"
}

export function availabilityLabel(state: Availability): string {
  switch (state) {
    case "local":
      return t("availLocal")
    case "cloud":
      return t("availCloud")
    case "downloading":
      return t("availDownloading")
    case "missing":
      return t("availMissing")
    case "link":
      return t("availLink")
  }
}

/** Primary PDF: explicit `primaryAttachmentKey` (if still a PDF), else `paper.pdf`, else first PDF. */
export function primaryPdf(item: LibraryItem): Attachment | null {
  const pdfs = item.attachments.filter((attachment) => attachmentKind(attachment) === "pdf")
  if (pdfs.length === 0) return null
  if (item.primaryAttachmentKey) {
    const explicit = pdfs.find((attachment) => attachment.key === item.primaryAttachmentKey)
    if (explicit) return explicit
  }
  const namedPaper = pdfs.find((attachment) => attachment.filename === "paper.pdf")
  return namedPaper ?? pdfs[0] ?? null
}

export function kindLabel(kind: ItemKind): string {
  switch (kind) {
    case "preprint":
      return t("kindPreprint")
    case "conferencePaper":
      return t("kindConferencePaper")
    case "journalArticle":
      return t("kindJournalArticle")
    case "book":
      return t("kindBook")
    case "bookSection":
      return t("kindBookSection")
    case "thesis":
      return t("kindThesis")
    case "report":
      return t("kindReport")
    case "webpage":
      return t("kindWebpage")
    case "presentation":
      return t("kindPresentation")
    case "document":
      return t("kindDocument")
    default:
      return kind
  }
}

export function authorShort(authors: string[]): string {
  if (authors.length === 0) return t("anonymous")
  const family = authors[0]?.split(/\s+/).filter(Boolean).at(-1) ?? authors[0]
  return authors.length > 1 ? t("authorsEtAl", family) : family
}

export function authorFull(authors: string[]): string {
  if (authors.length === 0) return t("anonymous")
  return authors.join(", ")
}

export function collectionPath(key: string): string {
  const names: string[] = []
  let current = collectionsSignal.value.find((collection) => collection.key === key)
  while (current) {
    names.unshift(current.name)
    const parentKey: string | null = current.parentKey
    current = parentKey ? collectionsSignal.value.find((collection) => collection.key === parentKey) : undefined
  }
  return names.join(" / ")
}

/** Stable hue per tag, so the same tag keeps its colour across views. */
export function tagHue(tag: string): number {
  let hash = 0
  for (const char of tag.toLowerCase()) hash = (hash * 31 + char.charCodeAt(0)) >>> 0
  return hash % 360
}

const stopWords = new Set(["a", "an", "the", "on", "of", "for", "in", "to", "and", "with", "via", "do", "we", "is", "are"])

function familyName(author: string): string {
  return author.split(/\s+/).filter(Boolean).at(-1) ?? author
}

function asciiWord(word: string): string {
  return word.normalize("NFKD").replace(/[^A-Za-z0-9]/g, "")
}

export function citeKey(item: LibraryItem): string {
  const family = asciiWord(item.authors[0] ? familyName(item.authors[0]) : "Unknown") || "Unknown"
  const word =
    item.title
      .split(/[\s:\-–—]+/)
      .map(asciiWord)
      .find((candidate) => candidate && !stopWords.has(candidate.toLowerCase())) ?? ""
  const cap = (text: string) => text.charAt(0).toUpperCase() + text.slice(1)
  return `${cap(family)}${item.year || ""}${cap(word)}`
}

function bibEscape(text: string): string {
  return text.replace(/([&%$#_{}])/g, "\\$1").replace(/~/g, "\\textasciitilde{}").replace(/\^/g, "\\textasciicircum{}")
}

export function bibtex(item: LibraryItem): string {
  const type = item.kind === "journalArticle" ? "article" : item.kind === "conferencePaper" ? "inproceedings" : "misc"
  const authors = item.authors
    .map((author) => {
      const parts = author.split(/\s+/).filter(Boolean)
      if (parts.length < 2) return `{${bibEscape(author)}}`
      const family = parts.pop() as string
      return `${bibEscape(family)}, ${bibEscape(parts.join(" "))}`
    })
    .join(" and ")
  const fields: [string, string][] = [
    ["author", authors],
    ["title", `{${bibEscape(item.title)}}`],
    ["year", item.year ? String(item.year) : ""],
  ]
  if (type === "article") fields.push(["journal", bibEscape(item.venue)])
  else if (type === "inproceedings") fields.push(["booktitle", bibEscape(item.venue)])
  if (item.doi) fields.push(["doi", item.doi])
  if (item.arxiv) fields.push(["eprint", item.arxiv], ["archivePrefix", "arXiv"])
  const body = fields
    .filter(([, value]) => value)
    .map(([name, value]) => `  ${name} = {${value}}`)
    .join(",\n")
  return `@${type}{${citeKey(item)},\n${body}\n}`
}
