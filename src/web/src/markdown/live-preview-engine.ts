import { RangeSetBuilder, StateField, type EditorState } from "@codemirror/state"
import { Decoration, EditorView, type DecorationSet } from "@codemirror/view"
import {
  CheckboxWidget,
  deriveCheckboxAriaLabel,
  HrWidget,
  ImageWidget,
  LinkWidget,
  MathWidget,
  TableWidget,
  type LinkHandler,
  type WikiHoverHandler,
} from "./live-preview-widgets"

export type LiveCursorTrigger =
  | { kind: "slash"; query: string; start: number; end: number }
  | { kind: "wiki"; query: string; start: number; end: number }

export type LiveMarkdownEditorHandle = {
  focus: (pos?: number) => void
  scrollToLine: (lineOneBased: number) => void
  wrapSelection: (prefix: string, suffix: string, placeholder: string) => void
  prefixCurrentLine: (prefix: string) => void
  insertBlockSnippet: (snippet: string, cursorOffset: number) => void
  replaceRange: (from: number, to: number, text: string, cursorOffset?: number) => void
  insertAtCursor: (text: string) => void
  getSelectionRange: () => { from: number; to: number }
  getDoc: () => string
}

type PendingDeco = { from: number; to: number; deco: Decoration; order: number }

function selectionOverlaps(state: EditorState, from: number, to: number): boolean {
  for (const range of state.selection.ranges) {
    if (range.from <= to && range.to >= from) return true
  }
  return false
}

function splitTableRow(line: string): string[] {
  let trimmed = line.trim()
  if (trimmed.startsWith("|")) trimmed = trimmed.slice(1)
  if (trimmed.endsWith("|")) trimmed = trimmed.slice(0, -1)
  return trimmed.split("|")
}

function isTableSeparator(line: string): boolean {
  return /^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)+\|?\s*$/.test(line)
}

function isTableRow(line: string): boolean {
  return line.includes("|") && line.trim().length > 1
}

export class LivePreviewEngine {
  constructor(
    private readonly getOnOpen: () => LinkHandler,
    private readonly getOnHover: () => WikiHoverHandler,
  ) {}

  createStateField(): StateField<DecorationSet> {
    return StateField.define<DecorationSet>({
      create: (state) => this.buildDecorations(state),
      update: (deco, tr) => {
        if (tr.docChanged || tr.selection) {
          return this.buildDecorations(tr.state)
        }
        return deco
      },
      provide: (f) => EditorView.decorations.from(f),
    })
  }

