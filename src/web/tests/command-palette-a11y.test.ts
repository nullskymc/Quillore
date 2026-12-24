import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { resolve } from "node:path"
import test from "node:test"
import { h, render } from "preact"

if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
}

if (typeof globalThis.requestAnimationFrame === "undefined") {
  globalThis.requestAnimationFrame = ((cb: FrameRequestCallback) => {
    cb(0)
    return 1
  }) as typeof globalThis.requestAnimationFrame
}
if (typeof globalThis.cancelAnimationFrame === "undefined") {
  globalThis.cancelAnimationFrame = () => undefined
}

const windowListeners = new Map<string, Set<(event: unknown) => void>>()

if (typeof globalThis.window === "undefined") {
  Object.defineProperty(globalThis, "window", {
    configurable: true,
    value: {
      location: { search: "" },
      localStorage: {
        getItem: () => null,
        setItem: () => undefined,
      },
      setTimeout: globalThis.setTimeout.bind(globalThis),
      clearTimeout: globalThis.clearTimeout.bind(globalThis),
      addEventListener: (type: string, fn: (event: unknown) => void) => {
        let set = windowListeners.get(type)
        if (!set) {
          set = new Set()
          windowListeners.set(type, set)
        }
        set.add(fn)
      },
      removeEventListener: (type: string, fn: (event: unknown) => void) => {
        windowListeners.get(type)?.delete(fn)
      },
      getComputedStyle: () => ({ display: "block", visibility: "visible" }),
    },
  })
}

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
  get textContent(): string {
    return this.childNodes.map((n) => n.textContent).join("")
  }
}

class MiniText extends MiniNode {
  data: string
  constructor(data: string) {
    super(3)
    this.data = data
  }
  override get textContent(): string {
    return this.data
  }
}

class MiniElement extends MiniNode {
  localName: string
  attrs = new Map<string, string>()
  listeners = new Map<string, Set<(event: unknown) => void>>()
  tabIndex = -1
  className = ""
  id = ""
  value = ""
  isConnected = true
  style: Record<string, string> = {}
  onkeydown: unknown = null
  oninput: unknown = null
  onclick: unknown = null
  onmousemove: unknown = null
  onmousedown: unknown = null

  constructor(tag: string) {
    super(1)
    this.localName = tag.toLowerCase()
  }
  get tagName(): string {
    return this.localName.toUpperCase()
  }
  get parentElement(): MiniElement | null {
    return this.parentNode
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
    const str = String(value)
    this.attrs.set(key, str)
    if (key === "tabindex") this.tabIndex = Number(str)
    if (key === "class") this.className = str
    if (key === "id") this.id = str
  }
  getAttribute(name: string): string | null {
    const key = name.toLowerCase()
    if (key === "id" && this.id) return this.id
    if (key === "class" && this.className) return this.className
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
  }
  addEventListener(type: string, fn: (event: unknown) => void): void {
    let set = this.listeners.get(type)
    if (!set) {
      set = new Set()
      this.listeners.set(type, set)
    }
    set.add(fn)
  }
  removeEventListener(type: string, fn: (event: unknown) => void): void {
    this.listeners.get(type)?.delete(fn)
  }
  dispatch(type: string, event: Record<string, unknown>): void {
    let cur: MiniElement | null = this
    while (cur) {
      const fns = cur.listeners.get(type)
      if (fns) {
        for (const fn of [...fns]) {
          fn.call(cur, { type, target: this, currentTarget: cur, preventDefault() {}, stopPropagation() {}, ...event })
        }
      }
      cur = cur.parentNode
    }
  }
  focus(): void {}
  select(): void {}
  scrollIntoView(): void {}
  contains(node: unknown): boolean {
    if (node === this) return true
    return this.childNodes.some((child) => (child instanceof MiniElement ? child.contains(node) : child === node))
  }
  closest(): MiniElement | null {
    return null
  }
  querySelector(selector: string): MiniElement | null {
    return this.querySelectorAll(selector)[0] ?? null
  }
  querySelectorAll(selector: string): MiniElement[] {
    const attrMatch = selector.match(/^\[([a-z0-9-]+)="([^"]+)"\]$/i)
    const out: MiniElement[] = []
    const walk = (el: MiniElement) => {
      for (const child of el.children) {
        if (attrMatch && child.getAttribute(attrMatch[1]) === attrMatch[2]) {
          out.push(child)
        }
        walk(child)
      }
    }
    walk(this)
    return out
  }
}

