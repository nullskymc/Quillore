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
  onclick: unknown = null
  disabled = false
  value = ""
  scrollTop = 0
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
  private listeners = new Map<string, Set<(event: unknown) => void>>()

  get classList() {
    return {
      contains: (name: string) => this.className.split(/\s+/).includes(name),
      add: (...names: string[]) => {
        const set = new Set(this.className.split(/\s+/).filter(Boolean))
        for (const n of names) set.add(n)
        this.className = [...set].join(" ")
      },
      remove: (...names: string[]) => {
        const set = new Set(this.className.split(/\s+/).filter(Boolean))
        for (const n of names) set.delete(n)
        this.className = [...set].join(" ")
      },
      toggle: (name: string, force?: boolean) => {
        const has = this.className.split(/\s+/).includes(name)
        const next = force === undefined ? !has : force
        if (next) this.classList.add(name)
        else this.classList.remove(name)
        return next
      },
    }
  }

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

  appendChild<T extends MiniNode>(node: T): T {
    if (node.parentNode) node.parentNode.removeChild(node)
    node.parentNode = this
    this.childNodes.push(node)
    return node
  }

  insertBefore<T extends MiniNode>(node: T, ref: MiniNode | null): T {
    if (node.parentNode) node.parentNode.removeChild(node)
    node.parentNode = this
    if (!ref) {
      this.childNodes.push(node)
      return node
    }
    const idx = this.childNodes.indexOf(ref)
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

  addEventListener(type: string, listener: (event: unknown) => void): void {
    let set = this.listeners.get(type)
    if (!set) {
      set = new Set()
      this.listeners.set(type, set)
    }
    set.add(listener)
  }

  removeEventListener(type: string, listener: (event: unknown) => void): void {
    this.listeners.get(type)?.delete(listener)
  }

  dispatchEvent(event: { type: string; target?: unknown; currentTarget?: unknown; stopPropagation?: () => void; preventDefault?: () => void }): boolean {
    const evt = {
      stopPropagation() {},
      preventDefault() {},
      ...event,
      target: event.target ?? this,
      currentTarget: this,
    }
    const listeners = this.listeners.get(evt.type)
    if (listeners) {
      for (const listener of [...listeners]) {
        listener.call(this, evt)
      }
    }
    return true
  }

  click(): void {
    this.dispatchEvent({ type: "click" })
  }

  focus(): void {}

  select(): void {}

  getBoundingClientRect(): { left: number; top: number; right: number; bottom: number; width: number; height: number } {
    return { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 }
  }

  querySelectorAll(predicate: (el: MiniElement) => boolean): MiniElement[] {
    const out: MiniElement[] = []
    const walk = (node: MiniNode) => {
      if (node instanceof MiniElement) {
        if (predicate(node)) out.push(node)
        for (const child of node.childNodes) walk(child)
      }
    }
    walk(this)
    return out
  }
}

class MiniDocument {
  body = new MiniElement("body")
  documentElement = new MiniElement("html")

  createElement(tagName: string): MiniElement {
    return new MiniElement(tagName)
  }

  createElementNS(_ns: string, tagName: string): MiniElement {
    return new MiniElement(tagName)
  }

  createTextNode(text: string): MiniText {
    return new MiniText(text)
  }

  addEventListener(): void {}
  removeEventListener(): void {}
}

if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
}

const miniDocument = new MiniDocument()
;(globalThis as Record<string, unknown>).document = miniDocument
;(globalThis as Record<string, unknown>).HTMLElement = MiniElement
;(globalThis as Record<string, unknown>).Node = MiniNode

if (typeof (globalThis as Record<string, unknown>).window === "undefined") {
  ;(globalThis as Record<string, unknown>).window = {
    location: { search: "" },
    addEventListener: () => {},
    removeEventListener: () => {},
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    requestAnimationFrame: (cb: () => void) => setTimeout(cb, 0),
    cancelAnimationFrame: (id: ReturnType<typeof setTimeout>) => clearTimeout(id),
    confirm: () => true,
    matchMedia: () => ({ matches: false, addEventListener: () => {}, removeEventListener: () => {} }),
    getSelection: () => null,
  }
}
if (typeof (globalThis as Record<string, unknown>).ResizeObserver === "undefined") {
  ;(globalThis as Record<string, unknown>).ResizeObserver = class ResizeObserver {
    observe(): void {}
    unobserve(): void {}
    disconnect(): void {}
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

const { MockTransport, setBridgeTransport } = await import("../src/lib/transport.ts")
const { annotations, loadAnnotations } = await import("../src/annotations-state.ts")
const { collectionsSignal, itemsSignal, libraryError, libraryPhase, parseItem, vaultName } = await import("../src/library-data.ts")
const { applyLibraryDelta, refreshLibrary } = await import("../src/load-library.ts")
const { languagePref, t } = await import("../src/i18n.ts")
const {
  companionOpen,
  companionTab,
  deskFilterText,
  deskInspectorTab,
  deskYearFilter,
  selectedCollectionKey,
  selectedTags,
  studioFindOpen,
  syncStatus,
} = await import("../src/state.ts")
const { SyncStatusBlock } = await import("../src/components/Collections.tsx")
const { resolveBootGate } = await import("../src/app.tsx")
const { CompanionPane } = await import("../src/components/CompanionPane.tsx")
const { DeskInspector } = await import("../src/components/DeskInspector.tsx")
const { TopicDesk } = await import("../src/components/TopicDesk.tsx")
const { executeCreateHighlight } = await import("../src/components/PdfJsStage.tsx")
const { PdfView } = await import("../src/components/PdfView.tsx")

languagePref.value = "en"

function flushMicrotasks(): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, 10))
}

