import assert from "node:assert/strict"
import test from "node:test"
import { h, render } from "preact"

// Minimal DOM harness sufficient for Preact render + ContextMenu focus & keyboard tests.
type Listener = (event: FakeEvent) => void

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
  currentTarget: FakeNode | null = null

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

const { effect } = await import("@preact/signals")
const {
  GlobalContextMenu,
  activeContextMenuId,
  activeContextMenuTrigger,
  closeContextMenu,
  contextMenuOpen,
  findFirstEnabledIndex,
  findLastEnabledIndex,
  findNextEnabledIndex,
  getContextMenuItemRole,
  getContextMenuTriggerState,
  handleContextMenuKeyDown,
  isContextMenuKeyEvent,
  openContextMenuAt,
  openContextMenuForElement,
  toContextMenuId,
  useContextMenuTriggerState,
} = await import("../src/components/ContextMenu.tsx")
const { getBridgeTransport, setBridgeTransport } = await import("../src/bridge.ts")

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

test("ContextMenu tracks active trigger identity, assigns role=menu id, and clears state on close", async () => {
  const { host, trigger, cleanup } = mountMenu()
  try {
    assert.equal(activeContextMenuTrigger.value, null)
    assert.equal(activeContextMenuId.value, null)
    assert.deepEqual(getContextMenuTriggerState("desk-filter-menu"), {
      expanded: false,
      controls: undefined,
    })

    openContextMenuAt(
      40,
      40,
      [{ type: "item", label: "Sort by Year", onSelect: () => {} }],
      {
        triggerId: "desk-filter-menu",
        menuId: "desk-filter-menu",
        triggerElement: trigger as unknown as HTMLElement,
      },
    )
    render(h(GlobalContextMenu, null), host as unknown as Element)
    await flush()

    assert.equal(activeContextMenuTrigger.value, "desk-filter-menu")
    assert.equal(activeContextMenuId.value, "desk-filter-menu")
    assert.deepEqual(getContextMenuTriggerState("desk-filter-menu"), {
      expanded: true,
      controls: "desk-filter-menu",
    })
    assert.deepEqual(getContextMenuTriggerState("other-menu"), {
      expanded: false,
      controls: undefined,
    })

    const rootMenu = host.querySelectorAll('[role="menu"]')[0]!
    assert.equal(rootMenu.getAttribute("id"), "desk-filter-menu")

    closeContextMenu({ restoreFocus: true })
    render(h(GlobalContextMenu, null), host as unknown as Element)
    await flush()

    assert.equal(activeContextMenuTrigger.value, null)
    assert.equal(activeContextMenuId.value, null)
    assert.deepEqual(getContextMenuTriggerState("desk-filter-menu"), {
      expanded: false,
      controls: undefined,
    })
    assertActiveElement(trigger, "trigger")
  } finally {
    cleanup()
  }
})

