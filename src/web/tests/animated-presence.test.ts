import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"

const TESTS_DIR = path.dirname(fileURLToPath(import.meta.url))
const WEB_SRC_DIR = path.resolve(TESTS_DIR, "../src")

// Minimal DOM stub for Preact rendering in Node
type Listener = (event: unknown) => void

class MiniNode {
  nodeType: number
  nodeName: string
  parentNode: MiniNode | null = null
  childNodes: MiniNode[] = []
  data = ""

  constructor(nodeType: number, nodeName: string) {
    this.nodeType = nodeType
    this.nodeName = nodeName
  }

  get nextSibling(): MiniNode | null {
    if (!this.parentNode) return null
    const idx = this.parentNode.childNodes.indexOf(this)
    return idx >= 0 && idx + 1 < this.parentNode.childNodes.length ? this.parentNode.childNodes[idx + 1] : null
  }

  get firstChild(): MiniNode | null {
    return this.childNodes[0] ?? null
  }

  appendChild(child: MiniNode): MiniNode {
    if (child.parentNode) child.parentNode.removeChild(child)
    child.parentNode = this
    this.childNodes.push(child)
    return child
  }

  insertBefore(child: MiniNode, ref: MiniNode | null): MiniNode {
    if (child.parentNode) child.parentNode.removeChild(child)
    child.parentNode = this
    if (!ref) {
      this.childNodes.push(child)
      return child
    }
    const idx = this.childNodes.indexOf(ref)
    if (idx === -1) this.childNodes.push(child)
    else this.childNodes.splice(idx, 0, child)
    return child
  }

  removeChild(child: MiniNode): MiniNode {
    const idx = this.childNodes.indexOf(child)
    if (idx >= 0) this.childNodes.splice(idx, 1)
    child.parentNode = null
    return child
  }

  contains(other: unknown): boolean {
    if (other === this) return true
    for (const child of this.childNodes) {
      if (child.contains(other)) return true
    }
    return false
  }
}

class MiniElement extends MiniNode {
  tagName: string
  attrs = new Map<string, string>()
  style: Record<string, string> = {}
  listeners = new Map<string, Set<Listener>>()
  className = ""
  tabIndex?: number
  hidden = false
  inert = false
  focusCount = 0
  onanimationend: Listener | null = null
  private readonly doc: MiniDocument

  constructor(doc: MiniDocument, tagName: string) {
    super(1, tagName.toUpperCase())
    this.doc = doc
    this.tagName = tagName.toUpperCase()
  }

  get isConnected(): boolean {
    let cur: MiniNode | null = this
    while (cur) {
      if (cur === this.doc.body) return true
      cur = cur.parentNode
    }
    return false
  }

  get parentElement(): MiniElement | null {
    return this.parentNode instanceof MiniElement ? this.parentNode : null
  }

  get children(): MiniElement[] {
    return this.childNodes.filter((n): n is MiniElement => n instanceof MiniElement)
  }

  setAttribute(name: string, value: string): void {
    this.attrs.set(name, String(value))
    if (name === "class") this.className = String(value)
    if (name === "inert") this.inert = true
    if (name === "hidden") this.hidden = true
  }

  removeAttribute(name: string): void {
    this.attrs.delete(name)
    if (name === "class") this.className = ""
    if (name === "inert") this.inert = false
    if (name === "hidden") this.hidden = false
  }

  getAttribute(name: string): string | null {
    if (name === "class") return this.className || this.attrs.get("class") || null
    return this.attrs.get(name) ?? null
  }

  hasAttribute(name: string): boolean {
    return this.attrs.has(name) || (name === "inert" && this.inert) || (name === "hidden" && this.hidden)
  }

  addEventListener(type: string, fn: Listener): void {
    let set = this.listeners.get(type)
    if (!set) {
      set = new Set()
      this.listeners.set(type, set)
    }
    set.add(fn)
  }

  removeEventListener(type: string, fn: Listener): void {
    this.listeners.get(type)?.delete(fn)
  }

  dispatchEvent(type: string, event: Record<string, unknown>): void {
    const full = { type, target: this, currentTarget: this, ...event }
    for (const fn of [...(this.listeners.get(type) ?? [])]) {
      fn.call(this, full)
    }
  }

