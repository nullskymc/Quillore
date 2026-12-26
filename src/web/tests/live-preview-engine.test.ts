import assert from "node:assert/strict"
import test from "node:test"
import { history, undo, undoDepth } from "@codemirror/commands"
import { EditorSelection, EditorState, Transaction, type TransactionSpec } from "@codemirror/state"
import type { DecorationSet, EditorView } from "@codemirror/view"

if (typeof globalThis.window === "undefined") {
  ;(globalThis as unknown as { window: Record<string, unknown> }).window = {}
}

const { LiveEditorController, LivePreviewEngine } = await import("../src/markdown/live-preview-engine.ts")
const {
  CheckboxWidget,
  HrWidget,
  ImageWidget,
  LinkWidget,
  MathWidget,
  TableWidget,
} = await import("../src/markdown/live-preview-widgets.ts")

type SerializedDeco = {
  from: number
  to: number
  className: string | null
  widgetName: string | null
  widget: unknown
  block: boolean
  side: number
}

function snapshotDecorations(decoSet: DecorationSet): SerializedDeco[] {
  const out: SerializedDeco[] = []
  const iter = decoSet.iter()
  while (iter.value) {
    const spec = iter.value.spec as {
      class?: string
      widget?: unknown
      block?: boolean
      side?: number
    }
    out.push({
      from: iter.from,
      to: iter.to,
      className: spec.class ?? null,
      widgetName: spec.widget ? spec.widget.constructor.name : null,
      widget: spec.widget ?? null,
      block: Boolean(spec.block),
      side: spec.side ?? 0,
    })
    iter.next()
  }
  return out
}

function assertMatchesFullBuild(
  engine: InstanceType<typeof LivePreviewEngine>,
  field: ReturnType<InstanceType<typeof LivePreviewEngine>["createStateField"]>,
  state: EditorState,
  label: string,
): void {
  const actual = snapshotDecorations(state.field(field))
  const expected = snapshotDecorations(engine.buildDecorations(state))
  assert.equal(
    actual.length,
    expected.length,
    `${label}: decoration count mismatch (actual=${actual.length}, expected=${expected.length})`,
  )
  for (let i = 0; i < expected.length; i += 1) {
    const a = actual[i]
    const e = expected[i]
    assert.equal(a.from, e.from, `${label} [${i}]: from mismatch`)
    assert.equal(a.to, e.to, `${label} [${i}]: to mismatch`)
    assert.equal(a.className, e.className, `${label} [${i}]: className mismatch`)
    assert.equal(a.widgetName, e.widgetName, `${label} [${i}]: widgetName mismatch`)
    assert.equal(a.block, e.block, `${label} [${i}]: block mismatch`)
    assert.equal(a.side, e.side, `${label} [${i}]: side mismatch`)
    if (e.widget) {
      assert.ok(a.widget, `${label} [${i}]: missing widget`)
      assert.equal(
        (a.widget as { eq: (other: unknown) => boolean }).eq(e.widget),
        true,
        `${label} [${i}]: widget eq() returned false`,
      )
    }
  }
}

type MockElement = {
  tagName: string
  className: string
  type?: string
  checked?: boolean
  src?: string
  alt?: string
  loading?: string
  textContent: string
  href?: string
  isConnected: boolean
  children: MockElement[]
  listeners: Map<string, Array<(e: unknown) => void>>
  attributes: Map<string, string>
  appendChild: (child: MockElement) => MockElement
  addEventListener: (type: string, cb: (e: unknown) => void) => void
  dispatchEvent: (type: string, event: unknown) => void
  setAttribute: (k: string, v: string) => void
  getAttribute: (k: string) => string | null
  getAttributeNS: () => null
  querySelectorAll: () => MockElement[]
  closest: () => null
  classList: { add: () => void }
}

