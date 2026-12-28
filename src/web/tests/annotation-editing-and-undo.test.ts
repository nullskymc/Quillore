import assert from "node:assert/strict"
import test from "node:test"
import { h, render } from "preact"
import type { PdfAnnotation } from "../src/annotations-state.ts"
import type { PdfJsViewportLike } from "../src/lib/pdfJsHelpers.ts"

if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
}
if (typeof (globalThis as Record<string, unknown>).document === "undefined") {
  ;(globalThis as Record<string, unknown>).document = {
    documentElement: { lang: "en", style: {} },
    addEventListener: () => {},
    removeEventListener: () => {},
  }
}
if (typeof (globalThis as Record<string, unknown>).window === "undefined") {
  ;(globalThis as Record<string, unknown>).window = {
    location: { search: "" },
    addEventListener: () => {},
    removeEventListener: () => {},
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    confirm: () => true,
    getSelection: () => null,
  }
}
if (typeof (globalThis as Record<string, unknown>).localStorage === "undefined") {
  const store = new Map<string, string>()
  ;(globalThis as Record<string, unknown>).localStorage = {
    getItem: (k: string) => store.get(k) ?? null,
    setItem: (k: string, v: string) => store.set(k, String(v)),
    removeItem: (k: string) => store.delete(k),
    clear: () => store.clear(),
  }
}

const { MockTransport, setBridgeTransport } = await import("../src/lib/transport.ts")
const { languagePref } = await import("../src/i18n.ts")
const { dismissEditToast, editToast, triggerEditToastUndo } = await import("../src/edit-state.ts")
const {
  annotations,
  createAnnotation,
  deleteAnnotation,
  deleteAnnotationWithUndo,
  loadAnnotations,
  resolveAnnotationKey,
  updateAnnotation,
} = await import("../src/annotations-state.ts")
const { executeCreateHighlight, PdfHighlightEditPopover } = await import("../src/components/PdfJsStage.tsx")
const {
  computeAnnotationAnchorBox,
  findHitAnnotationAtPoint,
  shouldOpenHighlightOnClick,
} = await import("../src/lib/pdfJsHelpers.ts")

languagePref.value = "en"

function makeAnnotation(overrides: Partial<PdfAnnotation> = {}): PdfAnnotation {
  return {
    key: "ANN-001",
    type: "highlight",
    color: "#ffd400",
    pageIndex: 0,
    rects: [[72, 680, 260, 700]],
    text: "Gradient descent converges under smoothness.",
    comment: "Verify Assumption 2",
    pageLabel: "1",
    syncState: "synced",
    updatedAt: 1000,
    sortIndex: "00000|000000|00001",
    ...overrides,
  }
}

function setupMockBridge() {
  const transport = new MockTransport()
  const posted: Array<{ id: string; method: string; params?: Record<string, unknown> }> = []
  transport.onRequest = (req) => {
    posted.push({
      id: req.id,
      method: req.method,
      params: req.params as Record<string, unknown> | undefined,
    })
  }
  setBridgeTransport(transport)
  return {
    transport,
    posted,
    cleanup() {
      setBridgeTransport(null)
    },
  }
}

