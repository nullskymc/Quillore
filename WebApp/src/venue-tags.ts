export type TitleParts = {
  shortName: string | null
  subtitle: string
}

const PREP_PREFIX_RE = /^(on|towards?|a|an|the|in|of|for|about|beyond|rethinking)\b/i
const ACRONYM_OR_TAG_RE = /([A-Z]{2,}|[-_0-9])/

export function splitPaperTitle(title: string): TitleParts {
  const cleaned = title.trim()
  if (!cleaned) return { shortName: null, subtitle: "" }
  const match = /^(.+?)(?::\s+|：\s*|\s+—\s+)(.+)$/.exec(cleaned)
  if (!match) return { shortName: null, subtitle: cleaned }

  const prefix = match[1].trim()
  const subtitle = match[2].trim()
  if (!subtitle || prefix.length < 2 || prefix.length > 26 || !/[A-Za-z0-9]/.test(prefix)) {
    return { shortName: null, subtitle: cleaned }
  }
  if (PREP_PREFIX_RE.test(prefix) && !ACRONYM_OR_TAG_RE.test(prefix)) {
    return { shortName: null, subtitle: cleaned }
  }
  return { shortName: prefix, subtitle }
}

const KNOWN_VENUE_RULES: [RegExp, string][] = [
  [/^Findings of the Association for Computational Linguistics:\s*([A-Z0-9-]+)/i, "Findings $1"],
  [/Advances in Neural Information Processing Systems/i, "NeurIPS"],
  [/IEEE Transactions on Pattern Analysis and Machine Intelligence/i, "TPAMI"],
  [/IEEE Transactions on Medical Imaging/i, "TMI"],
  [/International Journal of Computer Vision/i, "IJCV"],
  [/Journal of Machine Learning Research/i, "JMLR"],
  [/Transactions of the Association for Computational Linguistics/i, "TACL"],
  [/International Conference on Machine Learning/i, "ICML"],
  [/International Conference on Learning Representations/i, "ICLR"],
  [/Computer Vision and Pattern Recognition/i, "CVPR"],
  [/Winter Conference on Applications of Computer Vision/i, "WACV"],
  [/Empirical Methods in Natural Language Processing/i, "EMNLP"],
  [/North American Chapter of the Association for Computational Linguistics/i, "NAACL"],
  [/Association for Computational Linguistics/i, "ACL"],
  [/International Joint Conference on Artificial Intelligence/i, "IJCAI"],
  [/Acoustics,\s*Speech and Signal Processing/i, "ICASSP"],
  [/Computer Vision\s*[–—-]\s*ECCV(?:\s+\d{4})?\s+Workshops?/i, "ECCV-W"],
  [/Computer Vision\s*[–—-]\s*ECCV/i, "ECCV"],
  [/Medical Image Computing and Computer Assisted Intervention/i, "MICCAI"],
  [/Machine Intelligence Research/i, "MIR"],
  [/^Computational Linguistics$/i, "Comp. Ling."],
  [/^Proceedings of the IEEE$/i, "Proc. IEEE"],
]

export function abbreviateVenue(
  item: {
    venue: string
    kind: string
    year: number
    arxiv?: string | null
    doi?: string | null
    url?: string | null
  },
  preprintLabel = "Preprint",
): string {
  const yearShort = item.year > 0 ? `'${String(item.year).slice(-2)}` : ""
  const raw = item.venue.trim()

  let short = ""
  if (raw) {
    for (const [pattern, replacement] of KNOWN_VENUE_RULES) {
      const m = pattern.exec(raw)
      if (m) {
        short = replacement.replace("$1", m[1] ?? "")
        break
      }
    }
    if (!short) {
      // 提取末尾括号缩写，例如 "(ICML)" 或 "(IJCAI-26)" -> 剥离括号内自带年份后缀
      const paren = /\(([A-Z][A-Za-z0-9]*(?:-[A-Za-z]+)?)(?:-\d{2,4})?\)\s*$/.exec(raw)
      if (paren) {
        short = paren[1]
      } else {
        short = raw
          .replace(/^(?:Proceedings of the \d+(?:st|nd|rd|th)\s+|Proceedings of the\s+|\d{4}\s+IEEE(?:\/CVF)?\s+)/i, "")
          .replace(/^International Conference on\s+/i, "")
          .trim()
      }
    }
  } else if (item.arxiv || /arxiv\.org/i.test(item.url ?? "") || /arxiv/i.test(item.doi ?? "")) {
    short = "arXiv"
  } else if (item.kind === "preprint") {
    short = preprintLabel
  }

  if (!short) return item.year > 0 ? String(item.year) : ""
  // 若 short 本身已包含 4 位年份（如 "ACL 2026"），归一化为 "'26"
  const trailingYear = /\b(19|20)(\d{2})$/.exec(short)
  if (trailingYear) {
    return `${short.slice(0, trailingYear.index).trim()} '${trailingYear[2]}`
  }
  return yearShort ? `${short} ${yearShort}` : short
}

const NOISE_CARD_TAGS = new Set(["ai-read", "unread", "read", "inbox", "to-read"])
const ID_TAG_RE = /^(?:(?:arxiv|doi)[:/]\S+|\d{4}\.\d{4,5}(?:v\d+)?)$/i

export function isIdentifierTag(tag: string): boolean {
  return ID_TAG_RE.test(tag.trim())
}

export function visibleCardTags(tags: string[], venueBadge: string): string[] {
  const venueHead = venueBadge.split(/\s+'/)[0]?.toLowerCase() ?? ""
  return tags.filter((tag) => {
    const clean = tag.trim()
    if (!clean) return false
    const lower = clean.toLowerCase()
    if (NOISE_CARD_TAGS.has(lower)) return false
    if (isIdentifierTag(clean)) return false
    // 若标签就是 "ACL 2026" / "ICLR-2023" 且卡片顶栏已展示对应会议胶囊，避免上下重复
    if (venueHead && lower.replace(/[-_\s]?(19|20)\d{2}$/, "") === venueHead) return false
    return true
  })
}