test("ContextMenu clears active trigger when native bridge menu settles and falls back to web menu on bridge error", async () => {
  const { host, trigger, cleanup } = mountMenu()
  const prevTransport = getBridgeTransport()
  const posted: Array<{ id: string; method: string; params?: Record<string, unknown> }> = []
  let inboundListener: ((msg: unknown) => void) | null = null

  setBridgeTransport({
    kind: "mock",
    isAvailable: () => true,
    post: (request) => {
      posted.push(request as { id: string; method: string; params?: Record<string, unknown> })
    },
    onMessage: (listener) => {
      inboundListener = listener
      return () => {
        inboundListener = null
      }
    },
  })

  try {
    let selected = false
    openContextMenuAt(
      24,
      36,
      [{ type: "item", label: "Copy BibTeX", onSelect: () => (selected = true) }],
      {
        triggerId: "inspector-cite-menu",
        menuId: "inspector-cite-menu",
        triggerElement: trigger as unknown as HTMLElement,
      },
    )

    // While native bridge menu is open: expanded=true, but no web DOM menu -> controls=undefined
    assert.equal(contextMenuOpen.value, false)
    assert.equal(activeContextMenuTrigger.value, "inspector-cite-menu")
    assert.deepEqual(getContextMenuTriggerState("inspector-cite-menu"), {
      expanded: true,
      controls: undefined,
    })
    assert.equal(posted.length, 1)
    assert.equal(posted[0]!.method, "system.showContextMenu")

    // Native bridge resolves with item selection -> active trigger clears before callback runs
    inboundListener!({
      kind: "reply",
      response: { id: posted[0]!.id, ok: true, result: { selectedId: "m-0" } },
    })
    await flush()

    assert.equal(selected, true)
    assert.equal(activeContextMenuTrigger.value, null)
    assert.deepEqual(getContextMenuTriggerState("inspector-cite-menu"), {
      expanded: false,
      controls: undefined,
    })

    // Native bridge rejects -> falls back to web menu with menuId and controls
    openContextMenuAt(
      24,
      36,
      [{ type: "item", label: "Fallback Item", onSelect: () => {} }],
      {
        triggerId: "reader-cite-menu",
        menuId: "reader-cite-menu",
        triggerElement: trigger as unknown as HTMLElement,
      },
    )
    assert.equal(posted.length, 2)
    assert.deepEqual(getContextMenuTriggerState("reader-cite-menu"), {
      expanded: true,
      controls: undefined,
    })

    inboundListener!({
      kind: "reply",
      response: { id: posted[1]!.id, ok: false, error: { message: "bridge unavailable" } },
    })
    await flush()
    render(h(GlobalContextMenu, null), host as unknown as Element)
    await flush()

    assert.equal(contextMenuOpen.value, true)
    assert.deepEqual(getContextMenuTriggerState("reader-cite-menu"), {
      expanded: true,
      controls: "reader-cite-menu",
    })
    const fallbackMenu = host.querySelectorAll('[role="menu"]')[0]!
    assert.equal(fallbackMenu.getAttribute("id"), "reader-cite-menu")

    closeContextMenu()
    assert.equal(contextMenuOpen.value, false)
    assert.equal(activeContextMenuTrigger.value, null)
    assert.deepEqual(getContextMenuTriggerState("reader-cite-menu"), {
      expanded: false,
      controls: undefined,
    })
  } finally {
    setBridgeTransport(prevTransport)
    cleanup()
  }
})

