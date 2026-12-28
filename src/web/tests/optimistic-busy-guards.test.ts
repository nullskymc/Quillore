import assert from "node:assert/strict"
import test from "node:test"
import { h, render } from "preact"
import type { Collection, LibraryItem } from "../src/types.ts"

class MiniNode {
  nodeType: number
  parentNode: MiniElement | null = null
  childNodes: MiniNode[] = []

  constructor(nodeType: number) {
    this.nodeType = nodeType
  }

  get parentElement(): MiniElement | null {
    return this.parentNode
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
  attributes = new Map<string, string>()
  style: Record<string, unknown> = {
    setProperty(name: string, value: string) {
      this[name] = value
    },
    removeProperty(name: string) {
      delete this[name]
    },
  }
  dataset: Record<string, string> = {}
  disabled = false
  value = ""
  tabIndex = 0
  onclick: unknown = null
  oninput: unknown = null
  onsubmit: unknown = null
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

  get id(): string {
    return this.attributes.get("id") ?? ""
  }

  set id(value: string) {
    if (value) this.attributes.set("id", String(value))
    else this.attributes.delete("id")
  }

  setAttribute(name: string, value: string): void {
    const key = name.toLowerCase()
    if (key === "disabled") this.disabled = true
    this.attributes.set(key, String(value))
  }

  getAttribute(name: string): string | null {
    return this.attributes.get(name.toLowerCase()) ?? null
  }

  removeAttribute(name: string): void {
    const key = name.toLowerCase()
    if (key === "disabled") this.disabled = false
    this.attributes.delete(key)
  }

  hasAttribute(name: string): boolean {
    return this.attributes.has(name.toLowerCase())
  }

  appendChild<T extends MiniNode>(child: T): T {
    if (child.parentNode) child.parentNode.removeChild(child)
    child.parentNode = this
    this.childNodes.push(child)
    return child
  }

  insertBefore<T extends MiniNode>(child: T, ref: MiniNode | null): T {
    if (child.parentNode) child.parentNode.removeChild(child)
    child.parentNode = this
    if (!ref) {
      this.childNodes.push(child)
      return child
    }
    const idx = this.childNodes.indexOf(ref)
    if (idx >= 0) this.childNodes.splice(idx, 0, child)
    else this.childNodes.push(child)
    return child
  }

  removeChild<T extends MiniNode>(child: T): T {
    const idx = this.childNodes.indexOf(child)
    if (idx >= 0) {
      this.childNodes.splice(idx, 1)
      child.parentNode = null
    }
    return child
  }

  addEventListener(type: string, handler: (event: unknown) => void): void {
    const key = type.toLowerCase()
    let set = this.listeners.get(key)
    if (!set) {
      set = new Set()
      this.listeners.set(key, set)
    }
    set.add(handler)
  }

  removeEventListener(type: string, handler: (event: unknown) => void): void {
    this.listeners.get(type.toLowerCase())?.delete(handler)
  }

  dispatchEvent(event: { type: string; preventDefault?: () => void; stopPropagation?: () => void; target?: unknown; currentTarget?: unknown }): boolean {
    const key = event.type.toLowerCase()
    event.target ??= this
    event.currentTarget = this
    event.preventDefault ??= () => {}
    event.stopPropagation ??= () => {}
    for (const fn of [...(this.listeners.get(key) ?? [])]) {
      fn.call(this, event)
    }
    return true
  }

  focus(): void {}
  select(): void {}

  contains(target: MiniNode | null): boolean {
    let cur = target
    while (cur) {
      if (cur === this) return true
      cur = cur.parentNode
    }
    return false
  }

  getBoundingClientRect() {
    return { left: 0, top: 0, right: 320, bottom: 240, width: 320, height: 240 }
  }

  querySelectorAll(selector: string): MiniElement[] {
    const out: MiniElement[] = []
    const walk = (node: MiniNode) => {
      if (node instanceof MiniElement) {
        if (matchesSimpleSelector(node, selector)) out.push(node)
        for (const child of node.childNodes) walk(child)
      }
    }
    for (const child of this.childNodes) walk(child)
    return out
  }

  querySelector(selector: string): MiniElement | null {
    return this.querySelectorAll(selector)[0] ?? null
  }
}

function matchesSimpleSelector(el: MiniElement, selector: string): boolean {
  const s = selector.trim()
  if (s.startsWith(".")) return el.className.split(/\s+/).includes(s.slice(1))
  if (s.startsWith("#")) return el.id === s.slice(1)
  if (s.startsWith("[")) {
    const match = s.match(/^\[([^=\]]+)(?:="([^"]*)")?\]$/)
    if (!match) return false
    const attr = match[1]!
    const val = match[2]
    if (val === undefined) return el.hasAttribute(attr)
    return el.getAttribute(attr) === val
  }
  return el.tagName.toLowerCase() === s.toLowerCase()
}

function installMiniDom() {
  const body = new MiniElement("body")
  const docEl = new MiniElement("html")
  docEl.setAttribute("lang", "en")
  const doc = {
    documentElement: docEl,
    body,
    activeElement: null as MiniElement | null,
    createElement: (tag: string) => new MiniElement(tag),
    createElementNS: (_ns: string, tag: string) => new MiniElement(tag),
    createTextNode: (text: string) => new MiniText(text),
    addEventListener: () => {},
    removeEventListener: () => {},
    querySelector: (sel: string) => body.querySelector(sel),
    querySelectorAll: (sel: string) => body.querySelectorAll(sel),
  }
  const win = {
    innerWidth: 1280,
    innerHeight: 800,
    location: { search: "" },
    localStorage: {
      getItem: () => null,
      setItem: () => {},
      removeItem: () => {},
      clear: () => {},
    },
    matchMedia: () => ({
      matches: false,
      addEventListener: () => {},
      removeEventListener: () => {},
    }),
    addEventListener: () => {},
    removeEventListener: () => {},
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    requestAnimationFrame: (cb: (t: number) => void) => {
      queueMicrotask(() => cb(0))
      return 1
    },
    cancelAnimationFrame: () => {},
    getSelection: () => null,
  }
  Object.defineProperty(globalThis, "document", { configurable: true, value: doc })
  Object.defineProperty(globalThis, "window", { configurable: true, value: win })
  Object.defineProperty(globalThis, "localStorage", { configurable: true, value: win.localStorage })
  Object.defineProperty(globalThis, "requestAnimationFrame", { configurable: true, value: win.requestAnimationFrame })
  Object.defineProperty(globalThis, "cancelAnimationFrame", { configurable: true, value: win.cancelAnimationFrame })
  if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
    ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
  }
  return { body, doc }
}