function walkElements(root: MiniElement, pred: (el: MiniElement) => boolean, out: MiniElement[] = []): MiniElement[] {
  for (const child of root.children) {
    if (pred(child)) out.push(child)
    walkElements(child, pred, out)
  }
  return out
}

function installMiniDocument(): { root: MiniElement; restore: () => void } {
  const prevDoc = (globalThis as Record<string, unknown>).document
  const prevHtmlElement = (globalThis as Record<string, unknown>).HTMLElement
  const body = new MiniElement("body")
  const root = new MiniElement("div")
  root.className = "radix-themes"
  body.appendChild(root)

  ;(globalThis as Record<string, unknown>).HTMLElement = MiniElement
  ;(globalThis as Record<string, unknown>).document = {
    body,
    documentElement: { lang: "en", style: {} },
    activeElement: null,
    defaultView: globalThis.window,
    createElement: (tag: string) => new MiniElement(tag),
    createElementNS: (_ns: string, tag: string) => new MiniElement(tag),
    createTextNode: (text: string) => new MiniText(text),
    querySelector: (selector: string) => (selector === ".radix-themes" ? root : null),
  }

  return {
    root,
    restore: () => {
      render(null, root as unknown as Element)
      ;(globalThis as Record<string, unknown>).document = prevDoc
      ;(globalThis as Record<string, unknown>).HTMLElement = prevHtmlElement
    },
  }
}

const { CommandPalette } = await import("../src/components/CommandPalette.tsx")
const { commandPaletteOpen, standaloneMode } = await import("../src/state.ts")

const WEB_SRC = resolve(import.meta.dirname, "../src")

function extractBlock(css: string, startMarker: string): string {
  const idx = css.indexOf(startMarker)
  assert.notEqual(idx, -1, `Expected to find block starting with ${startMarker}`)
  const open = css.indexOf("{", idx)
  let depth = 0
  for (let i = open; i < css.length; i++) {
    if (css[i] === "{") depth++
    else if (css[i] === "}") {
      depth--
      if (depth === 0) return css.slice(open + 1, i)
    }
  }
  throw new Error(`Unclosed block for ${startMarker}`)
}

