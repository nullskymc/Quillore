import assert from "node:assert/strict"
import test from "node:test"
import { h, options, render, type VNode } from "preact"

// Install minimal browser globals before importing state/components
const storageMap = new Map<string, string>()
if (typeof globalThis.window === "undefined") {
  Object.defineProperty(globalThis, "window", {
    configurable: true,
    value: {
      innerWidth: 1280,
      innerHeight: 800,
      localStorage: {
        getItem: (key: string) => storageMap.get(key) ?? null,
        setItem: (key: string, value: string) => {
          storageMap.set(key, value)
        },
        removeItem: (key: string) => {
          storageMap.delete(key)
        },
      },
      addEventListener: () => undefined,
      removeEventListener: () => undefined,
      dispatchEvent: () => true,
      matchMedia: () => ({
        matches: false,
        addEventListener: () => undefined,
        removeEventListener: () => undefined,
      }),
      requestAnimationFrame: (cb: FrameRequestCallback) => {
        cb(0)
        return 1
      },
      cancelAnimationFrame: () => undefined,
      setTimeout: globalThis.setTimeout.bind(globalThis),
      clearTimeout: globalThis.clearTimeout.bind(globalThis),
    },
  })
}
if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
}

const { languagePref } = await import("../src/i18n.ts")
const { itemsSignal } = await import("../src/library-data.ts")
const {
  companionDrawerMode,
  companionOpen,
  companionTab,
  DEFAULT_STUDIO_PDF_STATE,
  outlineSidebarOpen,
  studioItemKey,
  studioPdfState,
} = await import("../src/state.ts")
const { Reader } = await import("../src/components/Reader.tsx")
const { PdfView } = await import("../src/components/PdfView.tsx")
const { CompanionPane } = await import("../src/components/CompanionPane.tsx")
const { NotionNoteEditor } = await import("../src/components/NotionNoteEditor.tsx")
const { LiveMarkdownEditor } = await import("../src/components/LiveMarkdownEditor.tsx")

class MiniNode {
  parentNode: MiniElement | null = null
  childNodes: MiniNode[] = []
  nodeType: number

  constructor(nodeType: number) {
    this.nodeType = nodeType
  }

  get firstChild(): MiniNode | null {
    return this.childNodes[0] ?? null
  }

  get nextSibling(): MiniNode | null {
    if (!this.parentNode) return null
    const siblings = this.parentNode.childNodes
    const idx = siblings.indexOf(this)
    return idx >= 0 && idx + 1 < siblings.length ? siblings[idx + 1]! : null
  }
}

class MiniText extends MiniNode {
  data: string
  constructor(text: string) {
    super(3)
    this.data = text
  }
  get textContent(): string {
    return this.data
  }
  set textContent(v: string) {
    this.data = String(v ?? "")
  }
}

class MiniElement extends MiniNode {
  tagName: string
  localName: string
  attrs = new Map<string, string>()
  style: Record<string, unknown> = {
    setProperty: (prop: string, val: string) => {
      this.style[prop] = val
    },
    removeProperty: (prop: string) => {
      delete this.style[prop]
    },
  }
  listeners = new Map<string, Set<(ev: unknown) => void>>()
  disabled = false
  value = ""
  tabIndex = 0
  onRectRead?: (el: MiniElement) => void

  constructor(tag: string, onRectRead?: (el: MiniElement) => void) {
    super(1)
    this.localName = tag.toLowerCase()
    this.tagName = tag.toUpperCase()
    this.onRectRead = onRectRead
  }

  get className(): string {
    return this.attrs.get("class") ?? ""
  }

  set className(val: string) {
    const next = String(val ?? "")
    if (next) this.attrs.set("class", next)
    else this.attrs.delete("class")
  }

  get textContent(): string {
    return this.childNodes
      .map((child) => (child instanceof MiniText ? child.data : (child as MiniElement).textContent))
      .join("")
  }

  set textContent(val: string) {
    this.childNodes = []
    if (val) this.appendChild(new MiniText(String(val)))
  }

  appendChild<T extends MiniNode>(child: T): T {
    if (child.parentNode) child.parentNode.removeChild(child)
    child.parentNode = this
    this.childNodes.push(child)
    return child
  }

  insertBefore<T extends MiniNode>(child: T, before: MiniNode | null): T {
    if (child.parentNode) child.parentNode.removeChild(child)
    child.parentNode = this
    if (!before) {
      this.childNodes.push(child)
      return child
    }
    const idx = this.childNodes.indexOf(before)
    if (idx === -1) this.childNodes.push(child)
    else this.childNodes.splice(idx, 0, child)
    return child
  }

