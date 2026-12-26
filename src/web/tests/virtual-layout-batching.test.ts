import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"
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
  clientHeight = 800
  clientWidth = 960
  scrollTop = 0
  measuredHeight = 36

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

  getBoundingClientRect() {
    const attrHeight = this.attrs.get("data-measured-height")
    const height = attrHeight ? Number(attrHeight) : this.measuredHeight
    return {
      left: 0,
      top: 0,
      right: this.clientWidth,
      bottom: height,
      width: this.clientWidth,
      height,
    }
  }
}

type MockRoEntry = {
  target: Element
  borderBoxSize?: ReadonlyArray<{ blockSize: number; inlineSize: number }>
}

class MockResizeObserver {
  static instances: MockResizeObserver[] = []
  callback: (entries: MockRoEntry[], observer: MockResizeObserver) => void
  observed = new Set<Element>()
  disconnected = false

  constructor(callback: (entries: MockRoEntry[], observer: MockResizeObserver) => void) {
    this.callback = callback
    MockResizeObserver.instances.push(this)
  }

  observe(el: Element): void {
    this.observed.add(el)
  }

  unobserve(el: Element): void {
    this.observed.delete(el)
  }

  disconnect(): void {
    this.disconnected = true
    this.observed.clear()
  }

  trigger(entries: MockRoEntry[]): void {
    if (this.disconnected) return
    this.callback(entries, this)
  }
}

async function flushAsync(): Promise<void> {
  await Promise.resolve()
  await new Promise((resolve) => setTimeout(resolve, 0))
  await new Promise((resolve) => setTimeout(resolve, 0))
}

async function withMiniEnv<T>(
  fn: (root: MiniElement) => Promise<T> | T,
  defaultRowHeight = 36,
): Promise<T> {
  const prevDoc = g.document
  const prevRo = g.ResizeObserver
  MockResizeObserver.instances = []
  g.ResizeObserver = MockResizeObserver
  const root = new MiniElement("div")
  const createEl = (tag: string) => {
    const el = new MiniElement(tag)
    el.measuredHeight = defaultRowHeight
    return el
  }
  g.document = {
    title: "",
    documentElement: { lang: "en", style: {} },
    createElement: createEl,
    createElementNS: (_ns: string, tag: string) => createEl(tag),
    createTextNode: (text: string) => new MiniText(text),
    getElementById: (id: string) => root.querySelector(`[id="${id}"]`),
    querySelector: (sel: string) => root.querySelector(sel),
    querySelectorAll: (sel: string) => root.querySelectorAll(sel),
    addEventListener: () => undefined,
    removeEventListener: () => undefined,
  }
  try {
    return await fn(root)
  } finally {
    render(null, root as unknown as Element)
    await flushAsync()
    g.document = prevDoc
    g.ResizeObserver = prevRo
    MockResizeObserver.instances = []
  }
}

const { useLayoutEffect, useRef } = await import("preact/hooks")
const { buildOffsets, updateOffsetsFrom } = await import("../src/lib/virtual-list.ts")
const { useVirtualLayout } = await import("../src/lib/useVirtualLayout.ts")
const { PaperRowList, MinimalPaperGrid } = await import("../src/components/DigestCardGrid.tsx")
import type { LibraryItem } from "../src/types.ts"

const webRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")

function makeItem(index: number): LibraryItem {
  return {
    key: `P${String(index).padStart(5, "0")}`,
    title: `Paper ${index}: Batched Virtual Layout`,
    authors: ["Ada Lovelace", "Alan Turing"],
    year: 2025,
    venue: "SOSP",
    kind: "conferencePaper",
    doi: null,
    arxiv: null,
    abstract: "Abstract",
    tags: ["perf"],
    collectionKeys: ["all"],
    attachments: [],
    notes: [],
    recent: false,
    starred: false,
    trashedAt: null,
  }
}

