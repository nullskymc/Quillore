import assert from "node:assert/strict"
import test from "node:test"
import { h, render } from "preact"

const storage = new Map<string, string>()
const localStorageStub = {
  getItem: (key: string) => storage.get(key) ?? null,
  setItem: (key: string, value: string) => {
    storage.set(key, String(value))
  },
  removeItem: (key: string) => {
    storage.delete(key)
  },
  clear: () => storage.clear(),
}

if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
}
if (typeof (globalThis as Record<string, unknown>).localStorage === "undefined") {
  ;(globalThis as Record<string, unknown>).localStorage = localStorageStub
}
if (typeof (globalThis as Record<string, unknown>).window === "undefined") {
  ;(globalThis as Record<string, unknown>).window = {
    localStorage: localStorageStub,
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    addEventListener: () => {},
    removeEventListener: () => {},
    confirm: () => true,
    innerWidth: 1200,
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

  get lastChild(): MiniNode | null {
    return this.childNodes[this.childNodes.length - 1] ?? null
  }

  get nextSibling(): MiniNode | null {
    if (!this.parentNode) return null
    const idx = this.parentNode.childNodes.indexOf(this)
    return idx >= 0 ? (this.parentNode.childNodes[idx + 1] ?? null) : null
  }

  get previousSibling(): MiniNode | null {
    if (!this.parentNode) return null
    const idx = this.parentNode.childNodes.indexOf(this)
    return idx > 0 ? (this.parentNode.childNodes[idx - 1] ?? null) : null
  }

  get textContent(): string {
    if (this instanceof MiniText) return this.data
    return this.childNodes.map((child) => child.textContent).join("")
  }

  set textContent(value: string) {
    for (const child of this.childNodes) child.parentNode = null
    this.childNodes = value ? [new MiniText(value)] : []
    if (this.childNodes[0] && this instanceof MiniElement) {
      this.childNodes[0].parentNode = this
    }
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
  value = ""
  onclick: unknown = null
  oninput: unknown = null
  onblur: unknown = null
  attributes = new Map<string, string>()
  style: Record<string, string> = {}
  private listeners = new Map<string, Set<(event: unknown) => void>>()

  constructor(tagName: string) {
    super(1)
    this.tagName = tagName.toUpperCase()
    this.nodeName = this.tagName
  }

  get className(): string {
    return this.attributes.get("class") ?? ""
  }

  set className(value: string) {
    if (value) this.attributes.set("class", String(value))
    else this.attributes.delete("class")
  }

  setAttribute(name: string, value: string): void {
    this.attributes.set(name, String(value))
  }

  getAttribute(name: string): string | null {
    return this.attributes.get(name) ?? null
  }

  removeAttribute(name: string): void {
    this.attributes.delete(name)
  }

  contains(node: MiniNode | null): boolean {
    if (!node) return false
    if (node === this) return true
    return this.childNodes.some((child) => (child instanceof MiniElement ? child.contains(node) : child === node))
  }

  focus(): void {}

  appendChild<T extends MiniNode>(node: T): T {
    if (node.parentNode) node.parentNode.removeChild(node)
    node.parentNode = this
    this.childNodes.push(node)
    return node
  }

  insertBefore<T extends MiniNode>(node: T, refNode: MiniNode | null): T {
    if (!refNode) return this.appendChild(node)
    if (node.parentNode) node.parentNode.removeChild(node)
    const idx = this.childNodes.indexOf(refNode)
    node.parentNode = this
    if (idx < 0) this.childNodes.push(node)
    else this.childNodes.splice(idx, 0, node)
    return node
  }

  removeChild<T extends MiniNode>(node: T): T {
    const idx = this.childNodes.indexOf(node)
    if (idx >= 0) {
      this.childNodes.splice(idx, 1)
      node.parentNode = null
    }
    return node
  }

  addEventListener(type: string, handler: (event: unknown) => void): void {
    let set = this.listeners.get(type)
    if (!set) {
      set = new Set()
      this.listeners.set(type, set)
    }
    set.add(handler)
  }

  removeEventListener(type: string, handler: (event: unknown) => void): void {
    this.listeners.get(type)?.delete(handler)
  }

  dispatchEvent(type: string, event: Record<string, unknown> = {}): void {
    const payload = { type, target: this, currentTarget: this, preventDefault() {}, stopPropagation() {}, ...event }
    const direct = (this as unknown as Record<string, unknown>)[`on${type}`]
    if (typeof direct === "function") direct.call(this, payload)
    for (const handler of this.listeners.get(type) ?? []) {
      handler.call(this, payload)
    }
  }
}

;(globalThis as Record<string, unknown>).document = {
  documentElement: { lang: "en", style: {} },
  createElement: (tag: string) => new MiniElement(tag),
  createElementNS: (_ns: string, tag: string) => new MiniElement(tag),
  createTextNode: (text: string) => new MiniText(text),
}

const { setBridgeTransport } = await import("../src/bridge.ts")
const { itemsSignal } = await import("../src/library-data.ts")
const { editToast, dismissEditToast } = await import("../src/edit-state.ts")
const { focusedChildKey } = await import("../src/state.ts")
const { sharedNoteSaveQueue } = await import("../src/lib/noteSaveQueue.ts")
const { NotionNoteEditor } = await import("../src/components/NotionNoteEditor.tsx")
import type { BridgeRequest, LibraryItem } from "../src/types.ts"

function makeItem(key: string, notes: LibraryItem["notes"], attachments: LibraryItem["attachments"] = []): LibraryItem {
  return {
    key,
    title: `Paper ${key}`,
    authors: ["Ada Lovelace"],
    year: 2026,
    venue: "ICLR",
    kind: "conferencePaper",
    doi: null,
    arxiv: null,
    abstract: "",
    tags: [],
    collectionKeys: [],
    attachments,
    notes,
    recent: true,
  }
}

function findAll(root: MiniElement, predicate: (el: MiniElement) => boolean): MiniElement[] {
  const out: MiniElement[] = []
  const visit = (node: MiniNode) => {
    if (node instanceof MiniElement) {
      if (predicate(node)) out.push(node)
      for (const child of node.childNodes) visit(child)
    }
  }
  visit(root)
  return out
}

function flushMicrotasks(): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, 15))
}