const { body } = installMiniDom()

const { MockTransport, setBridgeTransport } = await import("../src/lib/transport.ts")
const { collectionsSignal, itemsSignal } = await import("../src/library-data.ts")
const { languagePref, t } = await import("../src/i18n.ts")
const {
  clearDeskSelection,
  deskOrderedKeys,
  enterStudio,
  selectedCollectionKey,
  studioItemKey,
  toggleDeskSelection,
} = await import("../src/state.ts")
const {
  closeCollectionModal,
  closeEditItemModal,
  collectionModalState,
  dismissEditToast,
  editItemTarget,
  lastEditError,
  openCreateCollectionModal,
  openEditItemModal,
  pendingAttachFileItemKeys,
  pendingAttachPdfItemKeys,
  pendingPurgeKeys,
} = await import("../src/edit-state.ts")
const { BatchActionBar } = await import("../src/components/BatchActionBar.tsx")
const { AttachmentList } = await import("../src/components/AttachmentList.tsx")
const { Reader } = await import("../src/components/Reader.tsx")
const { CollectionModal, EditItemModal } = await import("../src/components/ItemModals.tsx")

languagePref.value = "en"

function makeItem(overrides: Partial<LibraryItem> = {}): LibraryItem {
  return {
    key: "ITEM0001",
    title: "Busy Guard Paper",
    authors: ["Ada Lovelace"],
    year: 2025,
    venue: "NeurIPS",
    kind: "conferencePaper",
    doi: null,
    arxiv: null,
    abstract: "Test abstract",
    tags: [],
    collectionKeys: ["COL00001"],
    primaryAttachmentKey: null,
    attachments: [],
    notes: [],
    recent: false,
    starred: false,
    readStatus: "unread",
    trashedAt: null,
    ...overrides,
  }
}