test("mounting 15 rows with non-estimated heights batches into one updateOffsetsFrom and zero buildOffsets rebuilds", async () => {
  await withMiniEnv(async (root) => {
    const totalCount = 10_000
    const entries = Array.from({ length: totalCount }, (_, i) => ({ id: `row-${i}`, estimate: 36 }))
    const mountedIndices = Array.from({ length: 15 }, (_, k) => 100 + k)
    // Assign varied non-estimated heights; mount in reverse order to verify minChanged tracking.
    const measuredHeights = new Map<number, number>(
      mountedIndices.map((idx, k) => [idx, 48 + (k % 5) * 11]),
    )

    let buildCount = 0
    const updateCalls: number[] = []
    const instrumentedBuildOffsets: typeof buildOffsets = (sizes) => {
      buildCount += 1
      return buildOffsets(sizes)
    }
    const instrumentedUpdateOffsetsFrom: typeof updateOffsetsFrom = (offsets, sizes, startIndex) => {
      updateCalls.push(startIndex)
      updateOffsetsFrom(offsets, sizes, startIndex)
    }

    const measureKey = (entry: { id: string; estimate: number }) => entry.id
    const estimateHeight = (entry: { id: string; estimate: number }) => entry.estimate

    let latestLayout: { sizes: Float64Array; offsets: Float64Array } | null = null
    let latestVersion = -1
    let renderCount = 0

    function Row({
      index,
      height,
      onMeasure,
    }: {
      index: number
      height: number
      onMeasure: (entryIndex: number, el: HTMLElement | null, detachingEl?: HTMLElement | null) => void
    }) {
      const ref = useRef<HTMLDivElement>(null)
      useLayoutEffect(() => {
        const el = ref.current
        if (!el) return
        onMeasure(index, el)
        return () => onMeasure(index, null, el)
      }, [index, onMeasure])
      return h("div", { ref, "data-index": String(index), "data-measured-height": String(height) })
    }

    function Harness() {
      renderCount += 1
      const { layout, layoutVersion, onMeasure } = useVirtualLayout({
        entries,
        estimateHeight,
        measureKey,
        buildOffsetsImpl: instrumentedBuildOffsets,
        updateOffsetsFromImpl: instrumentedUpdateOffsetsFrom,
      })
      latestLayout = layout
      latestVersion = layoutVersion
      return h(
        "div",
        { style: { height: `${layout.offsets[entries.length]}px` } },
        [...mountedIndices].reverse().map((idx) =>
          h(Row, { key: idx, index: idx, height: measuredHeights.get(idx)!, onMeasure }),
        ),
      )
    }

    render(h(Harness, {}), root as unknown as Element)
    const initialSizesRef = latestLayout!.sizes
    const initialOffsetsRef = latestLayout!.offsets

    assert.equal(buildCount, 1, "Initial mount should run buildOffsets exactly once")
    assert.equal(updateCalls.length, 0, "onMeasure calls should be coalesced until microtask flush")

    await flushAsync()

    assert.equal(buildCount, 1, "Batched measurement must trigger zero additional buildOffsets calls")
    assert.deepEqual(
      updateCalls,
      [100],
      "Mounting 15 rows in one commit must call updateOffsetsFrom exactly once from the lowest changed index (100)",
    )
    assert.strictEqual(latestLayout!.sizes, initialSizesRef, "sizes Float64Array must not be reallocated")
    assert.strictEqual(latestLayout!.offsets, initialOffsetsRef, "offsets Float64Array must not be reallocated")
    assert.equal(latestVersion, 1, "layoutVersion should increment once for the batched commit")
    assert.equal(renderCount, 2, "Component should re-render once after the batched microtask flush")

    // Verify exact numeric equivalence against a fresh buildOffsets pass.
    const expectedSizes = new Float64Array(totalCount).fill(36)
    for (const [idx, hVal] of measuredHeights) {
      expectedSizes[idx] = hVal
    }
    const expectedOffsets = buildOffsets(expectedSizes)
    assert.equal(latestLayout!.offsets.length, expectedOffsets.length)
    for (let i = 0; i < expectedOffsets.length; i += 1) {
      assert.equal(latestLayout!.offsets[i], expectedOffsets[i], `Offset mismatch at index ${i}`)
    }
  })
})