let latestBodyOnChange: ((next: string) => void) | null = null
let latestBodyOnBlur: (() => void) | null = null
let latestBodyValue = ""

function StubBodyEditor(props: { value: string; onChange: (next: string) => void; onBlur?: () => void }) {
  latestBodyValue = props.value
  latestBodyOnChange = props.onChange
  latestBodyOnBlur = props.onBlur ?? null
  return h("div", { className: "stub-body-editor", "data-value": props.value }, props.value)
}

function installMockBridge(handler: (req: BridgeRequest) => Promise<unknown> | unknown) {
  const requests: BridgeRequest[] = []
  let listener: ((raw: unknown) => void) | null = null
  setBridgeTransport({
    kind: "wkwebview",
    isAvailable: () => true,
    post: (req) => {
      requests.push(req)
      Promise.resolve()
        .then(() => handler(req))
        .then(
          (result) => listener?.({ id: req.id, ok: true, result }),
          (error: unknown) =>
            listener?.({
              id: req.id,
              ok: false,
              error: { message: error instanceof Error ? error.message : String(error) },
            }),
        )
    },
    onMessage: (cb) => {
      listener = cb
      return () => {
        listener = null
      }
    },
  })
  return requests
}

function renderEditor(container: MiniElement, item: LibraryItem, focusedNoteKey?: string | null) {
  render(
    h(NotionNoteEditor, {
      item,
      attachmentKey: null,
      currentPage: 1,
      paneWidth: 480,
      focusedNoteKey,
      BodyEditorComponent: StubBodyEditor as never,
      onJumpPage: () => {},
      onFocusAnnotation: () => {},
      onWikiTooltip: () => {},
    }),
    container as unknown as Element,
  )
}