  buildDecorations(state: EditorState): DecorationSet {
    const doc = state.doc
    const lineCount = doc.lines
    const pending: PendingDeco[] = []

    const addRange = (from: number, to: number, deco: Decoration, order = 0) => {
      if (from > to || from < 0 || to > doc.length) return
      pending.push({ from, to, deco, order })
    }
    const addLine = (pos: number, className: string) => {
      pending.push({ from: pos, to: pos, deco: Decoration.line({ class: className }), order: -1 })
    }

    let inFence = false
    let fenceChar = ""
    let i = 1

    while (i <= lineCount) {
      const line = doc.line(i)
      const text = line.text

      // Fenced code blocks
      const fenceMatch = text.match(/^\s*(```+|~~~+)/)
      if (fenceMatch) {
        const ch = fenceMatch[1][0]
        if (!inFence) {
          inFence = true
          fenceChar = ch
          addLine(line.from, "cm-md-codeblock")
          i += 1
          continue
        }
        if (ch === fenceChar) {
          inFence = false
          fenceChar = ""
          addLine(line.from, "cm-md-codeblock")
          i += 1
          continue
        }
      }
      if (inFence) {
        addLine(line.from, "cm-md-codeblock")
        i += 1
        continue
      }

      const mathNext = this.decorateDisplayMath(state, i, lineCount, addRange, addLine)
      if (mathNext !== null) {
        i = mathNext
        continue
      }

      const tableNext = this.decorateTable(state, i, lineCount, addRange)
      if (tableNext !== null) {
        i = tableNext
        continue
      }

      const skipInline = this.decorateLineBlock(state, line.from, line.to, text, addRange, addLine)
      if (skipInline) {
        i += 1
        continue
      }

      this.decorateInlineMarks(state, line.from, text, addRange)
      i += 1
    }

    pending.sort((a, b) => a.from - b.from || a.order - b.order || a.to - b.to)

    const builder = new RangeSetBuilder<Decoration>()
    for (const item of pending) {
      try {
        builder.add(item.from, item.to, item.deco)
      } catch {
        // Ignore rare overlapping replace conflict defensively
      }
    }
    return builder.finish()
  }

  private decorateDisplayMath(
    state: EditorState,
    i: number,
    lineCount: number,
    addRange: (from: number, to: number, deco: Decoration, order?: number) => void,
    addLine: (pos: number, className: string) => void,
  ): number | null {
    const doc = state.doc
    const line = doc.line(i)
    const text = line.text

    // Multi-line display math: $$ ... $$
    if (/^\s*\$\$\s*$/.test(text)) {
      let endIdx = -1
      for (let j = i + 1; j <= lineCount; j += 1) {
        if (/^\s*\$\$\s*$/.test(doc.line(j).text)) {
          endIdx = j
          break
        }
      }
      if (endIdx !== -1) {
        const endLine = doc.line(endIdx)
        const blockFrom = line.from
        const blockTo = endLine.to
        const texParts: string[] = []
        for (let j = i + 1; j < endIdx; j += 1) {
          texParts.push(doc.line(j).text)
        }
        const tex = texParts.join("\n")
        if (selectionOverlaps(state, blockFrom, blockTo)) {
          for (let j = i; j <= endIdx; j += 1) {
            addLine(doc.line(j).from, "cm-md-math-source")
          }
          addRange(
            blockTo,
            blockTo,
            Decoration.widget({
              widget: new MathWidget(tex, true, blockFrom, true),
              side: 1,
              block: true,
            }),
            5,
          )
        } else {
          addRange(
            blockFrom,
            blockTo,
            Decoration.replace({
              widget: new MathWidget(tex, true, Math.min(line.to + 1, endLine.from)),
              block: true,
            }),
            1,
          )
        }
        return endIdx + 1
      }
    }

    // Single-line display math: $$ ... $$
    const singleDisplayMath = text.match(/^(\s*)\$\$(.+?)\$\$\s*$/)
    if (singleDisplayMath) {
      const tex = singleDisplayMath[2]
      if (selectionOverlaps(state, line.from, line.to)) {
        addLine(line.from, "cm-md-math-source")
        addRange(
          line.to,
          line.to,
          Decoration.widget({
            widget: new MathWidget(tex, true, line.from, true),
            side: 1,
            block: true,
          }),
          5,
        )
      } else {
        addRange(
          line.from,
          line.to,
          Decoration.replace({
            widget: new MathWidget(tex, true, line.from + singleDisplayMath[1].length + 2),
            block: true,
          }),
          1,
        )
      }
      return i + 1
    }

    return null
  }

  private decorateTable(
    state: EditorState,
    i: number,
    lineCount: number,
    addRange: (from: number, to: number, deco: Decoration, order?: number) => void,
  ): number | null {
    const doc = state.doc
    const line = doc.line(i)
    const text = line.text
    if (i + 1 > lineCount || !isTableRow(text) || !isTableSeparator(doc.line(i + 1).text)) {
      return null
    }
    let endIdx = i + 1
    while (endIdx + 1 <= lineCount && isTableRow(doc.line(endIdx + 1).text)) {
      endIdx += 1
    }
    const tableFrom = line.from
    const tableTo = doc.line(endIdx).to
    if (!selectionOverlaps(state, tableFrom, tableTo)) {
      const rows: string[][] = [splitTableRow(text)]
      for (let j = i + 2; j <= endIdx; j += 1) {
        rows.push(splitTableRow(doc.line(j).text))
      }
      addRange(
        tableFrom,
        tableTo,
        Decoration.replace({
          widget: new TableWidget(rows, tableFrom, this.getOnOpen, this.getOnHover),
          block: true,
        }),
        1,
      )
      return endIdx + 1
    }
    return null
  }

  private decorateLineBlock(
    state: EditorState,
    lineFrom: number,
    lineTo: number,
    text: string,
    addRange: (from: number, to: number, deco: Decoration, order?: number) => void,
    addLine: (pos: number, className: string) => void,
  ): boolean {
    const active = selectionOverlaps(state, lineFrom, lineTo)

    // Horizontal rule
    if (/^\s*(?:---+|___+|\*\*\*+)\s*$/.test(text) && !active) {
      addRange(
        lineFrom,
        lineTo,
        Decoration.replace({ widget: new HrWidget(lineFrom), block: true }),
        1,
      )
      return true
    }

    // Standalone image line: ![alt](url)
    const imgMatch = text.match(/^\s*!\[([^\]]*)\]\(([^)\s]+)\)(.*)$/)
    if (imgMatch && !active) {
      const alt = imgMatch[1]
      const src = imgMatch[2]
      const trailing = imgMatch[3]
      const imgStart = lineFrom + text.indexOf("![")
      const imgEnd = imgStart + `![${alt}](${src})`.length
      addRange(imgStart, imgEnd, Decoration.replace({ widget: new ImageWidget(src, alt, imgStart) }), 1)
      if (!trailing.trim()) {
        return true
      }
    }

    // Headings
    const headingMatch = text.match(/^(#{1,6})\s+/)
    if (headingMatch) {
      const level = Math.min(headingMatch[1].length, 4)
      addLine(lineFrom, `cm-md-h${level}`)
      if (!active) {
        addRange(lineFrom, lineFrom + headingMatch[0].length, Decoration.replace({}), 1)
      } else {
        addRange(lineFrom, lineFrom + headingMatch[0].length, Decoration.mark({ class: "cm-md-punct" }), 2)
      }
    }

    // Blockquote
    const quoteMatch = text.match(/^(\s*>\s?)/)
    if (quoteMatch) {
      addLine(lineFrom, "cm-md-quote")
      if (!active) {
        addRange(lineFrom, lineFrom + quoteMatch[0].length, Decoration.replace({}), 1)
      } else {
        addRange(lineFrom, lineFrom + quoteMatch[0].length, Decoration.mark({ class: "cm-md-punct" }), 2)
      }
    }

    // Interactive Task list checkbox (preserves leading indentation & reveals syntax when editing)
    const taskMatch = text.match(/^(\s*)([-*+]\s+)(\[[ xX]\])(\s+)/)
    if (taskMatch) {
      const checked = taskMatch[3].toLowerCase() === "[x]"
      const replaceFrom = lineFrom + taskMatch[1].length
      const bracketFrom = replaceFrom + taskMatch[2].length
      const replaceTo = bracketFrom + 3
      const taskLabel = deriveCheckboxAriaLabel(text.slice(taskMatch[0].length))
      if (!selectionOverlaps(state, replaceFrom, replaceTo)) {
        addRange(
          replaceFrom,
          replaceTo,
          Decoration.replace({ widget: new CheckboxWidget(checked, bracketFrom, taskLabel) }),
          1,
        )
      }
    }

    return false
  }

  private decorateInlineMarks(
    state: EditorState,
    lineFrom: number,
    text: string,
    addRange: (from: number, to: number, deco: Decoration, order?: number) => void,
  ): void {
    const consumed: Array<[number, number]> = []
    const isConsumed = (f: number, t: number) => consumed.some(([cf, ct]) => f < ct && t > cf)

    // Inline code
    for (const m of text.matchAll(/`([^`\n]+)`/g)) {
      if (m.index == null) continue
      const f = lineFrom + m.index
      const t = f + m[0].length
      if (isConsumed(f, t)) continue
      consumed.push([f, t])
      if (selectionOverlaps(state, f, t)) {
        addRange(f, t, Decoration.mark({ class: "cm-md-code-inline" }), 2)
      } else {
        addRange(f, f + 1, Decoration.replace({}), 1)
        addRange(f + 1, t - 1, Decoration.mark({ class: "cm-md-code-inline" }), 2)
        addRange(t - 1, t, Decoration.replace({}), 1)
      }
    }

    // Inline math: $...$
    for (const m of text.matchAll(/(?<![\\$])\$([^\s$](?:[^$\n]*?[^\s$])?)\$(?!\$)/g)) {
      if (m.index == null) continue
      const f = lineFrom + m.index
      const t = f + m[0].length
      if (isConsumed(f, t)) continue
      consumed.push([f, t])
      if (selectionOverlaps(state, f, t)) {
        addRange(f, t, Decoration.mark({ class: "cm-md-code-inline" }), 2)
      } else {
        addRange(f, t, Decoration.replace({ widget: new MathWidget(m[1], false, f + 1) }), 1)
      }
    }

    // Wiki-links: [[CiteKey]]
    for (const m of text.matchAll(/\[\[([^\]\n]+)\]\]/g)) {
      if (m.index == null) continue
      const f = lineFrom + m.index
      const t = f + m[0].length
      if (isConsumed(f, t)) continue
      consumed.push([f, t])
      if (!selectionOverlaps(state, f, t)) {
        const key = m[1].trim()
        addRange(
          f,
          t,
          Decoration.replace({
            widget: new LinkWidget(
              key,
              `quillore://cite/${encodeURIComponent(key)}`,
              key,
              f + 2,
              this.getOnOpen,
              this.getOnHover,
            ),
          }),
          1,
        )
      }
    }

    // Markdown links: [label](url) (not images)
    for (const m of text.matchAll(/(?<!!)\[([^\]\n]+)\]\(([^)\s]+)\)/g)) {
      if (m.index == null) continue
      const f = lineFrom + m.index
      const t = f + m[0].length
      if (isConsumed(f, t)) continue
      consumed.push([f, t])
      if (!selectionOverlaps(state, f, t)) {
        addRange(
          f,
          t,
          Decoration.replace({
            widget: new LinkWidget(m[1], m[2], null, f + 1, this.getOnOpen, this.getOnHover),
          }),
          1,
        )
      }
    }

    // Bold: **text**
    for (const m of text.matchAll(/\*\*([^*\n]+)\*\*/g)) {
      if (m.index == null) continue
      const f = lineFrom + m.index
      const t = f + m[0].length
      if (isConsumed(f, t)) continue
      consumed.push([f, t])
      if (!selectionOverlaps(state, f, t)) {
        addRange(f, f + 2, Decoration.replace({}), 1)
        addRange(f + 2, t - 2, Decoration.mark({ class: "cm-md-bold" }), 2)
        addRange(t - 2, t, Decoration.replace({}), 1)
      } else {
        addRange(f + 2, t - 2, Decoration.mark({ class: "cm-md-bold" }), 2)
      }
    }

    // Strikethrough: ~~text~~
    for (const m of text.matchAll(/~~([^~\n]+)~~/g)) {
      if (m.index == null) continue
      const f = lineFrom + m.index
      const t = f + m[0].length
      if (isConsumed(f, t)) continue
      consumed.push([f, t])
      if (!selectionOverlaps(state, f, t)) {
        addRange(f, f + 2, Decoration.replace({}), 1)
        addRange(f + 2, t - 2, Decoration.mark({ class: "cm-md-strike" }), 2)
        addRange(t - 2, t, Decoration.replace({}), 1)
      } else {
        addRange(f + 2, t - 2, Decoration.mark({ class: "cm-md-strike" }), 2)
      }
    }

    // Italic: *text*
    for (const m of text.matchAll(/(?<!\*)\*([^*\n]+)\*(?!\*)/g)) {
      if (m.index == null) continue
      const f = lineFrom + m.index
      const t = f + m[0].length
      if (isConsumed(f, t)) continue
      consumed.push([f, t])
      if (!selectionOverlaps(state, f, t)) {
        addRange(f, f + 1, Decoration.replace({}), 1)
        addRange(f + 1, t - 1, Decoration.mark({ class: "cm-md-italic" }), 2)
        addRange(t - 1, t, Decoration.replace({}), 1)
      } else {
        addRange(f + 1, t - 1, Decoration.mark({ class: "cm-md-italic" }), 2)
      }
    }
  }