test("ResizeObserver height changes run updateOffsetsFrom once with zero Float64Array reallocations", async () => {
  await withMiniEnv(async (root) => {
    const entries = Array.from({ length: 500 }, (_, i) => ({ id: `item-${i}`, estimate: 36 }))
    let buildCount = 0
    const updateCalls: number[] = []
    const instrumentedBuildOffsets: typeof buildOffsets = (sizes) => {
      buildCount += 1
      return buildOffsets(sizes)
    }
    const instrumentedUpdateOffsetsFrom: typeof updateOffsetsFrom = (offsets, sizes, startIndex) => {
      updateCalls.push(startIndex)
      updateOffsetsFrom(offsets, sizes, startIndex)
    }
    const measureKey = (entry: { id: string; estimate: number }) => entry.id
    const estimateHeight = (entry: { id: string; estimate: number }) => entry.estimate

    let latestLayout: { sizes: Float64Array; offsets: Float64Array } | null = null
    let latestVersion = -1
    const mountedEls = new Map<number, HTMLElement>()

    function Row({
      index,
      onMeasure,
    }: {
      index: number
      onMeasure: (entryIndex: number, el: HTMLElement | null, detachingEl?: HTMLElement | null) => void
    }) {
      const ref = useRef<HTMLDivElement>(null)
      useLayoutEffect(() => {
        const el = ref.current
        if (!el) return
        mountedEls.set(index, el)
        onMeasure(index, el)
        return () => {
          mountedEls.delete(index)
          onMeasure(index, null, el)
        }
      }, [index, onMeasure])
      return h("div", { ref, "data-measured-height": "36" })
    }

    function Harness() {
      const { layout, layoutVersion, onMeasure } = useVirtualLayout({
        entries,
        estimateHeight,
        measureKey,
        buildOffsetsImpl: instrumentedBuildOffsets,
        updateOffsetsFromImpl: instrumentedUpdateOffsetsFrom,
      })
      latestLayout = layout
      latestVersion = layoutVersion
      return h(
        "div",
        null,
        [2, 5, 12].map((idx) => h(Row, { key: idx, index: idx, onMeasure })),
      )
    }

    render(h(Harness, {}), root as unknown as Element)
    await flushAsync()

    const sizesBeforeRo = latestLayout!.sizes
    const offsetsBeforeRo = latestLayout!.offsets
    assert.equal(buildCount, 1)
    assert.equal(updateCalls.length, 0)

    const ro = MockResizeObserver.instances[0]
    assert.ok(ro, "useVirtualLayout must create a ResizeObserver")

    // Report multi-element resize out of index order.
    ro.trigger([
      { target: mountedEls.get(12)!, borderBoxSize: [{ blockSize: 90, inlineSize: 600 }] },
      { target: mountedEls.get(5)!, borderBoxSize: [{ blockSize: 72, inlineSize: 600 }] },
    ])
    await flushAsync()

    assert.equal(buildCount, 1, "ResizeObserver must not trigger buildOffsets")
    assert.deepEqual(updateCalls, [5], "ResizeObserver must call updateOffsetsFrom once from minChanged (5)")
    assert.strictEqual(latestLayout!.sizes, sizesBeforeRo, "ResizeObserver must not reallocate sizes")
    assert.strictEqual(latestLayout!.offsets, offsetsBeforeRo, "ResizeObserver must not reallocate offsets")
    assert.equal(latestVersion, 1)

    const expectedSizes = new Float64Array(500).fill(36)
    expectedSizes[5] = 72
    expectedSizes[12] = 90
    const expectedOffsets = buildOffsets(expectedSizes)
    for (let i = 0; i < expectedOffsets.length; i += 1) {
      assert.equal(latestLayout!.offsets[i], expectedOffsets[i], `RO offset mismatch at ${i}`)
    }
  })
})

