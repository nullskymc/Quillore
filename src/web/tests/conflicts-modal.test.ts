import assert from "node:assert/strict"
import test from "node:test"
import { h, render } from "preact"

const keydownListeners = new Set<(event: KeyboardEvent) => void>()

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
  listeners = new Map<string, Set<(ev: unknown) => void>>()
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
  isConnected = true
  tabIndex?: number
  onclick: unknown = null
  onmousedown: unknown = null

  constructor(tag: string) {
    super(1)
    this.localName = tag.toLowerCase()
  }

  get tagName(): string {
    return this.localName.toUpperCase()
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
    if (idx >= 0) this.childNodes.splice(idx, 1)
    node.parentNode = null
    return node
  }

  setAttribute(name: string, value: string): void {
    const key = name.toLowerCase()
    this.attrs.set(key, String(value))
    if (key === "id") this.id = String(value)
    if (key === "class") this.className = String(value)
    if (key === "type") this.type = String(value)
    if (key === "value") this.value = String(value)
    if (key === "disabled") this.disabled = true
    if (key === "inert") this.inert = true
  }

  getAttribute(name: string): string | null {
    const key = name.toLowerCase()
    if (key === "id" && this.id) return this.id
    if (key === "class" && this.className) return this.className
    if (key === "type" && this.type) return this.type
    if (key === "disabled" && this.disabled) return ""
    return this.attrs.get(key) ?? null
  }

  hasAttribute(name: string): boolean {
    return this.getAttribute(name) !== null
  }

  removeAttribute(name: string): void {
    const key = name.toLowerCase()
    this.attrs.delete(key)
    if (key === "id") this.id = ""
    if (key === "class") this.className = ""
    if (key === "type") this.type = ""
    if (key === "disabled") this.disabled = false
    if (key === "inert") this.inert = false
  }

  focus(): void {
    miniDoc.activeElement = this
  }

  contains(node: unknown): boolean {
    if (node === this) return true
    for (const child of this.children) {
      if (child.contains(node)) return true
    }
    return false
  }

  closest(_selector: string): MiniElement | null {
    return null
  }

  querySelectorAll(selector: string): MiniElement[] {
    if (selector === "button" || selector === "aside") {
      return findAll(this, (el) => el.localName === selector)
    }
    return findAll(this, (el) => ["button", "input", "select", "textarea"].includes(el.localName))
  }

  addEventListener(type: string, listener: (ev: unknown) => void): void {
    let set = this.listeners.get(type)
    if (!set) {
      set = new Set()
      this.listeners.set(type, set)
    }
    set.add(listener)
  }

  removeEventListener(type: string, listener: (ev: unknown) => void): void {
    this.listeners.get(type)?.delete(listener)
  }

  dispatch(type: string, event: Record<string, unknown> = {}): void {
    const set = this.listeners.get(type)
    if (!set) return
    event.type = type
    event.target = event.target ?? this
    event.currentTarget = this
    event.preventDefault = event.preventDefault ?? (() => undefined)
    event.stopPropagation = event.stopPropagation ?? (() => undefined)
    for (const listener of [...set]) listener.call(this, event)
  }

  click(): void {
    if (this.disabled) return
    this.dispatch("click", { target: this })
  }
}

function findAll(
  root: MiniElement,
  predicate: (el: MiniElement) => boolean,
  out: MiniElement[] = [],
): MiniElement[] {
  if (predicate(root)) out.push(root)
  for (const child of root.children) findAll(child, predicate, out)
  return out
}

const miniDoc = {
  activeElement: null as MiniElement | null,
  defaultView: null,
  documentElement: { lang: "en" },
  createElement: (tag: string) => new MiniElement(tag),
  createElementNS: (_ns: string, tag: string) => new MiniElement(tag),
  createTextNode: (text: string) => new MiniText(text),
}

Object.defineProperty(globalThis, "document", {
  configurable: true,
  value: miniDoc,
})

Object.defineProperty(globalThis, "window", {
  configurable: true,
  value: {
    localStorage: {
      getItem: () => null,
      setItem: () => undefined,
    },
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    addEventListener: (type: string, listener: (event: KeyboardEvent) => void) => {
      if (type === "keydown") keydownListeners.add(listener)
    },
    removeEventListener: (type: string, listener: (event: KeyboardEvent) => void) => {
      if (type === "keydown") keydownListeners.delete(listener)
    },
  },
})