  static detectTrigger(state: EditorState): LiveCursorTrigger | null {
    const sel = state.selection.main
    if (!sel.empty) return null
    const pos = sel.head
    const line = state.doc.lineAt(pos)
    const before = line.text.slice(0, pos - line.from)

    const wikiMatch = before.match(/\[\[([^\]\n]*)$/)
    if (wikiMatch) {
      return {
        kind: "wiki",
        query: wikiMatch[1],
        start: pos - wikiMatch[0].length,
        end: pos,
      }
    }

    const slashMatch = before.match(/(?:^|\s)\/([a-zA-Z0-9\u4e00-\u9fa5_-]*)$/)
    if (slashMatch) {
      const slashOffset = slashMatch[0].indexOf("/")
      const start = pos - (slashMatch[0].length - slashOffset)
      return {
        kind: "slash",
        query: slashMatch[1],
        start,
        end: pos,
      }
    }

    return null
  }
}

export class LiveEditorController implements LiveMarkdownEditorHandle {
  private suppressEmit = false

  constructor(private readonly view: EditorView) {}

  get isEmittingSuppressed(): boolean {
    return this.suppressEmit
  }

  focus(pos?: number): void {
    this.view.focus()
    if (pos !== undefined) {
      const clamped = Math.max(0, Math.min(this.view.state.doc.length, pos))
      this.view.dispatch({ selection: { anchor: clamped } })
    }
  }