function makeRawItem(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    key: "ITEM0001",
    title: "Paper One",
    authors: ["Ada Lovelace"],
    year: 2025,
    venue: "NeurIPS",
    kind: "conferencePaper",
    doi: "10.1000/paper1",
    arxiv: null,
    abstract: "Original abstract",
    tags: [],
    collectionKeys: ["COL00001"],
    attachments: [],
    notes: [],
    recent: false,
    starred: false,
    readStatus: "inbox",
    trashedAt: null,
    ...overrides,
  }
}

function makeItem(overrides: Partial<LibraryItem> = {}): LibraryItem {
  return {
    key: "ITEM0001",
    title: "Paper One",
    authors: ["Ada Lovelace"],
    year: 2025,
    venue: "NeurIPS",
    kind: "conferencePaper",
    doi: "10.1000/paper1",
    arxiv: null,
    abstract: "Original abstract",
    tags: [],
    collectionKeys: ["COL00001"],
    attachments: [],
    notes: [],
    recent: false,
    starred: false,
    readStatus: "inbox",
    trashedAt: null,
    ...overrides,
  }
}

test("loadAnnotations ignores out-of-order responses and keeps only the latest attachment", async () => {
  const transport = new MockTransport()
  const pending = new Map<string, { id: number }>()
  transport.onRequest = (req) => {
    if (req.method === "annotations.list") {
      const key = (req.params as { attachmentKey: string }).attachmentKey
      pending.set(key, { id: req.id })
    }
  }
  setBridgeTransport(transport)
  annotations.value = []

  try {
    const reqA = loadAnnotations("ATT-A")
    const reqB = loadAnnotations("ATT-B")

    assert.ok(pending.has("ATT-A"))
    assert.ok(pending.has("ATT-B"))

    // Resolve B first, then A late
    transport.respond(pending.get("ATT-B")!.id, [
      { key: "ANN-B1", pageIndex: 0, text: "From B", rects: [[0, 0, 10, 10]] },
    ])
    await reqB
    assert.deepEqual(
      annotations.value.map((a) => a.key),
      ["ANN-B1"],
    )

    transport.respond(pending.get("ATT-A")!.id, [
      { key: "ANN-A1", pageIndex: 0, text: "Stale from A", rects: [[0, 0, 10, 10]] },
    ])
    await reqA
    assert.deepEqual(
      annotations.value.map((a) => a.key),
      ["ANN-B1"],
    )

    // Clearing with empty key invalidates in-flight request
    const reqC = loadAnnotations("ATT-C")
    await loadAnnotations("")
    assert.deepEqual(annotations.value, [])
    transport.respond(pending.get("ATT-C")!.id, [
      { key: "ANN-C1", pageIndex: 0, text: "Stale from C", rects: [[0, 0, 10, 10]] },
    ])
    await reqC
    assert.deepEqual(annotations.value, [])
  } finally {
    setBridgeTransport(null)
  }
})

test("refreshLibrary ignores out-of-order snapshots and snapshots superseded by applyLibraryDelta", async () => {
  const transport = new MockTransport()
  const pendingIds: number[] = []
  transport.onRequest = (req) => {
    if (req.method === "library.snapshot") {
      pendingIds.push(req.id)
    }
  }
  setBridgeTransport(transport)

  try {
    // 1. Out-of-order refreshLibrary responses
    const snap1 = refreshLibrary()
    const snap2 = refreshLibrary()
    assert.equal(pendingIds.length, 2)

    transport.respond(pendingIds[1], {
      vaultRoot: "/vault/newer",
      collections: [{ key: "COL2", name: "Newer", parentKey: null }],
      items: [makeRawItem({ key: "ITEM-NEW", title: "Newer Snapshot Item" })],
    })
    await snap2
    assert.equal(itemsSignal.value[0]?.key, "ITEM-NEW")
    assert.equal(vaultName.value, "newer")
    assert.equal(libraryPhase.value, "ready")

    // Older snapshot resolves late -> must be ignored
    transport.respond(pendingIds[0], {
      vaultRoot: "/vault/older",
      collections: [{ key: "COL1", name: "Older", parentKey: null }],
      items: [makeRawItem({ key: "ITEM-OLD", title: "Stale Snapshot Item" })],
    })
    await snap1
    assert.equal(itemsSignal.value[0]?.key, "ITEM-NEW")
    assert.equal(vaultName.value, "newer")

    // 2. Snapshot superseded by applyLibraryDelta
    const snap3 = refreshLibrary()
    assert.equal(pendingIds.length, 3)

    const applied = applyLibraryDelta({
      upsertItems: [makeRawItem({ key: "ITEM-NEW", title: "Updated via Local Delta" })],
    })
    assert.equal(applied, true)
    assert.equal(itemsSignal.value[0]?.title, "Updated via Local Delta")

    // In-flight snapshot started before delta resolves late -> must be ignored
    transport.respond(pendingIds[2], {
      vaultRoot: "/vault/stale",
      collections: [],
      items: [makeRawItem({ key: "ITEM-NEW", title: "Pre-Delta Stale Title" })],
    })
    await snap3
    assert.equal(itemsSignal.value[0]?.title, "Updated via Local Delta")

    // 3. Failed older snapshot superseded by applyLibraryDelta must not overwrite phase or libraryError
    const snap4 = refreshLibrary()
    assert.equal(pendingIds.length, 4)
    applyLibraryDelta({
      upsertItems: [makeRawItem({ key: "ITEM-NEW", title: "Delta Beats Stale Error" })],
    })
    transport.fail(pendingIds[3], { message: "Late timeout", category: "timeout" })
    await snap4
    assert.equal(libraryPhase.value, "ready")
    assert.equal(libraryError.value, null)
    assert.equal(itemsSignal.value[0]?.title, "Delta Beats Stale Error")
  } finally {
    setBridgeTransport(null)
  }
})