test("unmount within 700ms flushes dirty draft via notes.save and updates itemsSignal", async () => {
  sharedNoteSaveQueue.reset()
  focusedChildKey.value = null
  dismissEditToast()

  const item = makeItem("P1", [{ key: "N1", title: "First", markdown: "# First\n\nold body", updatedAt: "2026-12-01" }])
  itemsSignal.value = [item]

  const requests = installMockBridge((req) => {
    if (req.method === "notes.save") {
      return { noteKey: req.params?.noteKey ?? "N1", title: "First", updatedAt: "2026-12-23" }
    }
    return {}
  })

  const root = new MiniElement("div")
  renderEditor(root, item)
  await flushMicrotasks()

  assert.equal(latestBodyValue, "old body")
  latestBodyOnChange?.("updated before unmount")

  // Unmount immediately (well before 700ms debounce)
  render(null, root as unknown as Element)
  await flushMicrotasks()

  const saves = requests.filter((r) => r.method === "notes.save")
  assert.equal(saves.length, 1)
  assert.equal(saves[0]?.params?.itemKey, "P1")
  assert.equal(saves[0]?.params?.noteKey, "N1")
  assert.equal(saves[0]?.params?.markdown, "# First\n\nupdated before unmount")

  const updatedNote = itemsSignal.value.find((i) => i.key === "P1")?.notes.find((n) => n.key === "N1")
  assert.equal(updatedNote?.markdown, "# First\n\nupdated before unmount")
})

test("background unmount flush failure surfaces an error toast via showEditToast", async () => {
  sharedNoteSaveQueue.reset()
  focusedChildKey.value = null
  dismissEditToast()

  const item = makeItem("P_ERR", [{ key: "N_ERR", title: "Note", markdown: "# Note\n\nbase", updatedAt: "2026-12-01" }])
  itemsSignal.value = [item]

  installMockBridge((req) => {
    if (req.method === "notes.save") {
      throw new Error("vault write failed")
    }
    return {}
  })

  const root = new MiniElement("div")
  renderEditor(root, item)
  await flushMicrotasks()

  latestBodyOnChange?.("unsaved text")
  render(null, root as unknown as Element)
  await flushMicrotasks()

  assert.equal(editToast.value?.message, "vault write failed")
  dismissEditToast()
})

test("switching item.key within 700ms flushes previous paper without overwriting new paper draft", async () => {
  sharedNoteSaveQueue.reset()
  focusedChildKey.value = null

  const paperA = makeItem("PA", [{ key: "NA1", title: "Paper A", markdown: "# Paper A\n\nbody A", updatedAt: "2026-12-01" }])
  const paperB = makeItem("PB", [{ key: "NB1", title: "Paper B", markdown: "# Paper B\n\nbody B", updatedAt: "2026-12-02" }])
  itemsSignal.value = [paperA, paperB]

  let resolvePaperASave!: (value: unknown) => void
  const requests = installMockBridge((req) => {
    if (req.method === "notes.save") {
      return new Promise((resolve) => {
        resolvePaperASave = resolve
      })
    }
    return {}
  })

  const root = new MiniElement("div")
  renderEditor(root, paperA)
  await flushMicrotasks()

  latestBodyOnChange?.("edited body A")
  // Switch to paper B before 700ms timer fires
  renderEditor(root, paperB)
  await flushMicrotasks()

  assert.equal(latestBodyValue, "body B")
  const saves = requests.filter((r) => r.method === "notes.save")
  assert.equal(saves.length, 1)
  assert.equal(saves[0]?.params?.itemKey, "PA")
  assert.equal(saves[0]?.params?.noteKey, "NA1")
  assert.equal(saves[0]?.params?.markdown, "# Paper A\n\nedited body A")

  // Now Paper A's save resolves; Paper B's draft must remain untouched
  resolvePaperASave({ noteKey: "NA1", title: "Paper A", updatedAt: "2026-12-23" })
  await flushMicrotasks()

  assert.equal(latestBodyValue, "body B")
  assert.equal(
    itemsSignal.value.find((i) => i.key === "PA")?.notes.find((n) => n.key === "NA1")?.markdown,
    "# Paper A\n\nedited body A",
  )
  render(null, root as unknown as Element)
})