test("updateAnnotation applies optimistic color/comment updates and rolls back with error toast on RPC failure", async () => {
  const mock = setupMockBridge()
  dismissEditToast()
  try {
    annotations.value = [makeAnnotation()]

    // 1. Optimistic color update succeeds
    const colorPromise = updateAnnotation("ANN-001", { color: "#2ea8e5" })
    assert.equal(annotations.value[0]?.color, "#2ea8e5")
    assert.equal(annotations.value[0]?.syncState, "dirty")
    const colorReq = mock.posted[0]!
    assert.equal(colorReq.method, "annotations.update")
    assert.deepEqual(colorReq.params, { key: "ANN-001", color: "#2ea8e5" })
    mock.transport.respond(colorReq.id, { ok: true })
    const colorResult = await colorPromise
    assert.equal(colorResult?.color, "#2ea8e5")
    assert.equal(annotations.value[0]?.color, "#2ea8e5")

    // 2. Optimistic comment update fails -> rolls back comment only and displays error toast
    const commentPromise = updateAnnotation("ANN-001", { comment: "Updated note" })
    assert.equal(annotations.value[0]?.comment, "Updated note")
    const commentReq = mock.posted[1]!
    assert.equal(commentReq.method, "annotations.update")
    assert.deepEqual(commentReq.params, { key: "ANN-001", comment: "Updated note" })
    mock.transport.fail(commentReq.id, { message: "Vault database locked" })
    const commentResult = await commentPromise
    assert.equal(commentResult, null)
    assert.equal(annotations.value[0]?.comment, "Verify Assumption 2")
    assert.equal(annotations.value[0]?.color, "#2ea8e5")
    assert.equal(editToast.value?.message, "Vault database locked")
  } finally {
    annotations.value = []
    dismissEditToast()
    mock.cleanup()
  }
})

test("deleteAnnotation removes optimistically and restores annotation with error toast on RPC failure", async () => {
  const mock = setupMockBridge()
  dismissEditToast()
  try {
    annotations.value = [makeAnnotation({ key: "ANN-A" }), makeAnnotation({ key: "ANN-B", sortIndex: "00000|000000|00002" })]

    // 1. Successful delete
    const okPromise = deleteAnnotation("ANN-A")
    assert.deepEqual(annotations.value.map((a) => a.key), ["ANN-B"])
    const okReq = mock.posted[0]!
    assert.equal(okReq.method, "annotations.delete")
    assert.deepEqual(okReq.params, { key: "ANN-A" })
    mock.transport.respond(okReq.id, { ok: true, key: "ANN-A" })
    const deleted = await okPromise
    assert.equal(deleted?.key, "ANN-A")
    assert.deepEqual(annotations.value.map((a) => a.key), ["ANN-B"])

    // 2. Failed delete -> restores ANN-B and shows error toast
    const failPromise = deleteAnnotation("ANN-B")
    assert.deepEqual(annotations.value.map((a) => a.key), [])
    const failReq = mock.posted[1]!
    mock.transport.fail(failReq.id, { message: "Delete failed on disk" })
    const failed = await failPromise
    assert.equal(failed, null)
    assert.deepEqual(annotations.value.map((a) => a.key), ["ANN-B"])
    assert.equal(editToast.value?.message, "Delete failed on disk")
  } finally {
    annotations.value = []
    dismissEditToast()
    mock.cleanup()
  }
})

test("offline/dev-mode fallback supports createAnnotation, updateAnnotation, deleteAnnotation, and undo", async () => {
  setBridgeTransport(null)
  dismissEditToast()
  try {
    annotations.value = []
    const created = await createAnnotation({
      attachmentKey: "ATT-DEV",
      parentItemKey: "ITEM-DEV",
      color: "#ffd400",
      pageIndex: 1,
      pageLabel: "2",
      text: "Offline highlight",
      comment: "Initial",
      rects: [[10, 20, 120, 40]],
    })
    assert.ok(created)
    assert.equal(annotations.value.length, 1)
    assert.equal(annotations.value[0]?.comment, "Initial")

    const updated = await updateAnnotation(created.key, { color: "#5fb236", comment: "Edited offline" })
    assert.equal(updated?.color, "#5fb236")
    assert.equal(updated?.comment, "Edited offline")
    assert.equal(annotations.value[0]?.color, "#5fb236")
    assert.equal(annotations.value[0]?.comment, "Edited offline")

    const delPromise = deleteAnnotationWithUndo(updated!, {
      attachmentKey: "ATT-DEV",
      parentItemKey: "ITEM-DEV",
    })
    assert.equal(annotations.value.length, 0)
    assert.ok(editToast.value?.undo, "deleteAnnotationWithUndo should show an undo toast")
    await delPromise

    // Trigger undo -> recreates highlight with original metadata
    assert.equal(triggerEditToastUndo(), true)
    await new Promise((resolve) => setTimeout(resolve, 0))
    assert.equal(annotations.value.length, 1)
    assert.equal(annotations.value[0]?.color, "#5fb236")
    assert.equal(annotations.value[0]?.comment, "Edited offline")
    assert.equal(annotations.value[0]?.text, "Offline highlight")
    assert.equal(annotations.value[0]?.pageIndex, 1)
    assert.equal(annotations.value[0]?.pageLabel, "2")
    assert.deepEqual(annotations.value[0]?.rects, [[10, 20, 120, 40]])
  } finally {
    annotations.value = []
    dismissEditToast()
  }
})