test("refreshLibrary sets error phase on non-vault BridgeCallError while preserving loaded items, and unconfigured only on vault error", async () => {
  const transport = new MockTransport()
  let nextError: { message: string; category?: string } | null = null
  transport.onRequest = (req) => {
    if (req.method === "library.snapshot") {
      if (nextError) {
        transport.fail(req.id, nextError)
      } else {
        transport.respond(req.id, {
          vaultRoot: "/Users/test/ResearchVault",
          collections: [{ key: "COL00001", name: "Core", parentKey: null }],
          items: [makeRawItem({ key: "ITEM0001", title: "Loaded Paper" })],
        })
      }
    }
  }
  setBridgeTransport(transport)

  try {
    // Load initial snapshot -> ready
    nextError = null
    await refreshLibrary()
    assert.equal(libraryPhase.value, "ready")
    assert.equal(libraryError.value, null)
    assert.equal(itemsSignal.value.length, 1)
    assert.equal(collectionsSignal.value.length, 1)
    assert.equal(vaultName.value, "ResearchVault")

    // Transient non-vault bridge error -> error phase, items/collections/vaultName preserved
    nextError = { message: "IPC request timed out", category: "timeout" }
    await refreshLibrary()
    assert.equal(libraryPhase.value, "error")
    assert.equal(libraryError.value, "IPC request timed out")
    assert.equal(itemsSignal.value.length, 1)
    assert.equal(itemsSignal.value[0]?.title, "Loaded Paper")
    assert.equal(collectionsSignal.value.length, 1)
    assert.equal(vaultName.value, "ResearchVault")

    // Recovery on next successful refresh -> ready, libraryError cleared
    nextError = null
    await refreshLibrary()
    assert.equal(libraryPhase.value, "ready")
    assert.equal(libraryError.value, null)

    // Vault error -> unconfigured, items/collections cleared
    nextError = { message: "Vault not configured", category: "vault" }
    await refreshLibrary()
    assert.equal(libraryPhase.value, "unconfigured")
    assert.equal(libraryError.value, null)
    assert.deepEqual(itemsSignal.value, [])
    assert.deepEqual(collectionsSignal.value, [])
    assert.equal(vaultName.value, "")
  } finally {
    setBridgeTransport(null)
  }
})

test("SyncStatusBlock renders transient error label instead of sampleData/libraryNotConnected and resolveBootGate routes error to main", () => {
  assert.equal(resolveBootGate("loading", false), "boot")
  assert.equal(resolveBootGate("unconfigured", false), "onboarding")
  assert.equal(resolveBootGate("error", false), "main")
  assert.equal(resolveBootGate("ready", false), "main")
  assert.equal(resolveBootGate("error", true), "onboarding")

  const container = miniDocument.createElement("div")
  vaultName.value = "MyVault"
  libraryError.value = "Snapshot timed out"
  syncStatus.value = { state: "idle", pending: 0, conflicts: 0, lastSyncedAt: Date.now() }

  render(h(SyncStatusBlock, { phase: "error", count: 5, version: null }), container as unknown as Element)
  const text = container.textContent
  assert.ok(text.includes("MyVault"))
  assert.ok(text.includes("Snapshot timed out"))
  assert.ok(!text.includes(t("sampleData")))
  assert.ok(!text.includes(t("libraryNotConnected")))

  const dots = container.querySelectorAll((el) => el.className.includes("sync-dot"))
  assert.equal(dots.length, 1)
  assert.ok(dots[0].className.includes("bad"))

  const errorSub = container.querySelectorAll(
    (el) => el.className.includes("sync-sub") && el.getAttribute("title") === "Snapshot timed out",
  )
  assert.equal(errorSub.length, 1)

  render(null, container as unknown as Element)
})

test("SyncStatusBlock Retry button calls refreshLibrary, disables while pending, and clears error on recovery", async () => {
  const transport = new MockTransport()
  const pendingIds: number[] = []
  transport.onRequest = (req) => {
    if (req.method === "library.snapshot") {
      pendingIds.push(req.id)
    }
  }
  setBridgeTransport(transport)

  const container = miniDocument.createElement("div")
  vaultName.value = "MyVault"
  libraryPhase.value = "error"
  libraryError.value = "Bridge snapshot failed"
  syncStatus.value = { state: "idle", pending: 0, conflicts: 0, lastSyncedAt: Date.now() }

  try {
    render(h(SyncStatusBlock, { phase: "error", count: 0, version: null }), container as unknown as Element)
    const retryButtons = container.querySelectorAll(
      (el) => el.tagName === "BUTTON" && el.className.includes("sync-link") && el.textContent === t("retry"),
    )
    assert.equal(retryButtons.length, 1)
    assert.equal(retryButtons[0].disabled, false)

    retryButtons[0].click()
    await flushMicrotasks()
    assert.equal(pendingIds.length, 1)
    assert.equal(retryButtons[0].disabled, true)
    assert.equal(retryButtons[0].textContent, t("retrying"))

    transport.respond(pendingIds[0], {
      vaultRoot: "/Users/test/MyVault",
      collections: [],
      items: [makeRawItem({ key: "ITEM-REC1", title: "Recovered Paper" })],
    })
    await flushMicrotasks()

    assert.equal(libraryPhase.value, "ready")
    assert.equal(libraryError.value, null)

    render(h(SyncStatusBlock, { phase: libraryPhase.value, count: itemsSignal.value.length, version: null }), container as unknown as Element)
    const retryAfter = container.querySelectorAll(
      (el) => el.tagName === "BUTTON" && el.className.includes("sync-link"),
    )
    assert.equal(retryAfter.length, 0)
  } finally {
    render(null, container as unknown as Element)
    setBridgeTransport(null)
  }
})

