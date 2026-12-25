import { computed, signal } from "@preact/signals"
import { intlLocale, t, type MessageKey } from "./i18n"
import { collectionsSignal, itemsSignal } from "./library-data"
import type { Attachment, Collection, ItemKind, LibraryItem } from "./types"
import { abbreviateVenue as abbreviateVenueBase, splitPaperTitle, visibleCardTags, type TitleParts } from "./venue-tags"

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

const EMPTY_COLLECTIONS: Collection[] = []
const EMPTY_ITEM_INDICES: ReadonlySet<number> = new Set<number>()

const childrenByParent = computed<Map<string | null, Collection[]>>(() => {
  const map = new Map<string | null, Collection[]>()
  for (const collection of collectionsSignal.value) {
    const parentKey = collection.parentKey
    let list = map.get(parentKey)
    if (!list) {
      list = []
      map.set(parentKey, list)
    }
    list.push(collection)
  }
  return map
})

function descendantKeysFromMap(byParent: Map<string | null, Collection[]>, key: string): Set<string> {
  const visited = new Set<string>([key])
  const stack = [key]
  while (stack.length > 0) {
    const current = stack.pop()!
    if (!current) continue
    const children = byParent.get(current)
    if (!children) continue
    for (const child of children) {
      if (!visited.has(child.key)) {
        visited.add(child.key)
        stack.push(child.key)
      }
    }
  }
  return visited
}

const collectionCounts = computed<Map<string, number>>(() => {
  const items = itemsSignal.value
  const collections = collectionsSignal.value
  const recursive = includeSubcollections.value
  const byParent = childrenByParent.value

  let all = 0
  let recent = 0
  let starred = 0
  let unfiled = 0
  let trash = 0
  const directItems = new Map<string, Set<number>>()

  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]
    if (item.trashedAt != null) {
      trash += 1
      continue
    }
    all += 1
    if (item.starred === true) starred += 1
    if (item.recent || item.attachments.some((att) => (att.lastReadPage ?? 0) > 0)) recent += 1
    if (item.collectionKeys.length === 0) {
      unfiled += 1
    } else {
      for (const key of item.collectionKeys) {
        let set = directItems.get(key)
        if (!set) {
          set = new Set<number>()
          directItems.set(key, set)
        }
        set.add(i)
      }
    }
  }

  const counts = new Map<string, number>()

  if (!recursive) {
    for (const collection of collections) {
      counts.set(collection.key, directItems.get(collection.key)?.size ?? 0)
    }
    for (const [key, set] of directItems) {
      if (!counts.has(key)) counts.set(key, set.size)
    }
  } else {
    const resolved = new Map<string, ReadonlySet<number>>()
    const visiting = new Set<string>()

    const resolveAcyclic = (key: string): { items: ReadonlySet<number>; cycle: boolean } => {
      const cached = resolved.get(key)
      if (cached) return { items: cached, cycle: false }
      if (visiting.has(key)) return { items: EMPTY_ITEM_INDICES, cycle: true }

      const direct = directItems.get(key)
      const children = key ? byParent.get(key) : undefined
      if (!children || children.length === 0) {
        const leaf = direct ?? EMPTY_ITEM_INDICES
        resolved.set(key, leaf)
        return { items: leaf, cycle: false }
      }

      visiting.add(key)
      const merged = new Set<number>(direct)
      let cycle = false
      for (const child of children) {
        const childRes = resolveAcyclic(child.key)
        if (childRes.cycle) cycle = true
        for (const index of childRes.items) merged.add(index)
      }
      visiting.delete(key)

      if (!cycle) {
        resolved.set(key, merged)
      }
      return { items: merged, cycle }
    }

    const countForKey = (key: string): number => {
      const res = resolveAcyclic(key)
      if (!res.cycle) return res.items.size
      const merged = new Set<number>()
      for (const descKey of descendantKeysFromMap(byParent, key)) {
        const direct = directItems.get(descKey)
        if (direct) {
          for (const index of direct) merged.add(index)
        }
      }
      return merged.size
    }

    for (const collection of collections) {
      if (!counts.has(collection.key)) {
        counts.set(collection.key, countForKey(collection.key))
      }
    }
    for (const key of directItems.keys()) {
      if (!counts.has(key)) {
        counts.set(key, countForKey(key))
      }
    }
  }

  counts.set("all", all)
  counts.set("recent", recent)
  counts.set("starred", starred)
  counts.set("unfiled", unfiled)
  counts.set("trash", trash)
  return counts
})