test("pending TEMP-ANN-* edits and deletes reconcile once annotations.create resolves", async () => {
  const mock = setupMockBridge()
  dismissEditToast()
  try {
    await loadAnnotations("")
    annotations.value = []

    // Case 1: Update color & comment while create is in flight
    const createPromise = createAnnotation({
      attachmentKey: "ATT-1",
      parentItemKey: "ITEM-1",
      color: "#ffd400",
      pageIndex: 0,
      text: "In-flight highlight",
      rects: [[10, 20, 100, 40]],
    })
    assert.equal(annotations.value.length, 1)
    const tempKey = annotations.value[0]!.key
    assert.ok(tempKey.startsWith("TEMP-ANN-"))

    const updatePromise = updateAnnotation(tempKey, { color: "#a28ae5", comment: "Added while saving" })
    assert.equal(annotations.value[0]?.color, "#a28ae5")
    assert.equal(annotations.value[0]?.comment, "Added while saving")
    // Only annotations.create should have been sent so far
    assert.equal(mock.posted.length, 1)
    assert.equal(mock.posted[0]?.method, "annotations.create")

    // Resolve create with real server key
    mock.transport.respond(mock.posted[0]!.id, makeAnnotation({ key: "REAL-100", color: "#ffd400", comment: "" }))
    await createPromise
    // Optimistic edit must be preserved on REAL-100 and resolvedTempKeys must map tempKey -> REAL-100
    assert.equal(resolveAnnotationKey(tempKey), "REAL-100")
    assert.equal(annotations.value.length, 1)
    assert.equal(annotations.value[0]?.key, "REAL-100")
    assert.equal(annotations.value[0]?.color, "#a28ae5")
    assert.equal(annotations.value[0]?.comment, "Added while saving")

    // Now deferred annotations.update should be posted with REAL-100
    await new Promise((resolve) => setTimeout(resolve, 0))
    assert.equal(mock.posted.length, 2)
    assert.equal(mock.posted[1]?.method, "annotations.update")
    assert.deepEqual(mock.posted[1]?.params, { key: "REAL-100", color: "#a28ae5", comment: "Added while saving" })
    mock.transport.respond(mock.posted[1]!.id, { ok: true })
    await updatePromise

    // Case 2: Delete while create is in flight
    const create2Promise = createAnnotation({
      attachmentKey: "ATT-1",
      parentItemKey: "ITEM-1",
      color: "#ffd400",
      pageIndex: 0,
      text: "Delete while pending",
      rects: [[20, 30, 120, 50]],
    })
    const tempKey2 = annotations.value.find((a) => a.key.startsWith("TEMP-ANN-"))!.key
    const delete2Promise = deleteAnnotation(tempKey2)
    assert.equal(annotations.value.some((a) => a.key === tempKey2), false)
    assert.equal(mock.posted.length, 3)
    assert.equal(mock.posted[2]?.method, "annotations.create")

    mock.transport.respond(mock.posted[2]!.id, makeAnnotation({ key: "REAL-200" }))
    await create2Promise
    // Must not reappear after create resolves
    assert.equal(annotations.value.some((a) => a.key === "REAL-200"), false)
    await new Promise((resolve) => setTimeout(resolve, 0))
    assert.equal(mock.posted.length, 4)
    assert.equal(mock.posted[3]?.method, "annotations.delete")
    assert.deepEqual(mock.posted[3]?.params, { key: "REAL-200" })
    mock.transport.respond(mock.posted[3]!.id, { ok: true, key: "REAL-200" })
    await delete2Promise
  } finally {
    annotations.value = []
    dismissEditToast()
    mock.cleanup()
  }
})

