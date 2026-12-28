import assert from "node:assert/strict"
import test from "node:test"
import { h, render } from "preact"
import type { LibraryItem } from "../src/types.ts"

// ── Minimal DOM environment with bubbling, activeElement, and document/window listeners ──

type EventListenerFn = (ev: unknown) => void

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
  get nextSibling(): MiniNode | null {
    if (!this.parentNode) return null
    const idx = this.parentNode.childNodes.indexOf(this)
    return idx >= 0 ? (this.parentNode.childNodes[idx + 1] ?? null) : null
  }
  get textContent(): string {
    if (this instanceof MiniText) return this.data
    return this.childNodes.map((n) => n.textContent).join("")
  }
}

class MiniText extends MiniNode {
  data: string
  constructor(data: string) {
    super(3)
    this.data = data
  }
}

class MiniElement extends MiniNode {
  localName: string
  attrs = new Map<string, string>()
  listeners = new Map<string, Set<EventListenerFn>>()
  style: Record<string, unknown> = {
    setProperty: (k: string, v: string) => {
      this.style[k] = v
    },
    removeProperty: (k: string) => {
      delete this.style[k]
    },
  }
  className = ""
  id = ""
  type = ""
  value = ""
  disabled = false
  inert = false
  isContentEditable = false
  private _tabIndex: number | undefined = undefined
  onclick: unknown = null
  onsubmit: unknown = null
  onkeydown: unknown = null
  onfocus: unknown = null
  onblur: unknown = null

  constructor(tag: string) {
    super(1)
    this.localName = tag.toLowerCase()
  }

  get tagName(): string {
    return this.localName.toUpperCase()
  }

  get tabIndex(): number {
    if (this._tabIndex !== undefined) return this._tabIndex
    const attr = this.attrs.get("tabindex")
    if (attr !== null && attr !== undefined) {
      const parsed = Number.parseInt(attr, 10)
      return Number.isNaN(parsed) ? -1 : parsed
    }
    const tag = this.tagName
    if (tag === "BUTTON" || tag === "INPUT" || tag === "SELECT" || tag === "TEXTAREA") return 0
    return -1
  }

  set tabIndex(v: number) {
    this._tabIndex = v
    this.attrs.set("tabindex", String(v))
  }

  get isConnected(): boolean {
    let cur: MiniNode | null = this
    while (cur) {
      if (cur === docBody || cur === docElement) return true
      cur = cur.parentNode
    }
    return false
  }

  get children(): MiniElement[] {
    return this.childNodes.filter((n): n is MiniElement => n instanceof MiniElement)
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
      if (activeEl && (activeEl === (node as unknown) || (node instanceof MiniElement && node.contains(activeEl)))) {
        activeEl = docBody
      }
    }
    return node
  }

  contains(target: unknown): boolean {
    if (target === this) return true
    for (const child of this.childNodes) {
      if (child === target) return true
      if (child instanceof MiniElement && child.contains(target)) return true
    }
    return false
  }

  setAttribute(name: string, value: string): void {
    const key = name.toLowerCase()
    this.attrs.set(key, String(value))
    if (key === "class") this.className = String(value)
    if (key === "id") this.id = String(value)
    if (key === "disabled") this.disabled = true
    if (key === "inert") this.inert = true
  }

  removeAttribute(name: string): void {
    const key = name.toLowerCase()
    this.attrs.delete(key)
    if (key === "class") this.className = ""
    if (key === "disabled") this.disabled = false
    if (key === "inert") this.inert = false
  }

  getAttribute(name: string): string | null {
    const key = name.toLowerCase()
    if (key === "class") return this.className || null
    if (key === "id") return this.id || null
    return this.attrs.get(key) ?? null
  }

  hasAttribute(name: string): boolean {
    const key = name.toLowerCase()
    if (key === "disabled") return this.disabled || this.attrs.has("disabled")
    if (key === "inert") return this.inert || this.attrs.has("inert")
    return this.attrs.has(key)
  }

  addEventListener(type: string, fn: EventListenerFn): void {
    const key = type.toLowerCase()
    let set = this.listeners.get(key)
    if (!set) {
      set = new Set()
      this.listeners.set(key, set)
    }
    set.add(fn)
  }

  removeEventListener(type: string, fn: EventListenerFn): void {
    this.listeners.get(type.toLowerCase())?.delete(fn)
  }

  focus(): void {
    if (!this.isConnected || this.disabled) return
    const prev = activeEl
    if (prev === this) return
    activeEl = this
    if (prev && prev !== docBody) {
      prev.dispatchLocalEvent("focusout", { target: prev, relatedTarget: this })
      prev.dispatchLocalEvent("blur", { target: prev, relatedTarget: this })
    }
    this.dispatchLocalEvent("focusin", { target: this, relatedTarget: prev })
    this.dispatchLocalEvent("focus", { target: this, relatedTarget: prev })
  }

  select(): void {}

  getBoundingClientRect() {
    return { left: 0, top: 0, right: 1280, bottom: 800, width: 1280, height: 800 }
  }

  getClientRects() {
    if (this.style.display === "none") return []
    return [this.getBoundingClientRect()]
  }

  closest(selector: string): MiniElement | null {
    let cur: MiniElement | null = this
    while (cur) {
      if (matchesSimpleSelector(cur, selector)) return cur
      cur = cur.parentElement
    }
    return null
  }

  querySelectorAll(selector: string): MiniElement[] {
    const out: MiniElement[] = []
    const walk = (el: MiniElement) => {
      for (const child of el.children) {
        if (matchesSimpleSelector(child, selector)) out.push(child)
        walk(child)
      }
    }
    walk(this)
    return out
  }

  querySelector(selector: string): MiniElement | null {
    return this.querySelectorAll(selector)[0] ?? null
  }

  dispatchLocalEvent(type: string, extra: Record<string, unknown> = {}): Record<string, unknown> {
    const key = type.toLowerCase()
    let stopped = false
    const ev: Record<string, unknown> = {
      type: key,
      target: this,
      currentTarget: this,
      defaultPrevented: false,
      isComposing: false,
      preventDefault() {
        ev.defaultPrevented = true
      },
      stopPropagation() {
        stopped = true
        ev._stopped = true
      },
      _stopped: false,
      ...extra,
    }
    const set = this.listeners.get(key)
    if (set) {
      for (const fn of Array.from(set)) {
        fn.call(this, ev)
      }
    }
    const propHandler = (this as unknown as Record<string, unknown>)[`on${key}`]
    if (typeof propHandler === "function") {
      ;(propHandler as EventListenerFn).call(this, ev)
    }
    void stopped
    return ev
  }
}

