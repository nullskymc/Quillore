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
const { SlideOverDrawer } = await import("../src/components/SlideOverDrawer.tsx")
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

test("SlideOverDrawer disables pointer events on closing backdrop and panel and unmounts on backdrop animationend", async () => {
  const host = createHost()
  const trigger = miniDoc.createElement("button")
  miniDoc.body.appendChild(trigger)
  try {
    trigger.focus()
    assert.equal(modalStack.getStackSize(), 0)
    assert.equal(hasClosingOccludingOverlay.value, false)

    const renderDrawer = (open: boolean) => {
      render(
        h(
          SlideOverDrawer,
          {
            open,
            onClose: () => {},
            backdropClassName: "sidebar-drawer-backdrop",
            panelClassName: "sidebar-drawer-panel",
            ariaLabel: "Collections",
          },
          h("button", { type: "button" }, "All Papers"),
        ),
        host as unknown as Element,
      )
    }

    renderDrawer(true)
    await flush()
    assert.equal(modalStack.getStackSize(), 1)
    const backdrop = miniDoc.body.children.find((el) =>
      el.className.split(/\s+/).includes("sidebar-drawer-backdrop"),
    )
    assert.ok(backdrop, "SlideOverDrawer should portal backdrop to body")
    const panel = backdrop.children[0]!
    assert.equal(backdrop.getAttribute("data-state"), "open")
    assert.equal(panel.getAttribute("data-state"), "open")
    assert.notEqual(backdrop.style.pointerEvents, "none")
    assert.notEqual(panel.style.pointerEvents, "none")

    // Close -> backdrop and panel synchronize closing state and block pointer events immediately
    renderDrawer(false)
    await flush()
    assert.equal(modalStack.getStackSize(), 0)
    assert.equal(backdrop.getAttribute("data-state"), "closing")
    assert.equal(panel.getAttribute("data-state"), "closing")
    assert.equal(backdrop.getAttribute("aria-hidden"), "true")
    assert.equal(backdrop.style.pointerEvents, "none")
    assert.equal(panel.style.pointerEvents, "none")
    assert.equal(hasClosingOccludingOverlay.value, true)

    // Bubbled animationend from panel must not unmount prematurely
    backdrop.dispatchEvent("animationend", { target: panel, currentTarget: backdrop })
    await flush()
    assert.ok(miniDoc.body.children.includes(backdrop))

    // Backdrop animationend unmounts cleanly and clears occlusion flag
    backdrop.dispatchEvent("animationend", { target: backdrop, currentTarget: backdrop })
    await flush()
    assert.ok(!miniDoc.body.children.includes(backdrop))
    assert.equal(hasClosingOccludingOverlay.value, false)
  } finally {
    cleanupHost(host)
    if (trigger.parentNode) trigger.parentNode.removeChild(trigger)
  }
})

test("usePresenceSnapshot preserves note menu items on close while still showing empty state for live zero-match wiki queries", async () => {
  const host = createHost()
  try {
    let observedItems: string[] = []
    function MenuDemo({ open, items }: { open: boolean; items: string[] }) {
      const { mounted, state, onAnimationEnd } = useAnimatedPresence(open, { timeoutMs: 300 })
      const displayed = usePresenceSnapshot(open ? items : null, true) ?? []
      observedItems = displayed
      if (!mounted) return null
      return h(
        "div",
        { className: "anchored-popover notion-popover", "data-state": state, onAnimationEnd },
        displayed.length === 0
          ? h("div", { className: "notion-popover-empty" }, "No matching papers")
          : displayed.map((label) => h("button", { key: label, type: "button" }, label)),
      )
    }

    // Open with items
    render(h(MenuDemo, { open: true, items: ["Paper A", "Paper B"] }), host as unknown as Element)
    await flush()
    assert.deepEqual(observedItems, ["Paper A", "Paper B"])
    assert.equal(host.children[0]!.children.length, 2)

    // Live zero-match query while still open -> shows empty state
    render(h(MenuDemo, { open: true, items: [] }), host as unknown as Element)
    await flush()
    assert.deepEqual(observedItems, [])
    assert.equal(host.children[0]!.children[0]!.className, "notion-popover-empty")

    // Live query matches again
    render(h(MenuDemo, { open: true, items: ["Paper A"] }), host as unknown as Element)
    await flush()
    assert.deepEqual(observedItems, ["Paper A"])

    // Dismiss (open=false, live items cleared to []) -> retains ["Paper A"] during closing with no empty-state flash
    render(h(MenuDemo, { open: false, items: [] }), host as unknown as Element)
    await flush()
    assert.equal(host.children.length, 1)
    assert.equal(host.children[0]!.getAttribute("data-state"), "closing")
    assert.deepEqual(observedItems, ["Paper A"])
    assert.equal(host.children[0]!.children[0]!.tagName, "BUTTON")

    const root = host.children[0]!
    root.dispatchEvent("animationend", { target: root, currentTarget: root })
    await flush()
    assert.equal(host.children.length, 0)
  } finally {
    cleanupHost(host)
  }
})