function setupDeferredBridge() {
  const pending: Array<{ id: number; method: string; params: unknown }> = []
  const transport = new MockTransport()
  transport.onRequest = (req) => {
    pending.push({ id: req.id, method: req.method, params: req.params })
  }
  setBridgeTransport(transport)
  return {
    pending,
    transport,
    cleanup() {
      dismissEditToast()
      setBridgeTransport(null)
    },
  }
}

function findButtonByText(root: MiniElement, label: string): MiniElement | undefined {
  return root.querySelectorAll("button").find((btn) => btn.textContent.includes(label))
}

function flush(): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, 0))
}

test("BatchActionBar disables Purge forever with aria-busy while purge is pending", () => {
  const root = new MiniElement("div")
  body.appendChild(root)
  try {
    itemsSignal.value = [makeItem({ key: "TRASH1", trashedAt: 1700000000000 })]
    selectedCollectionKey.value = "trash"
    deskOrderedKeys.value = ["TRASH1"]
    clearDeskSelection()
    toggleDeskSelection("TRASH1")
    pendingPurgeKeys.value = new Set()

    render(h(BatchActionBar, null), root as unknown as Element)
    const purgeBtn = findButtonByText(root, t("purgeForever")) ?? root.querySelector(".danger")
    assert.ok(purgeBtn, "Expected Purge forever button in trash batch bar")
    assert.equal(purgeBtn.disabled, false)
    assert.equal(purgeBtn.getAttribute("aria-busy"), null)

    pendingPurgeKeys.value = new Set(["TRASH1"])
    render(h(BatchActionBar, null), root as unknown as Element)
    const busyPurgeBtn = findButtonByText(root, t("purgeForever")) ?? root.querySelector(".danger")
    assert.ok(busyPurgeBtn)
    assert.equal(busyPurgeBtn.disabled, true)
    assert.equal(busyPurgeBtn.getAttribute("aria-busy"), "true")
  } finally {
    pendingPurgeKeys.value = new Set()
    clearDeskSelection()
    render(null, root as unknown as Element)
    body.removeChild(root)
  }
})