test("TopicDesk in error phase with zero items renders role=alert with libraryError and Retry calls library.snapshot", async () => {
  const transport = new MockTransport()
  const pendingIds: number[] = []
  transport.onRequest = (req) => {
    if (req.method === "library.snapshot") {
      pendingIds.push(req.id)
    }
  }
  setBridgeTransport(transport)

  const container = miniDocument.createElement("div")
  collectionsSignal.value = []
  itemsSignal.value = []
  selectedCollectionKey.value = "all"
  selectedTags.value = []
  deskFilterText.value = ""
  deskYearFilter.value = null
  libraryPhase.value = "error"
  libraryError.value = "SQLite database is locked"

  try {
    render(h(TopicDesk, {}), container as unknown as Element)
    await flushMicrotasks()

    const alerts = container.querySelectorAll((el) => el.getAttribute("role") === "alert")
    assert.equal(alerts.length, 1)
    assert.ok(alerts[0].className.includes("desk-empty-error"))
    assert.ok(alerts[0].textContent.includes(t("libraryLoadFailed")))
    assert.ok(alerts[0].textContent.includes("SQLite database is locked"))
    assert.ok(!container.textContent.includes(t("noMatchingItems")))

    const retryButtons = alerts[0].querySelectorAll((el) => el.tagName === "BUTTON")
    assert.equal(retryButtons.length, 1)
    assert.equal(retryButtons[0].textContent, t("retry"))
    assert.equal(retryButtons[0].disabled, false)

    retryButtons[0].click()
    await flushMicrotasks()
    assert.equal(pendingIds.length, 1)
    assert.equal(retryButtons[0].disabled, true)
    assert.equal(retryButtons[0].textContent, t("retrying"))

    transport.respond(pendingIds[0], {
      vaultRoot: "/Users/test/MyVault",
      collections: [],
      items: [makeRawItem({ key: "ITEM-OK1", title: "Loaded After Retry" })],
    })
    await flushMicrotasks()

    assert.equal(libraryPhase.value, "ready")
    assert.equal(libraryError.value, null)
    const alertsAfter = container.querySelectorAll((el) => el.getAttribute("role") === "alert")
    assert.equal(alertsAfter.length, 0)
    assert.ok(container.textContent.includes("Loaded After Retry"))
  } finally {
    render(null, container as unknown as Element)
    setBridgeTransport(null)
  }
})

test("TopicDesk in error phase with preserved items renders non-blocking alert banner while keeping papers and filter empty state", async () => {
  const transport = new MockTransport()
  const pendingIds: number[] = []
  transport.onRequest = (req) => {
    if (req.method === "library.snapshot") {
      pendingIds.push(req.id)
    }
  }
  setBridgeTransport(transport)

  const container = miniDocument.createElement("div")
  collectionsSignal.value = []
  const cachedItem = parseItem(makeRawItem({ key: "ITEM-CACHED1", title: "Cached Paper Title", tags: ["systems"] }))
  assert.ok(cachedItem)
  itemsSignal.value = [cachedItem]
  selectedCollectionKey.value = "all"
  selectedTags.value = []
  deskFilterText.value = ""
  deskYearFilter.value = null
  libraryPhase.value = "error"
  libraryError.value = "IPC request timed out"

  try {
    render(h(TopicDesk, {}), container as unknown as Element)
    await flushMicrotasks()

    const banners = container.querySelectorAll(
      (el) => el.getAttribute("role") === "alert" && el.className.includes("desk-error-banner"),
    )
    assert.equal(banners.length, 1)
    assert.ok(banners[0].textContent.includes(t("libraryLoadFailed")))
    assert.ok(banners[0].textContent.includes("IPC request timed out"))
    assert.ok(container.textContent.includes("Cached Paper Title"))

    // Active tag filter producing zero filteredItems keeps the top error banner and shows normal empty filter state
    selectedTags.value = ["nonexistent-tag"]
    await flushMicrotasks()
    const bannersFiltered = container.querySelectorAll(
      (el) => el.getAttribute("role") === "alert" && el.className.includes("desk-error-banner"),
    )
    assert.equal(bannersFiltered.length, 1)
    assert.ok(container.textContent.includes(t("noMatchingItems")))

    const retryButtons = bannersFiltered[0].querySelectorAll((el) => el.tagName === "BUTTON")
    assert.equal(retryButtons.length, 1)
    retryButtons[0].click()
    await flushMicrotasks()
    assert.equal(pendingIds.length, 1)

    transport.respond(pendingIds[0], {
      vaultRoot: "/Users/test/MyVault",
      collections: [],
      items: [makeRawItem({ key: "ITEM-CACHED1", title: "Cached Paper Title" })],
    })
    await flushMicrotasks()
    assert.equal(libraryPhase.value, "ready")
    assert.equal(container.querySelectorAll((el) => el.getAttribute("role") === "alert").length, 0)
  } finally {
    selectedTags.value = []
    render(null, container as unknown as Element)
    setBridgeTransport(null)
  }
})