  scrollToLine(lineOneBased: number): void {
    const clamped = Math.max(1, Math.min(this.view.state.doc.lines, lineOneBased))
    const line = this.view.state.doc.line(clamped)
    this.view.focus()
    this.view.dispatch({
      selection: { anchor: line.from },
      effects: EditorView.scrollIntoView(line.from, { y: "start", yMargin: 24 }),
    })
  }

  wrapSelection(prefix: string, suffix: string, placeholder: string): void {
    const sel = this.view.state.selection.main
    const selected = this.view.state.sliceDoc(sel.from, sel.to)
    if (selected) {
      const insert = `${prefix}${selected}${suffix}`
      this.view.dispatch({
        changes: { from: sel.from, to: sel.to, insert },
        selection: { anchor: sel.from + insert.length },
      })
    } else {
      const insert = `${prefix}${placeholder}${suffix}`
      this.view.dispatch({
        changes: { from: sel.from, to: sel.to, insert },
        selection: {
          anchor: sel.from + prefix.length,
          head: sel.from + prefix.length + placeholder.length,
        },
      })
    }
    this.view.focus()
  }

  prefixCurrentLine(prefix: string): void {
    const sel = this.view.state.selection.main
    const startLine = this.view.state.doc.lineAt(sel.from)
    const endLine = this.view.state.doc.lineAt(sel.to)
    const block = this.view.state.sliceDoc(startLine.from, endLine.to)
    const updated = block
      .split("\n")
      .map((line) => {
        const cleaned = line.replace(/^(?:#{1,4}\s+|[-*+]\s+\[[ xX]\]\s+|[-*+]\s+|\d+\.\s+|>\s?)/, "")
        return `${prefix}${cleaned}`
      })
      .join("\n")
    this.view.dispatch({
      changes: { from: startLine.from, to: endLine.to, insert: updated },
      selection: { anchor: startLine.from + updated.length },
    })
    this.view.focus()
  }

  insertBlockSnippet(snippet: string, cursorOffset: number): void {
    const sel = this.view.state.selection.main
    const before = sel.from > 0 ? this.view.state.sliceDoc(sel.from - 1, sel.from) : ""
    const lead = sel.from > 0 && before !== "\n" ? "\n" : ""
    const insert = `${lead}${snippet}`
    const newDocLen = this.view.state.doc.length - (sel.to - sel.from) + insert.length
    const cursor = Math.max(0, Math.min(newDocLen, sel.from + lead.length + cursorOffset))
    this.view.dispatch({
      changes: { from: sel.from, to: sel.to, insert },
      selection: { anchor: cursor },
    })
    this.view.focus()
  }

  replaceRange(from: number, to: number, text: string, cursorOffset?: number): void {
    const anchor = from + (cursorOffset ?? text.length)
    this.view.dispatch({
      changes: { from, to, insert: text },
      selection: { anchor },
    })
    this.view.focus()
  }

  insertAtCursor(text: string): void {
    const sel = this.view.state.selection.main
    this.view.dispatch({
      changes: { from: sel.from, to: sel.to, insert: text },
      selection: { anchor: sel.from + text.length },
    })
    this.view.focus()
  }

  getSelectionRange(): { from: number; to: number } {
    const sel = this.view.state.selection.main
    return { from: sel.from, to: sel.to }
  }

  getDoc(): string {
    return this.view.state.doc.toString()
  }

  syncExternalDoc(value: string): void {
    if (this.view.composing) return
    const current = this.view.state.doc.toString()
    if (value === current) return
    this.suppressEmit = true
    try {
      const sel = this.view.state.selection.main
      const clampedAnchor = Math.min(sel.anchor, value.length)
      this.view.dispatch({
        changes: { from: 0, to: current.length, insert: value },
        selection: { anchor: clampedAnchor },
      })
    } finally {
      this.suppressEmit = false
    }
  }

  destroy(): void {
    this.view.destroy()
  }
}