function createMockElement(tagName: string): MockElement {
  const el: MockElement = {
    tagName: tagName.toUpperCase(),
    className: "",
    textContent: "",
    isConnected: true,
    children: [],
    listeners: new Map(),
    attributes: new Map(),
    appendChild(child) {
      this.children.push(child)
      return child
    },
    addEventListener(type, cb) {
      const list = this.listeners.get(type) ?? []
      list.push(cb)
      this.listeners.set(type, list)
    },
    dispatchEvent(type, event) {
      for (const cb of this.listeners.get(type) ?? []) {
        cb(event)
      }
    },
    setAttribute(k, v) {
      this.attributes.set(k, v)
    },
    getAttribute(k) {
      return this.attributes.get(k) ?? null
    },
    getAttributeNS() {
      return null
    },
    querySelectorAll() {
      return []
    },
    closest() {
      return null
    },
    classList: { add() {} },
  }
  return el
}

function withMockDocument<T>(fn: () => T): T {
  const prevDoc = (globalThis as unknown as { document?: unknown }).document
  ;(globalThis as unknown as { document: unknown }).document = {
    createElement: (tag: string) => createMockElement(tag),
  }
  try {
    return fn()
  } finally {
    if (prevDoc === undefined) {
      delete (globalThis as unknown as { document?: unknown }).document
    } else {
      ;(globalThis as unknown as { document?: unknown }).document = prevDoc
    }
  }
}

function createMockView(docLength: number, getPos: (dom: unknown) => number) {
  const dispatched: unknown[] = []
  let focused = 0
  const view = {
    state: { doc: { length: docLength } },
    posAtDOM: (dom: unknown) => getPos(dom),
    focus: () => {
      focused += 1
    },
    dispatch: (tr: unknown) => {
      dispatched.push(tr)
    },
  } as unknown as EditorView
  return { view, dispatched, getFocused: () => focused }
}

test("all six widgets compare content only in eq()", () => {
  const noopOpen = () => () => {}
  const noopHover = () => () => {}

  assert.equal(new MathWidget("x^2", false, 1).eq(new MathWidget("x^2", false, 1)), true)
  assert.equal(new MathWidget("x^2", false, 1).eq(new MathWidget("x^3", false, 1)), false)
  assert.equal(new MathWidget("x^2", false, 1).eq(new MathWidget("x^2", true, 1)), false)
  assert.equal(new MathWidget("x^2", true, 0, true).eq(new MathWidget("x^2", true, 0, false)), false)

  assert.equal(new CheckboxWidget(true, 2).eq(new CheckboxWidget(true, 2)), true)
  assert.equal(new CheckboxWidget(true, 2).eq(new CheckboxWidget(false, 2)), false)
  assert.equal(new CheckboxWidget(true, 2).eq(new CheckboxWidget(true, 3)), false)

  assert.equal(new HrWidget().eq(new HrWidget()), true)

  assert.equal(new ImageWidget("a.png", "alt").eq(new ImageWidget("a.png", "alt")), true)
  assert.equal(new ImageWidget("a.png", "alt").eq(new ImageWidget("b.png", "alt")), false)
  assert.equal(new ImageWidget("a.png", "alt").eq(new ImageWidget("a.png", "other")), false)

  assert.equal(
    new LinkWidget("Paper", "https://example.com", null, noopOpen, noopHover).eq(
      new LinkWidget("Paper", "https://example.com", null, () => () => {}, () => () => {}),
    ),
    true,
  )
  assert.equal(
    new LinkWidget("Cite", "quillore://cite/K1", "K1", noopOpen, noopHover).eq(
      new LinkWidget("Cite", "quillore://cite/K2", "K2", noopOpen, noopHover),
    ),
    false,
  )

  assert.equal(
    new TableWidget([
      ["A", "B"],
      ["1", "2"],
    ]).eq(
      new TableWidget([
        ["A", "B"],
        ["1", "2"],
      ]),
    ),
    true,
  )
  assert.equal(
    new TableWidget([
      ["A", "B"],
      ["1", "2"],
    ]).eq(
      new TableWidget([
        ["A", "B"],
        ["1", "3"],
      ]),
    ),
    false,
  )
  assert.equal(
    new TableWidget([["A", "B"]]).eq(
      new TableWidget([
        ["A", "B"],
        ["1", "2"],
      ]),
    ),
    false,
  )
})