test("AttachmentList disables Attach file with aria-busy while pending and closes inline link form immediately on valid submit", async () => {
  const mock = setupDeferredBridge()
  const root = new MiniElement("div")
  body.appendChild(root)
  try {
    const item = makeItem({ key: "ITEM-ATT-1" })
    itemsSignal.value = [item]
    pendingAttachFileItemKeys.value = new Set()

    render(h(AttachmentList, { item: itemsSignal.value[0]!, mode: "desk" }), root as unknown as Element)
    const attachFileBtn = findButtonByText(root, t("attachFile"))
    assert.ok(attachFileBtn, "Expected Attach file button")
    assert.equal(attachFileBtn.disabled, false)
    assert.equal(attachFileBtn.getAttribute("aria-busy"), null)

    // Clicking Attach file sets busy state & fires single IPC call
    attachFileBtn.dispatchEvent({ type: "click" })
    await flush()
    render(h(AttachmentList, { item: itemsSignal.value[0]!, mode: "desk" }), root as unknown as Element)
    const busyAttachBtn = findButtonByText(root, t("attachFile"))!
    assert.equal(busyAttachBtn.disabled, true)
    assert.equal(busyAttachBtn.getAttribute("aria-busy"), "true")
    const addFileCalls = mock.pending.filter((r) => r.method === "attachments.addFile")
    assert.equal(addFileCalls.length, 1)

    // Resolve cancel -> clears busy state
    mock.transport.respond(addFileCalls[0]!.id, { cancelled: true })
    await flush()
    render(h(AttachmentList, { item: itemsSignal.value[0]!, mode: "desk" }), root as unknown as Element)
    assert.equal(findButtonByText(root, t("attachFile"))!.disabled, false)
    assert.equal(findButtonByText(root, t("attachFile"))!.getAttribute("aria-busy"), null)

    // Open inline link form
    const addLinkBtn = findButtonByText(root, t("attachLink"))!
    addLinkBtn.dispatchEvent({ type: "click" })
    await flush()
    render(h(AttachmentList, { item: itemsSignal.value[0]!, mode: "desk" }), root as unknown as Element)
    const form = root.querySelector("form")
    assert.ok(form, "Expected inline link form to open")

    // Blank URL keeps form open with inline error
    form.dispatchEvent({ type: "submit" })
    await flush()
    render(h(AttachmentList, { item: itemsSignal.value[0]!, mode: "desk" }), root as unknown as Element)
    assert.ok(root.querySelector("form"), "Blank URL must keep inline link form open")
    assert.ok(root.querySelector('[role="alert"]'), "Blank URL must show inline error")

    // Valid URL adds optimistic link and closes inline form immediately before IPC settles
    const inputs = root.querySelectorAll("input")
    inputs[0]!.value = "https://example.org/preprint"
    inputs[0]!.dispatchEvent({ type: "input" })
    await flush()
    render(h(AttachmentList, { item: itemsSignal.value[0]!, mode: "desk" }), root as unknown as Element)
    root.querySelector("form")!.dispatchEvent({ type: "submit" })
    await flush()
    render(h(AttachmentList, { item: itemsSignal.value[0]!, mode: "desk" }), root as unknown as Element)

    assert.equal(root.querySelector("form"), null, "Inline link form must close immediately after optimistic commit")
    assert.equal(itemsSignal.value[0]!.attachments.length, 1, "Optimistic link must appear before IPC resolves")
    const addLinkCalls = mock.pending.filter((r) => r.method === "attachments.addLink")
    assert.equal(addLinkCalls.length, 1)

    mock.transport.respond(addLinkCalls[0]!.id, { attachmentKey: "ATT-SRV-99" })
    await flush()
    assert.equal(itemsSignal.value[0]!.attachments[0]!.key, "ATT-SRV-99")
  } finally {
    pendingAttachFileItemKeys.value = new Set()
    render(null, root as unknown as Element)
    body.removeChild(root)
    mock.cleanup()
  }
})

test("Reader NoPdfStudioStage disables Attach PDF with aria-busy while pending and clears on cancel", async () => {
  const mock = setupDeferredBridge()
  const root = new MiniElement("div")
  body.appendChild(root)
  try {
    const item = makeItem({ key: "ITEM-NOPDF-1", attachments: [] })
    itemsSignal.value = [item]
    studioItemKey.value = "ITEM-NOPDF-1"
    pendingAttachPdfItemKeys.value = new Set()

    render(h(Reader, { standalone: true }), root as unknown as Element)
    const attachPdfBtn = findButtonByText(root, t("attachPdf"))
    assert.ok(attachPdfBtn, "Expected Attach PDF button in NoPdfStudioStage")
    assert.equal(attachPdfBtn.disabled, false)
    assert.equal(attachPdfBtn.getAttribute("aria-busy"), null)

    attachPdfBtn.dispatchEvent({ type: "click" })
    await flush()
    render(h(Reader, { standalone: true }), root as unknown as Element)
    const busyBtn = findButtonByText(root, t("attachPdf"))!
    assert.equal(busyBtn.disabled, true)
    assert.equal(busyBtn.getAttribute("aria-busy"), "true")
    assert.equal(mock.pending.length, 1)
    assert.equal(mock.pending[0]!.method, "attachments.attachPDF")

    mock.transport.respond(mock.pending[0]!.id, { cancelled: true })
    await flush()
    render(h(Reader, { standalone: true }), root as unknown as Element)
    assert.equal(findButtonByText(root, t("attachPdf"))!.disabled, false)
    assert.equal(findButtonByText(root, t("attachPdf"))!.getAttribute("aria-busy"), null)
  } finally {
    studioItemKey.value = null
    pendingAttachPdfItemKeys.value = new Set()
    render(null, root as unknown as Element)
    body.removeChild(root)
    mock.cleanup()
  }
})