  focus(): void {
    this.focusCount += 1
    this.doc.activeElement = this
  }

  closest(selector: string): MiniElement | null {
    const parts = selector.split(",").map((s) => s.trim())
    let cur: MiniElement | null = this
    while (cur) {
      for (const part of parts) {
        if (part === "[hidden]" && cur.hasAttribute("hidden")) return cur
        if (part === "[inert]" && (cur.inert || cur.hasAttribute("inert"))) return cur
      }
      cur = cur.parentElement
    }
    return null
  }

  querySelectorAll(selector: string): MiniElement[] {
    const out: MiniElement[] = []
    const walk = (node: MiniNode) => {
      for (const child of node.childNodes) {
        if (child instanceof MiniElement) {
          if (
            (selector.includes("[data-state]") && child.hasAttribute("data-state")) ||
            (selector.includes("button") && child.tagName === "BUTTON") ||
            (selector.includes('[role="dialog"]') && child.getAttribute("role") === "dialog") ||
            (selector.startsWith(".") && child.className.split(/\s+/).includes(selector.slice(1)))
          ) {
            out.push(child)
          }
          walk(child)
        }
      }
    }
    walk(this)
    return out
  }
}

class MiniDocument {
  body: MiniElement
  documentElement: MiniElement
  activeElement: MiniElement | null = null
  defaultView = null

  constructor() {
    this.documentElement = new MiniElement(this, "html")
    this.body = new MiniElement(this, "body")
    this.documentElement.appendChild(this.body)
  }

  createElement(tag: string): MiniElement {
    return new MiniElement(this, tag)
  }

  createElementNS(_ns: string, tag: string): MiniElement {
    return new MiniElement(this, tag)
  }

  createTextNode(text: string): MiniNode {
    const n = new MiniNode(3, "#text")
    n.data = text
    return n
  }
}

let reducedMotionMatches = false
const miniDoc = new MiniDocument()
const winListeners = new Map<string, Set<Listener>>()

;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
;(globalThis as Record<string, unknown>).document = miniDoc
;(globalThis as Record<string, unknown>).window = {
  matchMedia: (query: string) => ({
    matches: query === "(prefers-reduced-motion: reduce)" ? reducedMotionMatches : false,
    media: query,
  }),
  setTimeout: globalThis.setTimeout.bind(globalThis),
  clearTimeout: globalThis.clearTimeout.bind(globalThis),
  addEventListener: (type: string, fn: Listener) => {
    let set = winListeners.get(type)
    if (!set) {
      set = new Set()
      winListeners.set(type, set)
    }
    set.add(fn)
  },
  removeEventListener: (type: string, fn: Listener) => {
    winListeners.get(type)?.delete(fn)
  },
}
;(globalThis as Record<string, unknown>).requestAnimationFrame = (cb: FrameRequestCallback) =>
  setTimeout(() => cb(16), 0) as unknown as number
;(globalThis as Record<string, unknown>).cancelAnimationFrame = (id: number) => clearTimeout(id)

const { h, render } = await import("preact")
const {
  hasClosingOccludingOverlay,
  useAnimatedPresence,
  usePresenceSnapshot,
} = await import("../src/components/useAnimatedPresence.ts")
const { ModalDialog } = await import("../src/components/ModalDialog.tsx")
const { modalStack } = await import("../src/components/modal-focus.ts")

const flush = (ms = 0) => new Promise((resolve) => setTimeout(resolve, ms))

function createHost(): MiniElement {
  const host = miniDoc.createElement("div")
  miniDoc.body.appendChild(host)
  return host
}

function cleanupHost(host: MiniElement) {
  render(null, host as unknown as Element)
  if (host.parentNode) host.parentNode.removeChild(host)
  reducedMotionMatches = false
}