test("executeCreateHighlight shows an undo toast that deletes the newly created highlight", async () => {
  const mock = setupMockBridge()
  dismissEditToast()
  try {
    annotations.value = []
    const execPromise = executeCreateHighlight({
      attachmentKey: "ATT-1",
      parentItemKey: "ITEM-1",
      color: "#ffd400",
      pendingSelection: {
        pageNum: 2,
        text: "Important lemma",
        rects: [[50, 400, 220, 420]],
        pageHeight: 792,
      },
      clearSelection: () => {},
      clearPendingSelection: () => {},
    })
    const createReq = mock.posted[0]!
    assert.equal(createReq.method, "annotations.create")
    mock.transport.respond(
      createReq.id,
      makeAnnotation({ key: "ANN-CREATED", pageIndex: 1, pageLabel: "2", text: "Important lemma" }),
    )
    const created = await execPromise
    assert.equal(created?.key, "ANN-CREATED")
    assert.ok(editToast.value?.undo, "Creating a highlight should show an undo toast")

    // Activate undo -> deletes ANN-CREATED
    assert.equal(triggerEditToastUndo(), true)
    assert.equal(annotations.value.length, 0)
    const deleteReq = mock.posted[1]!
    assert.equal(deleteReq.method, "annotations.delete")
    assert.deepEqual(deleteReq.params, { key: "ANN-CREATED" })
    mock.transport.respond(deleteReq.id, { ok: true, key: "ANN-CREATED" })
  } finally {
    annotations.value = []
    dismissEditToast()
    mock.cleanup()
  }
})

test("collapsed-selection click hit-testing distinguishes single clicks from drags, double-clicks, and text selections", () => {
  // Single primary click with collapsed selection -> true
  assert.equal(
    shouldOpenHighlightOnClick({
      button: 0,
      detail: 1,
      dragDistancePx: 0,
      selectionCollapsed: true,
      selectionText: "",
    }),
    true,
  )
  // Small jitter within threshold -> true
  assert.equal(
    shouldOpenHighlightOnClick({
      button: 0,
      detail: 1,
      dragDistancePx: 3.5,
      selectionCollapsed: true,
      selectionText: "",
    }),
    true,
  )
  // Drag across text -> false
  assert.equal(
    shouldOpenHighlightOnClick({
      button: 0,
      detail: 1,
      dragDistancePx: 12,
      selectionCollapsed: true,
      selectionText: "",
    }),
    false,
  )
  // Double-click word selection -> false
  assert.equal(
    shouldOpenHighlightOnClick({
      button: 0,
      detail: 2,
      dragDistancePx: 0,
      selectionCollapsed: true,
      selectionText: "",
    }),
    false,
  )
  // Non-primary mouse button -> false
  assert.equal(
    shouldOpenHighlightOnClick({
      button: 2,
      detail: 1,
      dragDistancePx: 0,
      selectionCollapsed: true,
      selectionText: "",
    }),
    false,
  )
  // Non-collapsed text selection -> false
  assert.equal(
    shouldOpenHighlightOnClick({
      button: 0,
      detail: 1,
      dragDistancePx: 0,
      selectionCollapsed: false,
      selectionText: "selected text",
    }),
    false,
  )

  // Viewport: 612x792 PDF at scale 1 (y-flip: pdfY -> 792 - pdfY)
  const viewport: PdfJsViewportLike = {
    width: 612,
    height: 792,
    scale: 1,
    convertToViewportRectangle: (rect) => [rect[0], 792 - rect[1], rect[2], 792 - rect[3]],
  }

  const wide = makeAnnotation({ key: "WIDE", rects: [[50, 650, 350, 720]] }) // viewport: x:[50..350], y:[72..142]
  const inner = makeAnnotation({ key: "INNER", rects: [[100, 680, 200, 700]] }) // viewport: x:[100..200], y:[92..112]

  // Point inside both picks the smaller/inner highlight
  const innerHit = findHitAnnotationAtPoint({ x: 150, y: 100 }, [wide, inner], viewport, 612, 792)
  assert.equal(innerHit?.annotation.key, "INNER")
  assert.ok(innerHit?.anchorBox)

  // Point only inside wide picks wide
  const wideHit = findHitAnnotationAtPoint({ x: 60, y: 80 }, [wide, inner], viewport, 612, 792)
  assert.equal(wideHit?.annotation.key, "WIDE")

  // Point outside all highlights returns null
  const miss = findHitAnnotationAtPoint({ x: 10, y: 10 }, [wide, inner], viewport, 612, 792)
  assert.equal(miss, null)

  // computeAnnotationAnchorBox produces normalized [0,1] bounds
  const box = computeAnnotationAnchorBox(inner.rects, viewport, 612, 792)
  assert.ok(box)
  assert.ok(box.left > 0.16 && box.left < 0.17)
  assert.ok(box.right > 0.32 && box.right < 0.33)
})