test("EditItemModal and CollectionModal close immediately on optimistic commit while keeping synchronous validation inline", async () => {
  const mock = setupDeferredBridge()
  const root = new MiniElement("div")
  body.appendChild(root)
  try {
    collectionsSignal.value = [{ key: "COL00001", name: "Reading", parentKey: null } as Collection]
    const item = makeItem({ key: "ITEM-MOD-1", title: "Original Title" })
    itemsSignal.value = [item]
    lastEditError.value = null

    // 1. EditItemModal: blank title stays open, valid title commits optimistically and closes immediately
    openEditItemModal(item)
    render(h(EditItemModal, null), root as unknown as Element)
    await flush()
    const titleInput = root.querySelector("input")!
    titleInput.value = "   "
    titleInput.dispatchEvent({ type: "input" })
    await flush()
    root.querySelector("form")!.dispatchEvent({ type: "submit" })
    await flush()
    assert.ok(editItemTarget.value, "Blank title must keep EditItemModal open")
    assert.equal(mock.pending.length, 0)

    titleInput.value = "Optimistically Saved Title"
    titleInput.dispatchEvent({ type: "input" })
    await flush()
    root.querySelector("form")!.dispatchEvent({ type: "submit" })
    await flush()
    assert.equal(editItemTarget.value, null, "EditItemModal must close immediately after optimistic commit")
    assert.equal(itemsSignal.value[0]!.title, "Optimistically Saved Title")
    assert.equal(mock.pending.length, 1)
    assert.equal(mock.pending[0]!.method, "items.update")

    // Backend failure rolls back title cleanly
    mock.transport.fail(mock.pending[0]!.id, { message: "Save rejected" })
    await flush()
    assert.equal(itemsSignal.value[0]!.title, "Original Title")

    // 2. CollectionModal: blank name stays open, valid name inserts/selects optimistically and closes immediately
    openCreateCollectionModal(null)
    render(h(CollectionModal, null), root as unknown as Element)
    await flush()
    const colInput = root.querySelector("input")!
    colInput.value = "   "
    colInput.dispatchEvent({ type: "input" })
    await flush()
    root.querySelector("form")!.dispatchEvent({ type: "submit" })
    await flush()
    assert.ok(collectionModalState.value, "Blank name must keep CollectionModal open")
    assert.equal(mock.pending.length, 1)

    colInput.value = "New Optimistic Col"
    colInput.dispatchEvent({ type: "input" })
    await flush()
    root.querySelector("form")!.dispatchEvent({ type: "submit" })
    await flush()
    assert.equal(collectionModalState.value, null, "CollectionModal must close immediately after optimistic commit")
    assert.equal(collectionsSignal.value.some((c) => c.name === "New Optimistic Col"), true)
    assert.equal(mock.pending.length, 2)
    assert.equal(mock.pending[1]!.method, "collections.create")

    mock.transport.respond(mock.pending[1]!.id, { key: "COL-SRV-55" })
    await flush()
    assert.equal(collectionsSignal.value.some((c) => c.key === "COL-SRV-55"), true)
    assert.equal(selectedCollectionKey.value, "COL-SRV-55")
  } finally {
    closeEditItemModal()
    closeCollectionModal()
    render(null, root as unknown as Element)
    body.removeChild(root)
    mock.cleanup()
  }
})