test("widget mousedown handlers resolve posAtDOM dynamically, clamp offsets, and guard detached DOM", () => {
  withMockDocument(() => {
    let dynamicPos = 10
    const mock = createMockView(30, () => dynamicPos)

    // MathWidget tracks shifted DOM position + relative cursorOffset, clamped to doc length
    const mathEl = new MathWidget("x^2", false, 1).toDOM(mock.view) as unknown as MockElement
    mathEl.dispatchEvent("mousedown", { preventDefault() {} })
    assert.deepEqual(mock.dispatched.at(-1), { selection: { anchor: 11 } })

    dynamicPos = 25
    mathEl.dispatchEvent("mousedown", { preventDefault() {} })
    assert.deepEqual(mock.dispatched.at(-1), { selection: { anchor: 26 } })

    dynamicPos = 50
    mathEl.dispatchEvent("mousedown", { preventDefault() {} })
    assert.deepEqual(mock.dispatched.at(-1), { selection: { anchor: 30 } })

    // Detached DOM node is safely ignored
    const prevCount = mock.dispatched.length
    mathEl.isConnected = false
    mathEl.dispatchEvent("mousedown", { preventDefault() {} })
    assert.equal(mock.dispatched.length, prevCount)

    // CheckboxWidget resolves shifted bracket position accurately
    dynamicPos = 12
    const checkboxEl = new CheckboxWidget(false, 2).toDOM(mock.view) as unknown as MockElement
    checkboxEl.dispatchEvent("mousedown", { preventDefault() {} })
    assert.deepEqual(mock.dispatched.at(-1), {
      changes: { from: 14, to: 17, insert: "[x]" },
    })

    // Out-of-bounds checkbox toggle is guarded
    dynamicPos = 29
    const beforeOob = mock.dispatched.length
    checkboxEl.dispatchEvent("mousedown", { preventDefault() {} })
    assert.equal(mock.dispatched.length, beforeOob)

    // HrWidget and ImageWidget resolve dynamic posAtDOM
    dynamicPos = 18
    const hrEl = new HrWidget().toDOM(mock.view) as unknown as MockElement
    hrEl.dispatchEvent("mousedown", { preventDefault() {} })
    assert.deepEqual(mock.dispatched.at(-1), { selection: { anchor: 18 } })

    dynamicPos = 22
    const imgEl = new ImageWidget("fig.png", "Figure").toDOM(mock.view) as unknown as MockElement
    imgEl.dispatchEvent("mousedown", { preventDefault() {} })
    assert.deepEqual(mock.dispatched.at(-1), { selection: { anchor: 22 } })

    // Throwing posAtDOM is guarded
    const throwingMock = createMockView(30, () => {
      throw new Error("DOM node not in editor")
    })
    const hrThrowEl = new HrWidget().toDOM(throwingMock.view) as unknown as MockElement
    hrThrowEl.dispatchEvent("mousedown", { preventDefault() {} })
    assert.equal(throwingMock.dispatched.length, 0)
  })
})