export function trashedCount(): number {
  return collectionCounts.value.get("trash") ?? 0
}

export function childCollections(parentKey: string | null): Collection[] {
  return childrenByParent.value.get(parentKey) ?? EMPTY_COLLECTIONS
}

export function collectionName(key: string): string {
  if (key === "recent") return t("recentReads")
  const virtual = virtualCollections.find((collection) => collection.key === key)
  if (virtual) return t(virtual.labelKey)
  return collectionsSignal.value.find((collection) => collection.key === key)?.name ?? t("paperFallback")
}

function descendantKeys(key: string): Set<string> {
  return descendantKeysFromMap(childrenByParent.value, key)
}

const collatorCache = new Map<string, Intl.Collator>()

export function getCollator(locale?: string, sensitivity?: "base"): Intl.Collator {
  const cacheKey = `${locale ?? ""}\u0000${sensitivity ?? ""}`
  let collator = collatorCache.get(cacheKey)
  if (!collator) {
    collator = sensitivity ? new Intl.Collator(locale, { sensitivity }) : new Intl.Collator(locale)
    collatorCache.set(cacheKey, collator)
  }
  return collator
}

type ItemSearchIndex = {
  titleParts: TitleParts
  deskText?: string
  paletteHaystack?: string
}

const itemSearchIndexCache = new WeakMap<LibraryItem, ItemSearchIndex>()

function getItemSearchIndex(item: LibraryItem): ItemSearchIndex {
  let entry = itemSearchIndexCache.get(item)
  if (!entry) {
    entry = { titleParts: splitPaperTitle(item.title) }
    itemSearchIndexCache.set(item, entry)
  }
  return entry
}

export function matchesDeskFilter(item: LibraryItem, normalizedNeedle: string): boolean {
  if (!normalizedNeedle) return true
  const entry = getItemSearchIndex(item)
  if (entry.deskText === undefined) {
    entry.deskText = [
      entry.titleParts.shortName ?? "",
      item.title,
      ...item.authors,
      item.venue,
      ...item.tags,
      item.abstract,
    ]
      .join("\u0000")
      .toLowerCase()
  }
  return entry.deskText.includes(normalizedNeedle)
}

const itemsByKey = computed<Map<string, LibraryItem>>(() => {
  const map = new Map<string, LibraryItem>()
  for (const item of itemsSignal.value) {
    if (!map.has(item.key)) {
      map.set(item.key, item)
    }
  }
  return map
})