test("styles.css and NotionNoteEditor enforce shared popover defaults, sidebar drawer exit motion, and snapshot retention", () => {
  const stylesCss = fs.readFileSync(path.join(WEB_SRC_DIR, "styles.css"), "utf8")
  const noteEditorTsx = fs.readFileSync(path.join(WEB_SRC_DIR, "components/NotionNoteEditor.tsx"), "utf8")

  // Shared anchored-popover default rules appear before consumer popover rules so consumers can override
  const anchoredOpenIdx = stylesCss.indexOf('.anchored-popover[data-state="open"]')
  const anchoredClosingIdx = stylesCss.indexOf('.anchored-popover[data-state="closing"]')
  const tagPopoverIdx = stylesCss.indexOf(".tag-popover {")
  assert.notEqual(anchoredOpenIdx, -1, "styles.css must define .anchored-popover[data-state='open']")
  assert.notEqual(anchoredClosingIdx, -1, "styles.css must define .anchored-popover[data-state='closing']")
  assert.ok(anchoredOpenIdx < tagPopoverIdx, ".anchored-popover defaults must precede consumer popover rules")
  assert.ok(anchoredClosingIdx < tagPopoverIdx, ".anchored-popover closing rule must precede consumer popover rules")
  assert.match(stylesCss, /\.anchored-popover\[data-state="closing"\]\s*\{[^}]*pointer-events:\s*none;/s)
  assert.match(
    stylesCss,
    /\.anchored-popover\[data-state="closing"\]\s*>\s*\.anchored-popover-surface\s*\{[^}]*animation:\s*popoverOut\s+var\(--dur-fast\)\s+var\(--ease-exit-snappy\)\s+both;/s,
  )

  // Shared closing drawer pointer blocking and sidebar drawer left-edge exit motion
  assert.match(stylesCss, /\.drawer-backdrop\[data-state="closing"\]\s*>\s*\*\s*\{[^}]*pointer-events:\s*none;/s)
  assert.match(stylesCss, /@keyframes\s+sidebarDrawerSlideOut\s*\{[\s\S]*?translateX\(-100%\)/)
  assert.match(
    stylesCss,
    /\.sidebar-drawer-panel\[data-state="closing"\]\s*\{[^}]*pointer-events:\s*none;[^}]*animation:\s*sidebarDrawerSlideOut\s+var\(--dur-basic\)\s+var\(--ease-exit-snappy\)\s+both;/s,
  )

  // Forced-colors border for sidebar-drawer-panel
  const forcedIdx = stylesCss.indexOf("@media (forced-colors: active)")
  assert.notEqual(forcedIdx, -1)
  const forcedBlock = stylesCss.slice(forcedIdx, stylesCss.indexOf("@media (prefers-reduced-motion: reduce)"))
  assert.match(forcedBlock, /\.sidebar-drawer-panel\s*\{[^}]*border-right:\s*1px\s+solid\s+CanvasText;/s)

  // NotionNoteEditor uses usePresenceSnapshot for slash and wiki popover lists
  assert.match(noteEditorTsx, /usePresenceSnapshot\(slashOpen\s*\?\s*filteredSlash\s*:\s*null/)
  assert.match(noteEditorTsx, /usePresenceSnapshot\(wikiOpen\s*\?\s*filteredWikiItems\s*:\s*null/)
})

test("useAnimatedPresence onTransitionEnd ignores child events and finishes exit on root transitionend", async () => {
  const host = createHost()
  try {
    function Demo({ open }: { open: boolean }) {
      const { mounted, state, onTransitionEnd } = useAnimatedPresence(open, { timeoutMs: 500 })
      if (!mounted) return null
      return h(
        "nav",
        { className: "pane sidebar", "data-state": state, onTransitionEnd },
        h("div", { className: "sidebar-child" }, "Collections"),
      )
    }

    render(h(Demo, { open: true }), host as unknown as Element)
    await flush()
    const nav = host.children[0]!
    assert.equal(nav.getAttribute("data-state"), "open")

    render(h(Demo, { open: false }), host as unknown as Element)
    await flush()
    assert.equal(host.children.length, 1)
    assert.equal(nav.getAttribute("data-state"), "closing")

    // Child transitionend must be ignored
    const child = nav.children[0]!
    nav.dispatchEvent("transitionend", { target: child, currentTarget: nav })
    await flush()
    assert.equal(host.children.length, 1)

    // Root transitionend finishes exit cleanly
    nav.dispatchEvent("transitionend", { target: nav, currentTarget: nav })
    await flush()
    assert.equal(host.children.length, 0)
  } finally {
    cleanupHost(host)
  }
})

test("SlideOverDrawer in desktop inline mode animates open/closing without occluding native PDF and unmounts on panel animationend", async () => {
  const host = createHost()
  try {
    assert.equal(hasClosingOccludingOverlay.value, false)

    const renderInline = (open: boolean) => {
      render(
        h(
          SlideOverDrawer,
          {
            open,
            asDrawer: false,
            onClose: () => {},
            panelClassName: "pdf-outline-sidebar is-drawer",
            inlinePanelClassName: "pdf-outline-sidebar",
            ariaLabel: "Document outline",
          },
          h("button", { type: "button" }, "Section 1"),
        ),
        host as unknown as Element,
      )
    }

    renderInline(true)
    await flush()
    assert.equal(host.children.length, 1)
    const inlineHost = host.children[0]!
    assert.equal(inlineHost.className, "drawer-inline-host")
    const panel = inlineHost.children[0]!
    assert.equal(panel.className, "pdf-outline-sidebar")
    assert.equal(panel.getAttribute("data-state"), "open")
    assert.equal(panel.getAttribute("aria-hidden"), null)
    assert.notEqual(panel.style.pointerEvents, "none")

    // Close -> panel stays visible in closing state, disables interaction, does NOT occlude native PDF
    renderInline(false)
    await flush()
    assert.equal(host.children.length, 1)
    assert.equal(inlineHost.hidden, false)
    assert.equal(panel.getAttribute("data-state"), "closing")
    assert.equal(panel.getAttribute("aria-hidden"), "true")
    assert.equal(panel.style.pointerEvents, "none")
    assert.equal(hasClosingOccludingOverlay.value, false)

    // Child animationend must not unmount prematurely
    const btn = panel.children[0]!
    panel.dispatchEvent("animationend", { target: btn, currentTarget: panel })
    await flush()
    assert.equal(host.children.length, 1)

    // Panel animationend unmounts cleanly
    panel.dispatchEvent("animationend", { target: panel, currentTarget: panel })
    await flush()
    assert.equal(host.children.length, 0)
    assert.equal(hasClosingOccludingOverlay.value, false)
  } finally {
    cleanupHost(host)
  }
})

test("SlideOverDrawer in desktop inline mode with keepMounted hides after animationend and short-circuits under reduced motion", async () => {
  const host = createHost()
  try {
    const renderCompanion = (open: boolean) => {
      render(
        h(
          SlideOverDrawer,
          {
            open,
            asDrawer: false,
            keepMounted: true,
            onClose: () => {},
            panelClassName: "companion-pane is-drawer",
            inlinePanelClassName: "companion-pane",
            ariaLabel: "Companion pane",
          },
          h("div", { className: "companion-content" }, "Notes"),
        ),
        host as unknown as Element,
      )
    }

    // Initially closed and never opened -> not mounted
    renderCompanion(false)
    assert.equal(host.children.length, 0)

    // Open -> mounted and visible with data-state="open"
    renderCompanion(true)
    await flush()
    assert.equal(host.children.length, 1)
    const inlineHost = host.children[0]!
    const panel = inlineHost.children[0]!
    assert.equal(inlineHost.hidden, false)
    assert.equal(panel.getAttribute("data-state"), "open")

    // Close -> stays visible with data-state="closing", pointerEvents none, aria-hidden true
    renderCompanion(false)
    await flush()
    assert.equal(inlineHost.hidden, false)
    assert.equal(panel.getAttribute("data-state"), "closing")
    assert.equal(panel.getAttribute("aria-hidden"), "true")
    assert.equal(panel.style.pointerEvents, "none")

    // Panel animationend -> keeps DOM mounted with hidden=true and clears data-state
    panel.dispatchEvent("animationend", { target: panel, currentTarget: panel })
    await flush()
    assert.equal(host.children.length, 1)
    assert.equal(inlineHost.hidden, true)
    assert.equal(panel.getAttribute("data-state"), null)

    // Reopen -> becomes visible again with data-state="open"
    renderCompanion(true)
    await flush()
    assert.equal(inlineHost.hidden, false)
    assert.equal(panel.getAttribute("data-state"), "open")

    // Under prefers-reduced-motion: reduce, close hides synchronously without waiting for animationend
    reducedMotionMatches = true
    renderCompanion(false)
    assert.equal(inlineHost.hidden, true)
    assert.equal(panel.getAttribute("data-state"), null)
  } finally {
    cleanupHost(host)
  }
})

test("workspace pane choreography rules cover sidebar, inline outline/companion panes, and floating/native PDF find bar", () => {
  const stylesCss = fs.readFileSync(path.join(WEB_SRC_DIR, "styles.css"), "utf8")
  const inspectorCss = fs.readFileSync(path.join(WEB_SRC_DIR, "components/reader-inspector.css"), "utf8")
  const annotationsCss = fs.readFileSync(path.join(WEB_SRC_DIR, "components/annotations.css"), "utf8")
  const appTsx = fs.readFileSync(path.join(WEB_SRC_DIR, "app.tsx"), "utf8")
  const pdfViewTsx = fs.readFileSync(path.join(WEB_SRC_DIR, "components/PdfView.tsx"), "utf8")

  // Synchronized desktop sidebar push-pull choreography in app.tsx and styles.css
  assert.match(appTsx, /const sidebarCollapsed = !isNarrowViewport && focusMode\.value/)
  assert.match(appTsx, /<Collections collapsed=\{sidebarCollapsed\} \/>/)
  assert.match(stylesCss, /\.app\.browse\s*\{[^}]*transition:\s*grid-template-columns\b/s)
  assert.match(stylesCss, /\.app\.browse\.focus\s*\{[^}]*grid-template-columns:\s*0px minmax\(0, 1fr\);[^}]*transition:\s*grid-template-columns\b/s)
  assert.match(stylesCss, /\.app\.browse\s*>\s*\.sidebar\s*>\s*\.sidebar-inner\s*\{[^}]*width:\s*var\(--sidebar-w\);/s)

  // Inline outline panel keyframes and reduced-motion block in reader-inspector.css
  assert.match(inspectorCss, /@keyframes\s+outlineInlineEnter\s*\{/)
  assert.match(inspectorCss, /@keyframes\s+outlineInlineExit\s*\{/)
  assert.match(inspectorCss, /\.pdf-outline-sidebar:not\(\.is-drawer\)\[data-state="open"\]/)
  assert.match(inspectorCss, /\.pdf-outline-sidebar:not\(\.is-drawer\)\[data-state="closing"\]\s*\{[^}]*pointer-events:\s*none;/s)
  assert.match(inspectorCss, /@media\s*\(prefers-reduced-motion:\s*reduce\)/)

  // Inline companion pane keyframes in styles.css
  assert.match(stylesCss, /@keyframes\s+companionInlineEnter\s*\{/)
  assert.match(stylesCss, /@keyframes\s+companionInlineExit\s*\{/)
  assert.match(stylesCss, /\.companion-pane:not\(\.is-drawer\)\[data-state="open"\]/)
  assert.match(stylesCss, /\.companion-pane:not\(\.is-drawer\)\[data-state="closing"\]\s*\{[^}]*pointer-events:\s*none;/s)

  // PDF find bar presence choreography and PDF.js floating overlay mode
  assert.match(pdfViewTsx, /useAnimatedPresence\(findOpen\)/)
  assert.match(pdfViewTsx, /usePdfJs\s*\?\s*"pdf-find-bar is-floating"\s*:\s*"pdf-find-bar"/)
  assert.match(annotationsCss, /\.pdf-view\s*\{[^}]*position:\s*relative;/s)
  assert.match(stylesCss, /\.pdf-find-bar\.is-floating\s*\{[^}]*position:\s*absolute;/s)
  assert.match(stylesCss, /\.pdf-find-bar\[data-state="open"\]\s*\{[^}]*animation:\s*pdfFindBarIn/s)
  assert.match(stylesCss, /\.pdf-find-bar\[data-state="closing"\]\s*\{[^}]*pointer-events:\s*none;[^}]*animation:\s*pdfFindBarOut/s)
})