test("selectNotePill during pending notes.save does not snap activeNoteKey back or abort loadNoteBody", async () => {
  sharedNoteSaveQueue.reset()
  focusedChildKey.value = null

  const item = makeItem("P_SW", [
    { key: "NA", title: "Note A", markdown: "# Note A\n\nalpha", updatedAt: "2026-12-01" },
    { key: "NB", title: "Note B", updatedAt: "2026-12-02" }, // markdown omitted -> lazy load via notes.get
  ])
  itemsSignal.value = [item]

  let resolveSaveA!: (value: unknown) => void
  let resolveLoadB!: (value: unknown) => void
  installMockBridge((req) => {
    if (req.method === "notes.save") {
      return new Promise((resolve) => {
        resolveSaveA = resolve
      })
    }
    if (req.method === "notes.get" && req.params?.noteKey === "NB") {
      return new Promise((resolve) => {
        resolveLoadB = resolve
      })
    }
    return {}
  })

  const root = new MiniElement("div")
  renderEditor(root, item)
  await flushMicrotasks()

  latestBodyOnChange?.("alpha edited")
  await flushMicrotasks()

  // Click Note B pill while Note A is dirty -> flushes Note A (pending) and starts loading Note B
  const pills = findAll(root, (el) => el.tagName === "BUTTON" && el.className.includes("notes-pill") && !el.className.includes("special") && !el.className.includes("add"))
  assert.equal(pills.length, 2)
  pills[1]?.dispatchEvent("click")
  await flushMicrotasks()

  // Resolve Note A's save BEFORE Note B's load finishes
  resolveSaveA({ noteKey: "NA", title: "Note A", updatedAt: "2026-12-23" })
  await flushMicrotasks()

  // Note A must be patched in itemsSignal, AND Note B must still be the active pill
  assert.equal(
    itemsSignal.value.find((i) => i.key === "P_SW")?.notes.find((n) => n.key === "NA")?.markdown,
    "# Note A\n\nalpha edited",
  )

  // Now resolve Note B's lazy load — it must NOT have been aborted by Note A's save response!
  resolveLoadB({ key: "NB", title: "Note B", markdown: "# Note B\n\nbeta loaded", updatedAt: "2026-12-02" })
  await flushMicrotasks()

  // Re-render with updated itemsSignal (simulating signal-driven parent update)
  renderEditor(root, itemsSignal.value.find((i) => i.key === "P_SW")!)
  await flushMicrotasks()

  assert.equal(latestBodyValue, "beta loaded")
  render(null, root as unknown as Element)
})

test("focusedChildKey selects non-first note on initial mount, handles live deep-link updates with flush, and preserves PDF attachment keys", async () => {
  sharedNoteSaveQueue.reset()

  const item = makeItem(
    "P_DL",
    [
      { key: "N1", title: "First Note", markdown: "# First Note\n\nbody 1", updatedAt: "2026-12-01" },
      { key: "N2", title: "Second Note", markdown: "# Second Note\n\nbody 2", updatedAt: "2026-12-02" },
    ],
    [
      {
        key: "PDF_ATT_2",
        title: "Supplement",
        filename: "supp.pdf",
        contentType: "application/pdf",
        linkMode: "imported_file",
        localState: "present",
        remoteBackend: null,
        url: null,
        sizeBytes: 1024,
        pageCount: 5,
        annotationCount: 0,
      },
    ],
  )
  itemsSignal.value = [item]

  const requests = installMockBridge((req) => {
    if (req.method === "notes.save") {
      return { noteKey: req.params?.noteKey ?? "N2", updatedAt: "2026-12-23" }
    }
    return {}
  })

  // 1. Initial mount with focusedChildKey pointing to second note N2
  focusedChildKey.value = "N2"
  const root = new MiniElement("div")
  renderEditor(root, item, "N2")
  await flushMicrotasks()
  assert.equal(latestBodyValue, "body 2")

  // 2. Edit N2, then receive live deep-link update to N1 -> must flush N2 and switch to N1
  latestBodyOnChange?.("body 2 edited")
  focusedChildKey.value = "N1"
  renderEditor(root, item, "N1")
  await flushMicrotasks()

  assert.equal(latestBodyValue, "body 1")
  const saves = requests.filter((r) => r.method === "notes.save")
  assert.equal(saves.length, 1)
  assert.equal(saves[0]?.params?.noteKey, "N2")
  assert.equal(saves[0]?.params?.markdown, "# Second Note\n\nbody 2 edited")

  // 3. When focusedChildKey matches a PDF attachment, switching note pills must NOT clear focusedChildKey
  focusedChildKey.value = "PDF_ATT_2"
  renderEditor(root, itemsSignal.value.find((i) => i.key === "P_DL")!, null)
  await flushMicrotasks()

  const pills = findAll(root, (el) => el.tagName === "BUTTON" && el.className.includes("notes-pill") && !el.className.includes("special") && !el.className.includes("add"))
  pills[1]?.dispatchEvent("click")
  await flushMicrotasks()

  assert.equal(focusedChildKey.value, "PDF_ATT_2")
  render(null, root as unknown as Element)
})

