import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"
import { createRef, h, render } from "preact"

const TESTS_DIR = path.dirname(fileURLToPath(import.meta.url))
const WEB_SRC_DIR = path.resolve(TESTS_DIR, "../src")

// Minimal browser-like DOM harness with capture + bubble propagation for window/document/elements.
type EventListenerFn = (event: FakeEvent) => void

class FakeEvent {
  type: string
  key: string
  shiftKey: boolean
  ctrlKey: boolean
  metaKey: boolean
  altKey: boolean
  isComposing: boolean
  bubbles: boolean
  defaultPrevented = false
  propagationStopped = false
  target: FakeNode | null = null
  currentTarget: unknown = null

  constructor(
    type: string,
    init: {
      key?: string
      shiftKey?: boolean
      ctrlKey?: boolean
      metaKey?: boolean
      altKey?: boolean
      isComposing?: boolean
      bubbles?: boolean
    } = {},
  ) {
    this.type = type
    this.key = init.key ?? ""
    this.shiftKey = Boolean(init.shiftKey)
    this.ctrlKey = Boolean(init.ctrlKey)
    this.metaKey = Boolean(init.metaKey)
    this.altKey = Boolean(init.altKey)
    this.isComposing = Boolean(init.isComposing)
    this.bubbles = init.bubbles ?? true
  }

  preventDefault(): void {
    this.defaultPrevented = true
  }

  stopPropagation(): void {
    this.propagationStopped = true
  }
}

class FakeNode {
  nodeType: number
  parentNode: FakeNode | null = null
  childNodes: FakeNode[] = []
  private _data = ""

  constructor(nodeType: number, data = "") {
    this.nodeType = nodeType
    this._data = data
  }

  get data(): string {
    return this._data
  }

  set data(value: string) {
    this._data = String(value)
  }

  get firstChild(): FakeNode | null {
    return this.childNodes[0] ?? null
  }

  get nextSibling(): FakeNode | null {
    if (!this.parentNode) return null
    const idx = this.parentNode.childNodes.indexOf(this)
    return idx >= 0 ? (this.parentNode.childNodes[idx + 1] ?? null) : null
  }

  get isConnected(): boolean {
    let cur: FakeNode | null = this
    while (cur) {
      if (cur === fakeDoc.body || cur === fakeDoc.documentElement) return true
      cur = cur.parentNode
    }
    return false
  }

  appendChild<T extends FakeNode>(child: T): T {
    if (child.parentNode) child.parentNode.removeChild(child)
    child.parentNode = this
    this.childNodes.push(child)
    return child
  }

  insertBefore<T extends FakeNode>(child: T, ref: FakeNode | null): T {
    if (!ref) return this.appendChild(child)
    if (child === ref) return child
    if (child.parentNode) child.parentNode.removeChild(child)
    const idx = this.childNodes.indexOf(ref)
    child.parentNode = this
    if (idx < 0) this.childNodes.push(child)
    else this.childNodes.splice(idx, 0, child)
    return child
  }

