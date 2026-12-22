import assert from "node:assert/strict"
import test from "node:test"
import { h, render, type VNode } from "preact"
import { computeRovingIndex, DisclosureButton, RadioGroup, TabList, TabPanel } from "../src/components/AriaPrimitives.tsx"

type AnyVNode = VNode<Record<string, unknown>>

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
  get nextSibling(): MiniNode | null {
    if (!this.parentNode) return null
    const idx = this.parentNode.childNodes.indexOf(this)
    return idx >= 0 ? (this.parentNode.childNodes[idx + 1] ?? null) : null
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
  tabIndex = 0
  disabled = false
  className = ""
  onclick: unknown = null
  onkeydown: unknown = null
  focusCount = 0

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
    if (key === "tabindex") this.tabIndex = Number(value)
  }

  getAttribute(name: string): string | null {
    return this.attrs.get(name.toLowerCase()) ?? null
  }

  removeAttribute(name: string): void {
    this.attrs.delete(name.toLowerCase())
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

  dispatch(type: string, event: Record<string, unknown>): void {
    const set = this.listeners.get(type)
    if (!set) return
    event.type = type
    event.currentTarget = this
    for (const listener of [...set]) listener.call(this, event)
  }

  focus(): void {
    this.focusCount += 1
  }
}

function withMiniDocument<T>(fn: (root: MiniElement) => T): T {
  const prevDoc = (globalThis as Record<string, unknown>).document
  const miniDoc = {
    createElement: (tag: string) => new MiniElement(tag),
    createElementNS: (_ns: string, tag: string) => new MiniElement(tag),
    createTextNode: (text: string) => new MiniText(text),
  }
  ;(globalThis as Record<string, unknown>).document = miniDoc
  const root = new MiniElement("div")
  try {
    return fn(root)
  } finally {
    render(null, root as unknown as Element)
    ;(globalThis as Record<string, unknown>).document = prevDoc
  }
}

function makeKeyEvent(
  key: string,
  opts: { isComposing?: boolean; metaKey?: boolean; ctrlKey?: boolean; altKey?: boolean } = {},
) {
  let defaultPrevented = false
  let propagationStopped = false
  const event = {
    key,
    isComposing: Boolean(opts.isComposing),
    metaKey: Boolean(opts.metaKey),
    ctrlKey: Boolean(opts.ctrlKey),
    altKey: Boolean(opts.altKey),
    preventDefault() {
      defaultPrevented = true
    },
    stopPropagation() {
      propagationStopped = true
    },
  }
  return {
    event,
    get defaultPrevented() {
      return defaultPrevented
    },
    get propagationStopped() {
      return propagationStopped
    },
  }
}

test("computeRovingIndex handles wrap-around, Home/End, orientations, and disabled items", () => {
  assert.equal(computeRovingIndex(0, 3, "ArrowRight"), 1)
  assert.equal(computeRovingIndex(2, 3, "ArrowRight"), 0)
  assert.equal(computeRovingIndex(0, 3, "ArrowLeft"), 2)
  assert.equal(computeRovingIndex(0, 3, "ArrowDown"), 1)
  assert.equal(computeRovingIndex(0, 3, "ArrowUp"), 2)
  assert.equal(computeRovingIndex(1, 3, "Home"), 0)
  assert.equal(computeRovingIndex(1, 3, "End"), 2)
  assert.equal(computeRovingIndex(1, 3, "Tab"), null)

  // Vertical-only orientation ignores horizontal arrows
  assert.equal(computeRovingIndex(0, 3, "ArrowRight", { orientation: "vertical" }), null)
  assert.equal(computeRovingIndex(0, 3, "ArrowLeft", { orientation: "vertical" }), null)
  assert.equal(computeRovingIndex(0, 3, "ArrowDown", { orientation: "vertical" }), 1)
  assert.equal(computeRovingIndex(0, 3, "ArrowUp", { orientation: "vertical" }), 2)

  // Skips disabled items
  const disabled = [false, true, false]
  assert.equal(computeRovingIndex(0, 3, "ArrowRight", { disabled }), 2)
  assert.equal(computeRovingIndex(2, 3, "ArrowLeft", { disabled }), 0)

  // Edge cases: empty or all disabled
  assert.equal(computeRovingIndex(0, 0, "ArrowRight"), null)
  assert.equal(computeRovingIndex(0, 2, "ArrowRight", { disabled: [true, true] }), null)
})