test("isContextMenuKeyEvent and handleContextMenuKeyDown open anchored menus on Shift+F10 and ContextMenu key and restore focus on Escape", async () => {
  assert.equal(isContextMenuKeyEvent(new FakeEvent("keydown", { key: "F10", shiftKey: true }) as unknown as KeyboardEvent), true)
  assert.equal(isContextMenuKeyEvent(new FakeEvent("keydown", { key: "ContextMenu" }) as unknown as KeyboardEvent), true)
  assert.equal(isContextMenuKeyEvent(new FakeEvent("keydown", { key: "F10" }) as unknown as KeyboardEvent), false)
  assert.equal(
    isContextMenuKeyEvent(new FakeEvent("keydown", { key: "F10", shiftKey: true, ctrlKey: true }) as unknown as KeyboardEvent),
    false,
  )
  assert.equal(
    isContextMenuKeyEvent(new FakeEvent("keydown", { key: "ContextMenu", isComposing: true }) as unknown as KeyboardEvent),
    false,
  )
  assert.equal(toContextMenuId("tag-menu", "Test Time/2025"), "tag-menu-Test_20_Time_2f_2025")

  const { host, trigger, cleanup } = mountMenu()
  try {
    const row = fakeDoc.createElement("div")
    const rowButton = fakeDoc.createElement("button")
    rowButton.textContent = "Collection Row"
    row.appendChild(rowButton)
    fakeDoc.body.appendChild(row)
    rowButton.focus()

    // Shift+F10 opens menu anchored below focused rowButton with triggerId/menuId
    const shiftF10 = new FakeEvent("keydown", { key: "F10", shiftKey: true })
    shiftF10.target = rowButton
    shiftF10.currentTarget = row
    const handledShiftF10 = handleContextMenuKeyDown(
      shiftF10 as unknown as KeyboardEvent,
      () => [{ type: "item", label: "Rename...", onSelect: () => {} }],
      { triggerId: "collection-menu-col1", menuId: "collection-menu-col1" },
    )
    assert.equal(handledShiftF10, true)
    assert.equal(shiftF10.defaultPrevented, true)
    assert.equal(shiftF10.propagationStopped, true)

    render(h(GlobalContextMenu, null), host as unknown as Element)
    await flush()

    assert.equal(contextMenuOpen.value, true)
    assert.deepEqual(getContextMenuTriggerState("collection-menu-col1"), {
      expanded: true,
      controls: "collection-menu-col1",
    })
    const rootMenu = host.querySelectorAll('[role="menu"]')[0]!
    assert.equal(rootMenu.getAttribute("id"), "collection-menu-col1")
    // Anchored from rowButton.getBoundingClientRect() -> left=100, bottom+4=132
    assert.equal(rootMenu.style.left, "100px")
    assert.equal(rootMenu.style.top, "132px")
    const items = getDirectMenuItems(rootMenu)
    assertActiveElement(items[0]!, "Rename...")

    // Escape closes menu and restores focus to rowButton
    pressKey(items[0]!, "Escape")
    render(h(GlobalContextMenu, null), host as unknown as Element)
    await flush()
    assert.equal(contextMenuOpen.value, false)
    assertActiveElement(rowButton, "rowButton")

    // ContextMenu key opens menu and restores focus to trigger on Escape
    trigger.focus()
    const ctxKey = new FakeEvent("keydown", { key: "ContextMenu" })
    ctxKey.target = trigger
    ctxKey.currentTarget = trigger
    const handledCtxKey = handleContextMenuKeyDown(
      ctxKey as unknown as KeyboardEvent,
      () => [{ type: "item", label: "Delete", danger: true, onSelect: () => {} }],
      { triggerId: "tag-menu-tta", menuId: "tag-menu-tta" },
    )
    assert.equal(handledCtxKey, true)
    assert.equal(ctxKey.defaultPrevented, true)
    assert.equal(ctxKey.propagationStopped, true)
    render(h(GlobalContextMenu, null), host as unknown as Element)
    await flush()
    assert.equal(activeContextMenuId.value, "tag-menu-tta")

    pressKey(fakeDoc.activeElement!, "Escape")
    render(h(GlobalContextMenu, null), host as unknown as Element)
    await flush()
    assert.equal(contextMenuOpen.value, false)
    assertActiveElement(trigger, "trigger")

    // Input targets are ignored so native text context menus remain intact
    const input = fakeDoc.createElement("input")
    row.appendChild(input)
    input.focus()
    const inputShiftF10 = new FakeEvent("keydown", { key: "F10", shiftKey: true })
    inputShiftF10.target = input
    inputShiftF10.currentTarget = row
    assert.equal(
      handleContextMenuKeyDown(inputShiftF10 as unknown as KeyboardEvent, () => [
        { type: "item", label: "Should Not Open", onSelect: () => {} },
      ]),
      false,
    )
    assert.equal(contextMenuOpen.value, false)

    // openContextMenuForElement anchors to the element and restores focus on Escape
    trigger.focus()
    openContextMenuForElement(
      trigger as unknown as HTMLElement,
      [{ type: "item", label: "Overflow Action", onSelect: () => {} }],
      { triggerId: "overflow-menu-1", menuId: "overflow-menu-1" },
    )
    render(h(GlobalContextMenu, null), host as unknown as Element)
    await flush()
    assert.deepEqual(getContextMenuTriggerState("overflow-menu-1"), {
      expanded: true,
      controls: "overflow-menu-1",
    })
    pressKey(fakeDoc.activeElement!, "Escape")
    render(h(GlobalContextMenu, null), host as unknown as Element)
    await flush()
    assertActiveElement(trigger, "trigger")
  } finally {
    cleanup()
  }
})