test("pending microtask flush is discarded on structural input change and on unmount", async () => {
  await withMiniEnv(async (root) => {
    const updateCalls: number[] = []
    const instrumentedUpdateOffsetsFrom: typeof updateOffsetsFrom = (offsets, sizes, startIndex) => {
      updateCalls.push(startIndex)
      updateOffsetsFrom(offsets, sizes, startIndex)
    }
    const measureKey = (entry: { id: string; estimate: number }) => entry.id
    const estimateHeight = (entry: { id: string; estimate: number }) => entry.estimate

    let latestLayout: { sizes: Float64Array; offsets: Float64Array } | null = null

    function Row({
      index,
      height,
      onMeasure,
    }: {
      index: number
      height: number
      onMeasure: (entryIndex: number, el: HTMLElement | null, detachingEl?: HTMLElement | null) => void
    }) {
      const ref = useRef<HTMLDivElement>(null)
      useLayoutEffect(() => {
        const el = ref.current
        if (!el) return
        onMeasure(index, el)
        return () => onMeasure(index, null, el)
      }, [index, onMeasure])
      return h("div", { ref, "data-measured-height": String(height) })
    }

    function Harness({
      entries,
      rowHeight,
    }: {
      entries: Array<{ id: string; estimate: number }>
      rowHeight: number
    }) {
      const { layout, onMeasure } = useVirtualLayout({
        entries,
        estimateHeight,
        measureKey,
        updateOffsetsFromImpl: instrumentedUpdateOffsetsFrom,
      })
      latestLayout = layout
      return h("div", null, h(Row, { key: entries[0]!.id, index: 0, height: rowHeight, onMeasure }))
    }

    // 1. Structural change before microtask flushes:
    const entriesA = Array.from({ length: 10 }, (_, i) => ({ id: `a-${i}`, estimate: 36 }))
    const entriesB = Array.from({ length: 4 }, (_, i) => ({ id: `b-${i}`, estimate: 50 }))

    render(h(Harness, { entries: entriesA, rowHeight: 80 }), root as unknown as Element)
    // Synchronously replace entries BEFORE the microtask from entriesA runs.
    // entriesB row 0 matches its estimate (50), so no new flush is queued for entriesB.
    render(h(Harness, { entries: entriesB, rowHeight: 50 }), root as unknown as Element)
    const layoutB = latestLayout!

    await flushAsync()

    assert.equal(updateCalls.length, 0, "Stale microtask from previous structural layout must be discarded")
    assert.equal(layoutB.sizes.length, 4)
    assert.equal(layoutB.offsets[4], 200, "Fresh layout offsets must remain untouched by discarded flush")

    // 2. Unmount before microtask flushes:
    const entriesC = Array.from({ length: 6 }, (_, i) => ({ id: `c-${i}`, estimate: 36 }))
    render(h(Harness, { entries: entriesC, rowHeight: 92 }), root as unknown as Element)
    render(null, root as unknown as Element)

    await flushAsync()

    assert.equal(updateCalls.length, 0, "Pending microtask flush must be discarded after unmount")
  })
})