test("upstream edits preserve downstream widget instances and match full-document builds", () => {
  const doc = [
    "# Intro",
    "Plain paragraph with $a + b$ and **bold** and [[Key1]].",
    "- [ ] Task item",
    "$$",
    "E = mc^2",
    "$$",
    "| Col A | Col B |",
    "| --- | --- |",
    "| 1 | 2 |",
    "---",
    "![Alt](https://example.com/img.png)",
    "```ts",
    "const x = 1",
    "```",
    "Trailing line with [link](https://example.com) and $y^2$.",
  ].join("\n")

  const engine = new LivePreviewEngine(
    () => () => {},
    () => () => {},
  )
  const field = engine.createStateField()
  let state = EditorState.create({
    doc,
    selection: { anchor: 0 },
    extensions: [field],
  })
  assertMatchesFullBuild(engine, field, state, "initial")

  const beforeWidgets = snapshotDecorations(state.field(field)).filter((d) => d.widget !== null)
  assert.ok(beforeWidgets.length >= 6)

  // Insert text at line 1 (upstream of all widgets)
  state = state.update({
    changes: { from: 2, to: 2, insert: "Updated " },
    selection: { anchor: 10 },
  }).state
  assertMatchesFullBuild(engine, field, state, "after upstream insert")

  const afterWidgets = snapshotDecorations(state.field(field)).filter((d) => d.widget !== null)
  assert.equal(afterWidgets.length, beforeWidgets.length)
  for (let i = 0; i < beforeWidgets.length; i += 1) {
    assert.equal(
      afterWidgets[i].widget,
      beforeWidgets[i].widget,
      `downstream widget [${i}] (${beforeWidgets[i].widgetName}) should remain the exact same mapped instance`,
    )
    assert.equal(afterWidgets[i].from, beforeWidgets[i].from + 8)
  }

  // Edit on the same line BEFORE inline math $a + b$: MathWidget.eq() must still be true
  const line2 = state.doc.line(2)
  const mathBefore = snapshotDecorations(state.field(field)).find(
    (d) => d.widgetName === "MathWidget" && d.from >= line2.from && d.to <= line2.to,
  )
  assert.ok(mathBefore?.widget)

  state = state.update({
    changes: { from: line2.from, to: line2.from, insert: "Very " },
    selection: { anchor: line2.from + 5 },
  }).state
  assertMatchesFullBuild(engine, field, state, "same-line edit before inline math")

  const line2After = state.doc.line(2)
  const mathAfter = snapshotDecorations(state.field(field)).find(
    (d) => d.widgetName === "MathWidget" && d.from >= line2After.from && d.to <= line2After.to,
  )
  assert.ok(mathAfter?.widget)
  assert.equal(
    (mathBefore.widget as InstanceType<typeof MathWidget>).eq(
      mathAfter.widget as InstanceType<typeof MathWidget>,
    ),
    true,
  )
})

test("selection moves across display math, tables, checkboxes, and fences match full builds", () => {
  const doc = [
    "# Heading",
    "$$x + y$$",
    "$$",
    "a^2 + b^2 = c^2",
    "$$",
    "| H1 | H2 |",
    "| --- | --- |",
    "| v1 | v2 |",
    "- [ ] check me",
    "```js",
    "let a = 1",
    "```",
    "End line",
  ].join("\n")

  const engine = new LivePreviewEngine(
    () => () => {},
    () => () => {},
  )
  const field = engine.createStateField()
  let state = EditorState.create({
    doc,
    selection: { anchor: 0 },
    extensions: [field],
  })

  const targetLines = [2, 4, 7, 9, 11, 13, 3, 6, 1]
  for (const lineNum of targetLines) {
    const pos = state.doc.line(lineNum).from + 1
    state = state.update({ selection: { anchor: Math.min(pos, state.doc.length) } }).state
    assertMatchesFullBuild(engine, field, state, `selection on line ${lineNum}`)
  }
})

