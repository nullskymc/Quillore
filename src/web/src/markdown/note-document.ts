import type { PdfAnnotation } from "../annotations-state"
import type { LibraryItem, Note } from "../types"

export type OutlineHeading = {
  level: number
  text: string
  line: number
  index: number
}

export class MarkdownNoteDocument {
  readonly markdown: string
  readonly title: string
  readonly body: string
  readonly hasFrontMatter: boolean

  private constructor(markdown: string, title: string, body: string, hasFrontMatter: boolean) {
    this.markdown = markdown
    this.title = title
    this.body = body
    this.hasFrontMatter = hasFrontMatter
  }

  static hasYamlFrontMatter(markdown: string): boolean {
    return /^---\r?\n[\s\S]*?\r?\n---(?:\r?\n|$)/.test(markdown)
  }

  static parse(markdown: string): MarkdownNoteDocument {
    if (MarkdownNoteDocument.hasYamlFrontMatter(markdown)) {
      return new MarkdownNoteDocument(markdown, "", markdown, true)
    }
    const match = markdown.match(/^# ([^\n]*)(?:\n\n?([\s\S]*))?$/)
    if (!match) {
      return new MarkdownNoteDocument(markdown, "", markdown, false)
    }
    return new MarkdownNoteDocument(markdown, match[1] ?? "", match[2] ?? "", false)
  }

  static combine(title: string, body: string, hasFrontMatter: boolean): string {
    if (hasFrontMatter) return body
    const cleanTitle = title.replace(/\r?\n/g, " ").trim()
    if (!cleanTitle) return body
    if (!body) return `# ${cleanTitle}\n`
    if (body.startsWith("\n")) return `# ${cleanTitle}\n${body}`
    return `# ${cleanTitle}\n\n${body}`
  }

  outline(): OutlineHeading[] {
    const lines = this.markdown.split("\n")
    const headings: OutlineHeading[] = []
    let inFence = false
    let fenceMarker = ""
    let idx = 0
    let i = 0

    if (lines[0]?.trim() === "---") {
      for (let j = 1; j < lines.length; j += 1) {
        if (lines[j]?.trim() === "---") {
          i = j + 1
          break
        }
      }
    }

    for (; i < lines.length; i += 1) {
      const raw = lines[i] ?? ""
      const fence = raw.match(/^\s*(```+|~~~+)/)
      if (fence) {
        const marker = fence[1][0]
        if (!inFence) {
          inFence = true
          fenceMarker = marker
        } else if (marker === fenceMarker) {
          inFence = false
          fenceMarker = ""
        }
        continue
      }
      if (inFence) continue
      const match = raw.match(/^(#{1,4})\s+(.+?)\s*#*$/)
      if (!match) continue
      const text = match[2]
        .replace(/\[([^\]]+)\]\([^)]+\)/g, "$1")
        .replace(/[*_`~]/g, "")
        .trim()
      if (!text) continue
      headings.push({
        level: match[1].length,
        text,
        line: i,
        index: idx,
      })
      idx += 1
    }
    return headings
  }

  stats(): { words: number; minutes: number } {
    const stripped = this.markdown
      .replace(/```[\s\S]*?```/g, " ")
      .replace(/!\[[^\]]*\]\([^)]+\)/g, " ")
      .replace(/\[([^\]]+)\]\([^)]+\)/g, "$1")
      .replace(/[#>*_`~|-]/g, " ")
    const cjk = stripped.match(/[\u4e00-\u9fff\u3400-\u4dbf\uf900-\ufaff]/g)?.length ?? 0
    const latin = stripped.match(/[A-Za-z0-9]+(?:['’-][A-Za-z0-9]+)*/g)?.length ?? 0
    const words = cjk + latin
    const minutes = words === 0 ? 0 : Math.max(1, Math.ceil(words / 260))
    return { words, minutes }
  }

  static compactLabel(note: Note, paperTitle: string, fallback: string): string {
    const sourceText = note.markdown ?? note.preview ?? ""
    const firstLine = sourceText
      .split("\n")
      .map((line) => line.replace(/^#+\s*/, "").replace(/[*_`]/g, "").trim())
      .find(Boolean)
    let raw = note.title.trim() || firstLine || fallback
    const colonIdx = raw.search(/[：:]/)
    if (colonIdx > 0) {
      const prefix = raw.slice(0, colonIdx).trim()
      const suffix = raw.slice(colonIdx + 1).trim()
      const normPaper = paperTitle.trim().toLowerCase()
      const normSuffix = suffix.toLowerCase()
      if (
        prefix &&
        normSuffix &&
        (normPaper.startsWith(normSuffix.slice(0, Math.min(12, normSuffix.length))) ||
          normSuffix.startsWith(normPaper.slice(0, Math.min(12, normPaper.length))))
      ) {
        raw = prefix
      }
    }
    return raw.length > 18 ? `${raw.slice(0, 17)}…` : raw
  }

  static formatAnnotation(entry: PdfAnnotation, itemKey: string): string {
    const pageLabel = entry.pageLabel || String(entry.pageIndex + 1)
    const link = `quillore://open?item=${itemKey}&page=${encodeURIComponent(pageLabel)}&annotation=${entry.key}`
    const comment = entry.comment.trim()
    if (entry.type === "image") {
      const head = `![Figure p.${pageLabel}](quillore://figure/${entry.key}) ([p.${pageLabel}](${link}))`
      return comment ? `${head}\n\n${comment}` : head
    }
    const quote = entry.text.trim()
    if (quote) {
      const head = `> “${quote}” ([p.${pageLabel}](${link}))`
      return comment ? `${head}\n>\n> ${comment}` : head
    }
    return comment ? `> ${comment} ([p.${pageLabel}](${link}))` : `> ([p.${pageLabel}](${link}))`
  }

  static buildAnnotationsStream(
    entries: PdfAnnotation[],
    item: LibraryItem,
    shortTitle: string,
    isZh: boolean,
  ): string {
    const title = shortTitle || item.title
    const heading = isZh ? `# ${title} · 批注流` : `# ${title} · Annotations`
    const blocks = entries.map((entry) => MarkdownNoteDocument.formatAnnotation(entry, item.key))
    return [heading, ...blocks].join("\n\n")
  }
}