test("useAnimatedPresence opens, enters closing state on close, ignores child animationend, and unmounts on root animationend", async () => {
  const host = createHost()
  try {
    function Demo({ open }: { open: boolean }) {
      const { mounted, state, onAnimationEnd } = useAnimatedPresence(open, { timeoutMs: 500 })
      if (!mounted) return null
      return h(
        "div",
        { className: "overlay-root", "data-state": state, onAnimationEnd },
        h("div", { className: "overlay-child" }, "Body"),
      )
    }

    render(h(Demo, { open: false }), host as unknown as Element)
    assert.equal(host.children.length, 0)

    render(h(Demo, { open: true }), host as unknown as Element)
    await flush()
    assert.equal(host.children.length, 1)
    const root = host.children[0]!
    assert.equal(root.getAttribute("data-state"), "open")

    // Close -> remains mounted with data-state="closing"
    render(h(Demo, { open: false }), host as unknown as Element)
    await flush()
    assert.equal(host.children.length, 1)
    assert.equal(root.getAttribute("data-state"), "closing")

    // Bubbled animationend from child must be ignored
    const child = root.children[0]!
    root.dispatchEvent("animationend", { target: child, currentTarget: root })
    await flush()
    assert.equal(host.children.length, 1)

    // Root animationend (target === currentTarget) unmounts cleanly
    root.dispatchEvent("animationend", { target: root, currentTarget: root })
    await flush()
    assert.equal(host.children.length, 0)
  } finally {
    cleanupHost(host)
  }
})

test("useAnimatedPresence unmounts via bounded timeout fallback when animationend does not fire", async () => {
  const host = createHost()
  try {
    function Demo({ open }: { open: boolean }) {
      const { mounted, state, onAnimationEnd } = useAnimatedPresence(open, { timeoutMs: 40 })
      if (!mounted) return null
      return h("div", { className: "overlay-root", "data-state": state, onAnimationEnd })
    }

    render(h(Demo, { open: true }), host as unknown as Element)
    await flush()
    assert.equal(host.children.length, 1)

    render(h(Demo, { open: false }), host as unknown as Element)
    await flush(10)
    assert.equal(host.children.length, 1)
    assert.equal(host.children[0]!.getAttribute("data-state"), "closing")

    await flush(60)
    assert.equal(host.children.length, 0)
  } finally {
    cleanupHost(host)
  }
})

test("useAnimatedPresence cancels fallback timer and returns to open immediately on rapid reopen during closing", async () => {
  const host = createHost()
  try {
    function Demo({ open }: { open: boolean }) {
      const { mounted, state, onAnimationEnd } = useAnimatedPresence(open, { timeoutMs: 45 })
      if (!mounted) return null
      return h("div", { className: "overlay-root", "data-state": state, onAnimationEnd })
    }

    render(h(Demo, { open: true }), host as unknown as Element)
    await flush()
    render(h(Demo, { open: false }), host as unknown as Element)
    await flush(15)
    assert.equal(host.children[0]!.getAttribute("data-state"), "closing")

    // Rapid reopen before fallback timer fires
    render(h(Demo, { open: true }), host as unknown as Element)
    await flush()
    assert.equal(host.children.length, 1)
    assert.equal(host.children[0]!.getAttribute("data-state"), "open")

    // Wait past original fallback timeout; overlay must remain mounted and open
    await flush(70)
    assert.equal(host.children.length, 1)
    assert.equal(host.children[0]!.getAttribute("data-state"), "open")
  } finally {
    cleanupHost(host)
  }
})

test("useAnimatedPresence short-circuits synchronously to unmounted when prefers-reduced-motion: reduce is active", async () => {
  const host = createHost()
  try {
    reducedMotionMatches = true
    function Demo({ open }: { open: boolean }) {
      const { mounted, state, onAnimationEnd } = useAnimatedPresence(open, { timeoutMs: 500 })
      if (!mounted) return null
      return h("div", { className: "overlay-root", "data-state": state, onAnimationEnd })
    }

    render(h(Demo, { open: true }), host as unknown as Element)
    await flush()
    assert.equal(host.children.length, 1)

    // Unmounts immediately on the very render open flips to false
    render(h(Demo, { open: false }), host as unknown as Element)
    assert.equal(host.children.length, 0)
  } finally {
    cleanupHost(host)
  }
})