test("fence toggling, unclosed display math, and edits inside fences/math match full builds", () => {
  const doc = [
    "# Top",
    "Before $x$",
    "```ts",
    "const a = 1",
    "```",
    "Middle **bold**",
    "$$",
    "y = mx + b",
    "$$",
    "After **bold2** and $z$",
  ].join("\n")

  const engine = new LivePreviewEngine(
    () => () => {},
    () => () => {},
  )
  const field = engine.createStateField()
  let state = EditorState.create({
    doc,
    selection: { anchor: 0 },
    extensions: [field],
  })

  // Edit inside existing fence (adding a line) — downstream math/bold stay intact
  const fenceBody = state.doc.line(4)
  const trailingBefore = snapshotDecorations(state.field(field)).find(
    (d) => d.widgetName === "MathWidget" && d.from > state.doc.line(9).to,
  )
  state = state.update({
    changes: { from: fenceBody.to, to: fenceBody.to, insert: "\nconst b = 2" },
    selection: { anchor: fenceBody.to + 12 },
  }).state
  assertMatchesFullBuild(engine, field, state, "insert line inside fence")
  const trailingAfter = snapshotDecorations(state.field(field)).find(
    (d) => d.widgetName === "MathWidget" && d.from > state.doc.line(10).to,
  )
  assert.equal(trailingAfter?.widget, trailingBefore?.widget)

  // Break closing fence so rest of document becomes fenced code
  const closingFence = state.doc.line(6)
  state = state.update({
    changes: { from: closingFence.from, to: closingFence.to, insert: "not a fence" },
    selection: { anchor: closingFence.from },
  }).state
  assertMatchesFullBuild(engine, field, state, "break closing fence")

  // Restore closing fence
  const restoredFence = state.doc.line(6)
  state = state.update({
    changes: { from: restoredFence.from, to: restoredFence.to, insert: "```" },
    selection: { anchor: restoredFence.from },
  }).state
  assertMatchesFullBuild(engine, field, state, "restore closing fence")

  // Insert an unclosed $$ line, then close it later, then remove the closing $$
  const afterLine = state.doc.line(state.doc.lines)
  state = state.update({
    changes: { from: afterLine.to, to: afterLine.to, insert: "\n$$\n\\alpha + \\beta" },
    selection: { anchor: afterLine.to + 1 },
  }).state
  assertMatchesFullBuild(engine, field, state, "append unclosed $$")

  const lastLine = state.doc.line(state.doc.lines)
  state = state.update({
    changes: { from: lastLine.to, to: lastLine.to, insert: "\n$$" },
    selection: { anchor: 0 },
  }).state
  assertMatchesFullBuild(engine, field, state, "close previously unclosed $$")

  const closeMathLine = state.doc.line(state.doc.lines)
  state = state.update({
    changes: { from: closeMathLine.from - 1, to: closeMathLine.to, insert: "" },
    selection: { anchor: 0 },
  }).state
  assertMatchesFullBuild(engine, field, state, "delete closing $$")
})

test("table creation, extension, breakage, multi-cursor edits, and full replace match full builds", () => {
  const doc = [
    "# Notes",
    "| A | B |",
    "not a sep",
    "| 1 | 2 |",
    "",
    "Footer $k$",
  ].join("\n")

  const engine = new LivePreviewEngine(
    () => () => {},
    () => () => {},
  )
  const field = engine.createStateField()
  let state = EditorState.create({
    doc,
    selection: { anchor: 0 },
    extensions: [field],
  })
  assertMatchesFullBuild(engine, field, state, "before table creation")

  // Turn line 3 into table separator -> lines 2..4 become a TableWidget
  const line3 = state.doc.line(3)
  state = state.update({
    changes: { from: line3.from, to: line3.to, insert: "| --- | --- |" },
    selection: { anchor: 0 },
  }).state
  assertMatchesFullBuild(engine, field, state, "after table creation")
  assert.ok(snapshotDecorations(state.field(field)).some((d) => d.widgetName === "TableWidget"))

  // Append a new row to the table
  const line4 = state.doc.line(4)
  state = state.update({
    changes: { from: line4.to, to: line4.to, insert: "\n| 3 | 4 |" },
    selection: { anchor: 0 },
  }).state
  assertMatchesFullBuild(engine, field, state, "after table row append")

  // Break the table by editing separator
  const sepLine = state.doc.line(3)
  state = state.update({
    changes: { from: sepLine.from, to: sepLine.to, insert: "plain text" },
    selection: { anchor: 0 },
  }).state
  assertMatchesFullBuild(engine, field, state, "after breaking table")
  assert.equal(
    snapshotDecorations(state.field(field)).some((d) => d.widgetName === "TableWidget"),
    false,
  )

  // Multi-cursor edit on two disjoint lines
  const l1 = state.doc.line(1)
  const l6 = state.doc.line(state.doc.lines)
  state = state.update({
    changes: [
      { from: l1.to, to: l1.to, insert: "!" },
      { from: l6.from, to: l6.from, insert: "Updated " },
    ],
    selection: EditorSelection.create([
      EditorSelection.cursor(l1.to + 1),
      EditorSelection.cursor(l6.from + 9),
    ]),
  }).state
  assertMatchesFullBuild(engine, field, state, "multi-cursor edit")

  // Full document replacement
  state = state.update({
    changes: {
      from: 0,
      to: state.doc.length,
      insert: "# Replaced\n\n~~~\ncode\n~~~\n\n$x + 1$",
    },
    selection: { anchor: 0 },
  }).state
  assertMatchesFullBuild(engine, field, state, "full document replacement")
})

