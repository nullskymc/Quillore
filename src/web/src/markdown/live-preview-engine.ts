import {
  RangeSetBuilder,
  StateField,
  Transaction,
  type EditorState,
  type Range,
} from "@codemirror/state"
import { Decoration, EditorView, type DecorationSet } from "@codemirror/view"
import {
  CheckboxWidget,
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

export type EditorCoordsRect = {
  left: number
  top: number
  right: number
  bottom: number
  width: number
  height: number
}

export type LiveMarkdownEditorHandle = {
  focus: (pos?: number) => void
  scrollToLine: (lineOneBased: number) => void
  wrapSelection: (prefix: string, suffix: string, placeholder: string) => void
  prefixCurrentLine: (prefix: string) => void
  insertBlockSnippet: (snippet: string, cursorOffset: number) => void
  replaceRange: (from: number, to: number, text: string, cursorOffset?: number) => void
  insertAtCursor: (text: string) => void
  getSelectionRange: () => { from: number; to: number }
  getCoordsAtPos: (pos?: number) => EditorCoordsRect | null
  getDoc: () => string
}

type PendingDeco = { from: number; to: number; deco: Decoration; order: number }
type LineInterval = { startLine: number; endLine: number }
type FenceInterval = { startLine: number; endLine: number; fenceChar: string; closed: boolean }
type LineHunk = {
  oldStartLine: number
  oldEndLine: number
  newStartLine: number
  newEndLine: number
  delta: number
}
type PreviewMeta = {
  fences: FenceInterval[]
  mathBlocks: LineInterval[]
  unclosedMathLine: number | null
  tables: LineInterval[]
}
type ScanResult = {
  pending: PendingDeco[]
  fences: FenceInterval[]
  mathBlocks: LineInterval[]
  unclosedMathLine: number | null
  tables: LineInterval[]
}

const FENCE_RE = /^\s*(```+|~~~+)/
const DISPLAY_MATH_DELIM_RE = /^\s*\$\$\s*$/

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

function isTableLikeLine(line: string): boolean {
  return isTableRow(line) || isTableSeparator(line)
}

function findIntervalContaining<T extends LineInterval>(
  line: number,
  intervals: readonly T[],
): T | null {
  let lo = 0
  let hi = intervals.length - 1
  while (lo <= hi) {
    const mid = (lo + hi) >> 1
    const iv = intervals[mid]
    if (line < iv.startLine) {
      hi = mid - 1
    } else if (line > iv.endLine) {
      lo = mid + 1
    } else {
      return iv
    }
  }
  return null
}

function findOverlappingInterval<T extends LineInterval>(
  startLine: number,
  endLine: number,
  intervals: readonly T[],
): T | null {
  let lo = 0
  let hi = intervals.length - 1
  while (lo <= hi) {
    const mid = (lo + hi) >> 1
    const iv = intervals[mid]
    if (endLine < iv.startLine) {
      hi = mid - 1
    } else if (startLine > iv.endLine) {
      lo = mid + 1
    } else {
      return iv
    }
  }
  return null
}

function mergeLineIntervals(ranges: LineInterval[]): LineInterval[] {
  if (ranges.length <= 1) return ranges
  ranges.sort((a, b) => a.startLine - b.startLine || a.endLine - b.endLine)
  const merged: LineInterval[] = [ranges[0]]
  for (let i = 1; i < ranges.length; i += 1) {
    const curr = ranges[i]
    const prev = merged[merged.length - 1]
    if (curr.startLine <= prev.endLine + 1) {
      if (curr.endLine > prev.endLine) prev.endLine = curr.endLine
    } else {
      merged.push(curr)
    }
  }
  return merged
}

function collectLineHunks(tr: Transaction): LineHunk[] {
  const oldDoc = tr.startState.doc
  const newDoc = tr.state.doc
  const raw: LineHunk[] = []
  tr.changes.iterChangedRanges((fromA, toA, fromB, toB) => {
    const oldStartLine = oldDoc.lineAt(fromA).number
    const oldEndLine = oldDoc.lineAt(toA).number
    const newStartLine = newDoc.lineAt(fromB).number
    const newEndLine = newDoc.lineAt(toB).number
    const delta = newEndLine - newStartLine - (oldEndLine - oldStartLine)
    raw.push({ oldStartLine, oldEndLine, newStartLine, newEndLine, delta })
  })
  if (raw.length <= 1) return raw
  const merged: LineHunk[] = [raw[0]]
  for (let i = 1; i < raw.length; i += 1) {
    const curr = raw[i]
    const prev = merged[merged.length - 1]
    if (curr.oldStartLine <= prev.oldEndLine) {
      prev.oldEndLine = Math.max(prev.oldEndLine, curr.oldEndLine)
      prev.newEndLine = Math.max(prev.newEndLine, curr.newEndLine)
      prev.delta = prev.newEndLine - prev.newStartLine - (prev.oldEndLine - prev.oldStartLine)
    } else {
      merged.push(curr)
    }
  }
  return merged
}

function mapOldStartLine(line: number, hunks: readonly LineHunk[], newLineCount: number): number {
  let offset = 0
  for (const h of hunks) {
    if (line < h.oldStartLine) {
      return Math.max(1, Math.min(newLineCount, line + offset))
    }
    if (line <= h.oldEndLine) {
      return Math.max(1, Math.min(newLineCount, h.newStartLine))
    }
    offset += h.delta
  }
  return Math.max(1, Math.min(newLineCount, line + offset))
}

function mapOldEndLine(line: number, hunks: readonly LineHunk[], newLineCount: number): number {
  let offset = 0
  for (const h of hunks) {
    if (line < h.oldStartLine) {
      return Math.max(1, Math.min(newLineCount, line + offset))
    }
    if (line <= h.oldEndLine) {
      return Math.max(1, Math.min(newLineCount, h.newEndLine))
    }
    offset += h.delta
  }
  return Math.max(1, Math.min(newLineCount, line + offset))
}

function shiftFences(
  fences: readonly FenceInterval[],
  hunks: readonly LineHunk[],
  newLineCount: number,
): FenceInterval[] {
  return fences.map((f) => ({
    startLine: mapOldStartLine(f.startLine, hunks, newLineCount),
    endLine: f.closed ? mapOldEndLine(f.endLine, hunks, newLineCount) : newLineCount,
    fenceChar: f.fenceChar,
    closed: f.closed,
  }))
}

function shiftIntervals(
  intervals: readonly LineInterval[],
  hunks: readonly LineHunk[],
  newLineCount: number,
): LineInterval[] {
  return intervals.map((iv) => ({
    startLine: mapOldStartLine(iv.startLine, hunks, newLineCount),
    endLine: mapOldEndLine(iv.endLine, hunks, newLineCount),
  }))
}

function buildSafeRanges(pending: PendingDeco[]): Range<Decoration>[] {
  if (pending.length === 0) return []
  pending.sort((a, b) => a.from - b.from || a.order - b.order || a.to - b.to)
  const builder = new RangeSetBuilder<Decoration>()
  const ranges: Range<Decoration>[] = []
  for (const item of pending) {
    try {
      builder.add(item.from, item.to, item.deco)
      ranges.push(item.deco.range(item.from, item.to))
    } catch {
      // Ignore rare overlapping replace conflict defensively
    }
  }
  return ranges
}

function buildDecorationSet(pending: PendingDeco[]): DecorationSet {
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

function replaceTablesInRange(
  existing: readonly LineInterval[],
  dirtyRanges: readonly LineInterval[],
  replacementTables: readonly LineInterval[],
): LineInterval[] {
  const kept: LineInterval[] = []
  for (const t of existing) {
    if (!findOverlappingInterval(t.startLine, t.endLine, dirtyRanges)) {
      kept.push(t)
    }
  }
  for (const t of replacementTables) {
    kept.push(t)
  }
  kept.sort((a, b) => a.startLine - b.startLine || a.endLine - b.endLine)
  return kept
}

export class LivePreviewEngine {
  private readonly getOnOpen: () => LinkHandler
  private readonly getOnHover: () => WikiHoverHandler
  private readonly metaByDeco = new WeakMap<DecorationSet, PreviewMeta>()

  constructor(getOnOpen: () => LinkHandler, getOnHover: () => WikiHoverHandler) {
    this.getOnOpen = getOnOpen
    this.getOnHover = getOnHover
  }

  createStateField(): StateField<DecorationSet> {
    return StateField.define<DecorationSet>({
      create: (state) => this.buildDecorationsWithMeta(state),
      update: (deco, tr) => this.updateDecorations(deco, tr),
      provide: (f) => EditorView.decorations.from(f),
    })
  }

  buildDecorations(state: EditorState): DecorationSet {
    const res = this.scanLines(state, 1, state.doc.lines, null)
    return buildDecorationSet(res.pending)
  }

  private buildDecorationsWithMeta(state: EditorState): DecorationSet {
    const res = this.scanLines(state, 1, state.doc.lines, null)
    const deco = buildDecorationSet(res.pending)
    this.metaByDeco.set(deco, {
      fences: res.fences,
      mathBlocks: res.mathBlocks,
      unclosedMathLine: res.unclosedMathLine,
      tables: res.tables,
    })
    return deco
  }

  private updateDecorations(prevDeco: DecorationSet, tr: Transaction): DecorationSet {
    if (!tr.docChanged && !tr.selection) {
      return prevDeco
    }

    const prevMeta = this.metaByDeco.get(prevDeco)
    if (!prevMeta) {
      return this.buildDecorationsWithMeta(tr.state)
    }

    if (!tr.docChanged) {
      return this.updateSelectionOnly(prevDeco, prevMeta, tr)
    }

    return this.updateDocChanged(prevDeco, prevMeta, tr)
  }

  private updateSelectionOnly(
    prevDeco: DecorationSet,
    meta: PreviewMeta,
    tr: Transaction,
  ): DecorationSet {
    const doc = tr.state.doc
    const dirty: LineInterval[] = []
    for (const r of tr.startState.selection.ranges) {
      dirty.push({
        startLine: doc.lineAt(r.from).number,
        endLine: doc.lineAt(r.to).number,
      })
    }
    for (const r of tr.state.selection.ranges) {
      dirty.push({
        startLine: doc.lineAt(r.from).number,
        endLine: doc.lineAt(r.to).number,
      })
    }

    const expanded = this.expandSelectionDirtyRanges(dirty, meta)
    let deco = prevDeco
    for (const range of expanded) {
      // Fence-only lines never change appearance on selection moves
      const fence = findIntervalContaining(range.startLine, meta.fences)
      if (fence && fence.endLine >= range.endLine) {
        continue
      }
      const res = this.scanLines(tr.state, range.startLine, range.endLine, meta.fences)
      const add = buildSafeRanges(res.pending)
      const filterFrom = doc.line(range.startLine).from
      const filterTo = doc.line(range.endLine).to
      deco = deco.update({
        filter: () => false,
        filterFrom,
        filterTo,
        add,
        sort: true,
      })
    }
    this.metaByDeco.set(deco, meta)
    return deco
  }

  private expandSelectionDirtyRanges(
    raw: LineInterval[],
    meta: PreviewMeta,
  ): LineInterval[] {
    const expanded: LineInterval[] = []
    for (const range of raw) {
      let startLine = range.startLine
      let endLine = range.endLine
      for (const m of meta.mathBlocks) {
        if (m.endLine >= startLine && m.startLine <= endLine) {
          startLine = Math.min(startLine, m.startLine)
          endLine = Math.max(endLine, m.endLine)
        }
      }
      for (const t of meta.tables) {
        if (t.endLine >= startLine && t.startLine <= endLine) {
          startLine = Math.min(startLine, t.startLine)
          endLine = Math.max(endLine, t.endLine)
        }
      }
      expanded.push({ startLine, endLine })
    }
    return mergeLineIntervals(expanded)
  }

  private updateDocChanged(
    prevDeco: DecorationSet,
    prevMeta: PreviewMeta,
    tr: Transaction,
  ): DecorationSet {
    const oldDoc = tr.startState.doc
    const newDoc = tr.state.doc
    const hunks = collectLineHunks(tr)
    if (hunks.length === 0) {
      return tr.selection ? this.updateSelectionOnly(prevDeco, prevMeta, tr) : prevDeco
    }

    let rescanFromLine = Infinity
    for (const hunk of hunks) {
      let fenceTouched = false
      for (let l = hunk.oldStartLine; l <= hunk.oldEndLine; l += 1) {
        if (FENCE_RE.test(oldDoc.line(l).text)) {
          fenceTouched = true
          break
        }
      }
      if (!fenceTouched) {
        for (let l = hunk.newStartLine; l <= hunk.newEndLine; l += 1) {
          if (FENCE_RE.test(newDoc.line(l).text)) {
            fenceTouched = true
            break
          }
        }
      }
      if (fenceTouched) {
        const prevFence = findOverlappingInterval(
          hunk.oldStartLine,
          hunk.oldEndLine,
          prevMeta.fences,
        )
        const mappedFenceStart = prevFence
          ? mapOldStartLine(prevFence.startLine, hunks, newDoc.lines)
          : hunk.newStartLine
        rescanFromLine = Math.min(rescanFromLine, mappedFenceStart, hunk.newStartLine)
        continue
      }

      // Check if this hunk is strictly inside an existing unchanged fence
      const enclosingFence = findIntervalContaining(hunk.oldStartLine, prevMeta.fences)
      const strictlyInsideFence =
        enclosingFence !== null &&
        hunk.oldStartLine > enclosingFence.startLine &&
        (enclosingFence.closed ? hunk.oldEndLine < enclosingFence.endLine : true)
      if (strictlyInsideFence) {
        continue
      }

      let mathDelimTouched = false
      for (let l = hunk.oldStartLine; l <= hunk.oldEndLine; l += 1) {
        if (DISPLAY_MATH_DELIM_RE.test(oldDoc.line(l).text)) {
          mathDelimTouched = true
          break
        }
      }
      if (!mathDelimTouched) {
        for (let l = hunk.newStartLine; l <= hunk.newEndLine; l += 1) {
          if (DISPLAY_MATH_DELIM_RE.test(newDoc.line(l).text)) {
            mathDelimTouched = true
            break
          }
        }
      }
      if (mathDelimTouched) {
        let candidate = hunk.newStartLine
        const prevMath = findOverlappingInterval(
          hunk.oldStartLine,
          hunk.oldEndLine,
          prevMeta.mathBlocks,
        )
        if (prevMath) {
          candidate = Math.min(candidate, mapOldStartLine(prevMath.startLine, hunks, newDoc.lines))
        }
        if (prevMeta.unclosedMathLine !== null && prevMeta.unclosedMathLine <= hunk.oldEndLine) {
          candidate = Math.min(
            candidate,
            mapOldStartLine(prevMeta.unclosedMathLine, hunks, newDoc.lines),
          )
        }
        rescanFromLine = Math.min(rescanFromLine, candidate)
      }
    }

    if (rescanFromLine <= newDoc.lines) {
      return this.updateWithForwardRescan(prevDeco, prevMeta, tr, hunks, rescanFromLine)
    }

    return this.updateLocalized(prevDeco, prevMeta, tr, hunks)
  }

  private updateWithForwardRescan(
    prevDeco: DecorationSet,
    prevMeta: PreviewMeta,
    tr: Transaction,
    hunks: readonly LineHunk[],
    initialRescanFrom: number,
  ): DecorationSet {
    const newDoc = tr.state.doc
    const shiftedFences = shiftFences(prevMeta.fences, hunks, newDoc.lines)
    const shiftedMath = shiftIntervals(prevMeta.mathBlocks, hunks, newDoc.lines)
    const shiftedTables = shiftIntervals(prevMeta.tables, hunks, newDoc.lines)

    // Back up rescanFromLine to a clean top-level boundary (outside any fence, math, or table)
    let rescanFrom = Math.max(1, Math.min(newDoc.lines, initialRescanFrom))
    let changed = true
    while (changed && rescanFrom > 1) {
      changed = false
      const f = findIntervalContaining(rescanFrom, shiftedFences)
      if (f && f.startLine < rescanFrom) {
        rescanFrom = f.startLine
        changed = true
      }
      const m = findIntervalContaining(rescanFrom, shiftedMath)
      if (m && m.startLine < rescanFrom) {
        rescanFrom = m.startLine
        changed = true
      }
      const t = findIntervalContaining(rescanFrom, shiftedTables)
      if (t && t.startLine < rescanFrom) {
        rescanFrom = t.startLine
        changed = true
      }
    }

    if (rescanFrom <= 1) {
      return this.buildDecorationsWithMeta(tr.state)
    }

    let deco = prevDeco.map(tr.changes)
    const prefixEnd = rescanFrom - 1
    const prefixFences = shiftedFences.filter((f) => f.endLine <= prefixEnd)
    const prefixMath = shiftedMath.filter((m) => m.endLine <= prefixEnd)
    let prefixTables = shiftedTables.filter((t) => t.endLine <= prefixEnd)

    // Rebuild any dirty lines strictly before rescanFrom (e.g. old/new selection or earlier hunk)
    const preDirty = this.collectDirtyRanges(tr, hunks, prefixFences, prefixMath, prefixTables, prefixEnd)
    if (preDirty.length > 0) {
      const rebuiltTables: LineInterval[] = []
      for (const range of preDirty) {
        const res = this.scanLines(tr.state, range.startLine, range.endLine, prefixFences)
        const add = buildSafeRanges(res.pending)
        deco = deco.update({
          filter: () => false,
          filterFrom: newDoc.line(range.startLine).from,
          filterTo: newDoc.line(range.endLine).to,
          add,
          sort: true,
        })
        rebuiltTables.push(...res.tables)
      }
      prefixTables = replaceTablesInRange(prefixTables, preDirty, rebuiltTables)
    }

    // Forward rescan from rescanFrom to EOF
    const tailRes = this.scanLines(tr.state, rescanFrom, newDoc.lines, null)
    const tailAdd = buildSafeRanges(tailRes.pending)
    deco = deco.update({
      filter: () => false,
      filterFrom: newDoc.line(rescanFrom).from,
      filterTo: newDoc.length,
      add: tailAdd,
      sort: true,
    })

    const nextUnclosed =
      prevMeta.unclosedMathLine !== null &&
      mapOldStartLine(prevMeta.unclosedMathLine, hunks, newDoc.lines) <= prefixEnd
        ? mapOldStartLine(prevMeta.unclosedMathLine, hunks, newDoc.lines)
        : tailRes.unclosedMathLine

    this.metaByDeco.set(deco, {
      fences: [...prefixFences, ...tailRes.fences],
      mathBlocks: [...prefixMath, ...tailRes.mathBlocks],
      unclosedMathLine: nextUnclosed,
      tables: [...prefixTables, ...tailRes.tables],
    })
    return deco
  }

  private updateLocalized(
    prevDeco: DecorationSet,
    prevMeta: PreviewMeta,
    tr: Transaction,
    hunks: readonly LineHunk[],
  ): DecorationSet {
    const newDoc = tr.state.doc
    const nextFences = shiftFences(prevMeta.fences, hunks, newDoc.lines)
    const nextMathBlocks = shiftIntervals(prevMeta.mathBlocks, hunks, newDoc.lines)
    const mappedTables = shiftIntervals(prevMeta.tables, hunks, newDoc.lines)
    const nextUnclosedMathLine =
      prevMeta.unclosedMathLine !== null
        ? mapOldStartLine(prevMeta.unclosedMathLine, hunks, newDoc.lines)
        : null

    const dirtyRanges = this.collectDirtyRanges(
      tr,
      hunks,
      nextFences,
      nextMathBlocks,
      mappedTables,
      newDoc.lines,
    )

    let totalDirtyLines = 0
    for (const r of dirtyRanges) {
      totalDirtyLines += r.endLine - r.startLine + 1
    }
    if (totalDirtyLines > Math.max(64, newDoc.lines * 0.5)) {
      return this.buildDecorationsWithMeta(tr.state)
    }

    let deco = prevDeco.map(tr.changes)
    const rebuiltTables: LineInterval[] = []
    for (const range of dirtyRanges) {
      const res = this.scanLines(tr.state, range.startLine, range.endLine, nextFences)
      const add = buildSafeRanges(res.pending)
      deco = deco.update({
        filter: () => false,
        filterFrom: newDoc.line(range.startLine).from,
        filterTo: newDoc.line(range.endLine).to,
        add,
        sort: true,
      })
      rebuiltTables.push(...res.tables)
    }

    const nextTables = replaceTablesInRange(mappedTables, dirtyRanges, rebuiltTables)
    this.metaByDeco.set(deco, {
      fences: nextFences,
      mathBlocks: nextMathBlocks,
      unclosedMathLine: nextUnclosedMathLine,
      tables: nextTables,
    })
    return deco
  }

  private collectDirtyRanges(
    tr: Transaction,
    hunks: readonly LineHunk[],
    fences: readonly FenceInterval[],
    mathBlocks: readonly LineInterval[],
    tables: readonly LineInterval[],
    maxLine: number,
  ): LineInterval[] {
    const newDoc = tr.state.doc
    const raw: LineInterval[] = []

    const pushClamped = (startLine: number, endLine: number) => {
      if (startLine > maxLine || endLine < 1) return
      raw.push({
        startLine: Math.max(1, startLine),
        endLine: Math.min(maxLine, endLine),
      })
    }

    for (const h of hunks) {
      pushClamped(h.newStartLine, h.newEndLine)
    }
    for (const r of tr.startState.selection.ranges) {
      const fromB = tr.changes.mapPos(r.from, -1)
      const toB = tr.changes.mapPos(r.to, 1)
      pushClamped(newDoc.lineAt(fromB).number, newDoc.lineAt(toB).number)
    }
    for (const r of tr.state.selection.ranges) {
      pushClamped(newDoc.lineAt(r.from).number, newDoc.lineAt(r.to).number)
    }

    const expanded: LineInterval[] = []
    for (const range of raw) {
      let startLine = range.startLine
      let endLine = range.endLine

      // Expand to enclosing display math blocks
      for (const m of mathBlocks) {
        if (m.endLine >= startLine && m.startLine <= endLine) {
          startLine = Math.min(startLine, m.startLine)
          endLine = Math.max(endLine, m.endLine)
        }
      }

      // Expand to overlapping or adjacent previously-known tables
      for (const t of tables) {
        if (t.endLine >= startLine - 1 && t.startLine <= endLine + 1) {
          startLine = Math.min(startLine, t.startLine)
          endLine = Math.max(endLine, t.endLine)
        }
      }

      // Walk across contiguous pipe-table lines outside fences/mathBlocks
      while (
        startLine > 1 &&
        !findIntervalContaining(startLine - 1, fences) &&
        !findIntervalContaining(startLine - 1, mathBlocks) &&
        isTableLikeLine(newDoc.line(startLine - 1).text)
      ) {
        startLine -= 1
      }
      while (
        endLine < maxLine &&
        !findIntervalContaining(endLine + 1, fences) &&
        !findIntervalContaining(endLine + 1, mathBlocks) &&
        isTableLikeLine(newDoc.line(endLine + 1).text)
      ) {
        endLine += 1
      }

      expanded.push({
        startLine: Math.max(1, startLine),
        endLine: Math.min(maxLine, endLine),
      })
    }

    return mergeLineIntervals(expanded)
  }

  private scanLines(
    state: EditorState,
    startLine: number,
    endLine: number,
    knownFences: readonly FenceInterval[] | null,
  ): ScanResult {
    const doc = state.doc
    const pending: PendingDeco[] = []
    const fences: FenceInterval[] = []
    const mathBlocks: LineInterval[] = []
    const tables: LineInterval[] = []
    let unclosedMathLine: number | null = null

    const addRange = (from: number, to: number, deco: Decoration, order = 0) => {
      if (from > to || from < 0 || to > doc.length) return
      pending.push({ from, to, deco, order })
    }
    const addLine = (pos: number, className: string) => {
      pending.push({ from: pos, to: pos, deco: Decoration.line({ class: className }), order: -1 })
    }

    let inFence = false
    let fenceChar = ""
    let fenceStartLine = 0
    let i = startLine

    while (i <= endLine) {
      const line = doc.line(i)
      const text = line.text

      if (knownFences !== null) {
        if (findIntervalContaining(i, knownFences)) {
          addLine(line.from, "cm-md-codeblock")
          i += 1
          continue
        }
      } else {
        // Fenced code blocks
        const fenceMatch = text.match(FENCE_RE)
        if (fenceMatch) {
          const ch = fenceMatch[1][0]
          if (!inFence) {
            inFence = true
            fenceChar = ch
            fenceStartLine = i
            addLine(line.from, "cm-md-codeblock")
            i += 1
            continue
          }
          if (ch === fenceChar) {
            fences.push({ startLine: fenceStartLine, endLine: i, fenceChar, closed: true })
            inFence = false
            fenceChar = ""
            fenceStartLine = 0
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
      }

      const mathNext = this.decorateDisplayMath(
        state,
        i,
        endLine,
        addRange,
        addLine,
        mathBlocks,
        knownFences === null
          ? () => {
              if (unclosedMathLine === null) unclosedMathLine = i
            }
          : undefined,
      )
      if (mathNext !== null) {
        i = mathNext
        continue
      }

      const tableNext = this.decorateTable(state, i, endLine, addRange, tables)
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

    if (knownFences === null && inFence) {
      fences.push({ startLine: fenceStartLine, endLine, fenceChar, closed: false })
    }

    return { pending, fences, mathBlocks, unclosedMathLine, tables }
  }

  private decorateDisplayMath(
    state: EditorState,
    i: number,
    lineCount: number,
    addRange: (from: number, to: number, deco: Decoration, order?: number) => void,
    addLine: (pos: number, className: string) => void,
    mathBlocks: LineInterval[],
    onUnclosed?: () => void,
  ): number | null {
    const doc = state.doc
    const line = doc.line(i)
    const text = line.text

    // Multi-line display math: $$ ... $$
    if (DISPLAY_MATH_DELIM_RE.test(text)) {
      let endIdx = -1
      for (let j = i + 1; j <= lineCount; j += 1) {
        if (DISPLAY_MATH_DELIM_RE.test(doc.line(j).text)) {
          endIdx = j
          break
        }
      }
      if (endIdx !== -1) {
        mathBlocks.push({ startLine: i, endLine: endIdx })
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
              widget: new MathWidget(tex, true, 0, true),
              side: 1,
              block: true,
            }),
            5,
          )
        } else {
          const cursorOffset = Math.min(line.to + 1, endLine.from) - blockFrom
          addRange(
            blockFrom,
            blockTo,
            Decoration.replace({
              widget: new MathWidget(tex, true, cursorOffset),
              block: true,
            }),
            1,
          )
        }
        return endIdx + 1
      }
      onUnclosed?.()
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
            widget: new MathWidget(tex, true, 0, true),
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
            widget: new MathWidget(tex, true, singleDisplayMath[1].length + 2),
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
    tables: LineInterval[],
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
    const lastTable = tables[tables.length - 1]
    if (!lastTable || i > lastTable.endLine) {
      tables.push({ startLine: i, endLine: endIdx })
    } else if (endIdx > lastTable.endLine) {
      lastTable.endLine = endIdx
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
          widget: new TableWidget(rows, this.getOnOpen, this.getOnHover),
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
        Decoration.replace({ widget: new HrWidget(), block: true }),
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
      addRange(imgStart, imgEnd, Decoration.replace({ widget: new ImageWidget(src, alt) }), 1)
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
      const bracketOffset = taskMatch[2].length
      const replaceTo = replaceFrom + bracketOffset + 3
      const taskLabel = text.slice(taskMatch[0].length).trim()
      if (!selectionOverlaps(state, replaceFrom, replaceTo)) {
        addRange(
          replaceFrom,
          replaceTo,
          Decoration.replace({ widget: new CheckboxWidget(checked, bracketOffset, taskLabel) }),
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
        addRange(f, t, Decoration.replace({ widget: new MathWidget(m[1], false, 1) }), 1)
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
            widget: new LinkWidget(m[1], m[2], null, this.getOnOpen, this.getOnHover),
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
  private readonly view: EditorView

  constructor(view: EditorView) {
    this.view = view
  }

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

  getCoordsAtPos(pos?: number): EditorCoordsRect | null {
    const rawPos = pos ?? this.view.state.selection.main.head
    const clamped = Math.max(0, Math.min(this.view.state.doc.length, rawPos))
    const coords = this.view.coordsAtPos(clamped)
    if (!coords) return null
    return {
      left: coords.left,
      top: coords.top,
      right: coords.right,
      bottom: coords.bottom,
      width: Math.max(0, coords.right - coords.left),
      height: Math.max(0, coords.bottom - coords.top),
    }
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
        annotations: Transaction.addToHistory.of(false),
      })
    } finally {
      this.suppressEmit = false
    }
  }

  destroy(): void {
    this.view.destroy()
  }
}