test("CommandPalette renders a valid ARIA grid with row, rowheader, gridcell, and mounted live status", async () => {
  const prevOpen = commandPaletteOpen.value
  const prevStandalone = standaloneMode.value
  const { root, restore } = installMiniDocument()

  try {
    standaloneMode.value = false
    commandPaletteOpen.value = true

    render(h(CommandPalette, {}), root as unknown as Element)
    await new Promise((r) => setTimeout(r, 0))

    // Combobox attributes
    const combobox = walkElements(root, (el) => el.localName === "input" && el.getAttribute("role") === "combobox")[0]
    assert.ok(combobox, "Expected combobox input")
    assert.equal(combobox.getAttribute("aria-haspopup"), "grid")
    assert.equal(combobox.getAttribute("aria-autocomplete"), "list")
    assert.equal(combobox.getAttribute("aria-expanded"), "true")
    assert.equal(combobox.getAttribute("aria-controls"), "command-palette-results")

    // Must not use role="listbox" or role="option"
    assert.equal(walkElements(root, (el) => el.getAttribute("role") === "listbox").length, 0)
    assert.equal(walkElements(root, (el) => el.getAttribute("role") === "option").length, 0)

    // Results container uses role="grid" with ONLY role="row" direct children
    const grids = walkElements(root, (el) => el.getAttribute("role") === "grid")
    assert.equal(grids.length, 1)
    const grid = grids[0]
    assert.equal(grid.id, "command-palette-results")
    assert.ok(grid.children.length > 0, "Expected rows in grid")
    for (const child of grid.children) {
      assert.equal(child.getAttribute("role"), "row", `Every direct child of role="grid" must have role="row"`)
    }

    // Section headers are inside role="row" with role="rowheader"
    const rowheaders = walkElements(grid, (el) => el.getAttribute("role") === "rowheader")
    assert.ok(rowheaders.length >= 1, "Expected at least one section rowheader")
    for (const header of rowheaders) {
      assert.equal(header.parentNode?.getAttribute("role"), "row")
    }

    // Selectable entry rows have id, aria-selected, and role="gridcell" children
    const entryRows = grid.children.filter((row) => row.hasAttribute("data-palette-index"))
    assert.ok(entryRows.length >= 2, "Expected multiple entry rows")
    assert.equal(entryRows[0].getAttribute("aria-selected"), "true")
    assert.equal(combobox.getAttribute("aria-activedescendant"), entryRows[0].id)
    for (const row of entryRows) {
      const cells = row.children.filter((c) => c.getAttribute("role") === "gridcell")
      assert.ok(cells.length >= 1, "Expected at least one role='gridcell' inside entry row")
    }

    // ArrowDown updates aria-selected and aria-activedescendant
    combobox.dispatch("keydown", { key: "ArrowDown" })
    await new Promise((r) => setTimeout(r, 0))
    const updatedRows = grid.children.filter((row) => row.hasAttribute("data-palette-index"))
    assert.equal(updatedRows[0].getAttribute("aria-selected"), "false")
    assert.equal(updatedRows[1].getAttribute("aria-selected"), "true")
    assert.equal(combobox.getAttribute("aria-activedescendant"), updatedRows[1].id)

    // Footer status span stays mounted with role="status" and aria-live="polite" and empty text when idle
    const statusSpans = walkElements(root, (el) => el.className.split(/\s+/).includes("palette-status"))
    assert.equal(statusSpans.length, 1, "Expected mounted .palette-status span")
    assert.equal(statusSpans[0].getAttribute("role"), "status")
    assert.equal(statusSpans[0].getAttribute("aria-live"), "polite")
    assert.equal(statusSpans[0].textContent, "")

    // Empty search results omit role="grid" and aria-activedescendant, keeping .palette-empty outside grid
    combobox.value = ">zzzz-nonexistent-command"
    combobox.dispatch("input", { currentTarget: combobox })
    await new Promise((r) => setTimeout(r, 0))

    assert.equal(combobox.getAttribute("aria-expanded"), "false")
    assert.equal(combobox.getAttribute("aria-activedescendant"), null)
    assert.equal(combobox.getAttribute("aria-controls"), null)
    assert.equal(walkElements(root, (el) => el.getAttribute("role") === "grid").length, 0)
    const emptyEl = walkElements(root, (el) => el.className.split(/\s+/).includes("palette-empty"))[0]
    assert.ok(emptyEl, "Expected .palette-empty element when no results")
    assert.equal(emptyEl.getAttribute("role"), "status")
  } finally {
    commandPaletteOpen.value = prevOpen
    standaloneMode.value = prevStandalone
    restore()
  }
})

test("CommandPalette wraps .palette-passages in role='gridcell' with button.palette-page-pill", () => {
  const source = readFileSync(resolve(WEB_SRC, "components/CommandPalette.tsx"), "utf8")
  assert.match(source, /<div\s+role="gridcell"\s+className="palette-passages">/)
  assert.doesNotMatch(source, /role="listbox"/)
  assert.doesNotMatch(source, /role="option"/)
})

test(".palette-page-pill enforces >= 24x24 CSS px target size and centered inline-flex layout", () => {
  const stylesCss = readFileSync(resolve(WEB_SRC, "styles.css"), "utf8")
  const tokensCss = readFileSync(resolve(WEB_SRC, "tokens.css"), "utf8")

  assert.match(tokensCss, /--target-min:\s*24px;/)

  const pillBlock = extractBlock(stylesCss, ".palette-page-pill {")
  assert.match(pillBlock, /display:\s*inline-flex/)
  assert.match(pillBlock, /align-items:\s*center/)
  assert.match(pillBlock, /justify-content:\s*center/)
  assert.match(pillBlock, /min-width:\s*(?:var\(--target-min(?:,\s*24px)?\)|24px)/)
  assert.match(pillBlock, /min-height:\s*(?:var\(--target-min(?:,\s*24px)?\)|24px)/)
  assert.match(pillBlock, /padding:\s*2px 8px/)
})

test("StorageSection .s-savebar-status exposes role='status' and aria-live='polite'", () => {
  const source = readFileSync(resolve(WEB_SRC, "components/settings/StorageSection.tsx"), "utf8")
  const statusMatch = source.match(/<span[\s\S]*?className=\{`s-savebar-status[\s\S]*?>/)
  assert.ok(statusMatch, "Expected .s-savebar-status span in StorageSection.tsx")
  assert.match(statusMatch[0], /\brole="status"/)
  assert.match(statusMatch[0], /\baria-live="polite"/)
})
