import type { Attachment, LibraryItem } from "../types"
import { abbreviateVenue, splitPaperTitle, visibleCardTags, type TitleParts } from "../venue-tags"

export type ItemProgress = {
  text: string
  done: boolean
  ratio: number
  visible: boolean
  page: number
  total: number
}

export type CachedItemDerivations = {
  localeKey: string
  titleParts: TitleParts
  venueBadge: string
  pdf: Attachment | null
  firstAuthor: string
  progress: ItemProgress
  cardTags: { tag: string; hue: number }[]
}

export type ItemDerivationLocale = {
  localeKey: string
  preprintLabel: string
  anonymousLabel: string
  formatEtAl: (family: string) => string
}

const DEFAULT_LOCALE: ItemDerivationLocale = {
  localeKey: "en",
  preprintLabel: "Preprint",
  anonymousLabel: "Anonymous",
  formatEtAl: (family) => `${family} et al.`,
}

function isPdfAttachment(attachment: Attachment): boolean {
  return attachment.linkMode !== "linked_url" && attachment.contentType.toLowerCase() === "application/pdf"
}

function resolvePrimaryPdf(item: LibraryItem): Attachment | null {
  const pdfs = item.attachments.filter(isPdfAttachment)
  if (pdfs.length === 0) return null
  if (item.primaryAttachmentKey) {
    const explicit = pdfs.find((attachment) => attachment.key === item.primaryAttachmentKey)
    if (explicit) return explicit
  }
  const namedPaper = pdfs.find((attachment) => attachment.filename === "paper.pdf")
  return namedPaper ?? pdfs[0] ?? null
}

function resolveAuthorShort(authors: string[], locale: ItemDerivationLocale): string {
  if (authors.length === 0) return locale.anonymousLabel
  const family = authors[0]?.split(/\s+/).filter(Boolean).at(-1) ?? authors[0] ?? ""
  return authors.length > 1 ? locale.formatEtAl(family) : family
}

function computeTagHue(tag: string): number {
  let hash = 0
  for (const char of tag.toLowerCase()) hash = (hash * 31 + char.charCodeAt(0)) >>> 0
  return hash % 360
}

const derivationsCache = new WeakMap<LibraryItem, CachedItemDerivations>()

/**
 * Computes and caches per-LibraryItem display derivations keyed by object reference + locale.
 * LibraryItem snapshots are replaced on mutations, so WeakMap entries stay fresh and GC-safe.
 */
export function getItemDerivations(
  item: LibraryItem,
  locale: ItemDerivationLocale = DEFAULT_LOCALE,
): CachedItemDerivations {
  const cached = derivationsCache.get(item)
  if (cached && cached.localeKey === locale.localeKey) {
    return cached
  }

  const titleParts = splitPaperTitle(item.title)
  const venueBadge = abbreviateVenue(item, locale.preprintLabel)
  const pdf = resolvePrimaryPdf(item)
  const total = pdf?.pageCount ?? 0
  const page = pdf?.lastReadPage ?? 0
  const progress: ItemProgress =
    total > 0 && page > 0
      ? {
          text: `p.${page}/${total}`,
          done: false,
          ratio: Math.min(1, Math.max(0.05, page / total)),
          visible: true,
          page,
          total,
        }
      : page > 0
        ? { text: `p.${page}`, done: false, ratio: 0.2, visible: true, page, total }
        : { text: "", done: false, ratio: 0, visible: false, page, total }

  const firstAuthor = resolveAuthorShort(item.authors, locale)
  const cardTags = visibleCardTags(item.tags, venueBadge)
    .slice(0, 2)
    .map((tag) => ({ tag, hue: computeTagHue(tag) }))

  const computed: CachedItemDerivations = {
    localeKey: locale.localeKey,
    titleParts,
    venueBadge,
    pdf,
    firstAuthor,
    progress,
    cardTags,
  }
  derivationsCache.set(item, computed)
  return computed
}