test("PdfHighlightEditPopover exposes accessible controls and handles color change, comment save, delete, and Escape", async () => {
  // Minimal DOM stub for Preact render
  type FakeNode = {
    nodeType: number
    tagName?: string
    localName?: string
    props: Record<string, unknown>
    attributes: Map<string, string>
    children: FakeNode[]
    parentNode: FakeNode | null
    textContent: string
    value?: string
    disabled?: boolean
    style: Record<string, unknown> & { setProperty(k: string, v: string): void }
    listeners: Map<string, Array<(e: any) => void>>
    setAttribute(k: string, v: string): void
    removeAttribute(k: string): void
    getAttribute(k: string): string | null
    appendChild(child: FakeNode): FakeNode
    insertBefore(child: FakeNode, ref: FakeNode | null): FakeNode
    removeChild(child: FakeNode): FakeNode
    addEventListener(type: string, fn: (e: any) => void): void
    removeEventListener(type: string, fn: (e: any) => void): void
  }

  function makeNode(tag: string | null, text = ""): FakeNode {
    const node: FakeNode = {
      nodeType: tag ? 1 : 3,
      tagName: tag ? tag.toUpperCase() : undefined,
      localName: tag ?? undefined,
      props: {},
      attributes: new Map(),
      children: [],
      get childNodes() {
        return this.children
      },
      get firstChild() {
        return this.children[0] ?? null
      },
      get nextSibling() {
        if (!this.parentNode) return null
        const idx = this.parentNode.children.indexOf(this)
        return idx >= 0 ? (this.parentNode.children[idx + 1] ?? null) : null
      },
      parentNode: null,
      textContent: text,
      style: {
        setProperty(k: string, v: string) {
          ;(this as Record<string, unknown>)[k] = v
        },
      },
      listeners: new Map(),
      setAttribute(k, v) {
        this.attributes.set(k, String(v))
      },
      removeAttribute(k) {
        this.attributes.delete(k)
      },
      getAttribute(k) {
        return this.attributes.get(k) ?? null
      },
      appendChild(child) {
        child.parentNode = this
        this.children.push(child)
        return child
      },
      insertBefore(child, ref) {
        child.parentNode = this
        const idx = ref ? this.children.indexOf(ref) : -1
        if (idx >= 0) this.children.splice(idx, 0, child)
        else this.children.push(child)
        return child
      },
      removeChild(child) {
        const idx = this.children.indexOf(child)
        if (idx >= 0) this.children.splice(idx, 1)
        child.parentNode = null
        return child
      },
      addEventListener(type, fn) {
        const key = type.toLowerCase()
        const list = this.listeners.get(key) ?? []
        list.push(fn)
        this.listeners.set(key, list)
      },
      removeEventListener(type, fn) {
        const key = type.toLowerCase()
        const list = this.listeners.get(key)
        if (!list) return
        const idx = list.indexOf(fn)
        if (idx >= 0) list.splice(idx, 1)
      },
    }
    return node
  }

  const prevDoc = (globalThis as Record<string, unknown>).document
  const fakeDoc = {
    documentElement: { lang: "en", style: {} },
    createElement: (tag: string) => makeNode(tag),
    createElementNS: (_ns: string, tag: string) => makeNode(tag),
    createTextNode: (text: string) => makeNode(null, text),
    addEventListener: () => {},
    removeEventListener: () => {},
  }
  ;(globalThis as Record<string, unknown>).document = fakeDoc

  const findAll = (root: FakeNode, pred: (n: FakeNode) => boolean): FakeNode[] => {
    const out: FakeNode[] = []
    if (pred(root)) out.push(root)
    for (const c of root.children) out.push(...findAll(c, pred))
    return out
  }

  try {
    const container = makeNode("div")
    let selectedColor = ""
    let savedComment = ""
    let quoted = false
    let deleted = false
    let closed = 0

    render(
      h(PdfHighlightEditPopover, {
        annotation: makeAnnotation({ color: "#ffd400", comment: "Old comment" }),
        onChangeColor: (c) => {
          selectedColor = c
        },
        onSaveComment: (m) => {
          savedComment = m
        },
        onQuote: () => {
          quoted = true
        },
        onDelete: () => {
          deleted = true
        },
        onClose: () => {
          closed += 1
        },
      }),
      container as unknown as Element,
    )

    const dispatch = (node: FakeNode, type: string, event: Record<string, unknown> = {}) => {
      const lower = type.toLowerCase()
      const listeners = node.listeners.get(lower) ?? []
      const preactMap = (node as unknown as { l?: Record<string, (e: unknown) => void> }).l
      const matchedKey = preactMap ? Object.keys(preactMap).find((k) => k.toLowerCase() === `${lower}false`) : undefined
      const eventType = matchedKey ? matchedKey.slice(0, -5) : lower
      for (const fn of listeners) {
        fn.call(node, { type: eventType, ...event })
      }
    }

    // Flush initial useEffect (rAF -> setTimeout) before mutating comment draft
    await new Promise((resolve) => setTimeout(resolve, 10))

    // Swatch buttons exist and clicking one triggers onChangeColor
    const swatches = findAll(container, (n) => n.localName === "button" && n.getAttribute("aria-pressed") !== null)
    assert.ok(swatches.length >= 5, "Should render highlight color swatches")
    dispatch(swatches[1]!, "click")
    assert.ok(selectedColor.startsWith("#"))

    // Delete button has accessible label and triggers onDelete
    const deleteBtn = findAll(container, (n) => n.getAttribute("aria-label") === "Delete highlight")[0]
    assert.ok(deleteBtn, "Delete button should expose accessible label")
    dispatch(deleteBtn, "click")
    assert.equal(deleted, true)

    // Quote button triggers onQuote
    const quoteBtn = findAll(container, (n) => n.localName === "button" && n.getAttribute("title") === "Quote to note")[0]
    assert.ok(quoteBtn, "Quote button should be rendered when onQuote is provided")
    dispatch(quoteBtn, "click")
    assert.equal(quoted, true)

    // Comment input has accessible label and form submit saves updated comment
    const commentInput = findAll(container, (n) => n.localName === "input")[0]
    assert.equal(commentInput?.getAttribute("aria-label"), "Annotation comment")
    dispatch(commentInput!, "input", { currentTarget: { value: "  New insight  " } })
    await new Promise((resolve) => setTimeout(resolve, 0))

    const form = findAll(container, (n) => n.localName === "form")[0]
    assert.ok(form)
    dispatch(form, "submit", { preventDefault: () => {} })
    assert.equal(savedComment, "New insight")
    assert.equal(closed, 1)

    // Escape on popover root calls onClose
    const popoverRoot = container.children[0]!
    dispatch(popoverRoot, "keydown", {
      key: "Escape",
      preventDefault: () => {},
      stopPropagation: () => {},
    })
    assert.equal(closed, 2)

    render(null, container as unknown as Element)
  } finally {
    ;(globalThis as Record<string, unknown>).document = prevDoc
  }
})