test("CompanionPane applies applied.delta and ignores stale metadata preview responses after item switch", async () => {
  const transport = new MockTransport()
  const pending = new Map<string, { id: number; apply: boolean }>()
  transport.onRequest = (req) => {
    if (req.method === "items.refreshMetadata") {
      const params = req.params as { itemKey: string; apply: boolean }
      pending.set(`${params.itemKey}:${params.apply ? "apply" : "check"}`, {
        id: req.id,
        apply: params.apply,
      })
    }
  }
  setBridgeTransport(transport)

  const itemA = makeItem({ key: "ITEM-A", title: "Paper A" })
  const itemB = makeItem({ key: "ITEM-B", title: "Paper B" })
  itemsSignal.value = [itemA, itemB]
  collectionsSignal.value = [{ key: "COL00001", name: "Core", parentKey: null } as Collection]
  companionOpen.value = true
  companionTab.value = "overview"

  const container = miniDocument.createElement("div")
  try {
    render(
      h(CompanionPane, {
        item: itemA,
        attachmentKey: null,
        onJumpPage: () => {},
        onFocusAnnotation: () => {},
      }),
      container as unknown as Element,
    )

    // Click the refresh metadata button for Paper A
    const refreshBtn = container.querySelectorAll(
      (el) => el.tagName === "BUTTON" && el.textContent.includes(t("refreshPublishedMeta")),
    )[0]
    assert.ok(refreshBtn, "Expected refresh metadata button in CompanionPane")
    refreshBtn.click()
    await flushMicrotasks()
    assert.ok(pending.has("ITEM-A:check"))

    // Switch to Paper B before Paper A's lookup finishes
    render(
      h(CompanionPane, {
        item: itemB,
        attachmentKey: null,
        onJumpPage: () => {},
        onFocusAnnotation: () => {},
      }),
      container as unknown as Element,
    )
    await flushMicrotasks()

    // Resolve Paper A's lookup late -> must be ignored on Paper B
    transport.respond(pending.get("ITEM-A:check")!.id, {
      source: "Crossref",
      changes: [{ field: "title", oldValue: "Paper A", newValue: "Published Paper A" }],
    })
    await flushMicrotasks()

    assert.equal(container.querySelectorAll((el) => el.className.includes("icp-refresh-preview")).length, 0)
    assert.equal(container.querySelectorAll((el) => el.className.includes("icp-refresh-note")).length, 0)

    // Now check and apply metadata on Paper B -> delta should update itemsSignal immediately
    const refreshBtnB = container.querySelectorAll(
      (el) => el.tagName === "BUTTON" && el.textContent.includes(t("refreshPublishedMeta")),
    )[0]
    refreshBtnB.click()
    await flushMicrotasks()
    assert.ok(pending.has("ITEM-B:check"))

    transport.respond(pending.get("ITEM-B:check")!.id, {
      source: "Crossref",
      changes: [{ field: "title", oldValue: "Paper B", newValue: "Published Paper B" }],
    })
    await flushMicrotasks()

    const applyBtn = container.querySelectorAll(
      (el) => el.tagName === "BUTTON" && el.textContent.includes(t("refreshMetaApply")),
    )[0]
    assert.ok(applyBtn, "Expected Apply button for Paper B preview")
    applyBtn.click()
    await flushMicrotasks()
    assert.ok(pending.has("ITEM-B:apply"))

    transport.respond(pending.get("ITEM-B:apply")!.id, {
      delta: {
        upsertItems: [makeRawItem({ key: "ITEM-B", title: "Published Paper B", venue: "ICML" })],
      },
    })
    await flushMicrotasks()

    const updatedB = itemsSignal.value.find((entry) => entry.key === "ITEM-B")
    assert.equal(updatedB?.title, "Published Paper B")
    assert.equal(updatedB?.venue, "ICML")
  } finally {
    render(null, container as unknown as Element)
    setBridgeTransport(null)
  }
})

test("DeskInspector ignores stale metadata preview responses after switching selected item", async () => {
  const transport = new MockTransport()
  const pending = new Map<string, number>()
  transport.onRequest = (req) => {
    if (req.method === "items.refreshMetadata") {
      const params = req.params as { itemKey: string; apply: boolean }
      pending.set(`${params.itemKey}:${params.apply ? "apply" : "check"}`, req.id)
    }
  }
  setBridgeTransport(transport)

  const itemA = makeItem({ key: "ITEM-A", title: "Desk Paper A", abstract: "" })
  const itemB = makeItem({ key: "ITEM-B", title: "Desk Paper B", abstract: "" })
  deskInspectorTab.value = "abstract"

  const container = miniDocument.createElement("div")
  try {
    render(h(DeskInspector, { item: itemA }), container as unknown as Element)

    const refreshBtn = container.querySelectorAll(
      (el) => el.tagName === "BUTTON" && el.textContent.includes(t("refreshPublishedMeta")),
    )[0]
    assert.ok(refreshBtn, "Expected refresh metadata button in DeskInspector")
    refreshBtn.click()
    await flushMicrotasks()
    assert.ok(pending.has("ITEM-A:check"))

    // Switch selected item to Paper B before Paper A resolves
    render(h(DeskInspector, { item: itemB }), container as unknown as Element)
    await flushMicrotasks()

    // Late response for Paper A must not appear in Paper B's inspector
    transport.respond(pending.get("ITEM-A:check")!, {
      source: "Crossref",
      changes: [{ field: "venue", oldValue: "", newValue: "ICLR 2026" }],
    })
    await flushMicrotasks()

    assert.equal(container.querySelectorAll((el) => el.className.includes("icp-refresh-preview")).length, 0)
    assert.equal(container.querySelectorAll((el) => el.className.includes("icp-refresh-note")).length, 0)
  } finally {
    render(null, container as unknown as Element)
    setBridgeTransport(null)
  }
})

