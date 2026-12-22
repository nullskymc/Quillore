import assert from "node:assert/strict"
import test from "node:test"
import { h, render } from "preact"

// Minimal DOM harness sufficient for Preact render + ContextMenu focus & keyboard tests.
type Listener = (event: FakeEvent) => void

class FakeEvent {
  type: string
  key: string
  isComposing: boolean
  bubbles: boolean
  defaultPrevented = false
  propagationStopped = false
  target: FakeNode | null = null
  currentTarget: FakeNode | null = null

  constructor(type: string, init: { key?: string; isComposing?: boolean; bubbles?: boolean } = {}) {
    this.type = type
    this.key = init.key ?? ""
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

  get textContent(): string {
    if (this.nodeType === 3) return this._data
    return this.childNodes.map((c) => c.textContent).join("")
  }

  set textContent(value: string) {
    this.childNodes = []
    if (value) this.appendChild(new FakeNode(3, value))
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
    if (idx < 0) {
      this.childNodes.push(child)
    } else {
      this.childNodes.splice(idx, 0, child)
    }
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
  style: Record<string, string> = {}
  attrs = new Map<string, string>()
  private listeners = new Map<string, Set<Listener>>()
  disabled = false
  tabIndex = -1
  type = ""
  className = ""
  onkeydown: Listener | null = null
  onclick: Listener | null = null
  onfocus: Listener | null = null
  onmouseenter: Listener | null = null
  onmouseleave: Listener | null = null
  oncontextmenu: Listener | null = null

  constructor(tagName: string) {
    super(1)
    this.tagName = tagName.toUpperCase()
    this.localName = tagName.toLowerCase()
  }

  setAttribute(name: string, value: string): void {
    const key = name.toLowerCase()
    const str = String(value)
    this.attrs.set(key, str)
    if (key === "class") this.className = str
    if (key === "tabindex") this.tabIndex = Number.parseInt(str, 10)
    if (key === "disabled") this.disabled = true
  }

  removeAttribute(name: string): void {
    const key = name.toLowerCase()
    this.attrs.delete(key)
    if (key === "class") this.className = ""
    if (key === "disabled") this.disabled = false
  }

  getAttribute(name: string): string | null {
    const key = name.toLowerCase()
    if (key === "tabindex") {
      return this.attrs.has("tabindex") ? this.attrs.get("tabindex")! : String(this.tabIndex)
    }
    if (key === "class") return this.className || this.attrs.get("class") || null
    return this.attrs.get(key) ?? null
  }

  hasAttribute(name: string): boolean {
    const key = name.toLowerCase()
    if (key === "disabled") return this.disabled || this.attrs.has("disabled")
    return this.attrs.has(key)
  }

  addEventListener(type: string, listener: Listener): void {
    const key = type.toLowerCase()
    let set = this.listeners.get(key)
    if (!set) {
      set = new Set()
      this.listeners.set(key, set)
    }
    set.add(listener)
  }

  removeEventListener(type: string, listener: Listener): void {
    this.listeners.get(type.toLowerCase())?.delete(listener)
  }

  dispatchEvent(event: FakeEvent): boolean {
    event.target = this
    // Window capture phase first
    for (const listener of [...(fakeWindow.captureListeners.get(event.type) ?? [])]) {
      event.currentTarget = null
      listener(event)
      if (event.propagationStopped) return !event.defaultPrevented
    }
    // Bubble from target up to root
    let cur: FakeNode | null = this
    while (cur) {
      if (cur instanceof FakeElement) {
        event.currentTarget = cur
        for (const listener of [...(cur.listeners.get(event.type) ?? [])]) {
          listener.call(cur, event)
        }
        if (event.propagationStopped || !event.bubbles) break
      }
      cur = cur.parentNode
    }
    return !event.defaultPrevented
  }

  focus(): void {
    if (this.disabled) return
    fakeDoc.activeElement = this
    const focusEvent = new FakeEvent("focus", { bubbles: false })
    this.dispatchEvent(focusEvent)
  }

  getBoundingClientRect(): DOMRect {
    return {
      x: 100,
      y: 100,
      left: 100,
      top: 100,
      right: 280,
      bottom: 128,
      width: 180,
      height: 28,
      toJSON: () => ({}),
    } as DOMRect
  }

  matchesSelector(selector: string): boolean {
    if (selector === ".ctx-menu") {
      return this.className.split(/\s+/).includes("ctx-menu")
    }
    if (selector === '[role="dialog"]') {
      return this.getAttribute("role") === "dialog"
    }
    if (selector === '[role="menu"]') {
      return this.getAttribute("role") === "menu"
    }
    if (selector === '[role="menuitem"], [role="menuitemcheckbox"]') {
      const r = this.getAttribute("role")
      return r === "menuitem" || r === "menuitemcheckbox"
    }
    return false
  }

  closest(selector: string): FakeElement | null {
    let cur: FakeNode | null = this
    while (cur) {
      if (cur instanceof FakeElement && cur.matchesSelector(selector)) return cur
      cur = cur.parentNode
    }
    return null
  }

  querySelectorAll(selector: string): FakeElement[] {
    const out: FakeElement[] = []
    const walk = (node: FakeNode) => {
      for (const child of node.childNodes) {
        if (child instanceof FakeElement) {
          if (child.matchesSelector(selector)) out.push(child)
          walk(child)
        }
      }
    }
    walk(this)
    return out
  }
}

class FakeDocument {
  documentElement = new FakeElement("html")
  body = new FakeElement("body")
  activeElement: FakeElement | null = null

  constructor() {
    this.documentElement.appendChild(this.body)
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
}

const fakeDoc = new FakeDocument()

const fakeWindow = {
  innerWidth: 1280,
  innerHeight: 800,
  captureListeners: new Map<string, Set<Listener>>(),
  bubbleListeners: new Map<string, Set<Listener>>(),
  localStorage: {
    getItem: () => null,
    setItem: () => undefined,
  },
  addEventListener(type: string, listener: Listener, capture = false) {
    const map = capture ? this.captureListeners : this.bubbleListeners
    let set = map.get(type)
    if (!set) {
      set = new Set()
      map.set(type, set)
    }
    set.add(listener)
  },
  removeEventListener(type: string, listener: Listener, capture = false) {
    const map = capture ? this.captureListeners : this.bubbleListeners
    map.get(type)?.delete(listener)
  },
  setTimeout: globalThis.setTimeout.bind(globalThis),
  clearTimeout: globalThis.clearTimeout.bind(globalThis),
  requestAnimationFrame: (cb: FrameRequestCallback) => globalThis.setTimeout(() => cb(Date.now()), 0) as unknown as number,
  cancelAnimationFrame: (id: number) => globalThis.clearTimeout(id),
}

Object.defineProperty(globalThis, "document", { configurable: true, value: fakeDoc })
Object.defineProperty(globalThis, "window", { configurable: true, value: fakeWindow })
Object.defineProperty(globalThis, "requestAnimationFrame", {
  configurable: true,
  value: fakeWindow.requestAnimationFrame,
})
Object.defineProperty(globalThis, "cancelAnimationFrame", {
  configurable: true,
  value: fakeWindow.cancelAnimationFrame,
})
Object.defineProperty(globalThis, "__QUILLORE_DEV_PDF__", { configurable: true, value: false })

const {
  GlobalContextMenu,
  closeContextMenu,
  contextMenuOpen,
  findFirstEnabledIndex,
  findLastEnabledIndex,
  findNextEnabledIndex,
  getContextMenuItemRole,
  openContextMenuAt,
} = await import("../src/components/ContextMenu.tsx")

async function flush(): Promise<void> {
  for (let i = 0; i < 3; i += 1) {
    await new Promise((resolve) => setTimeout(resolve, 0))
  }
}

function mountMenu(): { host: FakeElement; trigger: FakeElement; cleanup: () => void } {
  fakeDoc.body.childNodes = []
  const trigger = fakeDoc.createElement("button")
  fakeDoc.body.appendChild(trigger)
  const host = fakeDoc.createElement("div")
  fakeDoc.body.appendChild(host)
  trigger.focus()

  const rerender = () => {
    render(h(GlobalContextMenu, null), host as unknown as Element)
  }
  rerender()

  return {
    host,
    trigger,
    cleanup() {
      closeContextMenu()
      render(null, host as unknown as Element)
      fakeDoc.body.childNodes = []
      fakeDoc.activeElement = null
    },
  }
}

function getDirectMenuItems(menuEl: FakeElement): FakeElement[] {
  return menuEl.childNodes.filter(
    (node): node is FakeElement =>
      node instanceof FakeElement &&
      (node.getAttribute("role") === "menuitem" || node.getAttribute("role") === "menuitemcheckbox"),
  )
}

function assertActiveElement(expected: FakeElement, label: string): void {
  const actual = fakeDoc.activeElement
  assert.ok(
    actual === expected,
    `Expected activeElement to be ${label} (${expected.tagName}:${expected.textContent}), got ${actual ? `${actual.tagName}:${actual.textContent}` : "null"}`,
  )
}

function assertNotActiveElement(unexpected: FakeElement, label: string): void {
  assert.ok(
    fakeDoc.activeElement !== unexpected,
    `Expected activeElement NOT to be ${label} (${unexpected.tagName}:${unexpected.textContent})`,
  )
}

function pressKey(target: FakeElement, key: string): FakeEvent {
  const ev = new FakeEvent("keydown", { key, bubbles: true })
  target.dispatchEvent(ev)
  return ev
}

test("navigation helpers skip separators and disabled items with wrap-around", () => {
  const items = [
    { type: "item" as const, label: "Disabled first", disabled: true, onSelect: () => {} },
    { type: "separator" as const },
    { type: "item" as const, label: "First enabled", onSelect: () => {} },
    { type: "item" as const, label: "No handler" },
    { type: "separator" as const },
    { type: "item" as const, label: "Submenu", children: [{ type: "item" as const, label: "Child", onSelect: () => {} }] },
    { type: "item" as const, label: "Disabled last", disabled: true, onSelect: () => {} },
  ]

  assert.equal(findFirstEnabledIndex(items), 2)
  assert.equal(findLastEnabledIndex(items), 5)
  assert.equal(findNextEnabledIndex(items, 2, 1), 5)
  assert.equal(findNextEnabledIndex(items, 5, 1), 2)
  assert.equal(findNextEnabledIndex(items, 2, -1), 5)
  assert.equal(findNextEnabledIndex(items, 5, -1), 2)

  const allDisabled = [
    { type: "separator" as const },
    { type: "item" as const, label: "Off", disabled: true, onSelect: () => {} },
  ]
  assert.equal(findFirstEnabledIndex(allDisabled), -1)
  assert.equal(findLastEnabledIndex(allDisabled), -1)
  assert.equal(findNextEnabledIndex(allDisabled, -1, 1), -1)

  assert.equal(getContextMenuItemRole({ type: "item", label: "Plain", onSelect: () => {} }), "menuitem")
  assert.equal(
    getContextMenuItemRole({ type: "item", label: "Checked", checked: true, onSelect: () => {} }),
    "menuitemcheckbox",
  )
  assert.equal(
    getContextMenuItemRole({ type: "item", label: "Unchecked", checked: false, onSelect: () => {} }),
    "menuitemcheckbox",
  )
})

test("GlobalContextMenu moves initial focus to first enabled item and supports ArrowDown/ArrowUp/Home/End wrap-around", async () => {
  const { host, trigger, cleanup } = mountMenu()
  try {
    openContextMenuAt(40, 40, [
      { type: "item", label: "Disabled", disabled: true, onSelect: () => {} },
      { type: "separator" },
      { type: "item", label: "First", onSelect: () => {} },
      { type: "separator" },
      { type: "item", label: "Second", onSelect: () => {} },
      { type: "item", label: "Disabled Mid", disabled: true, onSelect: () => {} },
      { type: "item", label: "Third", onSelect: () => {} },
    ])
    render(h(GlobalContextMenu, null), host as unknown as Element)
    await flush()

    const menus = host.querySelectorAll('[role="menu"]')
    assert.equal(menus.length, 1)
    const items = getDirectMenuItems(menus[0]!)
    assert.equal(items.length, 5)

    // Initial focus skips disabled item and separator -> lands on "First" (index 1 in buttons)
    assertActiveElement(items[1]!, "First")
    assert.equal(items[1]!.tabIndex, 0)
    assert.equal(items[0]!.tabIndex, -1)
    assert.equal(items[2]!.tabIndex, -1)
    assert.equal(items[4]!.tabIndex, -1)

    // ArrowDown skips separator -> "Second"
    pressKey(fakeDoc.activeElement!, "ArrowDown")
    await flush()
    assertActiveElement(items[2]!, "Second")
    assert.equal(items[2]!.tabIndex, 0)
    assert.equal(items[1]!.tabIndex, -1)

    // ArrowDown skips "Disabled Mid" -> "Third"
    pressKey(fakeDoc.activeElement!, "ArrowDown")
    await flush()
    assertActiveElement(items[4]!, "Third")
    assert.equal(items[4]!.tabIndex, 0)

    // ArrowDown wraps around to "First"
    pressKey(fakeDoc.activeElement!, "ArrowDown")
    await flush()
    assertActiveElement(items[1]!, "First")

    // ArrowUp wraps around to "Third"
    pressKey(fakeDoc.activeElement!, "ArrowUp")
    await flush()
    assertActiveElement(items[4]!, "Third")

    // Home jumps to "First", End jumps to "Third"
    pressKey(fakeDoc.activeElement!, "Home")
    await flush()
    assertActiveElement(items[1]!, "First")

    pressKey(fakeDoc.activeElement!, "End")
    await flush()
    assertActiveElement(items[4]!, "Third")

    // Escape closes menu and restores focus to trigger
    pressKey(fakeDoc.activeElement!, "Escape")
    await flush()
    assert.equal(contextMenuOpen.value, false)
    assertActiveElement(trigger, "trigger")
  } finally {
    cleanup()
  }
})

test("Submenu opens via ArrowRight, Enter, Space, and click, closes via ArrowLeft and Escape restoring parent trigger focus", async () => {
  const { host, trigger, cleanup } = mountMenu()
  let selectedChild = ""
  try {
    openContextMenuAt(40, 40, [
      {
        type: "item",
        label: "Sort",
        children: [
          { type: "item", label: "By Year", checked: true, onSelect: () => (selectedChild = "year") },
          { type: "item", label: "By Title", checked: false, onSelect: () => (selectedChild = "title") },
        ],
      },
      { type: "item", label: "Delete", onSelect: () => {} },
    ])
    render(h(GlobalContextMenu, null), host as unknown as Element)
    await flush()

    const rootMenu = host.querySelectorAll('[role="menu"]')[0]!
    const rootItems = getDirectMenuItems(rootMenu)
    const sortTrigger = rootItems[0]!

    assertActiveElement(sortTrigger, "Sort")
    assert.equal(sortTrigger.getAttribute("aria-haspopup"), "menu")
    assert.equal(sortTrigger.getAttribute("aria-expanded"), "false")

    // ArrowRight opens submenu and moves focus to first child
    pressKey(sortTrigger, "ArrowRight")
    await flush()
    assert.equal(sortTrigger.getAttribute("aria-expanded"), "true")

    const menusAfterOpen = host.querySelectorAll('[role="menu"]')
    assert.equal(menusAfterOpen.length, 2)
    const subItems = getDirectMenuItems(menusAfterOpen[1]!)
    assert.equal(subItems.length, 2)
    assertActiveElement(subItems[0]!, "By Year")
    assert.equal(subItems[0]!.getAttribute("role"), "menuitemcheckbox")
    assert.equal(subItems[0]!.getAttribute("aria-checked"), "true")
    assert.equal(subItems[1]!.getAttribute("role"), "menuitemcheckbox")
    assert.equal(subItems[1]!.getAttribute("aria-checked"), "false")

    // ArrowLeft closes ONLY submenu and restores focus to sortTrigger
    pressKey(subItems[0]!, "ArrowLeft")
    await flush()
    assert.equal(contextMenuOpen.value, true)
    assert.equal(host.querySelectorAll('[role="menu"]').length, 1)
    assert.equal(sortTrigger.getAttribute("aria-expanded"), "false")
    assertActiveElement(sortTrigger, "Sort")

    // Enter reopens submenu and focuses first child; Escape closes ONLY submenu
    pressKey(sortTrigger, "Enter")
    await flush()
    assert.equal(host.querySelectorAll('[role="menu"]').length, 2)
    const subItems2 = getDirectMenuItems(host.querySelectorAll('[role="menu"]')[1]!)
    assertActiveElement(subItems2[0]!, "By Year")

    pressKey(subItems2[0]!, "Escape")
    await flush()
    assert.equal(contextMenuOpen.value, true)
    assert.equal(host.querySelectorAll('[role="menu"]').length, 1)
    assertActiveElement(sortTrigger, "Sort")

    // Click activates submenu trigger instead of returning early
    sortTrigger.dispatchEvent(new FakeEvent("click", { bubbles: true }))
    await flush()
    assert.equal(host.querySelectorAll('[role="menu"]').length, 2)
    const subItems3 = getDirectMenuItems(host.querySelectorAll('[role="menu"]')[1]!)
    assertActiveElement(subItems3[0]!, "By Year")

    // ArrowDown to second child and Enter selects it and closes entire menu
    pressKey(subItems3[0]!, "ArrowDown")
    await flush()
    assertActiveElement(subItems3[1]!, "By Title")

    pressKey(subItems3[1]!, "Enter")
    await flush()
    assert.equal(selectedChild, "title")
    assert.equal(contextMenuOpen.value, false)
    // Action selection does not force focus back to trigger
    assertNotActiveElement(trigger, "trigger")
  } finally {
    cleanup()
  }
})

test("All-disabled menu focuses role=menu container and dismisses cleanly on Escape or Tab", async () => {
  const { host, trigger, cleanup } = mountMenu()
  try {
    openContextMenuAt(40, 40, [
      { type: "item", label: "Unavailable", disabled: true, onSelect: () => {} },
    ])
    render(h(GlobalContextMenu, null), host as unknown as Element)
    await flush()

    const rootMenu = host.querySelectorAll('[role="menu"]')[0]!
    assert.equal(rootMenu.tabIndex, -1)
    assertActiveElement(rootMenu, "rootMenu")

    // Tab dismisses menu without trapping focus and restores focus to trigger
    const tabEv = pressKey(rootMenu, "Tab")
    await flush()
    assert.equal(tabEv.defaultPrevented, false)
    assert.equal(contextMenuOpen.value, false)
    assertActiveElement(trigger, "trigger")
  } finally {
    cleanup()
  }
})

test("Focus restoration skips disconnected triggers and newly opened dialogs", async () => {
  const { host, trigger, cleanup } = mountMenu()
  try {
    // Disconnected trigger is not focused on Escape
    openContextMenuAt(40, 40, [{ type: "item", label: "Action", onSelect: () => {} }])
    render(h(GlobalContextMenu, null), host as unknown as Element)
    await flush()

    fakeDoc.body.removeChild(trigger)
    assert.equal(trigger.isConnected, false)
    pressKey(fakeDoc.activeElement!, "Escape")
    await flush()
    assertNotActiveElement(trigger, "trigger")

    // Reattach trigger and verify selecting an item that opens a dialog preserves dialog focus
    fakeDoc.body.appendChild(trigger)
    trigger.focus()

    const dialog = fakeDoc.createElement("div")
    dialog.setAttribute("role", "dialog")
    const dialogInput = fakeDoc.createElement("input")
    dialog.appendChild(dialogInput)

    openContextMenuAt(40, 40, [
      {
        type: "item",
        label: "Edit Item",
        onSelect: () => {
          fakeDoc.body.appendChild(dialog)
          dialogInput.focus()
        },
      },
    ])
    render(h(GlobalContextMenu, null), host as unknown as Element)
    await flush()

    pressKey(fakeDoc.activeElement!, "Enter")
    await flush()
    assert.equal(contextMenuOpen.value, false)
    assertActiveElement(dialogInput, "dialogInput")
  } finally {
    cleanup()
  }
})
