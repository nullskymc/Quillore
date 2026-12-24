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
const { editToast, dismissEditToast } = await import("../src/edit-state.ts")
const {
  applyDeepLink,
  companionOpen,
  companionTab,
  focusedChildKey,
  standaloneMode,
  studioItemKey,
} = await import("../src/state.ts")
const { createDraftTargetId, createNoteSaveQueue, noteSaveQueue } = await import("../src/lib/noteSaveQueue.ts")
const { useNoteSession } = await import("../src/lib/useNoteSession.ts")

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