test("startNewNote during pending notes.save does not snap back, and rapid saves on new note send one create then one update", async () => {
  sharedNoteSaveQueue.reset()
  focusedChildKey.value = null

  const item = makeItem("P_NEW", [
    { key: "N_OLD", title: "Existing", markdown: "# Existing\n\nold text", updatedAt: "2026-12-01" },
  ])
  itemsSignal.value = [item]

  let resolveOldSave!: (value: unknown) => void
  let resolveCreate!: (value: unknown) => void
  let resolveUpdate!: (value: unknown) => void
  const saveRequests: BridgeRequest[] = []

  installMockBridge((req) => {
    if (req.method === "notes.save") {
      saveRequests.push(req)
      if (req.params?.noteKey === "N_OLD") {
        return new Promise((resolve) => {
          resolveOldSave = resolve
        })
      }
      if (!req.params?.noteKey) {
        return new Promise((resolve) => {
          resolveCreate = resolve
        })
      }
      return new Promise((resolve) => {
        resolveUpdate = resolve
      })
    }
    return {}
  })

  const root = new MiniElement("div")
  renderEditor(root, item)
  await flushMicrotasks()

  // Edit existing note, then immediately click '+' (startNewNote)
  latestBodyOnChange?.("old text edited")
  const addBtn = findAll(root, (el) => el.tagName === "BUTTON" && el.className.includes("notes-pill add"))[0]
  assert.ok(addBtn)
  addBtn.dispatchEvent("click")
  await flushMicrotasks()

  assert.equal(latestBodyValue, "")
  assert.equal(saveRequests.length, 1)
  assert.equal(saveRequests[0]?.params?.noteKey, "N_OLD")

  // Existing note save resolves while user is creating a new note -> must NOT snap back
  resolveOldSave({ noteKey: "N_OLD", title: "Existing", updatedAt: "2026-12-23" })
  await flushMicrotasks()
  assert.equal(latestBodyValue, "")

  // Type first edit on the brand-new note and blur to flush immediately
  latestBodyOnChange?.("brand new v1")
  latestBodyOnBlur?.()
  await flushMicrotasks()

  // Type second edit while first create is still pending and blur to flush again
  latestBodyOnChange?.("brand new v2")
  latestBodyOnBlur?.()
  await flushMicrotasks()

  // Only one create call should have been sent so far (no duplicate creates!)
  const newSavesBefore = saveRequests.filter((r) => r.params?.noteKey !== "N_OLD")
  assert.equal(newSavesBefore.length, 1)
  assert.equal(newSavesBefore[0]?.params?.noteKey, undefined)

  // Resolve the create with server-assigned noteKey -> follow-up must be an update with that noteKey
  resolveCreate({ noteKey: "N_CREATED", title: "brand new v1", updatedAt: "2026-12-23" })
  await flushMicrotasks()

  const newSavesAfter = saveRequests.filter((r) => r.params?.noteKey !== "N_OLD")
  assert.equal(newSavesAfter.length, 2)
  assert.equal(newSavesAfter[1]?.params?.noteKey, "N_CREATED")
  assert.equal(newSavesAfter[1]?.params?.markdown, "brand new v2")

  resolveUpdate({ noteKey: "N_CREATED", title: "brand new v2", updatedAt: "2026-12-23" })
  await flushMicrotasks()

  const created = itemsSignal.value.find((i) => i.key === "P_NEW")?.notes.find((n) => n.key === "N_CREATED")
  assert.equal(created?.markdown, "brand new v2")
  render(null, root as unknown as Element)
})