test("PdfJsStage executeCreateHighlight clears selection immediately after optimistic insertion and notifies on null or error", async () => {
  const pendingSelection = {
    pageNum: 2,
    text: "Key theorem statement",
    rects: [[10, 20, 100, 40] as [number, number, number, number]],
    pageHeight: 792,
    toolbarX: 50,
    toolbarY: 100,
  }

  // Case 1: createAnnotation resolves to null -> selection cleared immediately, notify error when resolved
  {
    let clearedDomSelection = false
    let clearedPending = false
    let selectedRectCalled = false
    const toasts: string[] = []
    let resolveCreate: ((value: null) => void) | null = null

    const promise = executeCreateHighlight({
      attachmentKey: "ATT-1",
      parentItemKey: "ITEM-1",
      color: "#ffd400",
      pendingSelection,
      onSelectRect: () => {
        selectedRectCalled = true
      },
      create: () =>
        new Promise((resolve) => {
          resolveCreate = resolve
        }),
      notifyError: (msg) => toasts.push(msg),
      clearSelection: () => {
        clearedDomSelection = true
      },
      clearPendingSelection: () => {
        clearedPending = true
      },
    })

    // Immediately cleared before RPC resolves
    assert.equal(clearedDomSelection, true)
    assert.equal(clearedPending, true)
    assert.equal(selectedRectCalled, true)
    assert.deepEqual(toasts, [])

    resolveCreate!(null)
    const result = await promise
    assert.equal(result, null)
    assert.deepEqual(toasts, [t("operationFailed")])
  }

  // Case 2: createAnnotation rejects -> selection cleared immediately, notify error message
  {
    let clearedDomSelection = false
    let clearedPending = false
    const toasts: string[] = []

    const result = await executeCreateHighlight({
      attachmentKey: "ATT-1",
      parentItemKey: "ITEM-1",
      color: "#ffd400",
      pendingSelection,
      create: async () => {
        throw new Error("Bridge write failed")
      },
      notifyError: (msg) => toasts.push(msg),
      clearSelection: () => {
        clearedDomSelection = true
      },
      clearPendingSelection: () => {
        clearedPending = true
      },
    })

    assert.equal(result, null)
    assert.equal(clearedDomSelection, true)
    assert.equal(clearedPending, true)
    assert.deepEqual(toasts, ["Bridge write failed"])
  }

  // Case 3: createAnnotation succeeds -> cleared immediately, no error toast
  {
    let clearedDomSelection = false
    let clearedPending = false
    let selectedRectCalled = false
    const toasts: string[] = []
    const savedAnnotation = {
      key: "ANN-1",
      type: "highlight",
      color: "#ffd400",
      pageIndex: 1,
      rects: [[10, 20, 100, 40]],
      text: "Key theorem statement",
      comment: "",
      pageLabel: "2",
      syncState: "dirty",
      updatedAt: 123,
      sortIndex: "00001|000000|00000",
    }

    const result = await executeCreateHighlight({
      attachmentKey: "ATT-1",
      parentItemKey: "ITEM-1",
      color: "#ffd400",
      pendingSelection,
      onSelectRect: () => {
        selectedRectCalled = true
      },
      create: async () => savedAnnotation,
      notifyError: (msg) => toasts.push(msg),
      clearSelection: () => {
        clearedDomSelection = true
      },
      clearPendingSelection: () => {
        clearedPending = true
      },
    })

    assert.deepEqual(result, savedAnnotation)
    assert.equal(clearedDomSelection, true)
    assert.equal(clearedPending, true)
    assert.equal(selectedRectCalled, true)
    assert.deepEqual(toasts, [])
  }
})

function makePdfItem(itemKey: string, attachmentKey: string): LibraryItem {
  return makeItem({
    key: itemKey,
    title: `Paper ${itemKey}`,
    attachments: [
      {
        key: attachmentKey,
        title: `${attachmentKey}.pdf`,
        filename: `${attachmentKey}.pdf`,
        contentType: "application/pdf",
        linkMode: "imported_file",
        localState: "present",
        remoteBackend: null,
        url: null,
        sizeBytes: 2048,
        pageCount: 10,
        annotationCount: 0,
      },
    ],
  })
}

