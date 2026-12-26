import assert from "node:assert/strict"
import test from "node:test"
import { h, render } from "preact"
import type { BridgeRequest, Item, Note } from "../src/types.ts"

if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
}
if (typeof (globalThis as Record<string, unknown>).window === "undefined") {
  ;(globalThis as Record<string, unknown>).window = {
    location: { search: "", pathname: "/" },
    addEventListener: () => {},
    removeEventListener: () => {},
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    confirm: () => true,
    open: () => null,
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
if (typeof (globalThis as Record<string, unknown>).requestAnimationFrame === "undefined") {
  ;(globalThis as Record<string, unknown>).requestAnimationFrame = (cb: () => void) => setTimeout(cb, 0)
  ;(globalThis as Record<string, unknown>).cancelAnimationFrame = (id: ReturnType<typeof setTimeout>) => clearTimeout(id)
}

class MiniNode {
  nodeType: number
  parentNode: MiniElement | null = null
  childNodes: MiniNode[] = []
  constructor(nodeType: number) {
    this.nodeType = nodeType
  }
  get firstChild(): MiniNode | null {
    return this.childNodes[0] ?? null
  }
  get nextSibling(): MiniNode | null {
    if (!this.parentNode) return null
    const idx = this.parentNode.childNodes.indexOf(this)
    return idx >= 0 ? (this.parentNode.childNodes[idx + 1] ?? null) : null
  }
}

class MiniText extends MiniNode {
  data: string
  constructor(data: string) {
    super(3)
    this.data = String(data)
  }
  get nodeValue(): string {
    return this.data
  }
  set nodeValue(value: string) {
    this.data = String(value)
  }
}

class MiniElement extends MiniNode {
  tagName: string
  nodeName: string
  namespaceURI = "http://www.w3.org/1999/xhtml"
  style: Record<string, string> = {}
  attributes = new Map<string, string>()
  constructor(tagName: string) {
    super(1)
    this.tagName = tagName.toUpperCase()
    this.nodeName = this.tagName
  }
  appendChild(child: MiniNode): MiniNode {
    return this.insertBefore(child, null)
  }
  insertBefore(child: MiniNode, before: MiniNode | null): MiniNode {
    if (child.parentNode) child.parentNode.removeChild(child)
    child.parentNode = this
    if (before === null) {
      this.childNodes.push(child)
    } else {
      const idx = this.childNodes.indexOf(before)
      if (idx >= 0) this.childNodes.splice(idx, 0, child)
      else this.childNodes.push(child)
    }
    return child
  }
  removeChild(child: MiniNode): MiniNode {
    const idx = this.childNodes.indexOf(child)
    if (idx >= 0) this.childNodes.splice(idx, 1)
    child.parentNode = null
    return child
  }
  setAttribute(name: string, value: string): void {
    this.attributes.set(name, String(value))
  }
  removeAttribute(name: string): void {
    this.attributes.delete(name)
  }
  getAttribute(name: string): string | null {
    return this.attributes.get(name) ?? null
  }
}

if (typeof (globalThis as Record<string, unknown>).document === "undefined") {
  ;(globalThis as Record<string, unknown>).document = {
    documentElement: { lang: "" },
    createElement: (tag: string) => new MiniElement(tag),
    createTextNode: (text: string) => new MiniText(text),
    createElementNS: (_ns: string, tag: string) => new MiniElement(tag),
  }
}

const { MockTransport, setBridgeTransport } = await import("../src/lib/transport.ts")
await import("../src/bridge.ts")
const { itemsSignal, libraryPhase } = await import("../src/library-data.ts")
const { editToast, dismissEditToast, resolveConfirm } = await import("../src/edit-state.ts")
const {
  applyDeepLink,
  clearPendingPdfExcerpts,
  companionDrawerMode,
  companionDrawerOpen,
  companionOpen,
  companionTab,
  enqueuePdfExcerpt,
  focusedChildKey,
  pendingPdfExcerpts,
  standaloneMode,
  studioItemKey,
} = await import("../src/state.ts")
const { createDraftTargetId, createNoteSaveQueue, noteSaveQueue } = await import("../src/lib/noteSaveQueue.ts")
const { useNoteSession, usePendingPdfExcerpts } = await import("../src/lib/useNoteSession.ts")

type Deferred<T> = {
  promise: Promise<T>
  resolve: (value: T) => void
  reject: (reason?: unknown) => void
}

function deferred<T>(): Deferred<T> {
  let resolve!: (value: T) => void
  let reject!: (reason?: unknown) => void
  const promise = new Promise<T>((res, rej) => {
    resolve = res
    reject = rej
  })
  return { promise, resolve, reject }
}

async function flushEffects(rounds = 4): Promise<void> {
  for (let i = 0; i < rounds; i += 1) {
    await new Promise((resolve) => setTimeout(resolve, 0))
  }
}

function createMockTransport(handler: (request: BridgeRequest, transport: InstanceType<typeof MockTransport>) => void) {
  const transport = new MockTransport()
  transport.onRequest = handler
  return transport
}

function makeItem(overrides: Partial<Item> = {}): Item {
  return {
    key: "ITEM0001",
    title: "Paper One",
    authors: ["Ada Lovelace"],
    year: 2025,
    venue: "NeurIPS",
    kind: "conferencePaper",
    doi: null,
    arxiv: null,
    abstract: "",
    tags: [],
    collectionKeys: [],
    attachments: [
      {
        key: "ATT_PDF_1",
        title: "paper.pdf",
        filename: "paper.pdf",
        contentType: "application/pdf",
        linkMode: "imported_file",
        localState: "present",
        remoteBackend: null,
        url: null,
        sizeBytes: 1024,
        pageCount: 10,
        annotationCount: 0,
      },
    ],
    notes: [
      {
        key: "NOTE1",
        title: "First Note",
        markdown: "# First Note\n\nInitial text",
        preview: "Initial text",
        updatedAt: "2026-01-01",
      },
      {
        key: "NOTE2",
        title: "Second Note",
        markdown: "# Second Note\n\nSecond body",
        preview: "Second body",
        updatedAt: "2026-01-02",
      },
    ],
    recent: false,
    starred: false,
    readStatus: "unread",
    trashedAt: null,
    ...overrides,
  }
}

type SessionHandle = ReturnType<typeof useNoteSession>

function mountSession(initialProps: {
  item: Item
  focusedNoteKey?: string | null
  viewingAnnotations?: boolean
}) {
  const container = new MiniElement("div") as unknown as Element
  let latest: SessionHandle | null = null
  let currentProps = { ...initialProps }

  function Harness(props: { item: Item; focusedNoteKey?: string | null; viewingAnnotations?: boolean }) {
    latest = useNoteSession({
      item: props.item,
      focusedNoteKey: props.focusedNoteKey,
      viewingAnnotations: props.viewingAnnotations ?? false,
    })
    return h("div", null, latest.activeNote?.key ?? "none")
  }

  function rerender(nextProps: Partial<typeof currentProps> = {}) {
    currentProps = { ...currentProps, ...nextProps }
    render(h(Harness, currentProps), container)
  }

  function unmount() {
    render(null, container)
  }

  rerender()

  return {
    get current(): SessionHandle {
      assert.ok(latest, "Session should be mounted")
      return latest
    },
    rerender,
    unmount,
  }
}

test("noteSaveQueue serializes brand-new note creation and coalesces rapid edits without duplicates", async () => {
  const calls: Array<Record<string, unknown>> = []
  const patched: Array<{ itemKey: string; note: Note; previousKey?: string | null }> = []
  const firstSave = deferred<{ noteKey: string; title: string }>()
  const secondSave = deferred<{ noteKey: string; title: string }>()

  const queue = createNoteSaveQueue({
    isBridgeAvailable: () => true,
    saveNote: (params) => {
      calls.push({ ...params })
      return calls.length === 1 ? firstSave.promise : secondSave.promise
    },
    patchNote: (itemKey, note, previousKey) => {
      patched.push({ itemKey, note, previousKey })
    },
    reportError: () => {},
    fallbackTitle: () => "Note",
    today: () => "2026-12-23",
  })

  const draftId = createDraftTargetId()
  const p1 = queue.enqueue({ itemKey: "ITEM1", logicalId: draftId, noteKey: null, markdown: "# Draft\n\nv1" })
  const p2 = queue.enqueue({ itemKey: "ITEM1", logicalId: draftId, noteKey: null, markdown: "# Draft\n\nv2" })
  const p3 = queue.enqueue({ itemKey: "ITEM1", logicalId: draftId, noteKey: null, markdown: "# Draft\n\nv3" })

  // Only one creation RPC should be in-flight while v2/v3 are coalesced.
  assert.equal(calls.length, 1)
  assert.equal(calls[0]?.noteKey, undefined)
  assert.equal(calls[0]?.markdown, "# Draft\n\nv1")

  firstSave.resolve({ noteKey: "NOTE_CREATED", title: "Draft" })
  const r1 = await p1
  assert.equal(r1.ok, true)
  if (r1.ok) assert.equal(r1.savedKey, "NOTE_CREATED")

  await flushEffects(2)
  assert.equal(calls.length, 2)
  assert.equal(calls[1]?.noteKey, "NOTE_CREATED")
  assert.equal(calls[1]?.markdown, "# Draft\n\nv3")

  secondSave.resolve({ noteKey: "NOTE_CREATED", title: "Draft" })
  const [r2, r3] = await Promise.all([p2, p3])
  assert.equal(r2.ok, true)
  assert.equal(r3.ok, true)
  assert.equal(queue.resolveNoteKey("ITEM1", draftId), "NOTE_CREATED")
  assert.equal(patched.length, 2)
  assert.equal(patched[0]?.note.key, "NOTE_CREATED")
  assert.equal(patched[1]?.note.markdown, "# Draft\n\nv3")
})

test("noteSaveQueue reports background failures via error handler and still drains follow-up edits", async () => {
  const errors: unknown[] = []
  const calls: Array<Record<string, unknown>> = []
  const firstSave = deferred<{ noteKey: string }>()
  const secondSave = deferred<{ noteKey: string }>()

  const queue = createNoteSaveQueue({
    isBridgeAvailable: () => true,
    saveNote: (params) => {
      calls.push({ ...params })
      return calls.length === 1 ? firstSave.promise : secondSave.promise
    },
    patchNote: () => {},
    reportError: (err) => errors.push(err),
    fallbackTitle: () => "Note",
    today: () => "2026-12-23",
  })

  const p1 = queue.enqueue({ itemKey: "ITEM1", logicalId: "NOTE1", noteKey: "NOTE1", markdown: "fail-v1" })
  const p2 = queue.enqueue({ itemKey: "ITEM1", logicalId: "NOTE1", noteKey: "NOTE1", markdown: "ok-v2" })

  firstSave.reject(new Error("Disk full"))
  const r1 = await p1
  assert.equal(r1.ok, false)
  assert.equal(errors.length, 1)

  await flushEffects(2)
  assert.equal(calls.length, 2)
  assert.equal(calls[1]?.markdown, "ok-v2")

  secondSave.resolve({ noteKey: "NOTE1" })
  const r2 = await p2
  assert.equal(r2.ok, true)
})

test("unmounting within the 700ms debounce window flushes dirty draft and patches itemsSignal", async () => {
  noteSaveQueue.reset()
  dismissEditToast()
  focusedChildKey.value = null
  const item = makeItem()
  itemsSignal.value = [item]

  const saveCalls: Array<Record<string, unknown>> = []
  const transport = createMockTransport((req, t) => {
    if (req.method === "notes.save") {
      const params = (req.params ?? {}) as Record<string, unknown>
      saveCalls.push(params)
      t.respond(req.id, {
        noteKey: params.noteKey ?? "NOTE_NEW",
        title: "First Note",
        updatedAt: "2026-12-23",
      })
    }
  })
  setBridgeTransport(transport)

  try {
    const session = mountSession({ item })
    await flushEffects()

    session.current.scheduleSave("# First Note\n\nTyped right before collapse")
    // Immediately unmount (simulating CompanionPane collapse or Overview tab switch within 700ms).
    session.unmount()
    await noteSaveQueue.waitForIdle()
    await flushEffects()

    assert.equal(saveCalls.length, 1)
    assert.equal(saveCalls[0]?.itemKey, "ITEM0001")
    assert.equal(saveCalls[0]?.noteKey, "NOTE1")
    assert.equal(saveCalls[0]?.markdown, "# First Note\n\nTyped right before collapse")

    const updatedItem = itemsSignal.value.find((i) => i.key === "ITEM0001")
    assert.equal(
      updatedItem?.notes.find((n) => n.key === "NOTE1")?.markdown,
      "# First Note\n\nTyped right before collapse",
    )
  } finally {
    setBridgeTransport(null)
    noteSaveQueue.reset()
  }
})

test("switching item.key within 700ms flushes the previous paper's note without overwriting the new paper's draft", async () => {
  noteSaveQueue.reset()
  focusedChildKey.value = null
  const paperA = makeItem({
    key: "PAPER_A",
    notes: [{ key: "NOTE_A1", title: "Note A", markdown: "# Note A\n\nOld A", updatedAt: "2026-01-01" }],
  })
  const paperB = makeItem({
    key: "PAPER_B",
    notes: [{ key: "NOTE_B1", title: "Note B", markdown: "# Note B\n\nOriginal B", updatedAt: "2026-01-01" }],
  })
  itemsSignal.value = [paperA, paperB]

  const saveCalls: Array<Record<string, unknown>> = []
  const transport = createMockTransport((req, t) => {
    if (req.method === "notes.save") {
      const params = (req.params ?? {}) as Record<string, unknown>
      saveCalls.push(params)
      t.respond(req.id, { noteKey: params.noteKey, updatedAt: "2026-12-23" })
    }
  })
  setBridgeTransport(transport)

  try {
    const session = mountSession({ item: paperA })
    await flushEffects()

    session.current.scheduleSave("# Note A\n\nEdited A before paper switch")
    session.rerender({ item: paperB })
    await flushEffects()
    await noteSaveQueue.waitForIdle()
    await flushEffects()

    assert.equal(saveCalls.length, 1)
    assert.equal(saveCalls[0]?.itemKey, "PAPER_A")
    assert.equal(saveCalls[0]?.noteKey, "NOTE_A1")
    assert.equal(saveCalls[0]?.markdown, "# Note A\n\nEdited A before paper switch")

    // New paper's draft state must reflect Paper B, never overwritten by Paper A's completed save.
    assert.equal(session.current.activeNote?.key, "NOTE_B1")
    assert.equal(session.current.noteDraft, "# Note B\n\nOriginal B")

    // Paper A's note in itemsSignal is updated.
    const savedPaperA = itemsSignal.value.find((i) => i.key === "PAPER_A")
    assert.equal(savedPaperA?.notes[0]?.markdown, "# Note A\n\nEdited A before paper switch")

    session.unmount()
  } finally {
    setBridgeTransport(null)
    noteSaveQueue.reset()
  }
})

test("switching notes or starting a new note during a pending notes.save does not snap back or abort loadNoteBody", async () => {
  noteSaveQueue.reset()
  focusedChildKey.value = null
  const noteA: Note = { key: "NOTE_A", title: "Note A", markdown: "# Note A\n\nStart A", updatedAt: "2026-01-01" }
  const noteB: Note = { key: "NOTE_B", title: "Note B", preview: "Lazy B", updatedAt: "2026-01-02" }
  const item = makeItem({ key: "ITEM_RACE", notes: [noteA, noteB] })
  itemsSignal.value = [item]

  const pendingSaves: BridgeRequest[] = []
  const pendingGets: BridgeRequest[] = []
  const transport = createMockTransport((req) => {
    if (req.method === "notes.save") pendingSaves.push(req)
    if (req.method === "notes.get") pendingGets.push(req)
  })
  setBridgeTransport(transport)

  try {
    const session = mountSession({ item })
    await flushEffects()

    session.current.scheduleSave("# Note A\n\nUpdated A")
    // Switch to lazy-loaded Note B while Note A's save is pending.
    session.current.selectNotePill(noteB)
    await flushEffects()

    assert.equal(pendingSaves.length, 1)
    assert.equal(pendingGets.length, 1)
    assert.equal(session.current.activeNoteKey, "NOTE_B")
    assert.equal(session.current.noteLoading, true)

    // Note A's save finishes while Note B is still loading.
    transport.respond(pendingSaves[0]!.id, { noteKey: "NOTE_A", updatedAt: "2026-12-23" })
    await noteSaveQueue.waitForIdle()
    await flushEffects()

    // Editor must NOT snap back to NOTE_A.
    assert.equal(session.current.activeNoteKey, "NOTE_B")
    assert.equal(session.current.creatingNew, false)

    // Now Note B's loadNoteBody finishes — it must succeed and populate noteDraft.
    transport.respond(pendingGets[0]!.id, {
      key: "NOTE_B",
      title: "Note B",
      markdown: "# Note B\n\nLoaded from bridge",
      updatedAt: "2026-01-02",
    })
    await flushEffects()

    assert.equal(session.current.activeNoteKey, "NOTE_B")
    assert.equal(session.current.noteLoading, false)
    assert.equal(session.current.noteDraft, "# Note B\n\nLoaded from bridge")

    // Verify startNewNote also resists stale responses.
    session.current.scheduleSave("# Note B\n\nEdited B before new note")
    session.current.startNewNote()
    await flushEffects()

    assert.equal(pendingSaves.length, 2)
    assert.equal(session.current.creatingNew, true)
    assert.equal(session.current.activeNoteKey, null)

    transport.respond(pendingSaves[1]!.id, { noteKey: "NOTE_B", updatedAt: "2026-12-23" })
    await noteSaveQueue.waitForIdle()
    await flushEffects()

    // Must still be creating a new note, not snapped back to NOTE_B.
    assert.equal(session.current.creatingNew, true)
    assert.equal(session.current.activeNoteKey, null)
    assert.equal(session.current.noteDraft, "")

    session.unmount()
  } finally {
    setBridgeTransport(null)
    noteSaveQueue.reset()
  }
})

test("excerpt callback ignores stale response after switching to another note", async () => {
  noteSaveQueue.reset()
  focusedChildKey.value = null
  const item = makeItem()
  itemsSignal.value = [item]

  const pendingSaves: BridgeRequest[] = []
  const transport = createMockTransport((req) => {
    if (req.method === "notes.save") pendingSaves.push(req)
  })
  setBridgeTransport(transport)

  try {
    const session = mountSession({ item })
    await flushEffects()

    // Trigger excerpt append on NOTE1, then immediately switch to NOTE2 before save resolves.
    const excerptPromise = session.current.applyExcerptToActiveNote("> Quoted line")
    session.current.selectNotePill(item.notes[1]!)
    await flushEffects()

    assert.equal(pendingSaves.length, 1)
    assert.equal(session.current.activeNoteKey, "NOTE2")

    transport.respond(pendingSaves[0]!.id, { noteKey: "NOTE1", updatedAt: "2026-12-23" })
    await excerptPromise
    await flushEffects()

    // Editor must remain on NOTE2 with NOTE2's draft, while NOTE1 in itemsSignal has the appended quote.
    assert.equal(session.current.activeNoteKey, "NOTE2")
    assert.equal(session.current.noteDraft, "# Second Note\n\nSecond body")
    const updatedNote1 = itemsSignal.value.find((i) => i.key === item.key)?.notes.find((n) => n.key === "NOTE1")
    assert.ok(updatedNote1?.markdown?.includes("> Quoted line"))

    session.unmount()
  } finally {
    setBridgeTransport(null)
    noteSaveQueue.reset()
  }
})

test("background flushed save failure surfaces an error toast via showEditToast", async () => {
  noteSaveQueue.reset()
  dismissEditToast()
  focusedChildKey.value = null
  const item = makeItem()
  itemsSignal.value = [item]

  const transport = createMockTransport((req, t) => {
    if (req.method === "notes.save") {
      t.fail(req.id, { message: "Vault is read-only" })
    }
  })
  setBridgeTransport(transport)

  try {
    const session = mountSession({ item })
    await flushEffects()

    session.current.scheduleSave("# First Note\n\nWill fail on unmount")
    session.unmount()

    await noteSaveQueue.waitForIdle()
    await flushEffects()

    assert.equal(editToast.value?.message, "Vault is read-only")
  } finally {
    dismissEditToast()
    setBridgeTransport(null)
    noteSaveQueue.reset()
  }
})

test("focusedChildKey selects non-first note on mount, flushes on live deep-link update, and preserves PDF attachment keys", async () => {
  noteSaveQueue.reset()
  const item = makeItem()
  itemsSignal.value = [item]
  libraryPhase.value = "ready"
  standaloneMode.value = true
  studioItemKey.value = item.key
  companionTab.value = "overview"
  companionOpen.value = false

  const saveCalls: Array<Record<string, unknown>> = []
  const transport = createMockTransport((req, t) => {
    if (req.method === "notes.save") {
      const params = (req.params ?? {}) as Record<string, unknown>
      saveCalls.push(params)
      t.respond(req.id, { noteKey: params.noteKey, updatedAt: "2026-12-23" })
    }
  })
  setBridgeTransport(transport)

  try {
    // Deep link with ?note=NOTE2 (even without explicit tab=notes) opens the notes tab and sets focusedChildKey.
    applyDeepLink({ action: "open", itemKey: item.key, noteKey: "NOTE2" })
    assert.equal(focusedChildKey.value, "NOTE2")
    assert.equal(companionTab.value, "notes")
    assert.equal(companionOpen.value, true)

    // Initial mount opens NOTE2 instead of item.notes[0] (NOTE1).
    const session = mountSession({ item })
    await flushEffects()
    assert.equal(session.current.activeNote?.key, "NOTE2")
    assert.equal(session.current.noteDraft, "# Second Note\n\nSecond body")
    // Consumed note key is cleared so later edits won't snap back.
    assert.equal(focusedChildKey.value, null)

    // Edit NOTE2, then trigger a deep-link update to NOTE1 while open — dirty draft on NOTE2 must flush first.
    session.current.scheduleSave("# Second Note\n\nEdited before deep-link switch")
    focusedChildKey.value = "NOTE1"
    session.rerender({ item, focusedNoteKey: "NOTE1" })
    await flushEffects()
    await noteSaveQueue.waitForIdle()
    await flushEffects()

    assert.equal(saveCalls.length, 1)
    assert.equal(saveCalls[0]?.noteKey, "NOTE2")
    assert.equal(saveCalls[0]?.markdown, "# Second Note\n\nEdited before deep-link switch")
    assert.equal(session.current.activeNote?.key, "NOTE1")
    assert.equal(session.current.noteDraft, "# First Note\n\nInitial text")

    // When focusedChildKey targets a PDF attachment, it MUST NOT be cleared.
    focusedChildKey.value = "ATT_PDF_1"
    session.rerender({ item, focusedNoteKey: null })
    await flushEffects()
    assert.equal(focusedChildKey.value, "ATT_PDF_1")

    session.unmount()
  } finally {
    focusedChildKey.value = null
    standaloneMode.value = false
    studioItemKey.value = null
    setBridgeTransport(null)
    noteSaveQueue.reset()
  }
})

test("load failure enters read-only error state, blocks all writes, preserves itemsSignal, and recovers on retryLoad or startNewNote", async () => {
  noteSaveQueue.reset()
  dismissEditToast()
  focusedChildKey.value = null
  const lazyNote: Note = { key: "NOTE_LAZY", title: "Lazy Note", preview: "On disk", updatedAt: "2026-01-01" }
  const item = makeItem({ key: "ITEM_LOAD_FAIL", notes: [lazyNote] })
  itemsSignal.value = [item]

  const getRequests: BridgeRequest[] = []
  const saveRequests: BridgeRequest[] = []
  const transport = createMockTransport((req) => {
    if (req.method === "notes.get") getRequests.push(req)
    if (req.method === "notes.save") saveRequests.push(req)
  })
  setBridgeTransport(transport)

  try {
    const session = mountSession({ item })
    await flushEffects()

    // While loadNoteBody is pending, state is "loading" and writes are blocked.
    assert.equal(session.current.noteLoadState, "loading")
    assert.equal(session.current.noteLoading, true)
    assert.equal(getRequests.length, 1)
    session.current.scheduleSave("# Should be ignored while loading")
    session.current.flushNoteNow()
    const loadingExcerpt = await session.current.applyExcerptToActiveNote("> Ignored while loading")
    assert.equal(loadingExcerpt, null)
    assert.equal(saveRequests.length, 0)

    // Reject notes.get -> enters "error" state with error message and leaves itemsSignal untouched.
    transport.fail(getRequests[0]!.id, { message: "Vault read timeout" })
    await flushEffects()

    assert.equal(session.current.noteLoadState, "error")
    assert.equal(session.current.noteLoading, false)
    assert.equal(session.current.noteLoadError, "Vault read timeout")
    assert.equal(editToast.value?.message, "Vault read timeout")
    const untouchedNote = itemsSignal.value.find((i) => i.key === item.key)?.notes[0]
    assert.equal(untouchedNote?.markdown, undefined)

    // Typing, flushing, or excerpts while in "error" MUST NOT call notes.save on NOTE_LAZY.
    session.current.scheduleSave("# Attempted overwrite")
    session.current.flushNoteNow()
    const errorExcerpt = await session.current.applyExcerptToActiveNote("> Attempted excerpt overwrite")
    assert.equal(errorExcerpt, null)
    await noteSaveQueue.waitForIdle()
    await flushEffects()
    assert.equal(saveRequests.length, 0)
    assert.equal(session.current.noteDraft, "")

    // Retry reloads via notes.get and unlocks editing only after the body loads.
    session.current.retryLoad()
    await flushEffects()
    assert.equal(session.current.noteLoadState, "loading")
    assert.equal(getRequests.length, 2)

    transport.respond(getRequests[1]!.id, {
      key: "NOTE_LAZY",
      title: "Lazy Note",
      markdown: "# Lazy Note\n\nRecovered body",
      updatedAt: "2026-01-01",
    })
    await flushEffects()

    assert.equal(session.current.noteLoadState, "ready")
    assert.equal(session.current.noteLoadError, null)
    assert.equal(session.current.noteDraft, "# Lazy Note\n\nRecovered body")

    // Editing now succeeds on NOTE_LAZY.
    session.current.scheduleSave("# Lazy Note\n\nRecovered body + edit")
    session.current.flushNoteNow()
    await flushEffects()
    assert.equal(saveRequests.length, 1)
    assert.equal((saveRequests[0]?.params as Record<string, unknown>)?.noteKey, "NOTE_LAZY")
    transport.respond(saveRequests[0]!.id, { noteKey: "NOTE_LAZY", updatedAt: "2026-12-24" })
    await noteSaveQueue.waitForIdle()

    // Verify startNewNote resets activeTargetRef to a new draft target (no noteKey).
    session.current.startNewNote()
    await flushEffects()
    assert.equal(session.current.creatingNew, true)
    assert.equal(session.current.activeNoteKey, null)
    assert.equal(session.current.noteLoadState, "ready")
    session.current.scheduleSave("# Fresh Draft\n\nNew content")
    session.current.flushNoteNow()
    await flushEffects()
    assert.equal(saveRequests.length, 2)
    assert.equal((saveRequests[1]?.params as Record<string, unknown>)?.noteKey, undefined)
    transport.respond(saveRequests[1]!.id, { noteKey: "NOTE_FRESH", updatedAt: "2026-12-24" })
    await noteSaveQueue.waitForIdle()

    session.unmount()
  } finally {
    dismissEditToast()
    setBridgeTransport(null)
    noteSaveQueue.reset()
  }
})

test("noteSaveQueue.cancelAndDrainTarget drops queued saves, suppresses patchNote on in-flight save, and does not block unrelated lanes", async () => {
  const calls: Array<Record<string, unknown>> = []
  const patched: Array<{ itemKey: string; noteKey: string }> = []
  const errors: unknown[] = []
  const targetInFlight = deferred<{ noteKey: string }>()
  const unrelatedInFlight = deferred<{ noteKey: string }>()

  const queue = createNoteSaveQueue({
    isBridgeAvailable: () => true,
    saveNote: (params) => {
      calls.push({ ...params })
      if (params.itemKey === "ITEM_TARGET") return targetInFlight.promise
      return unrelatedInFlight.promise
    },
    patchNote: (itemKey, note) => {
      patched.push({ itemKey, noteKey: note.key })
    },
    reportError: (err) => errors.push(err),
    fallbackTitle: () => "Note",
    today: () => "2026-12-24",
  })

  const pTarget1 = queue.enqueue({ itemKey: "ITEM_TARGET", logicalId: "NOTE_DEL", noteKey: "NOTE_DEL", markdown: "v1" })
  const pTarget2 = queue.enqueue({ itemKey: "ITEM_TARGET", logicalId: "NOTE_DEL", noteKey: "NOTE_DEL", markdown: "v2" })
  const pOther = queue.enqueue({ itemKey: "ITEM_OTHER", logicalId: "NOTE_KEEP", noteKey: "NOTE_KEEP", markdown: "other" })

  assert.equal(calls.length, 2)

  let cancelResolved = false
  const cancelPromise = queue
    .cancelAndDrainTarget("ITEM_TARGET", { logicalId: "NOTE_DEL", noteKey: "NOTE_DEL" })
    .then(() => {
      cancelResolved = true
    })

  // Queued v2 is dropped immediately and never sent to saveNote.
  const rTarget2 = await pTarget2
  assert.equal(rTarget2.ok, true)
  if (rTarget2.ok) assert.equal(rTarget2.skipped, true)
  assert.equal(cancelResolved, false)

  // Resolving target's in-flight save completes cancelAndDrainTarget WITHOUT waiting for ITEM_OTHER
  // and WITHOUT calling patchNote.
  targetInFlight.resolve({ noteKey: "NOTE_DEL" })
  await cancelPromise
  assert.equal(cancelResolved, true)
  const rTarget1 = await pTarget1
  assert.equal(rTarget1.ok, true)
  if (rTarget1.ok) assert.equal(rTarget1.skipped, true)
  assert.equal(calls.length, 2)
  assert.equal(patched.length, 0)
  assert.equal(errors.length, 0)

  // Unrelated lane finishes independently and still patches.
  unrelatedInFlight.resolve({ noteKey: "NOTE_KEEP" })
  const rOther = await pOther
  assert.equal(rOther.ok, true)
  assert.deepEqual(patched, [{ itemKey: "ITEM_OTHER", noteKey: "NOTE_KEEP" }])
})

test("removeActiveNote cancels queued saves, awaits in-flight save drain before notes.delete, and deleted note never reappears", async () => {
  noteSaveQueue.reset()
  dismissEditToast()
  focusedChildKey.value = null
  const item = makeItem({ key: "ITEM_DELETE_RACE" })
  itemsSignal.value = [item]

  const rpcOrder: string[] = []
  const pendingSaves: BridgeRequest[] = []
  const pendingDeletes: BridgeRequest[] = []
  const transport = createMockTransport((req) => {
    rpcOrder.push(req.method)
    if (req.method === "notes.save") pendingSaves.push(req)
    if (req.method === "notes.delete") pendingDeletes.push(req)
  })
  setBridgeTransport(transport)

  try {
    const session = mountSession({ item })
    await flushEffects()

    // Trigger an in-flight save on NOTE1, plus a queued follow-up edit.
    session.current.scheduleSave("# First Note\n\nIn-flight edit")
    session.current.flushNoteNow()
    session.current.scheduleSave("# First Note\n\nQueued edit after in-flight")
    await flushEffects()
    assert.equal(pendingSaves.length, 1)

    // Delete NOTE1 while its save is still in flight.
    const deletePromise = session.current.removeActiveNote()
    await flushEffects()
    resolveConfirm(true)
    await flushEffects()

    // notes.delete MUST NOT be dispatched until the in-flight notes.save drains.
    assert.equal(pendingDeletes.length, 0)

    // Complete the in-flight notes.save; patchNote must be suppressed and notes.delete dispatched next.
    transport.respond(pendingSaves[0]!.id, { noteKey: "NOTE1", updatedAt: "2026-12-24" })
    await flushEffects()

    assert.equal(pendingSaves.length, 1)
    assert.equal(pendingDeletes.length, 1)
    assert.deepEqual(rpcOrder, ["notes.save", "notes.delete"])

    transport.respond(pendingDeletes[0]!.id, { ok: true })
    await deletePromise
    await flushEffects()

    // NOTE1 must not reappear in itemsSignal.
    const updatedItem = itemsSignal.value.find((i) => i.key === item.key)
    assert.equal(updatedItem?.notes.some((n) => n.key === "NOTE1"), false)
    assert.equal(session.current.activeNoteKey, "NOTE2")

    session.unmount()
  } finally {
    dismissEditToast()
    setBridgeTransport(null)
    noteSaveQueue.reset()
  }
})

test("root excerpt buffer opens Notes across desktop and drawer modes and flushes FIFO once session is ready", async () => {
  noteSaveQueue.reset()
  dismissEditToast()
  clearPendingPdfExcerpts()
  focusedChildKey.value = null

  const lazyNote: Note = { key: "NOTE_TARGET", title: "Target", preview: "Body", updatedAt: "2026-01-01" }
  const item = makeItem({ key: "ITEM_EXCERPT", notes: [lazyNote] })
  itemsSignal.value = [item]

  // 1. Desktop closed + Overview tab -> enqueuePdfExcerpt validates payload and opens Notes.
  companionDrawerMode.value = false
  companionOpen.value = false
  companionTab.value = "overview"

  assert.equal(enqueuePdfExcerpt({ text: "missing annotationKey" }), null)
  assert.equal(pendingPdfExcerpts.value.length, 0)
  assert.equal(companionOpen.value, false)

  const first = enqueuePdfExcerpt({
    annotationKey: "ANN_1",
    attachmentKey: "ATT_PDF_1",
    pageLabel: "3",
    type: "highlight",
    text: "First excerpt",
    asFormula: false,
  })
  assert.ok(first)
  assert.equal(companionTab.value, "notes")
  assert.equal(companionOpen.value, true)

  // 2. Narrow drawer mode collapsed -> enqueuePdfExcerpt opens companionDrawerOpen on Notes.
  companionDrawerMode.value = true
  companionDrawerOpen.value = false
  companionTab.value = "overview"
  const second = enqueuePdfExcerpt({
    annotationKey: "ANN_2",
    attachmentKey: "ATT_PDF_1",
    pageLabel: "5",
    type: "image",
    text: "",
    asFormula: false,
  })
  assert.ok(second)
  assert.equal(companionTab.value, "notes")
  assert.equal(companionDrawerOpen.value, true)
  assert.equal(pendingPdfExcerpts.value.length, 2)

  // 3. Mount session + excerpt drain hook on a lazy-loaded note.
  const getRequests: BridgeRequest[] = []
  const savePayloads: Array<Record<string, unknown>> = []
  const transport = createMockTransport((req, t) => {
    if (req.method === "notes.get") {
      getRequests.push(req)
      return
    }
    if (req.method === "notes.save") {
      const params = (req.params ?? {}) as Record<string, unknown>
      savePayloads.push(params)
      t.respond(req.id, { noteKey: params.noteKey ?? "NOTE_TARGET", updatedAt: "2026-12-24" })
    }
  })
  setBridgeTransport(transport)

  const container = new MiniElement("div") as unknown as Element
  let latestSession: SessionHandle | null = null
  function ExcerptHarness(props: { item: Item }) {
    const session = useNoteSession({ item: props.item, viewingAnnotations: false })
    usePendingPdfExcerpts({
      item: props.item,
      noteLoadState: session.noteLoadState,
      applyExcerptToActiveNote: session.applyExcerptToActiveNote,
    })
    latestSession = session
    return h("div", null, session.noteLoadState)
  }

  try {
    render(h(ExcerptHarness, { item }), container)
    await flushEffects()

    // While loading, excerpts stay buffered and notes.save is not called.
    assert.equal(latestSession?.noteLoadState, "loading")
    assert.equal(pendingPdfExcerpts.value.length, 2)
    assert.equal(savePayloads.length, 0)

    // If load fails, excerpts remain buffered and an error toast is shown.
    transport.fail(getRequests[0]!.id, { message: "Disk unavailable" })
    await flushEffects()
    assert.equal(latestSession?.noteLoadState, "error")
    assert.equal(pendingPdfExcerpts.value.length, 2)
    assert.equal(savePayloads.length, 0)
    assert.ok(editToast.value?.message)

    // Retry and succeed -> excerpts drain in strict FIFO order.
    latestSession?.retryLoad()
    await flushEffects()
    assert.equal(getRequests.length, 2)
    transport.respond(getRequests[1]!.id, {
      key: "NOTE_TARGET",
      title: "Target",
      markdown: "# Target\n\nExisting body",
      updatedAt: "2026-01-01",
    })
    await flushEffects(8)

    assert.equal(latestSession?.noteLoadState, "ready")
    assert.equal(pendingPdfExcerpts.value.length, 0)
    assert.equal(savePayloads.length, 2)
    const finalMarkdown = String(savePayloads[1]?.markdown ?? "")
    const idxBody = finalMarkdown.indexOf("Existing body")
    const idxFirst = finalMarkdown.indexOf("First excerpt")
    const idxSecond = finalMarkdown.indexOf("quillore://figure/ANN_2")
    assert.ok(idxBody >= 0 && idxFirst > idxBody && idxSecond > idxFirst, `Expected FIFO order, got: ${finalMarkdown}`)

    render(null, container)
  } finally {
    clearPendingPdfExcerpts()
    companionDrawerMode.value = false
    companionDrawerOpen.value = false
    dismissEditToast()
    setBridgeTransport(null)
    noteSaveQueue.reset()
  }
})

test("applyExcerptToActiveNote serializes behind in-flight new-note auto-save without creating duplicate notes", async () => {
  noteSaveQueue.reset()
  dismissEditToast()
  focusedChildKey.value = null
  const item = makeItem({ key: "ITEM_NEW_EXCERPT", notes: [] })
  itemsSignal.value = [item]

  const pendingSaves: BridgeRequest[] = []
  const transport = createMockTransport((req) => {
    if (req.method === "notes.save") pendingSaves.push(req)
  })
  setBridgeTransport(transport)

  try {
    const session = mountSession({ item })
    await flushEffects()

    session.current.startNewNote()
    await flushEffects()

    // First auto-save on a brand-new note is in flight (no noteKey yet).
    session.current.scheduleSave("# Fresh Note\n\nHeading")
    session.current.flushNoteNow()
    await flushEffects()

    assert.equal(pendingSaves.length, 1)
    assert.equal((pendingSaves[0]?.params as Record<string, unknown>)?.noteKey, undefined)

    // Quote an excerpt before the first save resolves.
    const excerptPromise = session.current.applyExcerptToActiveNote("> Quoted during first save")
    await flushEffects()

    // Draft updates immediately, and NO second unkeyed notes.save is sent while the first is in flight.
    assert.equal(session.current.noteDraft, "# Fresh Note\n\nHeading\n\n> Quoted during first save")
    assert.equal(pendingSaves.length, 1)

    // Resolve first save -> queue binds NOTE_CREATED and sends follow-up save WITH noteKey.
    transport.respond(pendingSaves[0]!.id, {
      noteKey: "NOTE_CREATED",
      title: "Fresh Note",
      updatedAt: "2026-12-24",
    })
    await flushEffects()

    assert.equal(pendingSaves.length, 2)
    assert.equal((pendingSaves[1]?.params as Record<string, unknown>)?.noteKey, "NOTE_CREATED")
    assert.equal(
      (pendingSaves[1]?.params as Record<string, unknown>)?.markdown,
      "# Fresh Note\n\nHeading\n\n> Quoted during first save",
    )

    transport.respond(pendingSaves[1]!.id, {
      noteKey: "NOTE_CREATED",
      title: "Fresh Note",
      updatedAt: "2026-12-24",
    })
    const saved = await excerptPromise
    await noteSaveQueue.waitForIdle()
    await flushEffects()

    assert.equal(saved?.key, "NOTE_CREATED")
    assert.equal(session.current.activeNoteKey, "NOTE_CREATED")
    assert.equal(session.current.creatingNew, false)
    const updatedItem = itemsSignal.value.find((i) => i.key === item.key)
    assert.equal(updatedItem?.notes.length, 1)
    assert.equal(updatedItem?.notes[0]?.key, "NOTE_CREATED")
    assert.equal(updatedItem?.notes[0]?.markdown, "# Fresh Note\n\nHeading\n\n> Quoted during first save")

    session.unmount()
  } finally {
    dismissEditToast()
    setBridgeTransport(null)
    noteSaveQueue.reset()
  }
})

test("typing via scheduleSave during an in-flight excerpt save preserves both excerpt and new keystrokes", async () => {
  noteSaveQueue.reset()
  dismissEditToast()
  focusedChildKey.value = null
  const item = makeItem({ key: "ITEM_TYPING_RACE" })
  itemsSignal.value = [item]

  const pendingSaves: BridgeRequest[] = []
  const transport = createMockTransport((req) => {
    if (req.method === "notes.save") pendingSaves.push(req)
  })
  setBridgeTransport(transport)

  const container = new MiniElement("div") as unknown as Element
  let latest: SessionHandle | null = null
  function FastDebounceHarness(props: { item: Item }) {
    latest = useNoteSession({ item: props.item, viewingAnnotations: false, debounceMs: 20 })
    return h("div", null, latest.noteDraft)
  }

  try {
    render(h(FastDebounceHarness, { item }), container)
    await flushEffects()
    assert.ok(latest)

    const excerptPromise = latest.applyExcerptToActiveNote("> In-flight quote")
    await flushEffects()
    assert.equal(pendingSaves.length, 1)
    assert.equal(latest.noteDraft, "# First Note\n\nInitial text\n\n> In-flight quote")

    // User keeps typing while the excerpt save is still in flight.
    const typedDraft = `${latest.noteDraft}\n\nKeep typing right away`
    latest.scheduleSave(typedDraft)
    await flushEffects()
    assert.equal(latest.noteDraft, typedDraft)

    // Excerpt save resolves; must NOT overwrite the newer draft or cancel the pending auto-save.
    transport.respond(pendingSaves[0]!.id, { noteKey: "NOTE1", updatedAt: "2026-12-24" })
    const savedExcerpt = await excerptPromise
    await flushEffects()

    assert.equal(savedExcerpt?.key, "NOTE1")
    assert.equal(latest.noteDraft, typedDraft)

    // Wait for debounce timer to fire the follow-up auto-save.
    await new Promise((resolve) => setTimeout(resolve, 40))
    await flushEffects()

    assert.equal(pendingSaves.length, 2)
    assert.equal((pendingSaves[1]?.params as Record<string, unknown>)?.noteKey, "NOTE1")
    assert.equal((pendingSaves[1]?.params as Record<string, unknown>)?.markdown, typedDraft)

    transport.respond(pendingSaves[1]!.id, { noteKey: "NOTE1", updatedAt: "2026-12-24" })
    await noteSaveQueue.waitForIdle()
    await flushEffects()

    assert.equal(latest.noteDraft, typedDraft)
    const updatedNote = itemsSignal.value.find((i) => i.key === item.key)?.notes.find((n) => n.key === "NOTE1")
    assert.equal(updatedNote?.markdown, typedDraft)

    render(null, container)
  } finally {
    dismissEditToast()
    setBridgeTransport(null)
    noteSaveQueue.reset()
  }
})

test("removeActiveNote cancels and drains an in-flight excerpt save without resurrecting the deleted note", async () => {
  noteSaveQueue.reset()
  dismissEditToast()
  focusedChildKey.value = null
  const item = makeItem({ key: "ITEM_EXCERPT_DELETE" })
  itemsSignal.value = [item]

  const rpcOrder: string[] = []
  const pendingSaves: BridgeRequest[] = []
  const pendingDeletes: BridgeRequest[] = []
  const transport = createMockTransport((req) => {
    rpcOrder.push(req.method)
    if (req.method === "notes.save") pendingSaves.push(req)
    if (req.method === "notes.delete") pendingDeletes.push(req)
  })
  setBridgeTransport(transport)

  try {
    const session = mountSession({ item })
    await flushEffects()

    const excerptPromise = session.current.applyExcerptToActiveNote("> Excerpt before delete")
    await flushEffects()
    assert.equal(pendingSaves.length, 1)

    const deletePromise = session.current.removeActiveNote()
    await flushEffects()
    resolveConfirm(true)
    await flushEffects()

    // notes.delete must wait until the in-flight excerpt save drains.
    assert.equal(pendingDeletes.length, 0)

    transport.respond(pendingSaves[0]!.id, { noteKey: "NOTE1", updatedAt: "2026-12-24" })
    const excerptResult = await excerptPromise
    await flushEffects()

    assert.equal(excerptResult, null)
    assert.equal(pendingDeletes.length, 1)
    assert.deepEqual(rpcOrder, ["notes.save", "notes.delete"])

    transport.respond(pendingDeletes[0]!.id, { ok: true })
    await deletePromise
    await flushEffects()

    const updatedItem = itemsSignal.value.find((i) => i.key === item.key)
    assert.equal(updatedItem?.notes.some((n) => n.key === "NOTE1"), false)
    assert.equal(session.current.activeNoteKey, "NOTE2")

    session.unmount()
  } finally {
    dismissEditToast()
    setBridgeTransport(null)
    noteSaveQueue.reset()
  }
})

test("usePendingPdfExcerpts retains failed excerpts, halts draining, rolls back untouched draft, and retries once without duplication", async () => {
  noteSaveQueue.reset()
  dismissEditToast()
  clearPendingPdfExcerpts()
  focusedChildKey.value = null

  const item = makeItem({ key: "ITEM_EXCERPT_FAIL" })
  itemsSignal.value = [item]

  enqueuePdfExcerpt({
    annotationKey: "ANN_RETRY_1",
    attachmentKey: "ATT_PDF_1",
    pageLabel: "4",
    type: "highlight",
    text: "Must survive write failure",
    asFormula: false,
  })
  assert.equal(pendingPdfExcerpts.value.length, 1)

  let failSaves = true
  const savePayloads: Array<Record<string, unknown>> = []
  const transport = createMockTransport((req, t) => {
    if (req.method === "notes.save") {
      const params = (req.params ?? {}) as Record<string, unknown>
      savePayloads.push(params)
      if (failSaves) {
        t.fail(req.id, { message: "Storage write failed" })
      } else {
        t.respond(req.id, { noteKey: params.noteKey ?? "NOTE1", updatedAt: "2026-12-24" })
      }
    }
  })
  setBridgeTransport(transport)

  const container = new MiniElement("div") as unknown as Element
  let latestSession: SessionHandle | null = null
  function RetryHarness(props: { item: Item }) {
    const session = useNoteSession({ item: props.item, viewingAnnotations: false })
    usePendingPdfExcerpts({
      item: props.item,
      noteLoadState: session.noteLoadState,
      activeTargetKey: session.creatingNew ? "__new__" : (session.activeNote?.key ?? null),
      applyExcerptToActiveNote: session.applyExcerptToActiveNote,
    })
    latestSession = session
    return h("div", null, session.noteDraft)
  }

  try {
    render(h(RetryHarness, { item }), container)
    await flushEffects(6)

    // First attempt failed: draining halted, excerpt retained, error toast shown, optimistic append rolled back.
    assert.equal(savePayloads.length, 1)
    assert.equal(pendingPdfExcerpts.value.length, 1)
    assert.equal(editToast.value?.message, "Storage write failed")
    assert.equal(latestSession?.noteDraft, "# First Note\n\nInitial text")

    // Re-enable writes and enqueue a second excerpt to trigger a retry drain on NOTE1.
    failSaves = false
    dismissEditToast()
    enqueuePdfExcerpt({
      annotationKey: "ANN_RETRY_2",
      attachmentKey: "ATT_PDF_1",
      pageLabel: "5",
      type: "highlight",
      text: "Second passage after recovery",
      asFormula: false,
    })
    await flushEffects(8)
    await noteSaveQueue.waitForIdle()
    await flushEffects()

    assert.equal(pendingPdfExcerpts.value.length, 0)
    assert.equal(savePayloads.length, 3)
    const finalDraft = latestSession?.noteDraft ?? ""
    const firstMatches = finalDraft.match(/Must survive write failure/g) ?? []
    const secondMatches = finalDraft.match(/Second passage after recovery/g) ?? []
    assert.equal(firstMatches.length, 1, `Expected failed excerpt once without duplication, got: ${finalDraft}`)
    assert.equal(secondMatches.length, 1, `Expected second excerpt once, got: ${finalDraft}`)

    render(null, container)
  } finally {
    clearPendingPdfExcerpts()
    dismissEditToast()
    setBridgeTransport(null)
    noteSaveQueue.reset()
  }
})

test("applyExcerptToActiveNote preserves offline local note creation fallback when bridge is unavailable", async () => {
  noteSaveQueue.reset()
  dismissEditToast()
  focusedChildKey.value = null
  setBridgeTransport(null)

  const item = makeItem({ key: "ITEM_OFFLINE", notes: [] })
  itemsSignal.value = [item]

  try {
    const session = mountSession({ item })
    await flushEffects()

    const saved = await session.current.applyExcerptToActiveNote("> Offline excerpt")
    await flushEffects()

    assert.ok(saved)
    assert.equal(saved.markdown, "> Offline excerpt\n")
    assert.equal(session.current.activeNoteKey, saved.key)
    assert.equal(session.current.noteDraft, "> Offline excerpt\n")
    const updatedItem = itemsSignal.value.find((i) => i.key === item.key)
    assert.equal(updatedItem?.notes.length, 1)
    assert.equal(updatedItem?.notes[0]?.key, saved.key)

    session.unmount()
  } finally {
    dismissEditToast()
    noteSaveQueue.reset()
  }
})

test("useNoteSession sessionKey changes on note switch, new note, delete, paper switch, and deep-link switch", async () => {
  noteSaveQueue.reset()
  dismissEditToast()
  focusedChildKey.value = null

  const paperA = makeItem({ key: "ITEM_SESSION_A" })
  const paperB = makeItem({
    key: "ITEM_SESSION_B",
    notes: [
      {
        key: "NOTE_B1",
        title: "Paper B Note",
        markdown: "# Paper B Note\n\nBody B",
        preview: "Body B",
        updatedAt: "2026-01-03",
      },
    ],
  })
  itemsSignal.value = [paperA, paperB]

  const transport = createMockTransport((req, t) => {
    if (req.method === "notes.delete") {
      t.respond(req.id, { ok: true })
    }
  })
  setBridgeTransport(transport)

  try {
    const session = mountSession({ item: paperA })
    await flushEffects()

    // Initial note
    const initialKey = session.current.sessionKey
    assert.equal(initialKey, "ITEM_SESSION_A:NOTE1")

    // Switch to Note 2
    session.current.selectNotePill(paperA.notes[1]!)
    await flushEffects()
    assert.equal(session.current.sessionKey, "ITEM_SESSION_A:NOTE2")
    assert.notEqual(session.current.sessionKey, initialKey)

    // Start a new note
    session.current.startNewNote()
    await flushEffects()
    const newNoteKey1 = session.current.sessionKey
    assert.ok(newNoteKey1.startsWith("ITEM_SESSION_A:draft:"))
    assert.notEqual(newNoteKey1, "ITEM_SESSION_A:NOTE2")

    // Start another new note from a new note -> distinct sessionKey
    session.current.startNewNote()
    await flushEffects()
    const newNoteKey2 = session.current.sessionKey
    assert.ok(newNoteKey2.startsWith("ITEM_SESSION_A:draft:"))
    assert.notEqual(newNoteKey2, newNoteKey1)

    // Deep-link switch to Note 1
    session.rerender({ focusedNoteKey: "NOTE1" })
    await flushEffects()
    assert.equal(session.current.sessionKey, "ITEM_SESSION_A:NOTE1")

    // Delete active note (NOTE1) -> falls back to NOTE2 with new sessionKey
    const deleteNote1Promise = session.current.removeActiveNote()
    await flushEffects(2)
    resolveConfirm(true)
    await deleteNote1Promise
    await flushEffects()
    assert.equal(session.current.activeNoteKey, "NOTE2")
    assert.equal(session.current.sessionKey, "ITEM_SESSION_A:NOTE2")

    // Delete remaining note (NOTE2) -> falls back to empty draft with fresh sessionKey
    const updatedPaperA = itemsSignal.value.find((i) => i.key === paperA.key) ?? paperA
    session.rerender({ item: updatedPaperA, focusedNoteKey: null })
    await flushEffects()
    const deleteNote2Promise = session.current.removeActiveNote()
    await flushEffects(2)
    resolveConfirm(true)
    await deleteNote2Promise
    await flushEffects()
    assert.equal(session.current.activeNoteKey, null)
    assert.ok(session.current.sessionKey.startsWith("ITEM_SESSION_A:draft:"))
    assert.notEqual(session.current.sessionKey, "ITEM_SESSION_A:NOTE2")

    // Switch papers -> new itemKey + noteKey in sessionKey
    const beforePaperSwitch = session.current.sessionKey
    session.rerender({ item: paperB, focusedNoteKey: null })
    await flushEffects()
    assert.equal(session.current.sessionKey, "ITEM_SESSION_B:NOTE_B1")
    assert.notEqual(session.current.sessionKey, beforePaperSwitch)

    session.unmount()
  } finally {
    dismissEditToast()
    setBridgeTransport(null)
    noteSaveQueue.reset()
  }
})

test("useNoteSession keeps sessionKey stable when a new draft receives its saved noteKey or same-note external sync arrives", async () => {
  noteSaveQueue.reset()
  dismissEditToast()
  focusedChildKey.value = null

  const item = makeItem({ key: "ITEM_STABLE_KEY" })
  itemsSignal.value = [item]

  let createdCount = 0
  const transport = createMockTransport((req, t) => {
    if (req.method === "notes.save") {
      const params = (req.params ?? {}) as { noteKey?: string | null }
      const assignedKey = params.noteKey ?? `NOTE_SAVED_${++createdCount}`
      t.respond(req.id, { noteKey: assignedKey, updatedAt: "2026-12-25" })
    }
  })
  setBridgeTransport(transport)

  try {
    const container = new MiniElement("div") as unknown as Element
    let latest: SessionHandle | null = null
    function LiveItemHarness() {
      const liveItem = itemsSignal.value.find((entry) => entry.key === item.key) ?? item
      latest = useNoteSession({ item: liveItem, viewingAnnotations: false })
      return h("div", null, latest.sessionKey)
    }
    const getSession = (): SessionHandle => {
      assert.ok(latest, "Session should be mounted")
      return latest
    }

    render(h(LiveItemHarness, null), container)
    await flushEffects()

    // Start new note and commit via auto-save / flushNoteNow
    getSession().startNewNote()
    await flushEffects()
    const draftSessionKey = getSession().sessionKey
    assert.ok(draftSessionKey.startsWith("ITEM_STABLE_KEY:draft:"))

    getSession().scheduleSave("# Fresh Draft\n\nParagraph one")
    getSession().flushNoteNow()
    await noteSaveQueue.waitForIdle()
    await flushEffects()

    assert.equal(getSession().creatingNew, false)
    assert.equal(getSession().activeNoteKey, "NOTE_SAVED_1")
    assert.equal(getSession().sessionKey, draftSessionKey)

    // Same-note external sync updates noteDraft without changing sessionKey
    const currentItem = itemsSignal.value.find((i) => i.key === item.key) ?? item
    const externallySyncedItem: Item = {
      ...currentItem,
      notes: currentItem.notes.map((n) =>
        n.key === "NOTE_SAVED_1"
          ? { ...n, markdown: "# Fresh Draft\n\nParagraph one\n\nSynced from disk" }
          : n,
      ),
    }
    itemsSignal.value = [externallySyncedItem]
    await flushEffects()

    assert.equal(getSession().noteDraft, "# Fresh Draft\n\nParagraph one\n\nSynced from disk")
    assert.equal(getSession().sessionKey, draftSessionKey)

    // Starting another new note and saving via applyExcerptToActiveNote also preserves sessionKey
    getSession().startNewNote()
    await flushEffects()
    const excerptDraftKey = getSession().sessionKey
    assert.notEqual(excerptDraftKey, draftSessionKey)

    const saved = await getSession().applyExcerptToActiveNote("> Quoted passage")
    await noteSaveQueue.waitForIdle()
    await flushEffects()

    assert.ok(saved)
    assert.equal(saved.key, "NOTE_SAVED_2")
    assert.equal(getSession().activeNoteKey, "NOTE_SAVED_2")
    assert.equal(getSession().sessionKey, excerptDraftKey)

    render(null, container)
  } finally {
    dismissEditToast()
    setBridgeTransport(null)
    noteSaveQueue.reset()
  }
})