test("useContextMenuTriggerState isolates re-renders to the active trigger and batches paired signal writes", async () => {
  const { host, trigger, cleanup } = mountMenu()
  const triggerHost = fakeDoc.createElement("div")
  fakeDoc.body.appendChild(triggerHost)

  const TRIGGER_COUNT = 50
  const renderCounts = new Map<string, number>()
  const latestStates = new Map<string, { expanded: boolean; controls: string | undefined }>()

  function TriggerProbe({ id, triggerId }: { id: string; triggerId: string | null }) {
    const state = useContextMenuTriggerState(triggerId)
    renderCounts.set(id, (renderCounts.get(id) ?? 0) + 1)
    latestStates.set(id, state)
    return h("button", {
      type: "button",
      "data-probe": id,
      "aria-expanded": state.expanded ? "true" : "false",
      "aria-controls": state.controls,
    })
  }

  function TriggerGrid() {
    const children = []
    for (let i = 0; i < TRIGGER_COUNT; i += 1) {
      const id = `trigger-${i}`
      children.push(h(TriggerProbe, { key: id, id, triggerId: id }))
    }
    children.push(h(TriggerProbe, { key: "disabled", id: "disabled", triggerId: null }))
    return h("div", null, children)
  }

  let effectNotifications = 0
  let stopEffect: (() => void) | null = null

  try {
    render(h(TriggerGrid, null), triggerHost as unknown as Element)
    await flush()

    // Reset counts after initial mount
    for (const key of renderCounts.keys()) {
      renderCounts.set(key, 0)
    }

    stopEffect = effect(() => {
      void activeContextMenuTrigger.value
      void activeContextMenuId.value
      void contextMenuOpen.value
      effectNotifications += 1
    })
    effectNotifications = 0

    // Open menu on trigger-0 -> single batched notification, only trigger-0 re-renders
    openContextMenuAt(
      16,
      24,
      [{ type: "item", label: "Action A", onSelect: () => {} }],
      {
        triggerId: "trigger-0",
        menuId: "trigger-0",
        triggerElement: trigger as unknown as HTMLElement,
      },
    )
    await flush()

    assert.equal(effectNotifications, 1, "openContextMenuAt should notify subscribers once via batch()")
    assert.equal(renderCounts.get("trigger-0"), 1, "active trigger should re-render once on open")
    assert.deepEqual(latestStates.get("trigger-0"), { expanded: true, controls: "trigger-0" })
    for (let i = 1; i < TRIGGER_COUNT; i += 1) {
      assert.equal(renderCounts.get(`trigger-${i}`), 0, `unrelated trigger-${i} should not re-render on open`)
    }
    assert.equal(renderCounts.get("disabled"), 0, "null triggerId should never re-render")

    // Switch menu directly from trigger-0 to trigger-1 -> single batched notification, only trigger-0 and trigger-1 re-render
    effectNotifications = 0
    openContextMenuAt(
      32,
      48,
      [{ type: "item", label: "Action B", onSelect: () => {} }],
      {
        triggerId: "trigger-1",
        menuId: "trigger-1",
        triggerElement: trigger as unknown as HTMLElement,
      },
    )
    await flush()

    assert.equal(effectNotifications, 1, "switching menus should notify subscribers once via batch()")
    assert.equal(renderCounts.get("trigger-0"), 2, "previously active trigger-0 should re-render once on switch")
    assert.equal(renderCounts.get("trigger-1"), 1, "newly active trigger-1 should re-render once on switch")
    assert.deepEqual(latestStates.get("trigger-0"), { expanded: false, controls: undefined })
    assert.deepEqual(latestStates.get("trigger-1"), { expanded: true, controls: "trigger-1" })
    for (let i = 2; i < TRIGGER_COUNT; i += 1) {
      assert.equal(renderCounts.get(`trigger-${i}`), 0, `unrelated trigger-${i} should not re-render on switch`)
    }
    assert.equal(renderCounts.get("disabled"), 0, "null triggerId should never re-render on switch")

    // Close menu -> single batched notification, only trigger-1 re-renders
    effectNotifications = 0
    closeContextMenu()
    await flush()

    assert.equal(effectNotifications, 1, "closeContextMenu should notify subscribers once via batch()")
    assert.equal(renderCounts.get("trigger-0"), 2, "inactive trigger-0 should not re-render on close")
    assert.equal(renderCounts.get("trigger-1"), 2, "active trigger-1 should re-render once on close")
    assert.deepEqual(latestStates.get("trigger-1"), { expanded: false, controls: undefined })
    for (let i = 2; i < TRIGGER_COUNT; i += 1) {
      assert.equal(renderCounts.get(`trigger-${i}`), 0, `unrelated trigger-${i} should not re-render on close`)
    }
    assert.equal(renderCounts.get("disabled"), 0, "null triggerId should never re-render on close")
  } finally {
    stopEffect?.()
    render(null, triggerHost as unknown as Element)
    cleanup()
  }
})