  removeChild<T extends MiniNode>(child: T): T {
    const idx = this.childNodes.indexOf(child)
    if (idx !== -1) this.childNodes.splice(idx, 1)
    child.parentNode = null
    return child
  }

  setAttribute(name: string, value: string): void {
    const key = name.toLowerCase()
    const str = String(value)
    this.attrs.set(key, str)
    if (key === "disabled") this.disabled = true
  }

  getAttribute(name: string): string | null {
    return this.attrs.get(name.toLowerCase()) ?? null
  }

  removeAttribute(name: string): void {
    const key = name.toLowerCase()
    this.attrs.delete(key)
    if (key === "disabled") this.disabled = false
  }

  addEventListener(type: string, fn: (ev: unknown) => void): void {
    const key = type.toLowerCase()
    let set = this.listeners.get(key)
    if (!set) {
      set = new Set()
      this.listeners.set(key, set)
    }
    set.add(fn)
  }

  removeEventListener(type: string, fn: (ev: unknown) => void): void {
    this.listeners.get(type.toLowerCase())?.delete(fn)
  }

  getBoundingClientRect(): DOMRect {
    this.onRectRead?.(this)
    return {
      x: 0,
      y: 0,
      left: 0,
      top: 0,
      right: 1280,
      bottom: 800,
      width: 1280,
      height: 800,
      toJSON: () => ({}),
    } as DOMRect
  }

  querySelectorAll(selector: string): MiniElement[] {
    const out: MiniElement[] = []
    const walk = (node: MiniNode) => {
      for (const child of node.childNodes) {
        if (child instanceof MiniElement) {
          const matches =
            selector === "button"
              ? child.localName === "button"
              : selector.startsWith(".")
                ? child.className.split(/\s+/).includes(selector.slice(1))
                : false
          if (matches) out.push(child)
          walk(child)
        }
      }
    }
    walk(this)
    return out
  }
}

async function flushMicrotasks(): Promise<void> {
  for (let i = 0; i < 6; i += 1) {
    await new Promise((resolve) => setTimeout(resolve, 0))
  }
}

async function withMockDom<T>(
  onRectRead: ((el: MiniElement) => void) | undefined,
  fn: (root: MiniElement) => Promise<T>,
): Promise<T> {
  const prevDoc = (globalThis as Record<string, unknown>).document
  const body = new MiniElement("body", onRectRead)
  const root = new MiniElement("div", onRectRead)
  body.appendChild(root)
  ;(globalThis as Record<string, unknown>).document = {
    body,
    title: "",
    activeElement: null,
    createElement: (tag: string) => new MiniElement(tag, onRectRead),
    createElementNS: (_ns: string, tag: string) => new MiniElement(tag, onRectRead),
    createTextNode: (text: string) => new MiniText(text),
    querySelector: () => null,
    addEventListener: () => undefined,
    removeEventListener: () => undefined,
  }
  try {
    return await fn(root)
  } finally {
    render(null, root as unknown as Element)
    ;(globalThis as Record<string, unknown>).document = prevDoc
  }
}

function makeSampleItem(withPdf = true) {
  return {
    key: "iso-item-1",
    title: "FlashAttention: Fast and Memory-Efficient Exact Attention",
    authors: ["Tri Dao"],
    year: 2022,
    venue: "NeurIPS",
    kind: "conferencePaper",
    tags: [],
    collectionKeys: [],
    abstract: "An IO-aware exact attention algorithm.",
    doi: null,
    arxiv: null,
    url: "",
    citeKey: "dao2022",
    dateAdded: "2025-01-01",
    dateModified: "2025-01-01",
    starred: false,
    readStatus: "reading",
    recent: false,
    trashedAt: null,
    attachments: withPdf
      ? [
          {
            key: "pdf-iso-1",
            title: "Main Paper",
            filename: "flash.pdf",
            contentType: "application/pdf",
            kind: "pdf",
          },
        ]
      : [],
    notes: [],
  } as unknown as (typeof itemsSignal.value)[number]
}