  removeChild<T extends FakeNode>(child: T): T {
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

class FakeElement extends FakeNode {
  readonly tagName: string
  readonly localName: string
  style: Record<string, string> & {
    setProperty: (name: string, value: string) => void
    getPropertyValue: (name: string) => string
    removeProperty: (name: string) => void
  } = Object.assign({} as Record<string, string>, {
    setProperty(this: Record<string, string>, name: string, value: string) {
      this[name] = value
    },
    getPropertyValue(this: Record<string, string>, name: string) {
      return this[name] ?? ""
    },
    removeProperty(this: Record<string, string>, name: string) {
      delete this[name]
    },
  })
  attrs = new Map<string, string>()
  private listeners = new Map<string, Set<EventListenerFn>>()
  disabled = false
  inert = false
  tabIndex = 0
  type = ""
  className = ""
  id = ""
  onkeydown: EventListenerFn | null = null
  onclick: EventListenerFn | null = null
  onmousedown: EventListenerFn | null = null
  onfocus: EventListenerFn | null = null
  onmouseenter: EventListenerFn | null = null
  onmouseleave: EventListenerFn | null = null
  oncontextmenu: EventListenerFn | null = null
  focusCount = 0
  rect = { left: 100, top: 100, right: 200, bottom: 130, width: 100, height: 30 }

  constructor(tagName: string) {
    super(1)
    this.tagName = tagName.toUpperCase()
    this.localName = tagName.toLowerCase()
  }

  get parentElement(): FakeElement | null {
    return this.parentNode instanceof FakeElement ? this.parentNode : null
  }

  get children(): FakeElement[] {
    return this.childNodes.filter((n): n is FakeElement => n instanceof FakeElement)
  }

  get offsetWidth(): number {
    return this.rect.width
  }

  get offsetHeight(): number {
    return this.rect.height
  }

  getBoundingClientRect(): DOMRect {
    return { x: this.rect.left, y: this.rect.top, ...this.rect, toJSON: () => ({}) } as DOMRect
  }

  setAttribute(name: string, value: string): void {
    const key = name.toLowerCase()
    const str = String(value)
    this.attrs.set(key, str)
    if (key === "class") this.className = str
    if (key === "id") this.id = str
    if (key === "tabindex") this.tabIndex = Number.parseInt(str, 10)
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
    if (key === "class") return this.className || this.attrs.get("class") || null
    if (key === "id") return this.id || this.attrs.get("id") || null
    return this.attrs.get(key) ?? null
  }

  hasAttribute(name: string): boolean {
    const key = name.toLowerCase()
    if (key === "disabled") return this.disabled || this.attrs.has("disabled")
    if (key === "inert") return this.inert || this.attrs.has("inert")
    return this.attrs.has(key)
  }

  addEventListener(type: string, listener: EventListenerFn): void {
    const key = type.toLowerCase()
    let set = this.listeners.get(key)
    if (!set) {
      set = new Set()
      this.listeners.set(key, set)
    }
    set.add(listener)
  }

  removeEventListener(type: string, listener: EventListenerFn): void {
    this.listeners.get(type.toLowerCase())?.delete(listener)
  }

  matchesPart(part: string): boolean {
    if (part.startsWith(".")) {
      return this.className.split(/\s+/).includes(part.slice(1))
    }
    if (part === '[role="dialog"]') return this.getAttribute("role") === "dialog"
    if (part === '[role="menu"]') return this.getAttribute("role") === "menu"
    if (part === '[role="menuitem"]') return this.getAttribute("role") === "menuitem"
    if (part === '[role="menuitemcheckbox"]') return this.getAttribute("role") === "menuitemcheckbox"
    if (part === "[hidden]") return this.hasAttribute("hidden")
    if (part === "[inert]") return this.inert || this.hasAttribute("inert")
    if (part === "fieldset[disabled]") return this.localName === "fieldset" && (this.disabled || this.hasAttribute("disabled"))
    if (part === "legend") return this.localName === "legend"
    return false
  }

  closest(selector: string): FakeElement | null {
    const parts = selector.split(",").map((s) => s.trim())
    let cur: FakeNode | null = this
    while (cur) {
      if (cur instanceof FakeElement) {
        for (const part of parts) {
          if (cur.matchesPart(part)) return cur
        }
      }
      cur = cur.parentNode
    }
    return null
  }

  private matchesFocusableSelector(): boolean {
    const tag = this.localName
    const isDisabled = this.disabled || this.hasAttribute("disabled")
    if ((tag === "a" || tag === "area") && this.hasAttribute("href")) return true
    if (tag === "button" && !isDisabled) return true
    if (tag === "input" && !isDisabled && this.getAttribute("type") !== "hidden") return true
    if ((tag === "select" || tag === "textarea") && !isDisabled) return true
    if (this.hasAttribute("tabindex") || this.tabIndex < 0) return true
    return false
  }

  querySelector(selector: string): FakeElement | null {
    return this.querySelectorAll(selector)[0] ?? null
  }

  querySelectorAll(selector: string): FakeElement[] {
    const out: FakeElement[] = []
    const isFocusableQuery = selector.includes("button:not([disabled])")
    const parts = selector.split(",").map((s) => s.trim())
    const walk = (node: FakeNode) => {
      for (const child of node.childNodes) {
        if (!(child instanceof FakeElement)) continue
        if (isFocusableQuery) {
          if (child.matchesFocusableSelector()) out.push(child)
        } else if (parts.some((p) => child.matchesPart(p))) {
          out.push(child)
        }
        walk(child)
      }
    }
    walk(this)
    return out
  }

  focus(): void {
    if (this.disabled || this.inert || this.closest("[inert]")) return
    this.focusCount += 1
    fakeDoc.activeElement = this
  }

  dispatchEvent(event: FakeEvent): boolean {
    event.target = this
    // 1. Window capture
    for (const listener of [...(fakeWindow.captureListeners.get(event.type) ?? [])]) {
      event.currentTarget = fakeWindow
      listener(event)
      if (event.propagationStopped) return !event.defaultPrevented
    }
    // 2. Document capture
    for (const listener of [...(fakeDoc.captureListeners.get(event.type) ?? [])]) {
      event.currentTarget = fakeDoc
      listener(event)
      if (event.propagationStopped) return !event.defaultPrevented
    }
    // 3. Target + ancestor bubble
    let cur: FakeNode | null = this
    while (cur && !event.propagationStopped) {
      if (cur instanceof FakeElement) {
        event.currentTarget = cur
        for (const listener of [...(cur.listeners.get(event.type) ?? [])]) {
          listener.call(cur, event)
        }
        if (!event.bubbles) return !event.defaultPrevented
      }
      cur = cur.parentNode
    }
    // 4. Document bubble
    if (!event.propagationStopped) {
      for (const listener of [...(fakeDoc.bubbleListeners.get(event.type) ?? [])]) {
        event.currentTarget = fakeDoc
        listener(event)
        if (event.propagationStopped) return !event.defaultPrevented
      }
    }
    // 5. Window bubble
    if (!event.propagationStopped) {
      for (const listener of [...(fakeWindow.bubbleListeners.get(event.type) ?? [])]) {
        event.currentTarget = fakeWindow
        listener(event)
      }
    }
    return !event.defaultPrevented
  }
}

class FakeDocument {
  documentElement = new FakeElement("html")
  body = new FakeElement("body")
  activeElement: FakeElement | null = null
  defaultView = null
  captureListeners = new Map<string, Set<EventListenerFn>>()
  bubbleListeners = new Map<string, Set<EventListenerFn>>()

  constructor() {
    this.documentElement.appendChild(this.body)
    ;(this.documentElement as unknown as { dataset: Record<string, string> }).dataset = { platform: "macos" }
  }

  createElement(tag: string): FakeElement {
    return new FakeElement(tag)
  }

  createElementNS(_ns: string, tag: string): FakeElement {
    return new FakeElement(tag)
  }

  createTextNode(text: string): FakeNode {
    return new FakeNode(3, text)
  }

  querySelector(selector: string): FakeElement | null {
    return this.body.querySelector(selector)
  }

  addEventListener(type: string, listener: EventListenerFn, capture = false): void {
    const map = capture ? this.captureListeners : this.bubbleListeners
    let set = map.get(type)
    if (!set) {
      set = new Set()
      map.set(type, set)
    }
    set.add(listener)
  }

  removeEventListener(type: string, listener: EventListenerFn, capture = false): void {
    const map = capture ? this.captureListeners : this.bubbleListeners
    map.get(type)?.delete(listener)
  }
}

const fakeDoc = new FakeDocument()
const memoryStorage = new Map<string, string>()
const fakeWindow = {
  innerWidth: 900,
  innerHeight: 760,
  captureListeners: new Map<string, Set<EventListenerFn>>(),
  bubbleListeners: new Map<string, Set<EventListenerFn>>(),
  localStorage: {
    getItem: (k: string) => memoryStorage.get(k) ?? null,
    setItem: (k: string, v: string) => memoryStorage.set(k, String(v)),
    removeItem: (k: string) => memoryStorage.delete(k),
  },
  navigator: { language: "en-US" },
  location: { search: "" },
  addEventListener(type: string, listener: EventListenerFn, capture = false) {
    const map = capture ? this.captureListeners : this.bubbleListeners
    let set = map.get(type)
    if (!set) {
      set = new Set()
      map.set(type, set)
    }
    set.add(listener)
  },
  removeEventListener(type: string, listener: EventListenerFn, capture = false) {
    const map = capture ? this.captureListeners : this.bubbleListeners
    map.get(type)?.delete(listener)
  },
  setTimeout: globalThis.setTimeout.bind(globalThis),
  clearTimeout: globalThis.clearTimeout.bind(globalThis),
  requestAnimationFrame: (cb: FrameRequestCallback) => {
    cb(Date.now())
    return 1
  },
  cancelAnimationFrame: () => {},
}

Object.defineProperty(globalThis, "document", { configurable: true, value: fakeDoc })
Object.defineProperty(globalThis, "window", { configurable: true, value: fakeWindow })
Object.defineProperty(globalThis, "localStorage", { configurable: true, value: fakeWindow.localStorage })
Object.defineProperty(globalThis, "requestAnimationFrame", { configurable: true, value: fakeWindow.requestAnimationFrame })
Object.defineProperty(globalThis, "cancelAnimationFrame", { configurable: true, value: fakeWindow.cancelAnimationFrame })
Object.defineProperty(globalThis, "__QUILLORE_DEV_PDF__", { configurable: true, value: false })

const { modalStack, createModalStackManager } = await import("../src/components/modal-focus.ts")
const { SlideOverDrawer } = await import("../src/components/SlideOverDrawer.tsx")
const { ModalDialog } = await import("../src/components/ModalDialog.tsx")
const { AnchoredPopover } = await import("../src/components/AnchoredPopover.tsx")
const { GlobalContextMenu, openContextMenuAt, closeContextMenu, contextMenuOpen } = await import(
  "../src/components/ContextMenu.tsx"
)
const { EditToast } = await import("../src/components/EditToast.tsx")
const { WikiHoverCard } = await import("../src/components/CompanionPane.tsx")
const { LiveAnnouncer } = await import("../src/components/a11y/LiveAnnouncer.tsx")
const { restorePopoverFocus } = await import("../src/components/popover-focus.ts")
const editState = await import("../src/edit-state.ts")

async function flush(): Promise<void> {
  for (let i = 0; i < 3; i += 1) {
    await new Promise((resolve) => setTimeout(resolve, 0))
  }
}

function createThemeMount() {
  fakeDoc.body.childNodes = []
  fakeDoc.activeElement = null
  const appHost = fakeDoc.createElement("div")
  appHost.setAttribute("id", "app")
  fakeDoc.body.appendChild(appHost)
  return {
    appHost,
    getThemeRoot(): FakeElement {
      const root = fakeDoc.querySelector(".radix-themes")
      assert.ok(root, "Expected .radix-themes container")
      return root
    },
    renderInTheme(children: unknown) {
      render(h("div", { className: "radix-themes" }, children as never), appHost as unknown as Element)
    },
    cleanup() {
      closeContextMenu()
      editState.dismissEditToast()
      render(null, appHost as unknown as Element)
      fakeDoc.body.childNodes = []
      fakeDoc.activeElement = null
    },
  }
}

function pressKey(
  target: FakeElement,
  key: string,
  opts: { shiftKey?: boolean; isComposing?: boolean } = {},
): FakeEvent {
  const ev = new FakeEvent("keydown", { key, shiftKey: opts.shiftKey, isComposing: opts.isComposing, bubbles: true })
  target.dispatchEvent(ev)
  return ev
}

function assertActiveElement(expected: FakeElement | null, label: string): void {
  const actual = fakeDoc.activeElement
  assert.ok(
    actual === expected,
    `Expected activeElement to be ${label} (${expected ? `${expected.tagName}.${expected.className}` : "null"}), got ${actual ? `${actual.tagName}.${actual.className}` : "null"}`,
  )
}

test("SlideOverDrawer portals to .radix-themes and marks outer app chrome inert while keeping toast layer and live announcer interactive", async () => {
  const { getThemeRoot, renderInTheme, cleanup } = createThemeMount()
  try {
    const outerTriggerRef = createRef<HTMLButtonElement>()
    const drawerBtnRef = createRef<HTMLButtonElement>()
    let drawerOpen = false

    const renderApp = () => {
      renderInTheme([
        h(
          "div",
          { className: "app" },
          h("aside", { className: "sidebar" }, h("button", { type: "button" }, "Sidebar")),
          h(
            "main",
            { className: "desk" },
            h("header", { className: "desk-header" }, h("button", { ref: outerTriggerRef, type: "button" }, "Toggle")),
            h(
              "div",
              { className: "desk-workspace" },
              h(
                SlideOverDrawer,
                {
                  open: drawerOpen,
                  onClose: () => {
                    drawerOpen = false
                  },
                  backdropClassName: "desk-drawer-backdrop",
                  panelClassName: "desk-inspector is-drawer",
                  ariaLabel: "Inspector",
                },
                h("button", { ref: drawerBtnRef, type: "button" }, "Inside Drawer"),
              ),
            ),
          ),
        ),
        h("div", { className: "toast-layer", "data-toast-layer": "", "data-inert-exempt": "" }, h(EditToast, null)),
        h(LiveAnnouncer, null),
      ])
    }

    renderApp()
    await flush()

    const themeRoot = getThemeRoot()
    const outerTrigger = outerTriggerRef.current as unknown as FakeElement
    outerTrigger.focus()
    assert.equal(fakeDoc.activeElement, outerTrigger)

    drawerOpen = true
    renderApp()
    await flush()

    const appEl = themeRoot.children.find((el) => el.className === "app")!
    const toastLayer = themeRoot.children.find((el) => el.hasAttribute("data-toast-layer"))!
    const liveAnnouncerEl = themeRoot.children.find((el) => el.hasAttribute("data-live-announcer"))!
    const drawerBackdrop = themeRoot.children.find((el) => el.className.includes("drawer-backdrop"))

    // Drawer is portaled to .radix-themes (NOT inside .desk-workspace)
    assert.ok(drawerBackdrop, "SlideOverDrawer must portal to .radix-themes")
    assert.equal(drawerBackdrop.parentElement, themeRoot)
    assert.equal(appEl.contains(drawerBackdrop), false)

    // Entire .app shell (including sidebar, desk header, workspace) is inert
    assert.equal(appEl.inert, true)
    assert.equal(appEl.hasAttribute("inert"), true)

    // Toast layer and LiveAnnouncer stay non-inert
    assert.equal(toastLayer.inert, false)
    assert.equal(liveAnnouncerEl.inert, false)
    assert.equal(drawerBackdrop.inert, false)
    assert.equal(fakeDoc.activeElement, drawerBtnRef.current as unknown as FakeElement)

    // Escape closes drawer, un-inerts .app, and restores focus to outer trigger
    pressKey(fakeDoc.activeElement!, "Escape")
    assert.equal(drawerOpen, false)
    renderApp()
    await flush()

    assert.equal(appEl.inert, false)
    assert.equal(fakeDoc.activeElement, outerTrigger)
    assert.equal(modalStack.getStackSize(), 0)
  } finally {
    cleanup()
  }
})

test("AnchoredPopover inside SlideOverDrawer supports inner Escape, Escape dismissal, outside click, Tab/Shift+Tab exit, and trigger focus return", async () => {
  const { getThemeRoot, renderInTheme, cleanup } = createThemeMount()
  try {
    const outerBtnRef = createRef<HTMLButtonElement>()
    const popoverTriggerRef = createRef<HTMLButtonElement>()
    const nextDrawerBtnRef = createRef<HTMLButtonElement>()
    const popoverInputRef = createRef<HTMLInputElement>()
    const popoverLastBtnRef = createRef<HTMLButtonElement>()

    let drawerOpen = false
    let popoverOpen = false
    let query = "ai"
    let drawerCloses = 0
    let popoverCloses = 0

    const renderApp = () => {
      renderInTheme([
        h("div", { className: "app" }, h("button", { ref: outerBtnRef, type: "button" }, "Outer")),
        h(
          SlideOverDrawer,
          {
            open: drawerOpen,
            onClose: () => {
              drawerCloses += 1
              drawerOpen = false
            },
            panelClassName: "desk-inspector is-drawer",
            ariaLabel: "Inspector",
          },
          h("button", { ref: popoverTriggerRef, type: "button" }, "Add Tag"),
          h(
            AnchoredPopover,
            {
              open: popoverOpen,
              onClose: () => {
                popoverCloses += 1
                popoverOpen = false
              },
              anchorRef: popoverTriggerRef,
              triggerRef: popoverTriggerRef,
              initialFocusRef: popoverInputRef,
              className: "edit-pop",
              ariaLabel: "Tags",
            },
            h("input", {
              ref: popoverInputRef,
              value: query,
              onKeyDown: (ev: KeyboardEvent) => {
                if (ev.key === "Escape" && query) {
                  ev.preventDefault()
                  ev.stopPropagation()
                  query = ""
                }
              },
            }),
            h("button", { ref: popoverLastBtnRef, type: "button" }, "Apply"),
          ),
          h("button", { ref: nextDrawerBtnRef, type: "button" }, "Next In Drawer"),
        ),
      ])
    }

    renderApp()
    await flush()

    drawerOpen = true
    renderApp()
    await flush()

    popoverOpen = true
    renderApp()
    await flush()

    const themeRoot = getThemeRoot()
    const appEl = themeRoot.children.find((el) => el.className === "app")!
    const drawerBackdrop = themeRoot.children.find((el) => el.className.includes("drawer-backdrop"))!
    const popoverEl = themeRoot.children.find((el) => el.querySelector(".edit-pop") !== null)!
    const triggerEl = popoverTriggerRef.current as unknown as FakeElement
    const nextDrawerBtn = nextDrawerBtnRef.current as unknown as FakeElement
    const inputEl = popoverInputRef.current as unknown as FakeElement
    const lastBtnEl = popoverLastBtnRef.current as unknown as FakeElement

    assert.equal(appEl.inert, true)
    assert.equal(drawerBackdrop.inert, false)
    assert.equal(popoverEl.inert, false)
    assert.equal(popoverEl.style.zIndex, "var(--z-popover)")
    assert.equal(fakeDoc.activeElement, inputEl)

    // 1. First Escape is consumed by inner search input -> neither popover nor drawer closes
    pressKey(inputEl, "Escape")
    assert.equal(query, "")
    assert.equal(popoverOpen, true)
    assert.equal(drawerOpen, true)
    assert.equal(popoverCloses, 0)
    assert.equal(drawerCloses, 0)

    // 2. Second Escape closes ONLY the popover and restores focus to trigger inside drawer
    renderApp()
    await flush()
    pressKey(inputEl, "Escape")
    assert.equal(popoverOpen, false)
    assert.equal(drawerOpen, true)
    assert.equal(popoverCloses, 1)
    assert.equal(drawerCloses, 0)

    renderApp()
    await flush()
    assert.equal(fakeDoc.activeElement, triggerEl)

    // 3. Reopen popover and dismiss via outside click -> closes ONLY popover
    popoverOpen = true
    renderApp()
    await flush()
    const outsideClick = new FakeEvent("pointerdown", { bubbles: true })
    nextDrawerBtn.dispatchEvent(outsideClick)
    assert.equal(popoverOpen, false)
    assert.equal(drawerOpen, true)
    assert.equal(popoverCloses, 2)
    assert.equal(drawerCloses, 0)
    renderApp()
    await flush()

    // 4. Reopen popover and forward Tab from last control -> closes popover and focuses nextDrawerBtn
    popoverOpen = true
    renderApp()
    await flush()
    const lastBtn2 = popoverLastBtnRef.current as unknown as FakeElement
    lastBtn2.focus()
    const tabEv = pressKey(lastBtn2, "Tab")
    assert.equal(tabEv.defaultPrevented, true)
    assert.equal(popoverOpen, false)
    assert.equal(drawerOpen, true)
    assert.equal(fakeDoc.activeElement, nextDrawerBtn)
    renderApp()
    await flush()
    assert.equal(fakeDoc.activeElement, nextDrawerBtn)

    // 5. Reopen popover and Shift+Tab from first control -> closes popover and focuses triggerEl
    popoverOpen = true
    renderApp()
    await flush()
    const firstInput3 = popoverInputRef.current as unknown as FakeElement
    firstInput3.focus()
    const shiftTabEv = pressKey(firstInput3, "Tab", { shiftKey: true })
    assert.equal(shiftTabEv.defaultPrevented, true)
    assert.equal(popoverOpen, false)
    assert.equal(drawerOpen, true)
    assert.equal(fakeDoc.activeElement, triggerEl)
    renderApp()
    await flush()
    assert.equal(fakeDoc.activeElement, triggerEl)

    // 6. Now Escape closes the drawer itself
    pressKey(triggerEl, "Escape")
    assert.equal(drawerOpen, false)
    assert.equal(drawerCloses, 1)
    renderApp()
    await flush()
    assert.equal(modalStack.getStackSize(), 0)
  } finally {
    cleanup()
  }
})

test("GlobalContextMenu over SlideOverDrawer and ModalDialog closes only the menu on Escape and keeps host surface open", async () => {
  const { getThemeRoot, renderInTheme, cleanup } = createThemeMount()
  try {
    const drawerTriggerRef = createRef<HTMLButtonElement>()
    const modalTriggerRef = createRef<HTMLButtonElement>()
    let drawerOpen = false
    let modalOpen = false
    let drawerCloses = 0
    let modalCloses = 0

    const renderApp = () => {
      renderInTheme([
        h("div", { className: "app" }),
        h(
          SlideOverDrawer,
          {
            open: drawerOpen,
            onClose: () => {
              drawerCloses += 1
              drawerOpen = false
            },
            panelClassName: "desk-inspector is-drawer",
            ariaLabel: "Inspector",
          },
          h("button", { ref: drawerTriggerRef, type: "button" }, "Cite"),
        ),
        h(
          ModalDialog,
          {
            open: modalOpen,
            onClose: () => {
              modalCloses += 1
              modalOpen = false
            },
            backdropClassName: "modal-backdrop",
            dialogClassName: "modal-panel",
            ariaLabel: "Conflicts",
          },
          h("button", { ref: modalTriggerRef, type: "button" }, "Row Action"),
        ),
        h(GlobalContextMenu, null),
      ])
    }

    renderApp()
    await flush()

    drawerOpen = true
    renderApp()
    await flush()

    const themeRoot = getThemeRoot()
    const drawerTrigger = drawerTriggerRef.current as unknown as FakeElement
    drawerTrigger.focus()

    // Open context menu with submenu over SlideOverDrawer
    openContextMenuAt(
      50,
      50,
      [
        {
          type: "item",
          label: "Export",
          children: [{ type: "item", label: "BibTeX", onSelect: () => {} }],
        },
        { type: "item", label: "Copy", onSelect: () => {} },
      ],
      { triggerElement: drawerTrigger as unknown as HTMLElement },
    )
    renderApp()
    await flush()

    const ctxMenu = themeRoot.querySelector(".ctx-menu")!
    assert.ok(ctxMenu)
    assert.equal(ctxMenu.inert, false)
    assert.equal(contextMenuOpen.value, true)

    // Open submenu and press Escape -> closes ONLY submenu
    const firstItem = fakeDoc.activeElement!
    pressKey(firstItem, "ArrowRight")
    renderApp()
    await flush()
    assert.equal(themeRoot.querySelectorAll('[role="menu"]').length, 2)

    pressKey(fakeDoc.activeElement!, "Escape")
    renderApp()
    await flush()
    assert.equal(themeRoot.querySelectorAll('[role="menu"]').length, 1)
    assert.equal(contextMenuOpen.value, true)
    assert.equal(drawerOpen, true)
    assert.equal(drawerCloses, 0)

    // Press Escape on root menu -> closes ONLY menu, restores focus to drawerTrigger, drawer stays open
    pressKey(fakeDoc.activeElement!, "Escape")
    renderApp()
    await flush()
    assert.equal(contextMenuOpen.value, false)
    assert.equal(drawerOpen, true)
    assert.equal(drawerCloses, 0)
    assert.equal(fakeDoc.activeElement, drawerTrigger)

    // Open context menu again and press Escape when target is outside .ctx-menu (body)
    openContextMenuAt(50, 50, [{ type: "item", label: "Copy", onSelect: () => {} }], {
      triggerElement: drawerTrigger as unknown as HTMLElement,
    })
    renderApp()
    await flush()
    pressKey(fakeDoc.body, "Escape")
    renderApp()
    await flush()
    assert.equal(contextMenuOpen.value, false)
    assert.equal(drawerOpen, true)
    assert.equal(drawerCloses, 0)
    assert.equal(fakeDoc.activeElement, drawerTrigger)

    // Now test ModalDialog + GlobalContextMenu
    modalOpen = true
    renderApp()
    await flush()
    const modalTrigger = modalTriggerRef.current as unknown as FakeElement
    assert.equal(fakeDoc.activeElement, modalTrigger)

    openContextMenuAt(60, 60, [{ type: "item", label: "Keep Local", onSelect: () => {} }], {
      triggerElement: modalTrigger as unknown as HTMLElement,
    })
    renderApp()
    await flush()
    assert.equal(contextMenuOpen.value, true)

    pressKey(fakeDoc.activeElement!, "Escape")
    renderApp()
    await flush()
    assert.equal(contextMenuOpen.value, false)
    assert.equal(modalOpen, true)
    assert.equal(modalCloses, 0)
    assert.equal(drawerOpen, true)
    assert.equal(drawerCloses, 0)
    assert.equal(fakeDoc.activeElement, modalTrigger)

    // Close modal then drawer
    modalOpen = false
    drawerOpen = false
    renderApp()
    await flush()
    assert.equal(modalStack.getStackSize(), 0)
  } finally {
    cleanup()
  }
})

test("EditToast stays non-inert and interactive above open ModalDialog and modal-hosted AnchoredPopover layers above --z-modal", async () => {
  const { getThemeRoot, renderInTheme, cleanup } = createThemeMount()
  try {
    const modalBtnRef = createRef<HTMLButtonElement>()
    let modalOpen = true
    let popoverOpen = false
    let undoCalls = 0

    editState.showEditToast("Conflict resolved", () => {
      undoCalls += 1
    })

    const renderApp = () => {
      renderInTheme([
        h("div", { className: "app" }),
        h(
          ModalDialog,
          {
            open: modalOpen,
            onClose: () => {
              modalOpen = false
            },
            backdropClassName: "modal-backdrop",
            dialogClassName: "modal-panel conflicts-modal",
            ariaLabel: "Sync Conflicts",
          },
          h("button", { ref: modalBtnRef, type: "button" }, "Resolve"),
          h(
            AnchoredPopover,
            {
              open: popoverOpen,
              onClose: () => {
                popoverOpen = false
              },
              anchorRef: modalBtnRef,
              triggerRef: modalBtnRef,
              className: "modal-popover",
            },
            h("button", { type: "button" }, "Option"),
          ),
        ),
        h("div", { className: "toast-layer", "data-toast-layer": "", "data-inert-exempt": "" }, h(EditToast, null)),
        h(LiveAnnouncer, null),
      ])
    }

    renderApp()
    await flush()

    popoverOpen = true
    renderApp()
    await flush()

    const themeRoot = getThemeRoot()
    const appEl = themeRoot.children.find((el) => el.className === "app")!
    const toastLayer = themeRoot.children.find((el) => el.hasAttribute("data-toast-layer"))!
    const toastEl = toastLayer.querySelector(".edit-toast")!
    const modalPopover = themeRoot.children.find((el) => el.querySelector(".modal-popover") !== null)!

    assert.equal(appEl.inert, true)
    assert.equal(toastLayer.inert, false)
    assert.ok(toastEl, "EditToast must render inside .toast-layer")
    assert.equal(modalPopover.style.zIndex, "var(--z-modal-popover)")

    // Clicking Undo on EditToast works while ConflictsModal stays open
    const undoBtn = toastEl.querySelector(".edit-toast-undo")!
    assert.ok(undoBtn)
    undoBtn.focus()
    assert.equal(fakeDoc.activeElement, undoBtn)
    undoBtn.dispatchEvent(new FakeEvent("click", { bubbles: true }))
    assert.equal(undoCalls, 1)
    assert.equal(editState.editToast.value, null)
    assert.equal(modalOpen, true)

    // Show another toast and verify Close button works while modal stays open
    editState.showEditToast("Saved")
    renderApp()
    await flush()
    const closeBtn = toastLayer.querySelector(".edit-toast-close")!
    assert.ok(closeBtn)
    closeBtn.dispatchEvent(new FakeEvent("click", { bubbles: true }))
    assert.equal(editState.editToast.value, null)
    assert.equal(modalOpen, true)

    popoverOpen = false
    modalOpen = false
    renderApp()
    await flush()
    assert.equal(modalStack.getStackSize(), 0)
  } finally {
    cleanup()
  }
})

test("restorePopoverFocus restores focus into active host drawer/modal but aborts when a different modal owns focus", () => {
  const win = {
    addEventListener: () => {},
    removeEventListener: () => {},
  }
  const manager = createModalStackManager(fakeDoc as unknown as Parameters<typeof createModalStackManager>[0], win)

  const root = fakeDoc.body.appendChild(fakeDoc.createElement("div"))
  const drawerBackdrop = root.appendChild(fakeDoc.createElement("div"))
  const drawerPanel = drawerBackdrop.appendChild(fakeDoc.createElement("aside"))
  drawerPanel.setAttribute("role", "dialog")
  const drawerTrigger = drawerPanel.appendChild(fakeDoc.createElement("button"))

  const modalBackdrop = root.appendChild(fakeDoc.createElement("div"))
  const modalPanel = modalBackdrop.appendChild(fakeDoc.createElement("div"))
  modalPanel.setAttribute("role", "dialog")
  const modalInput = modalPanel.appendChild(fakeDoc.createElement("input"))

  const hDrawer = manager.register({
    kind: "drawer",
    rootEl: drawerBackdrop as unknown as Parameters<typeof manager.register>[0]["rootEl"],
    dialogEl: drawerPanel as unknown as Parameters<typeof manager.register>[0]["dialogEl"],
    onClose: () => {},
  })

  // Active host is drawer -> restoring to drawerTrigger succeeds even when activeElement is inside drawer
  fakeDoc.activeElement = drawerPanel
  assert.equal(
    restorePopoverFocus({
      trigger: drawerTrigger,
      doc: fakeDoc as unknown as Parameters<typeof restorePopoverFocus>[0]["doc"],
      modalStack: manager,
    }),
    true,
  )
  assert.equal(fakeDoc.activeElement, drawerTrigger)

  // A newer modal opens on top of drawer -> restoring to drawerTrigger must abort
  const hModal = manager.register({
    kind: "modal",
    rootEl: modalBackdrop as unknown as Parameters<typeof manager.register>[0]["rootEl"],
    dialogEl: modalPanel as unknown as Parameters<typeof manager.register>[0]["dialogEl"],
    initialFocusEl: modalInput as unknown as Parameters<typeof manager.register>[0]["initialFocusEl"],
    onClose: () => {},
  })

  assert.equal(
    restorePopoverFocus({
      trigger: drawerTrigger,
      doc: fakeDoc as unknown as Parameters<typeof restorePopoverFocus>[0]["doc"],
      modalStack: manager,
    }),
    false,
  )
  assert.equal(fakeDoc.activeElement, modalInput)

  hModal.unregister()
  hDrawer.unregister()
  fakeDoc.body.removeChild(root)
})

test("multi-modal stacking over SlideOverDrawer preserves LIFO Escape, inert toggling, and lower-modal unmount focus handoff", async () => {
  const { getThemeRoot, renderInTheme, cleanup } = createThemeMount()
  try {
    const outerTriggerRef = createRef<HTMLButtonElement>()
    const drawerBtnRef = createRef<HTMLButtonElement>()
    const modal1InputRef = createRef<HTMLInputElement>()
    const modal2BtnRef = createRef<HTMLButtonElement>()

    let drawerOpen = false
    let modal1Open = false
    let modal2Open = false
    let drawerCloses = 0
    let modal1Closes = 0
    let modal2Closes = 0

    const renderApp = () => {
      renderInTheme([
        h("div", { className: "app" }, h("button", { ref: outerTriggerRef, type: "button" }, "Outer Trigger")),
        h(
          SlideOverDrawer,
          {
            open: drawerOpen,
            onClose: () => {
              drawerCloses += 1
              drawerOpen = false
            },
            panelClassName: "desk-inspector is-drawer",
            ariaLabel: "Inspector",
          },
          h("button", { ref: drawerBtnRef, type: "button" }, "Edit Item"),
        ),
        h(
          ModalDialog,
          {
            open: modal1Open,
            onClose: () => {
              modal1Closes += 1
              modal1Open = false
            },
            backdropClassName: "modal-backdrop modal1-backdrop",
            dialogClassName: "modal-panel",
            initialFocusRef: modal1InputRef,
            ariaLabel: "Modal 1",
          },
          h("input", { ref: modal1InputRef }),
        ),
        h(
          ModalDialog,
          {
            open: modal2Open,
            onClose: () => {
              modal2Closes += 1
              modal2Open = false
            },
            backdropClassName: "modal-backdrop modal2-backdrop",
            dialogClassName: "modal-panel",
            ariaLabel: "Modal 2",
          },
          h("button", { ref: modal2BtnRef, type: "button" }, "Confirm"),
        ),
      ])
    }

    renderApp()
    await flush()
    const themeRoot = getThemeRoot()
    const outerTrigger = outerTriggerRef.current as unknown as FakeElement
    outerTrigger.focus()

    // Open drawer -> modal1 -> modal2
    drawerOpen = true
    renderApp()
    await flush()
    const drawerBtn = drawerBtnRef.current as unknown as FakeElement
    assertActiveElement(drawerBtn, "drawerBtn")

    modal1Open = true
    renderApp()
    await flush()
    const modal1Input = modal1InputRef.current as unknown as FakeElement
    assertActiveElement(modal1Input, "modal1Input")

    modal2Open = true
    renderApp()
    await flush()
    const modal2Btn = modal2BtnRef.current as unknown as FakeElement
    assertActiveElement(modal2Btn, "modal2Btn")

    const drawerBackdrop = themeRoot.children.find((el) => el.className.includes("drawer-backdrop"))!
    const modal1Backdrop = themeRoot.children.find((el) => el.className.includes("modal1-backdrop"))!
    const modal2Backdrop = themeRoot.children.find((el) => el.className.includes("modal2-backdrop"))!

    assert.equal(drawerBackdrop.inert, true)
    assert.equal(modal1Backdrop.inert, true)
    assert.equal(modal2Backdrop.inert, false)

    // Lower modal1 unmounts beneath modal2 -> focus stays on modal2, and previousFocus transfers to drawerBtn
    modal1Open = false
    renderApp()
    await flush()
    assertActiveElement(modal2Btn, "modal2Btn")

    // Escape closes modal2 and restores focus to drawerBtn (transferred from modal1)
    pressKey(modal2Btn, "Escape")
    assert.equal(modal2Closes, 1)
    assert.equal(modal1Closes, 0)
    assert.equal(drawerCloses, 0)
    renderApp()
    await flush()

    assert.equal(drawerBackdrop.inert, false)
    assertActiveElement(drawerBtn, "drawerBtn")

    // Escape closes drawer and restores focus to outerTrigger
    pressKey(drawerBtn, "Escape")
    assert.equal(drawerCloses, 1)
    renderApp()
    await flush()
    assertActiveElement(outerTrigger, "outerTrigger")
    assert.equal(modalStack.getStackSize(), 0)
  } finally {
    cleanup()
  }
})

test("z-index tokens and stylesheets layer toasts and modal popovers above --z-modal and fix .drawer-backdrop to viewport", () => {
  const tokensCss = fs.readFileSync(path.join(WEB_SRC_DIR, "tokens.css"), "utf8")
  const editingCss = fs.readFileSync(path.join(WEB_SRC_DIR, "components/editing.css"), "utf8")
  const stylesCss = fs.readFileSync(path.join(WEB_SRC_DIR, "styles.css"), "utf8")
  const appTsx = fs.readFileSync(path.join(WEB_SRC_DIR, "app.tsx"), "utf8")

  const readToken = (name: string): number => {
    const match = tokensCss.match(new RegExp(`${name}:\\s*(\\d+)`))
    assert.ok(match, `Expected ${name} in tokens.css`)
    return Number(match[1])
  }

  const zOverlay = readToken("--z-overlay")
  const zPopover = readToken("--z-popover")
  const zModal = readToken("--z-modal")
  const zModalPopover = readToken("--z-modal-popover")
  const zToast = readToken("--z-toast")
  const zMenu = readToken("--z-menu")

  assert.ok(zPopover > zOverlay, "--z-popover must be above --z-overlay")
  assert.ok(zModalPopover > zModal, "--z-modal-popover must be above --z-modal")
  assert.ok(zToast > zModal, "--z-toast must be above --z-modal")
  assert.ok(zMenu > zToast, "--z-menu must be above --z-toast")

  assert.match(editingCss, /\.toast-layer\s*\{[\s\S]*?z-index:\s*var\(--z-toast\)/)
  assert.match(editingCss, /\.edit-toast\s*\{[\s\S]*?z-index:\s*var\(--z-toast\)/)
  assert.match(stylesCss, /\.drawer-backdrop\s*\{[\s\S]*?position:\s*fixed/)
  assert.match(stylesCss, /\.wiki-hover-card\s*\{[\s\S]*?z-index:\s*var\(--z-popover\)/)
  assert.match(appTsx, /data-toast-layer=""/)
  assert.match(appTsx, /<EditToast\s*\/>/)
})

test("WikiHoverCard portals to .radix-themes with data-inert-exempt and stays interactive above SlideOverDrawer", async () => {
  const { getThemeRoot, renderInTheme, cleanup } = createThemeMount()
  try {
    let drawerOpen = false
    let drawerCloses = 0
    let tooltipOpen = false
    let enterCount = 0
    let leaveCount = 0

    const tooltip = {
      title: "Test Paper",
      excerpt: "Preview excerpt",
      anchorRect: { left: 500, top: 200, right: 620, bottom: 220, width: 120, height: 20 } as DOMRect,
    }

    const renderApp = () => {
      renderInTheme([
        h("div", { className: "app" }),
        h(
          SlideOverDrawer,
          {
            open: drawerOpen,
            asDrawer: true,
            onClose: () => {
              drawerCloses += 1
              drawerOpen = false
            },
            backdropClassName: "companion-drawer-backdrop",
            panelClassName: "companion-pane is-drawer",
            panelStyle: { "--companion-w": "360px" },
            ariaLabel: "Companion",
          },
          h("button", { type: "button" }, "Note Link"),
          tooltipOpen
            ? h(WikiHoverCard, {
                tooltip,
                id: "wiki-hover-tooltip",
                onMouseEnter: () => {
                  enterCount += 1
                },
                onMouseLeave: () => {
                  leaveCount += 1
                },
              })
            : null,
        ),
      ])
    }

    renderApp()
    await flush()

    drawerOpen = true
    tooltipOpen = true
    renderApp()
    await flush()

    const themeRoot = getThemeRoot()
    const appEl = themeRoot.children.find((el) => el.className === "app")!
    const drawerBackdrop = themeRoot.children.find((el) => el.className.includes("companion-drawer-backdrop"))!
    const drawerPanel = drawerBackdrop.querySelector(".companion-pane")!
    const hoverCard = themeRoot.children.find((el) => el.querySelector(".wiki-hover-card") !== null)

    // Drawer panel receives forwarded --companion-w style across the portal
    assert.equal(drawerPanel.style["--companion-w"], "360px")

    // WikiHoverCard is portaled directly into .radix-themes (outside .companion-pane.is-drawer)
    assert.ok(hoverCard, "WikiHoverCard must portal into .radix-themes")
    assert.equal(hoverCard.parentElement, themeRoot)
    assert.equal(drawerBackdrop.contains(hoverCard), false)
    assert.equal(hoverCard.hasAttribute("data-inert-exempt"), true)
    assert.equal(hoverCard.getAttribute("role"), "tooltip")
    assert.ok(hoverCard.style.transform?.startsWith("translate3d("), "WikiHoverCard must position via translate3d")

    // Outer app is inert, but drawer and data-inert-exempt hover card remain interactive
    assert.equal(appEl.inert, true)
    assert.equal(drawerBackdrop.inert, false)
    assert.equal(hoverCard.inert, false)

    // Pointer entering/leaving or clicking on the portaled hover card does not dismiss the drawer
    hoverCard.dispatchEvent(new FakeEvent("mouseenter", { bubbles: false }))
    hoverCard.dispatchEvent(new FakeEvent("mousedown", { bubbles: true }))
    hoverCard.dispatchEvent(new FakeEvent("mouseleave", { bubbles: false }))
    assert.equal(enterCount, 1)
    assert.equal(leaveCount, 1)
    assert.equal(drawerCloses, 0)
    assert.equal(drawerOpen, true)

    tooltipOpen = false
    drawerOpen = false
    renderApp()
    await flush()
    assert.equal(modalStack.getStackSize(), 0)
  } finally {
    cleanup()
  }
})

test("WikiHoverCard tracks live anchor across scroll frames, hides outside scroll container or on disconnect, and unmounts immediately under reduced motion", async () => {
  const { getThemeRoot, renderInTheme, cleanup } = createThemeMount()
  const win = globalThis.window as unknown as {
    matchMedia?: (query: string) => { matches: boolean }
  }
  const prevMatchMedia = win.matchMedia
  let reducedMotion = false
  win.matchMedia = (query: string) => ({
    matches: query.includes("prefers-reduced-motion: reduce") ? reducedMotion : false,
  })
  const dispatchWindowScroll = () => {
    const ev = new FakeEvent("scroll")
    for (const fn of [...(fakeWindow.captureListeners.get("scroll") ?? [])]) {
      fn(ev)
    }
    for (const fn of [...(fakeWindow.bubbleListeners.get("scroll") ?? [])]) {
      fn(ev)
    }
  }

  try {
    const scrollContainer = new FakeElement("div")
    let containerRect = { left: 400, top: 100, right: 800, bottom: 500, width: 400, height: 400 }
    scrollContainer.getBoundingClientRect = () => ({ ...containerRect })
    const linkEl = new FakeElement("a")
    let linkRect = { left: 440, top: 260, right: 560, bottom: 280, width: 120, height: 20 }
    linkEl.getBoundingClientRect = () => ({ ...linkRect })
    scrollContainer.appendChild(linkEl)

    let closeCalls = 0
    let activeTooltip: {
      key: string
      title: string
      excerpt: string
      anchorEl: HTMLElement
      scrollContainerEl: HTMLElement
    } | null = null

    const renderCard = () => {
      renderInTheme([
        h(WikiHoverCard, {
          tooltip: activeTooltip,
          id: "wiki-hover-tooltip",
          onClose: () => {
            closeCalls += 1
            activeTooltip = null
          },
        }),
      ])
    }

    // Mount .radix-themes first, then attach scrollContainer and open WikiHoverCard
    renderCard()
    await flush()

    const themeRoot = getThemeRoot()
    themeRoot.appendChild(scrollContainer)

    activeTooltip = {
      key: "Vaswani2017",
      title: "Attention Is All You Need",
      excerpt: "The dominant sequence transduction models...",
      anchorEl: linkEl as unknown as HTMLElement,
      scrollContainerEl: scrollContainer as unknown as HTMLElement,
    }
    renderCard()
    await flush()

    const hoverCard = themeRoot.children.find((el) => el.querySelector(".wiki-hover-card") !== null)
    assert.ok(hoverCard, "WikiHoverCard should mount when tooltip is active")
    assert.equal(hoverCard.getAttribute("data-state"), "open")
    assert.equal(hoverCard.style.left, "0px")
    assert.equal(hoverCard.style.top, "0px")
    const initialTransform = hoverCard.style.transform
    assert.ok(initialTransform && initialTransform.startsWith("translate3d("))

    // Scrolling updates live anchor rect -> transform tracks the link
    linkRect = { left: 440, top: 320, right: 560, bottom: 340, width: 120, height: 20 }
    dispatchWindowScroll()
    await flush()
    assert.notEqual(hoverCard.style.transform, initialTransform)
    assert.notEqual(hoverCard.style.visibility, "hidden")

    // Scrolling link outside scrollContainerEl hides the card cleanly
    linkRect = { left: 440, top: 40, right: 560, bottom: 60, width: 120, height: 20 }
    dispatchWindowScroll()
    await flush()
    assert.equal(hoverCard.style.visibility, "hidden")
    assert.equal(hoverCard.style.pointerEvents, "none")

    // Scrolling back into container restores visibility
    linkRect = { left: 440, top: 260, right: 560, bottom: 280, width: 120, height: 20 }
    dispatchWindowScroll()
    await flush()
    assert.notEqual(hoverCard.style.visibility, "hidden")

    // Disconnecting anchorEl hides immediately and calls onClose
    scrollContainer.removeChild(linkEl)
    dispatchWindowScroll()
    await flush()
    assert.equal(closeCalls, 1)

    // Re-open with a connected anchor, then close under prefers-reduced-motion: reduce -> unmounts immediately
    scrollContainer.appendChild(linkEl)
    activeTooltip = {
      key: "Vaswani2017",
      title: "Attention Is All You Need",
      excerpt: "Reduced motion test",
      anchorEl: linkEl as unknown as HTMLElement,
      scrollContainerEl: scrollContainer as unknown as HTMLElement,
    }
    renderCard()
    await flush()
    assert.ok(themeRoot.children.find((el) => el.querySelector(".wiki-hover-card") !== null))

    reducedMotion = true
    activeTooltip = null
    renderCard()
    await flush()
    assert.equal(
      themeRoot.children.find((el) => el.querySelector(".wiki-hover-card") !== null),
      undefined,
      "WikiHoverCard must unmount immediately under prefers-reduced-motion: reduce",
    )
  } finally {
    win.matchMedia = prevMatchMedia
    cleanup()
  }
})