function matchesSimpleSelector(el: MiniElement, selector: string): boolean {
  const parts = selector.split(",").map((s) => s.trim()).filter(Boolean)
  for (const part of parts) {
    if (part.startsWith(".")) {
      const cls = part.slice(1)
      if (el.className.split(/\s+/).includes(cls)) return true
    } else if (part.startsWith("[") && part.endsWith("]")) {
      const inner = part.slice(1, -1)
      const eqIdx = inner.indexOf("=")
      if (eqIdx < 0) {
        if (el.hasAttribute(inner)) return true
      } else {
        const attr = inner.slice(0, eqIdx).trim()
        const val = inner.slice(eqIdx + 1).trim().replace(/^["']|["']$/g, "")
        if (el.getAttribute(attr) === val) return true
      }
    } else if (part.includes("[") && !part.startsWith("[")) {
      const bracketIdx = part.indexOf("[")
      const tag = part.slice(0, bracketIdx).toUpperCase()
      const attrPart = part.slice(bracketIdx)
      if ((!tag || el.tagName === tag) && matchesSimpleSelector(el, attrPart)) return true
    } else if (el.tagName === part.toUpperCase()) {
      return true
    }
  }
  return false
}

const docElement = new MiniElement("html")
const docBody = new MiniElement("body")
docElement.appendChild(docBody)
let activeEl: MiniElement = docBody

const docListeners = new Map<string, Set<{ fn: EventListenerFn; capture: boolean }>>()
const winListeners = new Map<string, Set<{ fn: EventListenerFn; capture: boolean }>>()

function addTargetListener(
  map: Map<string, Set<{ fn: EventListenerFn; capture: boolean }>>,
  type: string,
  fn: EventListenerFn,
  capture = false,
) {
  const key = type.toLowerCase()
  let set = map.get(key)
  if (!set) {
    set = new Set()
    map.set(key, set)
  }
  set.add({ fn, capture: Boolean(capture) })
}

function removeTargetListener(
  map: Map<string, Set<{ fn: EventListenerFn; capture: boolean }>>,
  type: string,
  fn: EventListenerFn,
  capture = false,
) {
  const set = map.get(type.toLowerCase())
  if (!set) return
  for (const entry of Array.from(set)) {
    if (entry.fn === fn && entry.capture === Boolean(capture)) {
      set.delete(entry)
    }
  }
}

function dispatchBubblingKeyDown(target: MiniElement, init: Record<string, unknown> = {}) {
  const ev: Record<string, unknown> = {
    type: "keydown",
    key: "Escape",
    code: "Escape",
    target,
    currentTarget: target,
    defaultPrevented: false,
    isComposing: false,
    metaKey: false,
    ctrlKey: false,
    altKey: false,
    shiftKey: false,
    _stopped: false,
    preventDefault() {
      ev.defaultPrevented = true
    },
    stopPropagation() {
      ev._stopped = true
    },
    ...init,
  }

  // 1. Window capture listeners (e.g. modalStack)
  for (const entry of Array.from(winListeners.get("keydown") ?? [])) {
    if (entry.capture && !ev._stopped) {
      entry.fn(ev)
    }
  }
  if (ev._stopped) return ev

  // 2. Document capture listeners
  for (const entry of Array.from(docListeners.get("keydown") ?? [])) {
    if (entry.capture && !ev._stopped) {
      entry.fn(ev)
    }
  }
  if (ev._stopped) return ev

  // 3. Target + ancestor bubble listeners
  let cur: MiniElement | null = target
  while (cur && !ev._stopped) {
    ev.currentTarget = cur
    const set = cur.listeners.get("keydown")
    if (set) {
      for (const fn of Array.from(set)) {
        fn.call(cur, ev)
      }
    }
    if (typeof cur.onkeydown === "function") {
      ;(cur.onkeydown as EventListenerFn).call(cur, ev)
    }
    cur = cur.parentElement
  }
  if (ev._stopped) return ev

  // 4. Document bubble listeners (Reader unified Escape coordinator)
  for (const entry of Array.from(docListeners.get("keydown") ?? [])) {
    if (!entry.capture && !ev._stopped) {
      ev.currentTarget = fakeDocument
      entry.fn(ev)
    }
  }
  if (ev._stopped) return ev

  // 5. Window bubble listeners (app.tsx global onKeyDown)
  for (const entry of Array.from(winListeners.get("keydown") ?? [])) {
    if (!entry.capture && !ev._stopped) {
      ev.currentTarget = fakeWindow
      entry.fn(ev)
    }
  }
  return ev
}

const fakeDocument = {
  documentElement: docElement,
  body: docBody,
  title: "",
  get activeElement() {
    return activeEl
  },
  set activeElement(el: MiniElement | null) {
    activeEl = el ?? docBody
  },
  createElement: (tag: string) => new MiniElement(tag),
  createElementNS: (_ns: string, tag: string) => new MiniElement(tag),
  createTextNode: (data: string) => new MiniText(data),
  addEventListener: (type: string, fn: EventListenerFn, capture?: boolean) =>
    addTargetListener(docListeners, type, fn, capture),
  removeEventListener: (type: string, fn: EventListenerFn, capture?: boolean) =>
    removeTargetListener(docListeners, type, fn, capture),
  querySelector: (selector: string) => docElement.querySelector(selector),
  querySelectorAll: (selector: string) => docElement.querySelectorAll(selector),
}

const fakeWindow = {
  location: { search: "" },
  innerWidth: 1280,
  localStorage: {
    _store: new Map<string, string>(),
    getItem(k: string) {
      return this._store.get(k) ?? null
    },
    setItem(k: string, v: string) {
      this._store.set(k, String(v))
    },
    removeItem(k: string) {
      this._store.delete(k)
    },
  },
  addEventListener: (type: string, fn: EventListenerFn, capture?: boolean) =>
    addTargetListener(winListeners, type, fn, capture),
  removeEventListener: (type: string, fn: EventListenerFn, capture?: boolean) =>
    removeTargetListener(winListeners, type, fn, capture),
  dispatchEvent: (ev: { type: string }) => {
    for (const entry of Array.from(winListeners.get(ev.type.toLowerCase()) ?? [])) {
      entry.fn(ev)
    }
    return true
  },
  setTimeout: globalThis.setTimeout.bind(globalThis),
  clearTimeout: globalThis.clearTimeout.bind(globalThis),
  requestAnimationFrame: (cb: FrameRequestCallback) => {
    return globalThis.setTimeout(() => cb(0), 0) as unknown as number
  },
  cancelAnimationFrame: (id: number) => {
    globalThis.clearTimeout(id)
  },
  getSelection: () => null,
  open: () => null,
  close: () => {},
}

;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
Object.defineProperty(globalThis, "HTMLElement", { configurable: true, writable: true, value: MiniElement })
Object.defineProperty(globalThis, "Element", { configurable: true, writable: true, value: MiniElement })
Object.defineProperty(globalThis, "Node", { configurable: true, writable: true, value: MiniNode })
Object.defineProperty(globalThis, "document", { configurable: true, writable: true, value: fakeDocument })
Object.defineProperty(globalThis, "window", { configurable: true, writable: true, value: fakeWindow })
Object.defineProperty(globalThis, "localStorage", { configurable: true, writable: true, value: fakeWindow.localStorage })
Object.defineProperty(globalThis, "requestAnimationFrame", {
  configurable: true,
  writable: true,
  value: fakeWindow.requestAnimationFrame,
})
Object.defineProperty(globalThis, "cancelAnimationFrame", {
  configurable: true,
  writable: true,
  value: fakeWindow.cancelAnimationFrame,
})
if (typeof globalThis.CustomEvent === "undefined") {
  ;(globalThis as Record<string, unknown>).CustomEvent = class CustomEvent {
    type: string
    detail: unknown
    constructor(type: string, init?: { detail?: unknown }) {
      this.type = type
      this.detail = init?.detail
    }
  }
}

class FakeResizeObserver {
  observe() {}
  disconnect() {}
}
;(globalThis as Record<string, unknown>).ResizeObserver = FakeResizeObserver

// ── Dynamic imports after DOM globals are installed ──

const { MockTransport, setBridgeTransport } = await import("../src/lib/transport.ts")
const { itemsSignal } = await import("../src/library-data.ts")
const { languagePref, t } = await import("../src/i18n.ts")
const state = await import("../src/state.ts")
const editState = await import("../src/edit-state.ts")
const { modalStack, type ModalElementLike } = await import("../src/components/modal-focus.ts")
const { closeContextMenu, openContextMenuAt } = await import("../src/components/ContextMenu.tsx")
const { setActivePdfController } = await import("../src/lib/pdfController.ts")
const { onKeyDown } = await import("../src/app.tsx")
const {
  captureReturnFocus,
  handleReaderEscape,
  isFocusableElement,
  isReaderEscapeBlocked,
  restoreReaderFocus,
} = await import("../src/lib/reader-escape.ts")
const { Reader } = await import("../src/components/Reader.tsx")

languagePref.value = "en"

async function flushEffects() {
  await new Promise((resolve) => setTimeout(resolve, 0))
  await new Promise((resolve) => setTimeout(resolve, 0))
}

function makePdfItem(key = "PAPER01", attKey = "ATT01"): LibraryItem {
  return {
    key,
    title: "Attention Is All You Need",
    authors: ["Ashish Vaswani"],
    year: 2017,
    venue: "NeurIPS",
    kind: "conferencePaper",
    doi: null,
    arxiv: null,
    abstract: "Transformer architecture.",
    tags: [],
    collectionKeys: [],
    primaryAttachmentKey: attKey,
    attachments: [
      {
        key: attKey,
        title: "Paper PDF",
        filename: "paper.pdf",
        contentType: "application/pdf",
        linkMode: "imported_file",
        available: true,
        localPath: "/tmp/paper.pdf",
      } as LibraryItem["attachments"][number],
    ],
    notes: [],
    recent: false,
    starred: false,
    readStatus: "unread",
    trashedAt: null,
  }
}

function resetState() {
  state.settingsOpen.value = false
  state.commandPaletteOpen.value = false
  state.conflictsModalOpen.value = false
  state.standaloneMode.value = true
  state.studioFindOpen.value = false
  state.outlineSidebarOpen.value = false
  state.setCompanionDrawerMode(false)
  state.setCompanionOpen(false)
  closeContextMenu()
  editState.addItemModalOpen.value = false
  editState.editItemTarget.value = null
  editState.collectionModalState.value = null
  editState.tagModalState.value = null
  editState.batchTagModalKeys.value = null
  editState.confirmDialogState.value = null
  editState.dismissEditToast()
  activeEl = docBody
}

function makeModalElement(): ModalElementLike {
  const attrs = new Map<string, string>()
  return {
    parentElement: null,
    children: [],
    isConnected: true,
    focus: () => {},
    contains: () => false,
    querySelectorAll: () => [],
    getAttribute: (name: string) => attrs.get(name) ?? null,
    hasAttribute: (name: string) => attrs.has(name),
    setAttribute: (name: string, value: string) => attrs.set(name, value),
    removeAttribute: (name: string) => attrs.delete(name),
  }
}

// ── Unit tests for reader-escape helpers ──

test("handleReaderEscape dismisses inline reader controls in deterministic order: page-edit -> find -> notice", () => {
  resetState()
  let editingPage = true
  let findOpen = true
  let hasNotice = true
  const order: string[] = []

  const handlers = {
    isEditingPage: () => editingPage,
    cancelPageEdit: () => {
      editingPage = false
      order.push("page-edit")
    },
    isFindOpen: () => findOpen,
    closeFind: () => {
      findOpen = false
      order.push("find")
    },
    hasNotice: () => hasNotice,
    dismissNotice: () => {
      hasNotice = false
      order.push("notice")
    },
  }

  const makeEsc = () => {
    let stopped = false
    const ev = {
      key: "Escape",
      isComposing: false,
      defaultPrevented: false,
      preventDefault() {
        ev.defaultPrevented = true
      },
      stopPropagation() {
        stopped = true
      },
    }
    return { ev: ev as unknown as KeyboardEvent, wasStopped: () => stopped, wasPrevented: () => ev.defaultPrevented }
  }

  const e1 = makeEsc()
  assert.equal(handleReaderEscape(e1.ev, handlers), "page-edit")
  assert.equal(e1.wasPrevented(), true)
  assert.equal(e1.wasStopped(), true)

  const e2 = makeEsc()
  assert.equal(handleReaderEscape(e2.ev, handlers), "find")
  assert.equal(e2.wasPrevented(), true)
  assert.equal(e2.wasStopped(), true)

  const e3 = makeEsc()
  assert.equal(handleReaderEscape(e3.ev, handlers), "notice")
  assert.equal(e3.wasPrevented(), true)
  assert.equal(e3.wasStopped(), true)

  const e4 = makeEsc()
  assert.equal(handleReaderEscape(e4.ev, handlers), null)
  assert.equal(e4.wasPrevented(), false)
  assert.equal(e4.wasStopped(), false)

  assert.deepEqual(order, ["page-edit", "find", "notice"])
})

test("handleReaderEscape yields to IME composition, blocking overlays, context menus, and popovers", () => {
  resetState()
  let closed = false
  const handlers = {
    isEditingPage: () => false,
    cancelPageEdit: () => {
      closed = true
    },
    isFindOpen: () => true,
    closeFind: () => {
      closed = true
    },
    hasNotice: () => false,
    dismissNotice: () => {
      closed = true
    },
  }

  // IME composition
  const composingEv = {
    key: "Escape",
    isComposing: true,
    defaultPrevented: false,
    preventDefault() {},
    stopPropagation() {},
  } as unknown as KeyboardEvent
  assert.equal(handleReaderEscape(composingEv, handlers), null)
  assert.equal(closed, false)

  // Blocking modal signal
  state.commandPaletteOpen.value = true
  try {
    assert.equal(isReaderEscapeBlocked(), true)
    assert.equal(
      handleReaderEscape(
        { key: "Escape", isComposing: false, defaultPrevented: false, preventDefault() {}, stopPropagation() {} } as unknown as KeyboardEvent,
        handlers,
      ),
      null,
    )
    assert.equal(closed, false)
  } finally {
    state.commandPaletteOpen.value = false
  }

  // Context menu
  openContextMenuAt(10, 10, [{ type: "item", label: "Test", onSelect: () => {} }])
  try {
    assert.equal(isReaderEscapeBlocked(), true)
    assert.equal(
      handleReaderEscape(
        { key: "Escape", isComposing: false, defaultPrevented: false, preventDefault() {}, stopPropagation() {} } as unknown as KeyboardEvent,
        handlers,
      ),
      null,
    )
    assert.equal(closed, false)
  } finally {
    closeContextMenu()
  }

  // Popover in modalStack
  const popoverHandle = modalStack.register({
    kind: "popover",
    rootEl: makeModalElement(),
    dialogEl: makeModalElement(),
    onClose: () => {},
  })
  try {
    assert.equal(isReaderEscapeBlocked(), true)
    assert.equal(
      handleReaderEscape(
        { key: "Escape", isComposing: false, defaultPrevented: false, preventDefault() {}, stopPropagation() {} } as unknown as KeyboardEvent,
        handlers,
      ),
      null,
    )
    assert.equal(closed, false)
  } finally {
    popoverHandle.unregister()
  }
})

test("isFocusableElement, captureReturnFocus, and restoreReaderFocus avoid disconnected, disabled, and body targets", () => {
  const btn = new MiniElement("button")
  const disabledBtn = new MiniElement("button")
  disabledBtn.disabled = true
  const detachedBtn = new MiniElement("button")
  const fallbackMain = new MiniElement("main")
  fallbackMain.tabIndex = -1
  const plainDiv = new MiniElement("div")

  docBody.appendChild(btn)
  docBody.appendChild(disabledBtn)
  docBody.appendChild(fallbackMain)
  docBody.appendChild(plainDiv)

  try {
    assert.equal(isFocusableElement(docBody), false)
    assert.equal(isFocusableElement(docElement), false)
    assert.equal(isFocusableElement(detachedBtn), false)
    assert.equal(isFocusableElement(disabledBtn), false)
    assert.equal(isFocusableElement(plainDiv), false)
    assert.equal(isFocusableElement(btn), true)
    assert.equal(isFocusableElement(fallbackMain), true)

    btn.focus()
    assert.equal(captureReturnFocus() as unknown, btn)
    assert.equal(captureReturnFocus(btn as unknown as HTMLElement), null)

    // Falls back from disconnected/disabled preferred target to connected fallback
    const focused = restoreReaderFocus(detachedBtn as unknown as HTMLElement, [
      disabledBtn as unknown as HTMLElement,
      fallbackMain as unknown as HTMLElement,
    ])
    assert.equal(focused as unknown, fallbackMain)
    assert.equal(activeEl, fallbackMain)
  } finally {
    docBody.removeChild(btn)
    docBody.removeChild(disabledBtn)
    docBody.removeChild(fallbackMain)
    docBody.removeChild(plainDiv)
  }
})

// ── Integration tests with mounted Reader + PdfView + global onKeyDown ──

async function mountReaderHarness() {
  resetState()
  const bridgeCalls: Array<{ method: string; params: unknown }> = []
  const goToPageCalls: number[] = []
  let pdfErrorHandler: ((payload: unknown) => void) | null = null

  const transport = new MockTransport()
  transport.onRequest = (req) => {
    bridgeCalls.push({ method: req.method, params: req.params })
    if (req.method === "pdf.open") {
      transport.respond(req.id, {
        status: "ready",
        currentPage: 2,
        pageCount: 12,
        scale: 1,
        zoomMode: "fit-width",
        displayMode: "single",
      })
    } else if (req.method === "pdf.find") {
      const q = (req.params as { query?: string })?.query ?? ""
      transport.respond(req.id, { query: q, total: 3, current: 1, page: 2 })
    } else if (req.method === "pdf.findNext") {
      transport.respond(req.id, { query: "attention", total: 3, current: 2, page: 4 })
    } else if (req.method === "pdf.findPrevious") {
      transport.respond(req.id, { query: "attention", total: 3, current: 1, page: 2 })
    } else if (req.method === "pdf.outline") {
      transport.respond(req.id, { items: [] })
    } else if (req.method === "annotations.list") {
      transport.respond(req.id, { annotations: [] })
    } else {
      transport.respond(req.id, { ok: true })
    }
  }
  setBridgeTransport(transport)

  pdfErrorHandler = (payload: unknown) => {
    transport.emit("pdf.error", payload)
  }

  setActivePdfController({
    capabilities: { autoCrop: false, areaSelect: false },
    goToPage: async (page: number) => {
      goToPageCalls.push(page)
    },
    goBack: async () => {},
    goForward: async () => {},
    zoom: async () => {},
    setViewOptions: async () => {},
    focusAnnotation: async () => {},
  })

  const item = makePdfItem()
  itemsSignal.value = [item]
  state.studioItemKey.value = item.key

  const container = new MiniElement("div")
  docBody.appendChild(container)
  fakeWindow.addEventListener("keydown", onKeyDown as unknown as EventListenerFn)

  render(h(Reader, { standalone: true }), container as unknown as Element)
  await flushEffects()
  await flushEffects()

  return {
    container,
    bridgeCalls,
    goToPageCalls,
    emitPdfError: (message: string) => pdfErrorHandler?.({ message }),
    cleanup: async () => {
      fakeWindow.removeEventListener("keydown", onKeyDown as unknown as EventListenerFn)
      render(null, container as unknown as Element)
      await flushEffects()
      docBody.removeChild(container)
      setActivePdfController(null)
      setBridgeTransport(null)
      resetState()
    },
  }
}

test("Find bar Escape from input, Prev/Next/Close buttons, and PDF stage closes find and restores focus without dismissing editToast", async () => {
  const harness = await mountReaderHarness()
  try {
    const outlineBtn = harness.container.querySelector(`[aria-label="${t("outline")}"]`)
    const findToolbarBtn = harness.container.querySelector(`[aria-label="${t("findInPdf")}"]`)
    assert.ok(outlineBtn, "Expected Outline toolbar button")
    assert.ok(findToolbarBtn, "Expected Find toolbar button")

    // 1. Focus Outline button, open Find via shortcut event, press Escape on Next button -> returns to Outline button
    outlineBtn.focus()
    assert.ok(activeEl === outlineBtn, "Outline button should be focused")
    editState.showEditToast("Copied citation")

    fakeWindow.dispatchEvent(new CustomEvent("quillore:pdf-find"))
    await flushEffects()
    assert.equal(state.studioFindOpen.value, true)

    const findInput = harness.container.querySelector(".pdf-find-field")?.querySelector("input")
    assert.ok(findInput, "Expected find input inside .pdf-find-field")
    assert.ok(activeEl === findInput, "Find input should receive focus when find opens")

    // Type query and wait for debounced pdf.find so Prev/Next buttons become enabled
    findInput.value = "attention"
    findInput.dispatchLocalEvent("input", { currentTarget: findInput })
    await new Promise((resolve) => setTimeout(resolve, 200))
    await flushEffects()

    // Enter and Shift+Enter still step matches
    dispatchBubblingKeyDown(findInput, { key: "Enter", shiftKey: false })
    await flushEffects()
    assert.ok(harness.bridgeCalls.some((c) => c.method === "pdf.findNext"), "Enter should step to next match")

    dispatchBubblingKeyDown(findInput, { key: "Enter", shiftKey: true })
    await flushEffects()
    assert.ok(harness.bridgeCalls.some((c) => c.method === "pdf.findPrevious"), "Shift+Enter should step to previous match")

    // Move focus to Next button and press Escape -> closes find, restores focus to Outline button, keeps editToast open
    const nextBtn = harness.container.querySelector(`[aria-label="${t("findNext")}"]`)
    assert.ok(nextBtn, "Expected Next match button")
    assert.equal(nextBtn.disabled, false, "Next match button should be enabled when matches exist")
    nextBtn.focus()
    assert.ok(activeEl === nextBtn, "Next match button should be focused")

    const escNext = dispatchBubblingKeyDown(nextBtn, { key: "Escape" })
    await flushEffects()
    assert.equal(escNext.defaultPrevented, true)
    assert.equal(escNext._stopped, true)
    assert.equal(state.studioFindOpen.value, false)
    assert.ok(activeEl === outlineBtn, "Focus should return to prior focused Outline button")
    assert.ok(editState.editToast.value, "editToast must remain open when Escape closes find bar")

    // 2. Open Find with focus on PDF stage (document.body) -> Escape on PDF stage closes find and falls back to toolbar Find button
    activeEl = docBody
    fakeWindow.dispatchEvent(new CustomEvent("quillore:pdf-find"))
    await flushEffects()
    assert.equal(state.studioFindOpen.value, true)

    const nativeStage = harness.container.querySelector(".pdf-native-stage")
    assert.ok(nativeStage, "Expected PDF stage element")
    const escStage = dispatchBubblingKeyDown(nativeStage, { key: "Escape" })
    await flushEffects()
    assert.equal(escStage.defaultPrevented, true)
    assert.equal(state.studioFindOpen.value, false)
    assert.ok(activeEl === findToolbarBtn, "Focus should fall back to toolbar Find button when no prior focusable trigger existed")
    assert.ok(editState.editToast.value, "editToast must remain open when Escape closes find bar from PDF stage")

    // 3. Clicking toolbar Find button to close an open find bar runs clean closeFind() and clears native find
    harness.bridgeCalls.length = 0
    outlineBtn.focus()
    fakeWindow.dispatchEvent(new CustomEvent("quillore:pdf-find"))
    await flushEffects()
    assert.equal(state.studioFindOpen.value, true)

    findToolbarBtn.dispatchLocalEvent("click")
    await flushEffects()
    assert.equal(state.studioFindOpen.value, false)
    assert.ok(
      harness.bridgeCalls.some((c) => c.method === "pdf.clearFind"),
      "Toolbar Find toggle close should invoke pdf.clearFind via closeFind()",
    )
    assert.ok(activeEl === outlineBtn, "Focus should return to saved Outline button after toolbar Find close")

    // 4. Subsequent Escape with no inline reader controls open dismisses editToast
    dispatchBubblingKeyDown(nativeStage, { key: "Escape" })
    await flushEffects()
    assert.equal(editState.editToast.value, null, "Global Escape should dismiss editToast once no inline reader control is active")
  } finally {
    await harness.cleanup()
  }
})

test("Inline page jump Escape and Enter restore focus to .studio-page-btn, while blur commits without stealing focus", async () => {
  const harness = await mountReaderHarness()
  try {
    const pageBtn = harness.container.querySelector(".studio-page-btn")
    const outlineBtn = harness.container.querySelector(`[aria-label="${t("outline")}"]`)
    assert.ok(pageBtn, "Expected .studio-page-btn")
    assert.ok(outlineBtn, "Expected Outline button")

    // 1. Escape cancels edit, does NOT call goToPage, does NOT dismiss editToast, and restores focus to .studio-page-btn
    editState.showEditToast("Saved")
    pageBtn.dispatchLocalEvent("click")
    await flushEffects()

    const pageInput1 = harness.container.querySelector(".studio-page-input")?.querySelector("input")
    assert.ok(pageInput1, "Expected input inside .studio-page-input after clicking page button")
    assert.ok(activeEl === pageInput1, "Page input should be focused after clicking page button")

    pageInput1.value = "9"
    pageInput1.dispatchLocalEvent("input", { currentTarget: pageInput1 })
    await flushEffects()

    const escEv = dispatchBubblingKeyDown(pageInput1, { key: "Escape" })
    await flushEffects()
    assert.equal(escEv.defaultPrevented, true)
    assert.equal(escEv._stopped, true)
    assert.equal(harness.container.querySelector(".studio-page-input"), null)
    assert.equal(harness.goToPageCalls.length, 0, "Escape must cancel page jump without navigating")
    const remountedPageBtn1 = harness.container.querySelector(".studio-page-btn")
    assert.ok(remountedPageBtn1, "Expected remounted .studio-page-btn")
    assert.ok(activeEl === remountedPageBtn1, "Escape in page jump must focus remounted .studio-page-btn")
    assert.ok(editState.editToast.value, "editToast must remain visible when Escape cancels page jump")

    // 2. Enter (form submit) commits clamped page and restores focus to .studio-page-btn
    remountedPageBtn1.dispatchLocalEvent("click")
    await flushEffects()

    const pageInput2 = harness.container.querySelector(".studio-page-input")?.querySelector("input")
    const pageForm = harness.container.querySelector(".studio-page-form")
    assert.ok(pageInput2 && pageForm, "Expected page input and form")
    pageInput2.value = "7"
    pageInput2.dispatchLocalEvent("input", { currentTarget: pageInput2 })
    await flushEffects()

    pageForm.dispatchLocalEvent("submit")
    await flushEffects()
    assert.deepEqual(harness.goToPageCalls, [7])
    const remountedPageBtn2 = harness.container.querySelector(".studio-page-btn")
    assert.ok(remountedPageBtn2)
    assert.ok(activeEl === remountedPageBtn2, "Enter submit must focus remounted .studio-page-btn")

    // 3. Blur (tabbing or clicking to another control) commits page edit and keeps focus on the new target
    remountedPageBtn2.dispatchLocalEvent("click")
    await flushEffects()

    const pageInput3 = harness.container.querySelector(".studio-page-input")?.querySelector("input")
    assert.ok(pageInput3)
    pageInput3.value = "5"
    pageInput3.dispatchLocalEvent("input", { currentTarget: pageInput3 })
    await flushEffects()

    outlineBtn.focus()
    await flushEffects()
    assert.deepEqual(harness.goToPageCalls, [7, 5], "Blur should commit numeric page edit")
    assert.ok(activeEl === outlineBtn, "Blur commit must NOT steal focus from user's new target")
  } finally {
    await harness.cleanup()
  }
})

test("Inline PDF notice dismissal via Escape or close click restores focus and yields to open find bar", async () => {
  const harness = await mountReaderHarness()
  try {
    const outlineBtn = harness.container.querySelector(`[aria-label="${t("outline")}"]`)
    const findToolbarBtn = harness.container.querySelector(`[aria-label="${t("findInPdf")}"]`)
    assert.ok(outlineBtn && findToolbarBtn)

    // Emit PDF error while focused on Outline button
    outlineBtn.focus()
    harness.emitPdfError("Could not render page 3")
    await flushEffects()

    const notice = harness.container.querySelector(".pdf-inline-notice")
    const noticeClose = harness.container.querySelector(".pdf-inline-notice-close")
    assert.ok(notice && noticeClose, "Expected .pdf-inline-notice and its close button")

    // Open find bar as well: Escape should close find bar FIRST and leave notice visible
    fakeWindow.dispatchEvent(new CustomEvent("quillore:pdf-find"))
    await flushEffects()
    assert.equal(state.studioFindOpen.value, true)

    noticeClose.focus()
    dispatchBubblingKeyDown(noticeClose, { key: "Escape" })
    await flushEffects()
    assert.equal(state.studioFindOpen.value, false, "First Escape should close open find bar before notice")
    assert.ok(harness.container.querySelector(".pdf-inline-notice"), "Notice should remain visible after find bar closes")

    // Focus notice close button and press Escape -> unmounts notice and restores focus to prior control (not body)
    outlineBtn.focus()
    noticeClose.focus()
    assert.ok(activeEl === noticeClose, "Notice close button should be focused")
    dispatchBubblingKeyDown(noticeClose, { key: "Escape" })
    await flushEffects()
    assert.equal(harness.container.querySelector(".pdf-inline-notice"), null)
    assert.ok(activeEl !== docBody, "Focus must never drop to document.body after dismissing notice")
    assert.ok(activeEl === outlineBtn, "Focus should return to pre-notice Outline button")

    // Re-emit notice when activeElement is body -> clicking close button falls back to toolbar Find button (not body)
    activeEl = docBody
    harness.emitPdfError("Temporary PDF warning")
    await flushEffects()
    const noticeClose2 = harness.container.querySelector(".pdf-inline-notice-close")
    assert.ok(noticeClose2)
    noticeClose2.focus()
    noticeClose2.dispatchLocalEvent("click")
    await flushEffects()
    assert.equal(harness.container.querySelector(".pdf-inline-notice"), null)
    assert.ok(activeEl === findToolbarBtn, "Notice close click with no prior trigger should fall back to toolbar Find button")
  } finally {
    await harness.cleanup()
  }
})

test("Blocking modal or drawer consumes Escape and leaves find bar open", async () => {
  const harness = await mountReaderHarness()
  try {
    fakeWindow.dispatchEvent(new CustomEvent("quillore:pdf-find"))
    await flushEffects()
    assert.equal(state.studioFindOpen.value, true)

    let modalClosed = false
    const modalHandle = modalStack.register({
      kind: "modal",
      rootEl: makeModalElement(),
      dialogEl: makeModalElement(),
      onClose: () => {
        modalClosed = true
      },
    })
    try {
      const findInput = harness.container.querySelector(".pdf-find-field")
      assert.ok(findInput)
      dispatchBubblingKeyDown(findInput, { key: "Escape" })
      await flushEffects()
      assert.equal(modalClosed, true, "Modal should receive Escape first")
      assert.equal(state.studioFindOpen.value, true, "Find bar must remain open when modal consumes Escape")
    } finally {
      modalHandle.unregister()
    }
  } finally {
    await harness.cleanup()
  }
})