test("LiveEditorController.getCoordsAtPos reads active caret or explicit clamped pos and handles null", () => {
  const requested: number[] = []
  const state = EditorState.create({
    doc: "Hello /world",
    selection: { anchor: 7 },
  })
  let coordsResult: { left: number; top: number; right: number; bottom: number } | null = {
    left: 142,
    top: 210,
    right: 144,
    bottom: 228,
  }
  const mockView = {
    state,
    coordsAtPos(pos: number) {
      requested.push(pos)
      return coordsResult
    },
  } as unknown as EditorView

  const ctrl = new LiveEditorController(mockView)

  // Default pos uses current caret head (7)
  assert.deepEqual(ctrl.getCoordsAtPos(), {
    left: 142,
    top: 210,
    right: 144,
    bottom: 228,
    width: 2,
    height: 18,
  })
  assert.deepEqual(requested, [7])

  // Explicit pos is clamped to [0, doc.length]
  ctrl.getCoordsAtPos(-5)
  ctrl.getCoordsAtPos(999)
  assert.deepEqual(requested, [7, 0, state.doc.length])

  // Null coords from CodeMirror propagates as null
  coordsResult = null
  assert.equal(ctrl.getCoordsAtPos(6), null)
})

test("LiveEditorController.syncExternalDoc updates document without adding undo history", () => {
  let state = EditorState.create({
    doc: "Note A body",
    selection: { anchor: 11 },
    extensions: [history()],
  })
  const observedHistoryAnnotations: Array<boolean | undefined> = []
  const observedSuppressed: boolean[] = []
  let ctrl!: InstanceType<typeof LiveEditorController>

  const mockView = {
    get state() {
      return state
    },
    composing: false,
    dispatch(spec: TransactionSpec) {
      observedSuppressed.push(ctrl.isEmittingSuppressed)
      const tr = state.update(spec)
      observedHistoryAnnotations.push(tr.annotation(Transaction.addToHistory))
      state = tr.state
    },
  } as unknown as EditorView

  ctrl = new LiveEditorController(mockView)

  // External sync replaces doc without entering undo history
  ctrl.syncExternalDoc("Note B body")
  assert.equal(state.doc.toString(), "Note B body")
  assert.equal(ctrl.isEmittingSuppressed, false)
  assert.deepEqual(observedSuppressed, [true])
  assert.deepEqual(observedHistoryAnnotations, [false])
  assert.equal(undoDepth(state), 0)

  const undoneAfterSync = undo({
    state,
    dispatch(tr) {
      state = tr.state
    },
  })
  assert.equal(undoneAfterSync, false)
  assert.equal(state.doc.toString(), "Note B body")

  // Normal user edit enters history, and subsequent external sync does not add another history entry
  state = state.update({
    changes: { from: state.doc.length, to: state.doc.length, insert: " edited" },
    selection: { anchor: state.doc.length + 7 },
  }).state
  assert.equal(undoDepth(state), 1)

  ctrl.syncExternalDoc("Note B body edited + synced")
  assert.equal(state.doc.toString(), "Note B body edited + synced")
  assert.deepEqual(observedHistoryAnnotations, [false, false])
  assert.equal(undoDepth(state), 0)

  const undoneAfterSecondSync = undo({
    state,
    dispatch(tr) {
      state = tr.state
    },
  })
  assert.equal(undoneAfterSecondSync, false)
  assert.equal(state.doc.toString(), "Note B body edited + synced")
})