function installRenderCounter() {
  const counts = new Map<string, number>()
  const opts = options as unknown as { __r?: (vnode: VNode) => void }
  const prev = opts.__r
  opts.__r = (vnode: VNode) => {
    const type = vnode.type as { displayName?: string; name?: string } | string
    if (typeof type === "function") {
      const name = type.displayName || type.name || ""
      if (name) {
        counts.set(name, (counts.get(name) ?? 0) + 1)
      }
    }
    prev?.(vnode)
  }
  return {
    get: (name: string) => counts.get(name) ?? 0,
    restore: () => {
      opts.__r = prev
    },
  }
}

test("studioPdfState page turns and zoom steps keep Reader, PdfView, CompanionPane, NotionNoteEditor, and LiveMarkdownEditor render counts constant with zero render-time getBoundingClientRect calls", async () => {
  const prevLang = languagePref.value
  const prevItems = itemsSignal.value
  const prevStudioKey = studioItemKey.value
  const prevPdfState = studioPdfState.value
  const prevCompanionOpen = companionOpen.value
  const prevCompanionDrawer = companionDrawerMode.value
  const prevCompanionTab = companionTab.value
  const prevOutline = outlineSidebarOpen.value

  const item = makeSampleItem(true)
  const counter = installRenderCounter()
  let trackingRects = false
  let rectReadsDuringPdfUpdates = 0

  try {
    languagePref.value = "en"
    itemsSignal.value = [item]
    studioItemKey.value = item.key
    companionDrawerMode.value = false
    companionOpen.value = true
    companionTab.value = "notes"
    outlineSidebarOpen.value = false
    studioPdfState.value = {
      ...DEFAULT_STUDIO_PDF_STATE,
      phase: "ready",
      currentPage: 1,
      pageCount: 24,
      scale: 1.0,
      zoomMode: "fit-width",
    }

    await withMockDom(
      () => {
        if (trackingRects) rectReadsDuringPdfUpdates += 1
      },
      async (root) => {
        render(h(Reader, { standalone: false }), root as unknown as Element)
        await flushMicrotasks()

        // Wait for lazy PdfJsStage and NotionNoteEditor imports to finish before taking baseline counts
        await import("../src/components/PdfJsStage.tsx")
        await import("../src/components/NotionNoteEditor.tsx")
        await flushMicrotasks()
        await new Promise((resolve) => setTimeout(resolve, 40))
        await flushMicrotasks()

        const baseline = {
          Reader: counter.get("Reader"),
          PdfView: counter.get("PdfView"),
          CompanionPane: counter.get("CompanionPane"),
          NotionNoteEditor: counter.get("NotionNoteEditor"),
          LiveMarkdownEditor: counter.get("LiveMarkdownEditor"),
        }

        assert.ok(baseline.Reader >= 1, "Expected Reader to have mounted")
        assert.ok(baseline.PdfView >= 1, "Expected PdfView to have mounted")
        assert.ok(baseline.CompanionPane >= 1, "Expected CompanionPane to have mounted")
        assert.ok(baseline.NotionNoteEditor >= 1, "Expected NotionNoteEditor to have mounted")

        // Now simulate multiple PDF page turns and zoom steps during scrolling/zooming
        trackingRects = true
        for (const step of [
          { currentPage: 2, scale: 1.0 },
          { currentPage: 5, scale: 1.25 },
          { currentPage: 9, scale: 1.4 },
          { currentPage: 12, scale: 1.5 },
        ]) {
          studioPdfState.value = {
            ...studioPdfState.peek(),
            phase: "ready",
            pageCount: 24,
            currentPage: step.currentPage,
            scale: step.scale,
          }
          await flushMicrotasks()
        }
        trackingRects = false

        // Render counts for shell and panes must remain strictly constant
        assert.equal(counter.get("Reader"), baseline.Reader, "Reader must not re-render on studioPdfState updates")
        assert.equal(counter.get("PdfView"), baseline.PdfView, "PdfView must not re-render on studioPdfState updates")
        assert.equal(
          counter.get("CompanionPane"),
          baseline.CompanionPane,
          "CompanionPane must not re-render on studioPdfState updates",
        )
        assert.equal(
          counter.get("NotionNoteEditor"),
          baseline.NotionNoteEditor,
          "NotionNoteEditor must not re-render on studioPdfState updates",
        )
        assert.equal(
          counter.get("LiveMarkdownEditor"),
          baseline.LiveMarkdownEditor,
          "LiveMarkdownEditor must not re-render on studioPdfState updates",
        )
        assert.equal(
          rectReadsDuringPdfUpdates,
          0,
          "Expected zero render-time getBoundingClientRect() calls during PDF page/zoom updates",
        )

        // Verify leaf subscribers updated to the latest state (page 12 / 24, 150%, toolbar page-link ↗ p.12)
        const buttons = root.querySelectorAll("button")
        const pageBtn = buttons.find((b) => b.className.includes("studio-page-btn"))
        assert.ok(pageBtn, "Expected topbar page button")
        assert.equal(pageBtn.textContent.trim(), "12 / 24")

        const zoomBtn = buttons.find((b) => b.textContent.includes("150%"))
        assert.ok(zoomBtn, "Expected topbar zoom label to update to 150%")

        const pageLinkBtn = buttons.find((b) => b.className.includes("nt-page-btn"))
        assert.ok(pageLinkBtn, "Expected note toolbar page-link button")
        assert.ok(pageLinkBtn.textContent.includes("p.12"), `Expected p.12, got ${pageLinkBtn.textContent}`)
      },
    )
  } finally {
    counter.restore()
    languagePref.value = prevLang
    itemsSignal.value = prevItems
    studioItemKey.value = prevStudioKey
    studioPdfState.value = prevPdfState
    companionOpen.value = prevCompanionOpen
    companionDrawerMode.value = prevCompanionDrawer
    companionTab.value = prevCompanionTab
    outlineSidebarOpen.value = prevOutline
  }
})