if (typeof globalThis.requestAnimationFrame === "undefined") {
  ;(globalThis as Record<string, unknown>).requestAnimationFrame = (cb: (t: number) => void) => {
    queueMicrotask(() => cb(0))
    return 1
  }
}
if (typeof globalThis.cancelAnimationFrame === "undefined") {
  ;(globalThis as Record<string, unknown>).cancelAnimationFrame = () => undefined
}
if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
}

function dispatchEscape(): { defaultPrevented: boolean; propagationStopped: boolean } {
  let defaultPrevented = false
  let propagationStopped = false
  const event = {
    key: "Escape",
    shiftKey: false,
    isComposing: false,
    preventDefault() {
      defaultPrevented = true
    },
    stopPropagation() {
      propagationStopped = true
    },
    get defaultPrevented() {
      return defaultPrevented
    },
  } as unknown as KeyboardEvent
  for (const listener of [...keydownListeners]) {
    listener(event)
  }
  return { defaultPrevented, propagationStopped }
}

async function flush(): Promise<void> {
  await new Promise((resolve) => setTimeout(resolve, 15))
}

const { getBridgeTransport, setBridgeTransport } = await import("../src/bridge.ts")
const { languagePref, t } = await import("../src/i18n.ts")
const { conflictsModalOpen } = await import("../src/state.ts")
const { ConflictsModal } = await import("../src/components/ConflictsModal.tsx")

const SAMPLE_CONFLICT = {
  id: "conflict-1",
  kind: "note",
  entityKey: "note-1",
  itemKey: "item-1",
  title: "Attention Is All You Need",
  localSummary: "Local v1",
  remoteSummary: "Remote v2",
  localContent: "Local draft notes",
  remoteContent: "Remote synced notes",
  updatedAt: 1700000000000,
}

type DeferredReply = {
  resolve: (result?: unknown) => void
  reject: (message: string) => void
}

function installConflictBridgeMock() {
  let inboundListener: ((msg: unknown) => void) | null = null
  let currentConflicts = [SAMPLE_CONFLICT]
  let pendingResolve: DeferredReply | null = null

  const sendReply = (id: string, ok: boolean, payload: unknown) => {
    inboundListener?.({
      kind: "reply",
      response: ok ? { id, ok: true, result: payload } : { id, ok: false, error: { message: String(payload) } },
    })
  }

  setBridgeTransport({
    kind: "mock",
    isAvailable: () => true,
    post: (request) => {
      const req = request as { id: string; method: string }
      if (req.method === "sync.listConflicts") {
        queueMicrotask(() => sendReply(req.id, true, { conflicts: currentConflicts }))
        return
      }
      if (req.method === "library.snapshot") {
        queueMicrotask(() => sendReply(req.id, true, { vaultRoot: "", collections: [], items: [] }))
        return
      }
      if (req.method === "sync.resolveConflict") {
        pendingResolve = {
          resolve: (result = { ok: true }) => {
            currentConflicts = []
            sendReply(req.id, true, result)
          },
          reject: (message: string) => {
            sendReply(req.id, false, message)
          },
        }
      }
    },
    onMessage: (listener) => {
      inboundListener = listener
      return () => {
        inboundListener = null
      }
    },
  })

  return {
    getPendingResolve: () => pendingResolve,
  }
}