test("PaperRowList and MinimalPaperGrid update totalHeight and offsets in place after batched mount and ResizeObserver", async () => {
  await withMiniEnv(async (root) => {
    const items = Array.from({ length: 12 }, (_, i) => makeItem(i))
    const orderedKeys = items.map((item) => item.key)

    // PaperRowList with non-estimated row height (54px vs 36px estimate)
    render(
      h(PaperRowList, {
        groups: [{ id: "all", label: "All", items }],
        orderedKeys,
      }),
      root as unknown as Element,
    )
    await flushAsync()

    const listGrid = root.querySelector('[role="grid"]')
    assert.ok(listGrid, "PaperRowList must render role=grid")
    assert.equal(listGrid.style.height, `${12 * 54}px`, "PaperRowList totalHeight must reflect batched measured heights")
    assert.equal(
      listGrid.children[1]?.style.transform,
      "translateY(54px)",
      "Second PaperRow must shift to 54px after batched measurement",
    )

    // Resize first PaperRow via ResizeObserver to 70px
    const listRo = MockResizeObserver.instances.find((inst) => inst.observed.has(listGrid.children[0] as unknown as Element))
    assert.ok(listRo, "PaperRowList must observe rows with ResizeObserver")
    listRo.trigger([{ target: listGrid.children[0] as unknown as Element, borderBoxSize: [{ blockSize: 70, inlineSize: 960 }] }])
    await flushAsync()

    assert.equal(listGrid.style.height, `${70 + 11 * 54}px`, "PaperRowList totalHeight must update after ResizeObserver")
    assert.equal(
      listGrid.children[1]?.style.transform,
      "translateY(70px)",
      "Second PaperRow must shift to 70px after ResizeObserver",
    )

    // MinimalPaperGrid with non-estimated row height (54px vs 182px estimate)
    render(null, root as unknown as Element)
    MockResizeObserver.instances = []
    const gridScrollEl = new MiniElement("div")
    gridScrollEl.clientWidth = 960
    gridScrollEl.clientHeight = 800

    render(
      h(MinimalPaperGrid, {
        groups: [{ id: "all", label: "All", items }],
        orderedKeys,
        scrollRef: { current: gridScrollEl as unknown as HTMLDivElement },
      }),
      root as unknown as Element,
    )
    await flushAsync()

    const cardGrid = root.querySelector('[role="grid"]')
    assert.ok(cardGrid, "MinimalPaperGrid must render role=grid")
    const rowCount = cardGrid.children.length
    assert.equal(rowCount, 4, "12 items at 960px (3 cols) should render 4 card rows")
    assert.equal(
      cardGrid.style.height,
      `${rowCount * 54}px`,
      "MinimalPaperGrid totalHeight must reflect batched measured row heights",
    )
    assert.equal(
      cardGrid.children[1]?.style.transform,
      "translateY(54px)",
      "Second card row must shift to 54px after batched measurement",
    )

    // ResizeObserver on MinimalPaperGrid updates totalHeight and downstream translateY
    const gridRo = MockResizeObserver.instances.find((inst) =>
      inst.observed.has(cardGrid.children[0] as unknown as Element),
    )
    assert.ok(gridRo, "MinimalPaperGrid must observe card rows with ResizeObserver")
    gridRo.trigger([
      { target: cardGrid.children[0] as unknown as Element, borderBoxSize: [{ blockSize: 120, inlineSize: 960 }] },
    ])
    await flushAsync()

    assert.equal(
      cardGrid.style.height,
      `${120 + (rowCount - 1) * 54}px`,
      "MinimalPaperGrid totalHeight must update after ResizeObserver",
    )
    assert.equal(
      cardGrid.children[1]?.style.transform,
      "translateY(120px)",
      "Second card row must shift to 120px after ResizeObserver",
    )
  }, 54)
})

test("regression guard: DigestCardGrid uses shared useVirtualLayout without layoutVersion in layout useMemo", () => {
  const gridSrc = readFileSync(path.join(webRoot, "src/components/DigestCardGrid.tsx"), "utf8")
  const hookSrc = readFileSync(path.join(webRoot, "src/lib/useVirtualLayout.ts"), "utf8")

  const hookMatches = gridSrc.match(/useVirtualLayout\(/g) ?? []
  assert.equal(
    hookMatches.length,
    2,
    `Expected both PaperRowList and MinimalPaperGrid to call useVirtualLayout, found ${hookMatches.length}`,
  )
  assert.equal(
    /useMemo\([\s\S]*?buildOffsets[\s\S]*?layoutVersion/.test(gridSrc),
    false,
    "DigestCardGrid must not rebuild layout buffers on layoutVersion",
  )
  assert.equal(
    /useMemo\([\s\S]*?layoutVersion/.test(hookSrc),
    false,
    "useVirtualLayout must not include layoutVersion in its layout useMemo dependencies",
  )
  assert.ok(
    hookSrc.includes("queueMicrotask("),
    "useVirtualLayout must batch per-commit measurements via queueMicrotask",
  )
})