test("leaf PDF controls disable/hide when phase !== ready or no PDF is active, and NotionNoteEditor falls back to explicit currentPage prop", async () => {
  const prevLang = languagePref.value
  const prevItems = itemsSignal.value
  const prevStudioKey = studioItemKey.value
  const prevPdfState = studioPdfState.value
  const prevCompanionOpen = companionOpen.value
  const prevCompanionDrawer = companionDrawerMode.value

  const noPdfItem = makeSampleItem(false)

  try {
    languagePref.value = "en"
    itemsSignal.value = [noPdfItem]
    studioItemKey.value = noPdfItem.key
    companionDrawerMode.value = false
    companionOpen.value = false
    studioPdfState.value = {
      ...DEFAULT_STUDIO_PDF_STATE,
      phase: "none",
      currentPage: 1,
      pageCount: 0,
      scale: 1,
    }

    await withMockDom(undefined, async (root) => {
      render(h(Reader, { standalone: false }), root as unknown as Element)
      await flushMicrotasks()

      const buttons = root.querySelectorAll("button")
      const pageBtn = buttons.find((b) => b.className.includes("studio-page-btn"))
      assert.ok(pageBtn)
      assert.equal(pageBtn.disabled, true, "Page button must be disabled without active PDF")
      assert.equal(pageBtn.textContent.trim(), "—")

      // Render NotionNoteEditor directly with phase !== "ready" and NO explicit currentPage -> page-link hidden
      render(
        h(NotionNoteEditor, {
          item: noPdfItem,
          attachmentKey: null,
          paneWidth: 400,
          onJumpPage: () => undefined,
          onFocusAnnotation: () => undefined,
          onWikiTooltip: () => undefined,
        }),
        root as unknown as Element,
      )
      await flushMicrotasks()
      assert.equal(
        root.querySelectorAll("button").some((b) => b.className.includes("nt-page-btn")),
        false,
        "Page-link button must be hidden when no PDF is ready and no currentPage prop is provided",
      )

      // Render NotionNoteEditor with explicit currentPage={7} while studioPdfState.phase !== "ready" -> falls back to 7
      render(
        h(NotionNoteEditor, {
          item: noPdfItem,
          attachmentKey: "pdf-test",
          currentPage: 7,
          paneWidth: 400,
          onJumpPage: () => undefined,
          onFocusAnnotation: () => undefined,
          onWikiTooltip: () => undefined,
        }),
        root as unknown as Element,
      )
      await flushMicrotasks()
      const fallbackBtn = root.querySelectorAll("button").find((b) => b.className.includes("nt-page-btn"))
      assert.ok(fallbackBtn, "Expected fallback page-link button when currentPage prop is explicitly provided")
      assert.ok(fallbackBtn.textContent.includes("p.7"))
    })
  } finally {
    languagePref.value = prevLang
    itemsSignal.value = prevItems
    studioItemKey.value = prevStudioKey
    studioPdfState.value = prevPdfState
    companionOpen.value = prevCompanionOpen
    companionDrawerMode.value = prevCompanionDrawer
  }
})