test("ConflictsModal blocks Escape, backdrop click, and close button while sync.resolveConflict is busy and re-enables them after completion", async () => {
  const prevLang = languagePref.value
  const prevOpen = conflictsModalOpen.value
  const prevTransport = getBridgeTransport()
  const mock = installConflictBridgeMock()
  const root = new MiniElement("div")

  try {
    languagePref.value = "en"
    conflictsModalOpen.value = true

    render(h(ConflictsModal, null), root as unknown as Element)
    await flush()

    const backdrop = findAll(root, (el) => el.className === "modal-backdrop")[0]
    const dialog = findAll(root, (el) => el.getAttribute("role") === "dialog")[0]
    assert.ok(backdrop, "Expected modal backdrop")
    assert.ok(dialog, "Expected dialog element")
    assert.equal(dialog.className, "modal-window conflicts-modal")

    const closeBtn = findAll(root, (el) => el.localName === "button" && el.getAttribute("aria-label") === t("close"))[0]
    assert.ok(closeBtn, "Expected header close button")
    assert.equal(closeBtn.disabled, false)

    const keepLocalBtn = findAll(
      root,
      (el) => el.localName === "button" && el.textContent.trim() === t("resolveKeepLocal"),
    )[0]
    assert.ok(keepLocalBtn, "Expected keep local resolve button")

    // Start resolving conflict -> enters busy state
    keepLocalBtn.click()
    await flush()

    assert.ok(mock.getPendingResolve(), "Expected sync.resolveConflict bridge call to be pending")
    assert.equal(closeBtn.disabled, true, "Header close button should be disabled while busy")

    // Escape should not close the dialog while busy
    const esc = dispatchEscape()
    assert.equal(esc.defaultPrevented, true)
    assert.equal(conflictsModalOpen.value, true)

    // Backdrop click should not close the dialog while busy
    backdrop.dispatch("mousedown", { target: backdrop })
    assert.equal(conflictsModalOpen.value, true)

    // Direct close button click (even if forced) should not close while busy
    closeBtn.dispatch("click", { target: closeBtn })
    assert.equal(conflictsModalOpen.value, true)

    // Complete sync.resolveConflict -> exits busy state
    mock.getPendingResolve()!.resolve()
    await flush()

    assert.equal(closeBtn.disabled, false, "Header close button should re-enable after completion")

    // Escape now dismisses the dialog
    dispatchEscape()
    assert.equal(conflictsModalOpen.value, false)

    // Re-open to verify backdrop and close button also work when not busy
    conflictsModalOpen.value = true
    render(h(ConflictsModal, null), root as unknown as Element)
    await flush()

    const backdrop2 = findAll(root, (el) => el.className === "modal-backdrop")[0]!
    backdrop2.dispatch("mousedown", { target: backdrop2 })
    assert.equal(conflictsModalOpen.value, false)
  } finally {
    render(null, root as unknown as Element)
    await flush()
    conflictsModalOpen.value = prevOpen
    languagePref.value = prevLang
    setBridgeTransport(prevTransport)
  }
})

test("ConflictsModal re-enables dismissal controls after sync.resolveConflict fails", async () => {
  const prevLang = languagePref.value
  const prevOpen = conflictsModalOpen.value
  const prevTransport = getBridgeTransport()
  const mock = installConflictBridgeMock()
  const root = new MiniElement("div")

  try {
    languagePref.value = "en"
    conflictsModalOpen.value = true

    render(h(ConflictsModal, null), root as unknown as Element)
    await flush()

    const closeBtn = findAll(root, (el) => el.localName === "button" && el.getAttribute("aria-label") === t("close"))[0]!
    const keepRemoteBtn = findAll(
      root,
      (el) => el.localName === "button" && el.textContent.trim() === t("resolveKeepRemote"),
    )[0]!

    // Start resolving conflict -> enters busy state
    keepRemoteBtn.click()
    await flush()

    assert.equal(closeBtn.disabled, true)
    dispatchEscape()
    assert.equal(conflictsModalOpen.value, true)

    // Reject sync.resolveConflict -> finally resets busy to false and surfaces error
    mock.getPendingResolve()!.reject("Disk full")
    await flush()

    assert.equal(closeBtn.disabled, false, "Header close button should re-enable after failure")
    const alert = findAll(root, (el) => el.getAttribute("role") === "alert")[0]
    assert.ok(alert, "Expected error alert after failed conflict resolution")
    assert.equal(alert.textContent, "Disk full")

    // Close button now dismisses the dialog cleanly
    closeBtn.click()
    assert.equal(conflictsModalOpen.value, false)
  } finally {
    render(null, root as unknown as Element)
    await flush()
    conflictsModalOpen.value = prevOpen
    languagePref.value = prevLang
    setBridgeTransport(prevTransport)
  }
})
