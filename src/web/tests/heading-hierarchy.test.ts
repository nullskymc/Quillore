import assert from "node:assert/strict"
import test from "node:test"
import { h, render } from "preact"

const g = globalThis as Record<string, unknown>
if (typeof g.__QUILLORE_DEV_PDF__ === "undefined") {
  g.__QUILLORE_DEV_PDF__ = false
}

if (typeof globalThis.window === "undefined") {
  Object.defineProperty(globalThis, "window", {
    configurable: true,
    value: {
      location: { search: "", href: "http://localhost/" },
      localStorage: {
        getItem: () => null,
        setItem: () => undefined,
        removeItem: () => undefined,
      },
      matchMedia: () => ({
        matches: false,
        addEventListener: () => undefined,
        removeEventListener: () => undefined,
      }),
      addEventListener: () => undefined,
      removeEventListener: () => undefined,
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
    setProperty(name: string, value: string) {
      this[name] = value
    },
    getPropertyValue(name: string) {
      return typeof this[name] === "string" ? (this[name] as string) : ""
    },
    removeProperty(name: string) {
      delete this[name]
    },
  }
  className = ""
  tabIndex = 0
  disabled = false
  title = ""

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
  }

  getAttribute(name: string): string | null {
    const key = name.toLowerCase()
    if (key === "class" && this.className) return this.className
    if (key === "title" && this.title) return this.title
    return this.attrs.get(key) ?? null
  }

  removeAttribute(name: string): void {
    const key = name.toLowerCase()
    this.attrs.delete(key)
    if (key === "class") this.className = ""
    if (key === "title") this.title = ""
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

  getBoundingClientRect() {
    return { left: 0, top: 0, right: 1200, bottom: 800, width: 1200, height: 800 }
  }
}

function withMiniDocument<T>(fn: (root: MiniElement) => T): T {
  const prevDoc = g.document
  const miniDoc = {
    title: "",
    createElement: (tag: string) => new MiniElement(tag),
    createElementNS: (_ns: string, tag: string) => new MiniElement(tag),
    createTextNode: (text: string) => new MiniText(text),
    getElementById: () => null,
    querySelector: () => null,
    addEventListener: () => undefined,
    removeEventListener: () => undefined,
  }
  g.document = miniDoc
  const root = new MiniElement("div")
  try {
    return fn(root)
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

function collectHeadings(root: MiniElement): MiniElement[] {
  return collectElements(root, (el) => /^h[1-6]$/.test(el.localName))
}

const { MinimalPaperGrid } = await import("../src/components/DigestCardGrid.tsx")
const { Onboarding } = await import("../src/components/Onboarding.tsx")
const { Reader } = await import("../src/components/Reader.tsx")
const { itemsSignal } = await import("../src/library-data.ts")
const { companionOpen, focusedChildKey, studioItemKey } = await import("../src/state.ts")
import type { LibraryItem } from "../src/types.ts"

function makePaperItem(overrides: Partial<LibraryItem> = {}): LibraryItem {
  return {
    key: "PAPER001",
    title: "FlashAttention: Fast and Memory-Efficient Exact Attention with IO-Awareness",
    authors: ["Tri Dao", "Daniel Y. Fu"],
    year: 2022,
    venue: "NeurIPS",
    kind: "conferencePaper",
    doi: null,
    arxiv: "2205.14135",
    abstract: "Transformers are slow and memory-hungry on long sequences.",
    tags: [],
    collectionKeys: [],
    attachments: [],
    notes: [],
    recent: false,
    ...overrides,
  }
}

test("MinimalPaperGrid renders h2 headings (and no h3) for both short-name and full-title cards", () => {
  const shortNameItem = makePaperItem({
    key: "SHORT01",
    title: "FlashAttention: Fast and Memory-Efficient Exact Attention",
  })
  const fullTitleItem = makePaperItem({
    key: "FULL01",
    title: "Attention Is All You Need",
  })

  withMiniDocument((root) => {
    render(
      h(MinimalPaperGrid, {
        groups: [{ id: "all", label: "All", items: [shortNameItem, fullTitleItem] }],
        orderedKeys: [shortNameItem.key, fullTitleItem.key],
      }),
      root as unknown as Element,
    )

    const headings = collectHeadings(root)
    assert.deepEqual(
      headings.map((el) => el.localName),
      ["h2", "h2"],
    )
    assert.equal(headings[0]!.className, "digest-shortname")
    assert.equal(headings[0]!.textContent, "FlashAttention")
    assert.equal(headings[1]!.className, "digest-fulltitle")
    assert.equal(headings[1]!.textContent, "Attention Is All You Need")
  })
})

test("Onboarding renders a single h1 heading and no h2 on every step", () => {
  for (const step of ["welcome", "location", "drive"] as const) {
    withMiniDocument((root) => {
      render(
        h(Onboarding, {
          preview: step,
          onDone: () => undefined,
        }),
        root as unknown as Element,
      )

      const headings = collectHeadings(root)
      assert.deepEqual(
        headings.map((el) => el.localName),
        ["h1"],
        `Expected exactly one h1 and no lower headings on Onboarding step "${step}"`,
      )
      assert.equal(headings[0]!.className, "ob-title")
      assert.ok(headings[0]!.textContent.trim().length > 0)
    })
  }
})

test("Reader renders a single h1 in standalone PDF mode, a single h1 in no-PDF mode, and no topbar h1 when embedded", () => {
  const prevItems = itemsSignal.value
  const prevItemKey = studioItemKey.value
  const prevChildKey = focusedChildKey.value
  const prevCompanion = companionOpen.value

  const pdfItem = makePaperItem({
    key: "PDFITEM1",
    title: "FlashAttention: Fast and Memory-Efficient Exact Attention",
    attachments: [
      {
        key: "ATT001",
        title: "FlashAttention.pdf",
        filename: "FlashAttention.pdf",
        contentType: "application/pdf",
        linkMode: "imported_file",
        localState: "present",
        remoteBackend: null,
        url: null,
        sizeBytes: 1024,
        pageCount: 12,
        annotationCount: 0,
      },
    ],
  })
  const noPdfItem = makePaperItem({
    key: "NOPDF01",
    title: "Attention Is All You Need",
    attachments: [],
  })

  try {
    itemsSignal.value = [pdfItem, noPdfItem]
    focusedChildKey.value = null
    companionOpen.value = false

    // 1. Standalone Reader with active PDF -> single <h1> in topbar
    studioItemKey.value = pdfItem.key
    withMiniDocument((root) => {
      render(h(Reader, { standalone: true }), root as unknown as Element)
      const h1s = collectElements(root, (el) => el.localName === "h1")
      assert.equal(h1s.length, 1, "Standalone PDF mode must render exactly one h1")
      assert.equal(h1s[0]!.className, "studio-standalone-title")
      assert.equal(h1s[0]!.textContent, "FlashAttention")
      assert.equal(h1s[0]!.getAttribute("title"), pdfItem.title)
    })

    // 2. Standalone Reader without PDF -> topbar uses <span>, NoPdfStudioStage renders the single <h1>
    studioItemKey.value = noPdfItem.key
    withMiniDocument((root) => {
      render(h(Reader, { standalone: true }), root as unknown as Element)
      const topbarTitle = collectElements(root, (el) => el.className === "studio-standalone-title")
      assert.equal(topbarTitle.length, 1)
      assert.equal(topbarTitle[0]!.localName, "span", "No-PDF mode must keep topbar title as span")

      const h1s = collectElements(root, (el) => el.localName === "h1")
      assert.equal(h1s.length, 1, "No-PDF mode must render exactly one h1 via NoPdfStudioStage")
      assert.equal(h1s[0]!.textContent, noPdfItem.title)
    })

    // 3. Embedded Reader (standalone=false) with active PDF -> topbar stays <span> so host h1 is not duplicated
    studioItemKey.value = pdfItem.key
    withMiniDocument((root) => {
      render(h(Reader, { standalone: false }), root as unknown as Element)
      const topbarTitle = collectElements(root, (el) => el.className === "studio-standalone-title")
      assert.equal(topbarTitle.length, 1)
      assert.equal(topbarTitle[0]!.localName, "span", "Embedded Reader must keep topbar title as span")
      const h1s = collectElements(root, (el) => el.localName === "h1")
      assert.equal(h1s.length, 0, "Embedded Reader with PDF must not render an h1")
    })

    // 4. Empty state (no item) -> no h1
    studioItemKey.value = null
    withMiniDocument((root) => {
      render(h(Reader, { standalone: true }), root as unknown as Element)
      const h1s = collectElements(root, (el) => el.localName === "h1")
      assert.equal(h1s.length, 0)
    })
  } finally {
    itemsSignal.value = prevItems
    studioItemKey.value = prevItemKey
    focusedChildKey.value = prevChildKey
    companionOpen.value = prevCompanion
  }
})