test("usePresenceSnapshot retains last non-null value during closing and clears on unmount", async () => {
  const host = createHost()
  try {
    let observedText: string | null = null
    function Demo({ payload }: { payload: { label: string } | null }) {
      const { mounted, state, onAnimationEnd } = useAnimatedPresence(Boolean(payload), { timeoutMs: 300 })
      const snapshot = usePresenceSnapshot(payload, mounted)
      observedText = snapshot?.label ?? null
      if (!mounted || !snapshot) return null
      return h("div", { "data-state": state, onAnimationEnd }, snapshot.label)
    }

    render(h(Demo, { payload: { label: "Saved" } }), host as unknown as Element)
    await flush()
    assert.equal(observedText, "Saved")

    render(h(Demo, { payload: null }), host as unknown as Element)
    await flush()
    assert.equal(host.children.length, 1)
    assert.equal(observedText, "Saved")
    assert.equal(host.children[0]!.getAttribute("data-state"), "closing")

    const root = host.children[0]!
    root.dispatchEvent("animationend", { target: root, currentTarget: root })
    await flush()
    assert.equal(host.children.length, 0)
    assert.equal(observedText, null)
  } finally {
    cleanupHost(host)
  }
})

test("ModalDialog releases modalStack focus immediately on close, tracks PDF occlusion during closing, and handles rapid reopen", async () => {
  const host = createHost()
  const trigger = miniDoc.createElement("button")
  miniDoc.body.appendChild(trigger)
  try {
    trigger.focus()
    assert.equal(modalStack.getStackSize(), 0)
    assert.equal(hasClosingOccludingOverlay.value, false)

    const renderModal = (open: boolean) => {
      render(
        h(
          ModalDialog,
          {
            open,
            onClose: () => {},
            backdropClassName: "modal-backdrop",
            dialogClassName: "modal-window",
            ariaLabel: "Test Dialog",
          },
          h("button", { type: "button" }, "Action"),
        ),
        host as unknown as Element,
      )
    }

    renderModal(true)
    await flush()
    assert.equal(modalStack.getStackSize(), 1)
    assert.equal(hasClosingOccludingOverlay.value, false)
    const backdrop = host.children[0]!
    assert.equal(backdrop.getAttribute("data-state"), "open")
    assert.equal(backdrop.getAttribute("aria-hidden"), null)

    // Close: focus releases immediately, DOM stays mounted in closing state, occlusion signal is true
    renderModal(false)
    await flush()
    assert.equal(modalStack.getStackSize(), 0)
    assert.equal(miniDoc.activeElement, trigger)
    assert.equal(host.children.length, 1)
    assert.equal(backdrop.getAttribute("data-state"), "closing")
    assert.equal(backdrop.getAttribute("aria-hidden"), "true")
    assert.equal(hasClosingOccludingOverlay.value, true)

    // Rapid reopen during closing: single modalStack entry, occlusion closing flag clears
    renderModal(true)
    await flush()
    assert.equal(modalStack.getStackSize(), 1)
    assert.equal(host.children.length, 1)
    assert.equal(backdrop.getAttribute("data-state"), "open")
    assert.equal(hasClosingOccludingOverlay.value, false)

    // Close again and finish via animationend
    renderModal(false)
    await flush()
    assert.equal(modalStack.getStackSize(), 0)
    assert.equal(hasClosingOccludingOverlay.value, true)

    backdrop.dispatchEvent("animationend", { target: backdrop, currentTarget: backdrop })
    await flush()
    assert.equal(host.children.length, 0)
    assert.equal(hasClosingOccludingOverlay.value, false)
  } finally {
    cleanupHost(host)
    if (trigger.parentNode) trigger.parentNode.removeChild(trigger)
  }
})

test("overlay stylesheets use --ease-enter-snappy and --ease-exit-snappy and disable animations under prefers-reduced-motion", () => {
  const files = [
    "styles.css",
    "components/menus-modals.css",
    "components/editing.css",
    "components/settings/settings.css",
  ]
  for (const rel of files) {
    const css = fs.readFileSync(path.join(WEB_SRC_DIR, rel), "utf8")
    assert.match(css, /--ease-enter-snappy/, `${rel} should use --ease-enter-snappy`)
    assert.match(css, /--ease-exit-snappy/, `${rel} should use --ease-exit-snappy`)
    assert.match(css, /@media\s*\(prefers-reduced-motion:\s*reduce\)/, `${rel} should disable animations under reduced motion`)
    assert.match(css, /\[data-state="closing"\]/, `${rel} should style closing state`)
  }
})
