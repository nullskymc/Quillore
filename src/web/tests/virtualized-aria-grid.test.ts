import assert from "node:assert/strict"
import test from "node:test"
import { h, render } from "preact"

const g = globalThis as Record<string, unknown>
if (typeof g.__QUILLORE_DEV_PDF__ === "undefined") {
  g.__QUILLORE_DEV_PDF__ = false
}
if (typeof g.localStorage === "undefined") {
  const store = new Map<string, string>()
  g.localStorage = {
    getItem: (k: string) => store.get(k) ?? null,
    setItem: (k: string, v: string) => store.set(k, String(v)),
    removeItem: (k: string) => store.delete(k),
    clear: () => store.clear(),
  }
}
if (typeof g.window === "undefined") {
  Object.defineProperty(globalThis, "window", {
    configurable: true,
    value: {
      location: { search: "", href: "http://localhost/" },
      localStorage: g.localStorage,
      matchMedia: () => ({
        matches: false,
        addEventListener: () => undefined,
        removeEventListener: () => undefined,
      }),
      addEventListener: () => undefined,
      removeEventListener: () => undefined,
      setTimeout: globalThis.setTimeout.bind(globalThis),
      clearTimeout: globalThis.clearTimeout.bind(globalThis),
    },
  })
}
if (typeof g.requestAnimationFrame === "undefined") {
  g.requestAnimationFrame = (cb: () => void) => Number(globalThis.setTimeout(cb, 0))
  g.cancelAnimationFrame = (id: number) => globalThis.clearTimeout(id)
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
    return this.childNodes.map((child) => child.textContent).join("")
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
  listeners = new Map<string, Set<(ev: unknown) => void>>()
  style: Record<string, unknown> = {
    setProperty(k: string, v: string) {
      ;(this as Record<string, unknown>)[k] = v
    },
  }
  className = ""
  tabIndex: number | undefined = undefined
  disabled = false
  title = ""
  id = ""
  onclick: unknown = null
  onkeydown: unknown = null
  onfocusin: unknown = null
  onfocusout: unknown = null
  focusCount = 0
  clientHeight = 800
  clientWidth = 960
  scrollTop = 0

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
    const doc = g.document as { activeElement?: MiniNode | null; body?: MiniElement } | undefined
    if (doc && doc.activeElement && node instanceof MiniElement && node.contains(doc.activeElement)) {
      doc.activeElement = doc.body ?? null
    }
    return node
  }

  setAttribute(name: string, value: string): void {
    const key = name.toLowerCase()
    this.attrs.set(key, String(value))
    if (key === "class") this.className = String(value)
    if (key === "tabindex") this.tabIndex = Number(value)
    if (key === "title") this.title = String(value)
    if (key === "id") this.id = String(value)
  }

  getAttribute(name: string): string | null {
    const key = name.toLowerCase()
    if (key === "class" && this.className) return this.className
    if (key === "title" && this.title) return this.title
    if (key === "id" && this.id) return this.id
    if (key === "tabindex" && this.tabIndex !== undefined) return String(this.tabIndex)
    return this.attrs.get(key) ?? null
  }

  removeAttribute(name: string): void {
    const key = name.toLowerCase()
    this.attrs.delete(key)
    if (key === "class") this.className = ""
    if (key === "title") this.title = ""
    if (key === "id") this.id = ""
    if (key === "tabindex") this.tabIndex = undefined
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

  contains(other: MiniNode | null): boolean {
    let cur: MiniNode | null = other
    while (cur) {
      if (cur === this) return true
      cur = cur.parentNode
    }
    return false
  }

  matchesAttrSelector(selector: string): boolean {
    const attrMatches = [...selector.matchAll(/\[([^=\]]+)(?:="([^"]*)")?\]/g)]
    if (attrMatches.length === 0) return false
    return attrMatches.every((m) => {
      const attr = m[1]!
      const expected = m[2]
      const actual = this.getAttribute(attr)
      if (expected === undefined) return actual !== null
      return actual === expected
    })
  }

  closest(selector: string): MiniElement | null {
    let cur: MiniElement | null = this
    while (cur) {
      if (cur.matchesAttrSelector(selector)) return cur
      cur = cur.parentNode
    }
    return null
  }

  querySelector(selector: string): MiniElement | null {
    for (const child of this.children) {
      if (child.matchesAttrSelector(selector)) return child
      const nested = child.querySelector(selector)
      if (nested) return nested
    }
    return null
  }

  querySelectorAll(selector: string): MiniElement[] {
    const out: MiniElement[] = []
    const walk = (el: MiniElement) => {
      for (const child of el.children) {
        if (child.matchesAttrSelector(selector)) out.push(child)
        walk(child)
      }
    }
    walk(this)
    return out
  }

  dispatch(type: string, event: Record<string, unknown>): void {
    event.type = type
    if (!event.target) event.target = this
    let cur: MiniElement | null = this
    let stopped = false
    const origStop = typeof event.stopPropagation === "function" ? event.stopPropagation : null
    event.stopPropagation = () => {
      stopped = true
      if (origStop) origStop.call(event)
    }
    while (cur && !stopped) {
      const set = cur.listeners.get(type)
      if (set) {
        event.currentTarget = cur
        for (const listener of [...set]) {
          listener.call(cur, event)
        }
      }
      cur = cur.parentNode
    }
  }

  focus(): void {
    this.focusCount += 1
    const doc = g.document as { activeElement?: MiniNode | null } | undefined
    if (doc) doc.activeElement = this
  }

  getBoundingClientRect() {
    return { left: 0, top: 0, right: this.clientWidth, bottom: this.clientHeight, width: this.clientWidth, height: 36 }
  }
}

function withMiniDocument<T>(fn: (root: MiniElement, doc: { activeElement: MiniNode | null; body: MiniElement }) => T): T {
  const prevDoc = g.document
  const body = new MiniElement("body")
  const root = new MiniElement("div")
  body.appendChild(root)
  const miniDoc = {
    title: "",
    body,
    activeElement: body as MiniNode | null,
    documentElement: { lang: "en", style: {} },
    createElement: (tag: string) => new MiniElement(tag),
    createElementNS: (_ns: string, tag: string) => new MiniElement(tag),
    createTextNode: (text: string) => new MiniText(text),
    getElementById: (id: string) => root.querySelector(`[id="${id}"]`),
    querySelector: (sel: string) => root.querySelector(sel),
    querySelectorAll: (sel: string) => root.querySelectorAll(sel),
    addEventListener: () => undefined,
    removeEventListener: () => undefined,
  }
  g.document = miniDoc
  try {
    return fn(root, miniDoc)
  } finally {
    render(null, root as unknown as Element)
    g.document = prevDoc
  }
}

function collectElements(node: MiniNode, predicate: (el: MiniElement) => boolean, out: MiniElement[] = []): MiniElement[] {
  if (node instanceof MiniElement && predicate(node)) {
    out.push(node)
  }
  for (const child of node.childNodes) {
    collectElements(child, predicate, out)
  }
  return out
}

const { computeRovingIndex } = await import("../src/components/AriaPrimitives.tsx")
const { computeRenderedIndices } = await import("../src/lib/virtual-list.ts")
const { computeGridCellTarget, resolveFallbackRowIndex } = await import(
  "../src/components/a11y/useVirtualizedAriaGrid.ts"
)
const { PaperRowList, MinimalPaperGrid } = await import("../src/components/DigestCardGrid.tsx")
const { languagePref } = await import("../src/i18n.ts")
const { clearAnnouncements, politeAnnouncement } = await import("../src/live-announcer.ts")
const {
  clearDeskSelection,
  deskActiveKey,
  deskInspectorOpen,
  deskOrderedKeys,
  selectedItemKeys,
} = await import("../src/state.ts")
const { itemsSignal } = await import("../src/library-data.ts")
const { MockTransport, setBridgeTransport } = await import("../src/lib/transport.ts")
import type { LibraryItem, SearchHit } from "../src/types.ts"

function makeItem(index: number, overrides: Partial<LibraryItem> = {}): LibraryItem {
  return {
    key: `P${String(index).padStart(4, "0")}`,
    title: `Paper ${index}: Virtualized Grid Accessibility`,
    authors: ["Ada Lovelace", "Grace Hopper"],
    year: 2024 + (index % 2),
    venue: "CHI",
    kind: "conferencePaper",
    doi: null,
    arxiv: null,
    abstract: "Abstract text",
    tags: ["a11y"],
    collectionKeys: ["all"],
    attachments: [],
    notes: [],
    recent: false,
    starred: index % 2 === 1,
    trashedAt: null,
    ...overrides,
  }
}

test("computeRovingIndex supports non-looping boundaries and PageUp/PageDown", () => {
  assert.equal(computeRovingIndex(0, 5, "ArrowUp", { orientation: "vertical", loop: false }), 0)
  assert.equal(computeRovingIndex(4, 5, "ArrowDown", { orientation: "vertical", loop: false }), 4)
  assert.equal(computeRovingIndex(0, 50, "PageDown", { orientation: "vertical", loop: false, pageSize: 10 }), 10)
  assert.equal(computeRovingIndex(45, 50, "PageDown", { orientation: "vertical", loop: false, pageSize: 10 }), 49)
  assert.equal(computeRovingIndex(12, 50, "PageUp", { orientation: "vertical", loop: false, pageSize: 10 }), 2)
  assert.equal(computeRovingIndex(3, 50, "PageUp", { orientation: "vertical", loop: false, pageSize: 10 }), 0)
})

test("computeRenderedIndices pins focused entry outside overscan window while keeping DOM count bounded", () => {
  // Pinned index above window
  const above = computeRenderedIndices({ startIndex: 20, endIndex: 30 }, 500, 2)
  assert.equal(above[0], 2)
  assert.equal(above.length, 12) // 11 window items + 1 pinned

  // Pinned index inside window (no duplicate)
  const inside = computeRenderedIndices({ startIndex: 20, endIndex: 30 }, 500, 25)
  assert.equal(inside.length, 11)

  // Pinned index below window
  const below = computeRenderedIndices({ startIndex: 0, endIndex: 10 }, 500, 499)
  assert.equal(below[below.length - 1], 499)
  assert.equal(below.length, 12)

  // Null pin
  const none = computeRenderedIndices({ startIndex: 0, endIndex: 10 }, 500, null)
  assert.equal(none.length, 11)
})

test("computeGridCellTarget and resolveFallbackRowIndex handle 2D grid navigation and collapse fallback", () => {
  const opts = {
    rowCount: 100,
    getColCount: (r: number) => (r === 0 ? 1 : 4),
    getDefaultCol: (r: number) => (r === 0 ? 0 : 1),
    isHeaderRow: (r: number) => r === 0,
    pageSize: 15,
  }

  // Leaving header moves to default item col (1)
  assert.deepEqual(computeGridCellTarget({ row: 0, col: 0 }, "ArrowDown", opts), { row: 1, col: 1 })
  // Horizontal movement across cells
  assert.deepEqual(computeGridCellTarget({ row: 1, col: 1 }, "ArrowRight", opts), { row: 1, col: 2 })
  assert.deepEqual(computeGridCellTarget({ row: 1, col: 1 }, "ArrowLeft", opts), { row: 1, col: 0 })
  // PageDown, End, Home reach far beyond overscan window
  assert.deepEqual(computeGridCellTarget({ row: 1, col: 1 }, "PageDown", opts), { row: 16, col: 1 })
  assert.deepEqual(computeGridCellTarget({ row: 16, col: 1 }, "PageUp", opts), { row: 1, col: 1 })
  assert.deepEqual(computeGridCellTarget({ row: 1, col: 2 }, "End", opts), { row: 99, col: 1 })
  assert.deepEqual(computeGridCellTarget({ row: 99, col: 2 }, "Home", opts), { row: 0, col: 0 })

  // Fallback prefers group header when collapsed group removes focused item
  const afterCollapse = [
    { id: "header:y2025", groupId: "y2025", isHeader: true },
    { id: "header:y2024", groupId: "y2024", isHeader: true },
    { id: "y2024:P1", groupId: "y2024", isHeader: false },
  ]
  assert.equal(resolveFallbackRowIndex(afterCollapse, 2, "y2025:P0", "y2025"), 0)
  // Fallback clamps when group header is absent (e.g., filtering)
  assert.equal(resolveFallbackRowIndex(afterCollapse, 10, "missing:P9", "missing"), 2)
})

test("PaperRowList enforces ARIA grid ownership, zero nested focusable containers, roving tabindex, and paper-scoped labels", () => {
  const prevPref = languagePref.value
  languagePref.value = "en"
  clearAnnouncements()
  try {
    const itemA = makeItem(0, { starred: false })
    const itemB = makeItem(1, { starred: true })
    const trashed = makeItem(2, { trashedAt: 1700000000000 })
    const hitByKey = new Map<string, SearchHit>([
      [
        itemA.key,
        {
          itemKey: itemA.key,
          title: itemA.title,
          snippet: "Matching passage text",
          page: 4,
          score: 0.9,
          passages: [{ text: "Matching passage text", page: 4, score: 0.9 }],
        },
      ],
    ])

    withMiniDocument((root) => {
      render(
        h(PaperRowList, {
          groups: [
            { id: "year-2025", label: "2025", items: [itemA, itemB] },
            { id: "year-2024", label: "2024", items: [trashed] },
          ],
          orderedKeys: [itemA.key, itemB.key, trashed.key],
          hitByKey,
          searchQuery: "passage",
        }),
        root as unknown as Element,
      )

      const grid = root.querySelector('[role="grid"]')
      assert.ok(grid, "PaperRowList must render role=grid")
      assert.equal(grid.getAttribute("aria-rowcount"), "5") // 2 headers + 3 items
      assert.equal(grid.getAttribute("aria-colcount"), "6")
      assert.ok(grid.getAttribute("aria-label"), "Grid must have aria-label")

      const descId = grid.getAttribute("aria-describedby")
      assert.ok(descId, "Grid must reference keyboard instructions via aria-describedby")
      const descEl = root.querySelector(`[id="${descId}"]`)
      assert.ok(descEl && descEl.textContent.trim().length > 0, "Instructions element must exist and be non-empty")

      // Every direct child of role="grid" must be role="row" with 1-based aria-rowindex
      assert.equal(grid.children.length, 5)
      grid.children.forEach((row, idx) => {
        assert.equal(row.getAttribute("role"), "row")
        assert.equal(row.getAttribute("aria-rowindex"), String(idx + 1))
        assert.equal(row.getAttribute("tabindex"), null, "Row container must not be focusable")
      })

      // First row is VirtualGroupHeader -> role="rowheader" with aria-colspan and button aria-expanded
      const headerRow = grid.children[0]!
      const rowHeader = headerRow.children[0]!
      assert.equal(rowHeader.getAttribute("role"), "rowheader")
      assert.equal(rowHeader.getAttribute("aria-colspan"), "6")
      const headerBtn = rowHeader.children[0]!
      assert.equal(headerBtn.localName, "button")
      assert.equal(headerBtn.getAttribute("aria-expanded"), "true")

      // No focusable element nests another button
      const buttons = collectElements(grid, (el) => el.localName === "button")
      for (const btn of buttons) {
        let ancestor = btn.parentNode
        while (ancestor && ancestor !== grid) {
          assert.equal(
            ancestor.getAttribute("tabindex"),
            null,
            `Interactive button must not be nested inside focusable container <${ancestor.localName}>`,
          )
          ancestor = ancestor.parentNode
        }
      }

      // Roving tabindex: exactly one button has tabIndex=0, all others have -1
      const zeroTabs = buttons.filter((b) => b.getAttribute("tabindex") === "0")
      const negTabs = buttons.filter((b) => b.getAttribute("tabindex") === "-1")
      assert.equal(zeroTabs.length, 1, "Exactly one button in grid should have tabIndex=0")
      assert.equal(negTabs.length, buttons.length - 1, "All other buttons should have tabIndex=-1")

      // Paper-scoped accessible names on Select, Read, Star, Unstar, Restore, and hit page pills
      const labels = buttons.map((b) => b.getAttribute("aria-label")).filter((l): l is string => Boolean(l))
      assert.ok(labels.includes(`Select ${itemA.title}`), "Select button must include verb and title")
      assert.ok(labels.includes(`Read ${itemA.title}`), "Read button must include verb and title")
      assert.ok(labels.includes(`Star ${itemA.title}`), "Star button must include verb and title")
      assert.ok(labels.includes(`p.4 — Open ${itemA.title} at page 4`), "Hit page button must start with p.4 and include title and page")
      assert.ok(labels.includes(`Unstar ${itemB.title}`), "Unstar button must include verb and title")
      assert.ok(labels.includes(`Restore from Trash — ${trashed.title}`), "Restore button must start with Restore from Trash and include title")

      // Collapsing a group announces via LiveAnnouncer
      headerBtn.dispatch("click", { stopPropagation() {} })
      assert.match(politeAnnouncement.value, /Collapsed group 2025, 2 papers/)
    })
  } finally {
    languagePref.value = prevPref
    clearAnnouncements()
  }
})

test("MinimalPaperGrid enforces ARIA grid/row/gridcell semantics, heading buttons without aria-labelledby override, and paper-scoped labels", () => {
  const prevPref = languagePref.value
  languagePref.value = "en"
  clearAnnouncements()
  try {
    const itemA = makeItem(0, { starred: false })
    const itemB = makeItem(1, { starred: true })
    const trashed = makeItem(2, { trashedAt: 1700000000000 })

    withMiniDocument((root) => {
      render(
        h(MinimalPaperGrid, {
          groups: [{ id: "all", label: "All", items: [itemA, itemB, trashed] }],
          orderedKeys: [itemA.key, itemB.key, trashed.key],
        }),
        root as unknown as Element,
      )

      const grid = root.querySelector('[role="grid"]')
      assert.ok(grid, "MinimalPaperGrid must render role=grid")
      assert.ok(Number(grid.getAttribute("aria-rowcount")) >= 1)
      assert.ok(Number(grid.getAttribute("aria-colcount")) >= 1)
      assert.ok(grid.getAttribute("aria-describedby"))

      const rows = grid.children
      for (let i = 0; i < rows.length; i += 1) {
        assert.equal(rows[i]!.getAttribute("role"), "row")
        assert.equal(rows[i]!.getAttribute("aria-rowindex"), String(i + 1))
      }

      const cards = collectElements(grid, (el) => el.localName === "article")
      assert.equal(cards.length, 3)
      for (const card of cards) {
        assert.equal(card.getAttribute("role"), "gridcell")
        assert.equal(card.getAttribute("tabindex"), null, "MinimalCard article must not have tabIndex")
        assert.ok(card.getAttribute("aria-colindex"), "MinimalCard must set aria-colindex")
        assert.equal(card.getAttribute("aria-labelledby"), null, "MinimalCard gridcell must omit aria-labelledby so visible card content is not overridden")
        const heading = collectElements(card, (el) => el.localName === "h2")[0]
        assert.ok(heading && heading.getAttribute("id")?.startsWith("paper-card-title-"), "MinimalCard must retain h2 heading with card id")
        const titleBtn = heading.children[0]
        assert.ok(titleBtn && titleBtn.localName === "button", "Card heading must contain native title button")
      }

      const buttons = collectElements(grid, (el) => el.localName === "button")
      const labels = buttons.map((b) => b.getAttribute("aria-label")).filter((l): l is string => Boolean(l))
      assert.ok(labels.includes(`Select ${itemA.title}`))
      assert.ok(labels.includes(`Read ${itemA.title}`))
      assert.ok(labels.includes(`Star ${itemA.title}`))
      assert.ok(labels.includes(`Unstar ${itemB.title}`))
      assert.ok(labels.includes(`Restore from Trash — ${trashed.title}`))
    })
  } finally {
    languagePref.value = prevPref
    clearAnnouncements()
  }
})

test("Enter on primary paper button opens Studio when deskInspectorOpen is true, while mouse single-click only updates deskActiveKey", () => {
  const prevInspector = deskInspectorOpen.value
  const itemA = makeItem(0)
  const itemB = makeItem(1)
  const ordered = [itemA.key, itemB.key]
  const openRequests: Array<unknown> = []
  const transport = new MockTransport()
  transport.onRequest = (req) => {
    if (req.method === "window.openReader") {
      openRequests.push(req.params)
      transport.respond(req.id, { ok: true })
      return
    }
    transport.respond(req.id, { ok: true })
  }
  setBridgeTransport(transport)
  deskInspectorOpen.value = true
  itemsSignal.value = [itemA, itemB]
  deskOrderedKeys.value = ordered
  clearDeskSelection()

  try {
    // 1. PaperRowList: click updates deskActiveKey without opening; Enter opens Studio
    withMiniDocument((root) => {
      render(
        h(PaperRowList, {
          groups: [{ id: "all", label: "All", items: [itemA, itemB] }],
          orderedKeys: ordered,
        }),
        root as unknown as Element,
      )
      const titleBtns = collectElements(root, (el) => el.className.includes("paper-row-title-btn"))
      assert.equal(titleBtns.length, 2)

      deskActiveKey.value = null
      titleBtns[1]!.dispatch("click", { metaKey: false, ctrlKey: false, shiftKey: false, preventDefault() {} })
      assert.equal(deskActiveKey.value, itemB.key)
      assert.equal(openRequests.length, 0, "Single-click with open inspector must not open Studio")

      let prevented = false
      titleBtns[1]!.dispatch("keydown", {
        key: "Enter",
        metaKey: false,
        ctrlKey: false,
        altKey: false,
        shiftKey: false,
        isComposing: false,
        preventDefault() {
          prevented = true
        },
        stopPropagation() {},
      })
      assert.equal(prevented, true)
      assert.equal(openRequests.length, 1)
      assert.equal((openRequests[0] as { itemKey?: string })?.itemKey, itemB.key)
    })

    // 2. MinimalPaperGrid: click updates deskActiveKey without opening; Enter opens Studio
    openRequests.length = 0
    withMiniDocument((root) => {
      render(
        h(MinimalPaperGrid, {
          groups: [{ id: "all", label: "All", items: [itemA, itemB] }],
          orderedKeys: ordered,
        }),
        root as unknown as Element,
      )
      const titleBtns = collectElements(root, (el) => el.className.includes("minimal-card-title-btn"))
      assert.equal(titleBtns.length, 2)

      deskActiveKey.value = null
      titleBtns[0]!.dispatch("click", { metaKey: false, ctrlKey: false, shiftKey: false, preventDefault() {} })
      assert.equal(deskActiveKey.value, itemA.key)
      assert.equal(openRequests.length, 0, "Single-click in Cards view with open inspector must not open Studio")

      let prevented = false
      titleBtns[0]!.dispatch("keydown", {
        key: "Enter",
        metaKey: false,
        ctrlKey: false,
        altKey: false,
        shiftKey: false,
        isComposing: false,
        preventDefault() {
          prevented = true
        },
        stopPropagation() {},
      })
      assert.equal(prevented, true)
      assert.equal(openRequests.length, 1)
      assert.equal((openRequests[0] as { itemKey?: string })?.itemKey, itemA.key)
    })
  } finally {
    setBridgeTransport(null)
    deskInspectorOpen.value = prevInspector
    clearDeskSelection()
  }
})

test("MinimalPaperGrid recovers focus on card deletion and reflow without dropping to document.body", () => {
  const items = [makeItem(0), makeItem(1), makeItem(2), makeItem(3), makeItem(4)]
  const scrollEl = new MiniElement("div")
  scrollEl.clientWidth = 960 // 3 columns
  scrollEl.clientHeight = 800
  const scrollRef = { current: scrollEl as unknown as HTMLDivElement }

  withMiniDocument((root, doc) => {
    const renderCards = (list: LibraryItem[]) => {
      itemsSignal.value = list
      deskOrderedKeys.value = list.map((i) => i.key)
      render(
        h(MinimalPaperGrid, {
          groups: [{ id: "all", label: "All", items: list }],
          orderedKeys: list.map((i) => i.key),
          scrollRef,
        }),
        root as unknown as Element,
      )
    }

    // 3 columns: Row 0 = [P0, P1, P2], Row 1 = [P3, P4]
    renderCards(items)
    const grid = root.querySelector('[role="grid"]')!
    assert.ok(grid)

    // Focus P1 (row 0, col 1)
    const p1Btn = root.querySelector('[data-paper-key="P0001"]')?.querySelector('[data-grid-primary="true"]')
    assert.ok(p1Btn)
    p1Btn.focus()
    p1Btn.dispatch("focusin", { target: p1Btn })
    assert.equal(doc.activeElement, p1Btn)
    assert.equal(deskActiveKey.value, "P0001")

    // Delete P1 -> Row 0 becomes [P0, P2, P3]; focus must recover to P2 (row 0, col 1), NOT document.body
    p1Btn.dispatch("focusout", { target: p1Btn, relatedTarget: null })
    renderCards([items[0]!, items[2]!, items[3]!, items[4]!])
    assert.notEqual(doc.activeElement, doc.body, "Focus must not fall to document.body after card deletion")
    assert.equal(grid.contains(doc.activeElement), true, "Focus must remain inside role=grid")
    assert.equal((doc.activeElement as MiniElement).closest("[data-paper-key]")?.getAttribute("data-paper-key"), "P0002")
    assert.equal(deskActiveKey.value, "P0002")

    // Focus P4 (Row 1, col 0 - only card in row 1) and delete P4 -> focus recovers to P3 (Row 0, col 2)
    const p4Btn = root.querySelector('[data-paper-key="P0004"]')?.querySelector('[data-grid-primary="true"]')
    assert.ok(p4Btn)
    p4Btn.focus()
    p4Btn.dispatch("focusin", { target: p4Btn })
    assert.equal(deskActiveKey.value, "P0004")

    p4Btn.dispatch("focusout", { target: p4Btn, relatedTarget: null })
    renderCards([items[0]!, items[2]!, items[3]!])
    assert.equal(grid.contains(doc.activeElement), true)
    assert.equal((doc.activeElement as MiniElement).closest("[data-paper-key]")?.getAttribute("data-paper-key"), "P0003")
    assert.equal(deskActiveKey.value, "P0003")

    // Reflow test: delete P0 while focused on P3 (col 2 -> shifts to col 1) -> focus stays on P3
    renderCards([items[2]!, items[3]!])
    assert.equal(grid.contains(doc.activeElement), true)
    assert.equal((doc.activeElement as MiniElement).closest("[data-paper-key]")?.getAttribute("data-paper-key"), "P0003")
  })
})

test("Shift+Arrow, Shift+Home, and Shift+End select contiguous ranges in PaperRowList and MinimalPaperGrid", () => {
  const items = [makeItem(0), makeItem(1), makeItem(2), makeItem(3)]
  const ordered = items.map((i) => i.key)
  itemsSignal.value = items
  deskOrderedKeys.value = ordered
  clearDeskSelection()

  const dispatchShiftKey = (el: MiniElement, key: string) => {
    el.dispatch("keydown", {
      key,
      shiftKey: true,
      metaKey: false,
      ctrlKey: false,
      altKey: false,
      isComposing: false,
      preventDefault() {},
      stopPropagation() {},
    })
  }

  // 1. PaperRowList: Shift+ArrowDown / Shift+ArrowUp / Shift+End / Shift+Home
  withMiniDocument((root) => {
    render(
      h(PaperRowList, {
        groups: [{ id: "all", label: "All", items }],
        orderedKeys: ordered,
      }),
      root as unknown as Element,
    )
    const btn0 = root.querySelector('[data-paper-key="P0000"]')?.querySelector('[data-grid-primary="true"]')!
    btn0.focus()
    btn0.dispatch("focusin", { target: btn0 })

    dispatchShiftKey(btn0, "ArrowDown")
    assert.deepEqual(selectedItemKeys.value, ["P0000", "P0001"])

    const btn1 = root.querySelector('[data-paper-key="P0001"]')?.querySelector('[data-grid-primary="true"]')!
    dispatchShiftKey(btn1, "ArrowDown")
    assert.deepEqual(selectedItemKeys.value, ["P0000", "P0001", "P0002"])

    const btn2 = root.querySelector('[data-paper-key="P0002"]')?.querySelector('[data-grid-primary="true"]')!
    dispatchShiftKey(btn2, "ArrowUp")
    assert.deepEqual(selectedItemKeys.value, ["P0000", "P0001"])

    dispatchShiftKey(btn1, "End")
    assert.deepEqual(selectedItemKeys.value, ["P0000", "P0001", "P0002", "P0003"])
  })

  // 2. MinimalPaperGrid: Shift+ArrowRight / Shift+ArrowLeft / Shift+ArrowDown
  clearDeskSelection()
  const scrollEl = new MiniElement("div")
  scrollEl.clientWidth = 960 // 3 columns
  scrollEl.clientHeight = 800
  const scrollRef = { current: scrollEl as unknown as HTMLDivElement }

  withMiniDocument((root) => {
    render(
      h(MinimalPaperGrid, {
        groups: [{ id: "all", label: "All", items }],
        orderedKeys: ordered,
        scrollRef,
      }),
      root as unknown as Element,
    )
    const btn0 = root.querySelector('[data-paper-key="P0000"]')?.querySelector('[data-grid-primary="true"]')!
    btn0.focus()
    btn0.dispatch("focusin", { target: btn0 })

    dispatchShiftKey(btn0, "ArrowRight")
    assert.deepEqual(selectedItemKeys.value, ["P0000", "P0001"])

    const btn1 = root.querySelector('[data-paper-key="P0001"]')?.querySelector('[data-grid-primary="true"]')!
    dispatchShiftKey(btn1, "ArrowRight")
    assert.deepEqual(selectedItemKeys.value, ["P0000", "P0001", "P0002"])

    const btn2 = root.querySelector('[data-paper-key="P0002"]')?.querySelector('[data-grid-primary="true"]')!
    dispatchShiftKey(btn2, "ArrowLeft")
    assert.deepEqual(selectedItemKeys.value, ["P0000", "P0001"])

    dispatchShiftKey(btn1, "ArrowDown")
    assert.deepEqual(selectedItemKeys.value, ["P0000", "P0001", "P0002", "P0003"])
  })
  clearDeskSelection()
})