function waitMs(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

function getFindInput(container: MiniElement): MiniElement {
  const inputs = container.querySelectorAll((el) => el.tagName === "INPUT")
  assert.ok(inputs.length >= 1, "Expected find input element")
  return inputs[0]
}

function getFindCountText(container: MiniElement): string {
  const counts = container.querySelectorAll((el) => el.className.includes("pdf-find-count"))
  assert.equal(counts.length, 1, "Expected single .pdf-find-count element")
  return counts[0].textContent
}

function getButtonByLabel(container: MiniElement, label: string): MiniElement {
  const buttons = container.querySelectorAll((el) => el.tagName === "BUTTON" && el.getAttribute("aria-label") === label)
  assert.equal(buttons.length, 1, `Expected single button with aria-label="${label}"`)
  return buttons[0]
}

function typeFindQuery(input: MiniElement, value: string): void {
  input.value = value
  input.dispatchEvent({ type: "input", target: input, currentTarget: input })
}

test("PdfView native find ignores out-of-order pdf.find responses and late responses after clearing query", async () => {
  const transport = new MockTransport()
  const findRequests: Array<{ id: number; query: string }> = []
  transport.onRequest = (req) => {
    if (req.method === "pdf.open") {
      transport.respond(req.id, { status: "ready", pageCount: 10, currentPage: 1 })
    } else if (req.method === "pdf.find") {
      findRequests.push({ id: req.id, query: (req.params as { query: string }).query })
    } else if (req.method === "annotations.list" || req.method === "pdf.outline") {
      transport.respond(req.id, [])
    } else if (
      req.method === "pdf.layout" ||
      req.method === "pdf.setHighlightStyle" ||
      req.method === "pdf.syncAnnotations" ||
      req.method === "pdf.clearFind" ||
      req.method === "pdf.close"
    ) {
      transport.respond(req.id, { ok: true })
    }
  }
  setBridgeTransport(transport)
  studioFindOpen.value = false

  const container = miniDocument.createElement("div")
  try {
    render(h(PdfView, { item: makePdfItem("ITEM-PDF1", "ATT-PDF1") }), container as unknown as Element)
    await flushMicrotasks()

    studioFindOpen.value = true
    await flushMicrotasks()

    const input = getFindInput(container)
    typeFindQuery(input, "alpha")
    await waitMs(170)
    assert.equal(findRequests.length, 1)
    assert.equal(findRequests[0].query, "alpha")

    typeFindQuery(input, "beta")
    await waitMs(170)
    assert.equal(findRequests.length, 2)
    assert.equal(findRequests[1].query, "beta")

    // Newer query resolves first -> updates count
    transport.respond(findRequests[1].id, { query: "beta", total: 4, current: 1, page: 2 })
    await flushMicrotasks()
    assert.equal(getFindCountText(container), "1 / 4")

    // Older query resolves late -> must be ignored
    transport.respond(findRequests[0].id, { query: "alpha", total: 9, current: 3, page: 7 })
    await flushMicrotasks()
    assert.equal(getFindCountText(container), "1 / 4")

    // Clearing query invalidates an in-flight search
    typeFindQuery(input, "gamma")
    await waitMs(170)
    assert.equal(findRequests.length, 3)
    assert.equal(findRequests[2].query, "gamma")

    typeFindQuery(input, "")
    await flushMicrotasks()
    assert.equal(getFindCountText(container), "")

    transport.respond(findRequests[2].id, { query: "gamma", total: 5, current: 2, page: 3 })
    await flushMicrotasks()
    assert.equal(getFindCountText(container), "")
  } finally {
    studioFindOpen.value = false
    render(null, container as unknown as Element)
    setBridgeTransport(null)
  }
})

test("PdfView native stepFind ignores out-of-order pdf.findNext and pdf.findPrevious responses", async () => {
  const transport = new MockTransport()
  const stepRequests: Array<{ id: number; method: string }> = []
  transport.onRequest = (req) => {
    if (req.method === "pdf.open") {
      transport.respond(req.id, { status: "ready", pageCount: 10, currentPage: 1 })
    } else if (req.method === "pdf.find") {
      const q = (req.params as { query: string }).query
      transport.respond(req.id, { query: q, total: 5, current: 1, page: 1 })
    } else if (req.method === "pdf.findNext" || req.method === "pdf.findPrevious") {
      stepRequests.push({ id: req.id, method: req.method })
    } else if (req.method === "annotations.list" || req.method === "pdf.outline") {
      transport.respond(req.id, [])
    } else if (
      req.method === "pdf.layout" ||
      req.method === "pdf.setHighlightStyle" ||
      req.method === "pdf.syncAnnotations" ||
      req.method === "pdf.clearFind" ||
      req.method === "pdf.close"
    ) {
      transport.respond(req.id, { ok: true })
    }
  }
  setBridgeTransport(transport)
  studioFindOpen.value = false

  const container = miniDocument.createElement("div")
  try {
    render(h(PdfView, { item: makePdfItem("ITEM-STEP", "ATT-STEP") }), container as unknown as Element)
    await flushMicrotasks()

    studioFindOpen.value = true
    await flushMicrotasks()

    const input = getFindInput(container)
    typeFindQuery(input, "theorem")
    await waitMs(170)
    await flushMicrotasks()
    assert.equal(getFindCountText(container), "1 / 5")

    const nextBtn = getButtonByLabel(container, t("findNext"))
    const prevBtn = getButtonByLabel(container, t("findPrev"))

    // Rapidly trigger two findNext calls
    nextBtn.click()
    nextBtn.click()
    await flushMicrotasks()
    assert.equal(stepRequests.length, 2)
    assert.equal(stepRequests[0].method, "pdf.findNext")
    assert.equal(stepRequests[1].method, "pdf.findNext")

    // Second step resolves first -> count becomes 3 / 5
    transport.respond(stepRequests[1].id, { query: "theorem", total: 5, current: 3, page: 4 })
    await flushMicrotasks()
    assert.equal(getFindCountText(container), "3 / 5")

    // First step resolves late -> must be ignored
    transport.respond(stepRequests[0].id, { query: "theorem", total: 5, current: 2, page: 2 })
    await flushMicrotasks()
    assert.equal(getFindCountText(container), "3 / 5")

    // Rapidly trigger prev then next; next resolves first, prev resolves late -> must be ignored
    prevBtn.click()
    nextBtn.click()
    await flushMicrotasks()
    assert.equal(stepRequests.length, 4)
    assert.equal(stepRequests[2].method, "pdf.findPrevious")
    assert.equal(stepRequests[3].method, "pdf.findNext")

    transport.respond(stepRequests[3].id, { query: "theorem", total: 5, current: 4, page: 6 })
    await flushMicrotasks()
    assert.equal(getFindCountText(container), "4 / 5")

    transport.respond(stepRequests[2].id, { query: "theorem", total: 5, current: 2, page: 2 })
    await flushMicrotasks()
    assert.equal(getFindCountText(container), "4 / 5")
  } finally {
    studioFindOpen.value = false
    render(null, container as unknown as Element)
    setBridgeTransport(null)
  }
})

test("PdfView native find ignores in-flight responses after closeFind or external studioFindOpen toggle", async () => {
  const transport = new MockTransport()
  const findRequests: Array<{ id: number; query: string }> = []
  transport.onRequest = (req) => {
    if (req.method === "pdf.open") {
      transport.respond(req.id, { status: "ready", pageCount: 10, currentPage: 1 })
    } else if (req.method === "pdf.find") {
      findRequests.push({ id: req.id, query: (req.params as { query: string }).query })
    } else if (req.method === "annotations.list" || req.method === "pdf.outline") {
      transport.respond(req.id, [])
    } else if (
      req.method === "pdf.layout" ||
      req.method === "pdf.setHighlightStyle" ||
      req.method === "pdf.syncAnnotations" ||
      req.method === "pdf.clearFind" ||
      req.method === "pdf.close"
    ) {
      transport.respond(req.id, { ok: true })
    }
  }
  setBridgeTransport(transport)
  studioFindOpen.value = false

  const container = miniDocument.createElement("div")
  try {
    render(h(PdfView, { item: makePdfItem("ITEM-CLOSE", "ATT-CLOSE") }), container as unknown as Element)
    await flushMicrotasks()

    // 1. Close via closeFind button while pdf.find is pending
    studioFindOpen.value = true
    await flushMicrotasks()
    typeFindQuery(getFindInput(container), "alpha")
    await waitMs(170)
    assert.equal(findRequests.length, 1)

    const closeBtn = getButtonByLabel(container, t("findClose"))
    closeBtn.click()
    await flushMicrotasks()
    assert.equal(studioFindOpen.value, false)

    // Late response resolves after closeFind -> must be ignored
    transport.respond(findRequests[0].id, { query: "alpha", total: 6, current: 2, page: 3 })
    await flushMicrotasks()

    // Reopen find -> state must still be clean (Next disabled, empty count)
    studioFindOpen.value = true
    await flushMicrotasks()
    assert.equal(getFindCountText(container), "")
    assert.equal(getButtonByLabel(container, t("findNext")).disabled, true)

    // 2. Close externally via studioFindOpen.value = false (as in Reader.tsx) while pdf.find is pending
    typeFindQuery(getFindInput(container), "beta")
    await waitMs(170)
    assert.equal(findRequests.length, 2)

    studioFindOpen.value = false
    await flushMicrotasks()

    // Late response resolves after external close -> must be ignored
    transport.respond(findRequests[1].id, { query: "beta", total: 7, current: 4, page: 5 })
    await flushMicrotasks()

    // Reopen find immediately (before new debounce fires) -> stale "4 / 7" must not appear
    studioFindOpen.value = true
    await flushMicrotasks()
    assert.equal(getFindCountText(container), t("findNoMatches"))
    assert.equal(getButtonByLabel(container, t("findNext")).disabled, true)
  } finally {
    studioFindOpen.value = false
    render(null, container as unknown as Element)
    setBridgeTransport(null)
  }
})

test("PdfView native find ignores in-flight responses after switching attachment?.key mid-search", async () => {
  const transport = new MockTransport()
  const findRequests: Array<{ id: number; query: string }> = []
  transport.onRequest = (req) => {
    if (req.method === "pdf.open") {
      transport.respond(req.id, { status: "ready", pageCount: 10, currentPage: 1 })
    } else if (req.method === "pdf.find") {
      findRequests.push({ id: req.id, query: (req.params as { query: string }).query })
    } else if (req.method === "annotations.list" || req.method === "pdf.outline") {
      transport.respond(req.id, [])
    } else if (
      req.method === "pdf.layout" ||
      req.method === "pdf.setHighlightStyle" ||
      req.method === "pdf.syncAnnotations" ||
      req.method === "pdf.clearFind" ||
      req.method === "pdf.close"
    ) {
      transport.respond(req.id, { ok: true })
    }
  }
  setBridgeTransport(transport)
  studioFindOpen.value = false

  const itemA = makePdfItem("ITEM-A", "ATT-A")
  const itemB = makePdfItem("ITEM-B", "ATT-B")
  const container = miniDocument.createElement("div")
  try {
    render(h(PdfView, { item: itemA }), container as unknown as Element)
    await flushMicrotasks()

    studioFindOpen.value = true
    await flushMicrotasks()

    typeFindQuery(getFindInput(container), "matrix")
    await waitMs(170)
    assert.equal(findRequests.length, 1)

    // Switch attachment while pdf.find for ATT-A is still in-flight
    render(h(PdfView, { item: itemB }), container as unknown as Element)
    await flushMicrotasks()
    assert.equal(studioFindOpen.value, false)

    // Late response from ATT-A resolves -> must be ignored
    transport.respond(findRequests[0].id, { query: "matrix", total: 8, current: 3, page: 5 })
    await flushMicrotasks()

    // Open find on ATT-B -> stale result from ATT-A must not appear
    studioFindOpen.value = true
    await flushMicrotasks()
    assert.equal(getFindCountText(container), "")
    assert.equal(getButtonByLabel(container, t("findNext")).disabled, true)
  } finally {
    studioFindOpen.value = false
    render(null, container as unknown as Element)
    setBridgeTransport(null)
  }
})