function scope(collectionKey: string): LibraryItem[] {
  const allItems = itemsSignal.value
  if (collectionKey === "trash") {
    const keyCollator = getCollator()
    return allItems
      .filter((item) => item.trashedAt != null)
      .sort((left, right) => (right.trashedAt ?? 0) - (left.trashedAt ?? 0) || keyCollator.compare(left.key, right.key))
  }
  const activeItems = allItems.filter((item) => item.trashedAt == null)
  if (collectionKey === "all") return activeItems
  if (collectionKey === "starred") {
    return activeItems.filter((item) => item.starred === true)
  }
  if (collectionKey === "recent") {
    const keyCollator = getCollator()
    return activeItems
      .filter((item) => item.recent || item.attachments.some((att) => (att.lastReadPage ?? 0) > 0))
      .sort(
        (left, right) =>
          (right.lastOpenedAt ?? right.updatedAt ?? 0) - (left.lastOpenedAt ?? left.updatedAt ?? 0) ||
          keyCollator.compare(left.key, right.key),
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
  const locCollator = getCollator(intlLocale())
  return [...counts.entries()]
    .map(([tag, count]) => ({ tag, count }))
    .sort((left, right) => right.count - left.count || locCollator.compare(left.tag, right.tag))
}

function addedTimestamp(item: LibraryItem, collectionKey: string): number {
  if (collectionKey === "recent") {
    return item.lastOpenedAt ?? item.createdAt ?? item.updatedAt ?? 0
  }
  return item.createdAt ?? item.updatedAt ?? 0
}

export function sortLibraryItems(items: LibraryItem[], sortBy: SortBy, sortDir: SortDir, collectionKey: string): LibraryItem[] {
  const factor = sortDir === "asc" ? 1 : -1
  if (sortBy === "added") {
    const keyCollator = getCollator()
    return [...items].sort((left, right) => {
      const leftTs = addedTimestamp(left, collectionKey)
      const rightTs = addedTimestamp(right, collectionKey)
      if (leftTs !== rightTs) return (leftTs - rightTs) * factor
      if (left.year !== right.year) return (left.year - right.year) * factor
      return keyCollator.compare(left.key, right.key) * factor
    })
  }
  const loc = intlLocale()
  if (sortBy === "year") {
    const locCollator = getCollator(loc)
    return [...items].sort((left, right) => {
      const leftMissing = left.year <= 0
      const rightMissing = right.year <= 0
      if (leftMissing !== rightMissing) return leftMissing ? 1 : -1
      if (left.year !== right.year) return (left.year - right.year) * factor
      return locCollator.compare(left.title, right.title)
    })
  }
  if (sortBy === "title") {
    const baseCollator = getCollator(loc, "base")
    const keyCollator = getCollator()
    return [...items].sort((left, right) => {
      const cmp = baseCollator.compare(left.title, right.title)
      if (cmp !== 0) return cmp * factor
      return keyCollator.compare(left.key, right.key)
    })
  }
  const baseCollator = getCollator(loc, "base")
  const locCollator = getCollator(loc)
  return [...items].sort((left, right) => {
    const leftAuthor = left.authors[0] ?? ""
    const rightAuthor = right.authors[0] ?? ""
    if (!leftAuthor && rightAuthor) return 1
    if (leftAuthor && !rightAuthor) return -1
    const cmp = baseCollator.compare(leftAuthor, rightAuthor)
    if (cmp !== 0) return cmp * factor
    return (left.year - right.year) * -1 || locCollator.compare(left.title, right.title)
  })
}

export type ItemsForOptions = {
  limit?: number
  predicate?: (item: LibraryItem) => boolean
}

export function itemsFor(collectionKey: string, rawQuery: string, options?: ItemsForOptions): LibraryItem[] {
  const limit = options?.limit
  const predicate = options?.predicate
  if (limit !== undefined && limit <= 0) return []

  const query = rawQuery.trim().toLowerCase()
  const hasLimit = limit !== undefined && Number.isFinite(limit)

  if (collectionKey === "trash" || collectionKey === "recent") {
    const scoped = scope(collectionKey)
    if (!query && !predicate && !hasLimit) return scoped
    const result: LibraryItem[] = []
    for (const item of scoped) {
      if (predicate && !predicate(item)) continue
      if (query && !haystack(item).includes(query)) continue
      result.push(item)
      if (hasLimit && result.length >= limit) break
    }
    return result
  }

  if (!query && !predicate && !hasLimit) {
    return scope(collectionKey)
  }

  const allItems = itemsSignal.value
  const recursive = includeSubcollections.value
  const allowedKeys =
    collectionKey === "all" ||
    collectionKey === "starred" ||
    collectionKey === "unfiled" ||
    !recursive
      ? null
      : descendantKeys(collectionKey)

  const result: LibraryItem[] = []
  for (let i = 0; i < allItems.length; i += 1) {
    const item = allItems[i]
    if (item.trashedAt != null) continue
    if (collectionKey === "starred") {
      if (item.starred !== true) continue
    } else if (collectionKey === "unfiled") {
      if (item.collectionKeys.length !== 0) continue
    } else if (collectionKey !== "all") {
      if (allowedKeys) {
        if (!item.collectionKeys.some((key) => allowedKeys.has(key))) continue
      } else if (!item.collectionKeys.includes(collectionKey)) {
        continue
      }
    }
    if (predicate && !predicate(item)) continue
    if (query && !haystack(item).includes(query)) continue
    result.push(item)
    if (hasLimit && result.length >= limit) break
  }
  return result
}

export function collectionCount(key: string): number {
  return collectionCounts.value.get(key) ?? 0
}

export function findItem(key: string): LibraryItem | null {
  return itemsByKey.value.get(key) ?? null
}

function haystack(item: LibraryItem): string {
  const entry = getItemSearchIndex(item)
  if (entry.paletteHaystack === undefined) {
    entry.paletteHaystack = [
      entry.titleParts.shortName ?? "",
      item.title,
      item.authors.join(" "),
      item.venue,
      item.tags.join(" "),
      String(item.year),
      ...item.attachments.map((attachment) => `${attachment.title} ${attachment.filename ?? ""}`),
      ...item.notes.map((note) => `${note.title} ${note.preview ?? note.markdown ?? ""}`),
    ]
      .join("\n")
      .toLowerCase()
  }
  return entry.paletteHaystack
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