test("TabList renders roving tabIndex, aria-selected, aria-controls, and moves focus on arrow/Home/End keys", () => {
  withMiniDocument((root) => {
    const changes: string[] = []
    render(
      h(TabList, {
        idPrefix: "add-item",
        label: "Import method",
        value: "pdf",
        className: "modal-segmented",
        tabClassName: "modal-seg-btn",
        activeTabClassName: "modal-seg-btn active",
        options: [
          { id: "identifier", content: "Identifier" },
          { id: "pdf", content: "PDF" },
          { id: "manual", content: "Manual" },
        ],
        onChange: (next: string) => changes.push(next),
      }),
      root as unknown as Element,
    )

    const tablist = root.children[0]
    assert.equal(tablist.getAttribute("role"), "tablist")
    assert.equal(tablist.getAttribute("aria-label"), "Import method")

    const buttons = tablist.children
    assert.equal(buttons.length, 3)

    assert.deepEqual(
      buttons.map((b) => b.getAttribute("role")),
      ["tab", "tab", "tab"],
    )
    assert.deepEqual(
      buttons.map((b) => b.getAttribute("id")),
      ["add-item-tab-identifier", "add-item-tab-pdf", "add-item-tab-manual"],
    )
    assert.deepEqual(
      buttons.map((b) => b.getAttribute("aria-controls")),
      ["add-item-panel-identifier", "add-item-panel-pdf", "add-item-panel-manual"],
    )
    assert.deepEqual(
      buttons.map((b) => b.getAttribute("aria-selected")),
      ["false", "true", "false"],
    )
    assert.deepEqual(
      buttons.map((b) => b.getAttribute("tabindex")),
      ["-1", "0", "-1"],
    )

    const right = makeKeyEvent("ArrowRight")
    buttons[1].dispatch("keydown", right.event)
    assert.equal(right.defaultPrevented, true)
    assert.equal(right.propagationStopped, true)
    assert.equal(buttons[2].focusCount, 1)
    assert.deepEqual(changes, ["manual"])

    const home = makeKeyEvent("Home")
    buttons[1].dispatch("keydown", home.event)
    assert.equal(buttons[0].focusCount, 1)
    assert.deepEqual(changes, ["manual", "identifier"])

    // Modifier keys are ignored
    const metaRight = makeKeyEvent("ArrowRight", { metaKey: true })
    buttons[1].dispatch("keydown", metaRight.event)
    assert.equal(metaRight.defaultPrevented, false)
    assert.deepEqual(changes, ["manual", "identifier"])
  })
})

test("TabPanel links aria-labelledby to tab id and returns null when inactive", () => {
  const inactive = TabPanel({
    idPrefix: "add-item",
    tabId: "pdf",
    active: false,
    children: "Hidden",
  })
  assert.equal(inactive, null)

  const active = TabPanel({
    idPrefix: "add-item",
    tabId: "pdf",
    active: true,
    className: "modal-form",
    children: "Visible",
  }) as AnyVNode
  assert.equal(active.type, "div")
  assert.equal(active.props.role, "tabpanel")
  assert.equal(active.props.id, "add-item-panel-pdf")
  assert.equal(active.props["aria-labelledby"], "add-item-tab-pdf")
  assert.equal(active.props.className, "modal-form")
})

test("RadioGroup enforces roving tabIndex, moves focus, and distinguishes keyboard vs pointer selection", () => {
  withMiniDocument((root) => {
    const events: Array<{ id: string; source: string }> = []
    render(
      h(RadioGroup, {
        label: "Search mode",
        value: "hybrid",
        className: "segmented",
        optionClassName: "segment",
        activeOptionClassName: "segment active",
        options: [
          { id: "hybrid", content: "Hybrid" },
          { id: "semantic", content: "Semantic" },
          { id: "lexical", content: "Lexical" },
        ],
        onChange: (next: string, source: string) => events.push({ id: next, source }),
      }),
      root as unknown as Element,
    )

    const group = root.children[0]
    assert.equal(group.getAttribute("role"), "radiogroup")
    assert.equal(group.getAttribute("aria-label"), "Search mode")

    const buttons = group.children
    assert.deepEqual(
      buttons.map((b) => b.getAttribute("role")),
      ["radio", "radio", "radio"],
    )
    assert.deepEqual(
      buttons.map((b) => b.getAttribute("aria-checked")),
      ["true", "false", "false"],
    )
    assert.deepEqual(
      buttons.map((b) => b.getAttribute("tabindex")),
      ["0", "-1", "-1"],
    )

    const down = makeKeyEvent("ArrowDown")
    buttons[0].dispatch("keydown", down.event)
    assert.equal(down.defaultPrevented, true)
    assert.equal(down.propagationStopped, true)
    assert.equal(buttons[1].focusCount, 1)

    const end = makeKeyEvent("End")
    buttons[0].dispatch("keydown", end.event)
    assert.equal(buttons[2].focusCount, 1)

    buttons[2].dispatch("click", { detail: 1 })
    buttons[1].dispatch("click", { detail: 0 })

    assert.deepEqual(events, [
      { id: "semantic", source: "keyboard" },
      { id: "lexical", source: "keyboard" },
      { id: "lexical", source: "pointer" },
      { id: "semantic", source: "keyboard" },
    ])
  })
})

test("DisclosureButton sets type=button, aria-expanded, and aria-controls", () => {
  const vnode = DisclosureButton({
    expanded: true,
    controls: "ingest-queue-drawer",
    className: "ingest-pill",
    children: "Queue",
  }) as AnyVNode

  assert.equal(vnode.type, "button")
  assert.equal(vnode.props.type, "button")
  assert.equal(vnode.props["aria-expanded"], true)
  assert.equal(vnode.props["aria-controls"], "ingest-queue-drawer")
  assert.equal(vnode.props.className, "ingest-pill")
})
