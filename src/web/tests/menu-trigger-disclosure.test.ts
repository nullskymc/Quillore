import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import test from "node:test"
import { h, render, type VNode } from "preact"

if (typeof globalThis.window === "undefined") {
  Object.defineProperty(globalThis, "window", {
    configurable: true,
    value: {
      innerWidth: 1280,
      innerHeight: 800,
      localStorage: {
        getItem: () => null,
        setItem: () => undefined,
      },
      addEventListener: () => undefined,
      removeEventListener: () => undefined,
      setTimeout: globalThis.setTimeout.bind(globalThis),
      clearTimeout: globalThis.clearTimeout.bind(globalThis),
      requestAnimationFrame: (cb: FrameRequestCallback) => globalThis.setTimeout(() => cb(Date.now()), 0),
      cancelAnimationFrame: (id: number) => globalThis.clearTimeout(id),
    },
  })
}

Object.defineProperty(globalThis, "__QUILLORE_DEV_PDF__", { configurable: true, value: false })
if (typeof globalThis.requestAnimationFrame === "undefined") {
  Object.defineProperty(globalThis, "requestAnimationFrame", {
    configurable: true,
    value: (cb: FrameRequestCallback) => globalThis.setTimeout(() => cb(Date.now()), 0),
  })
}
if (typeof globalThis.cancelAnimationFrame === "undefined") {
  Object.defineProperty(globalThis, "cancelAnimationFrame", {
    configurable: true,
    value: (id: number) => globalThis.clearTimeout(id),
  })
}

const { languagePref, t } = await import("../src/i18n.ts")
const { getBridgeTransport, setBridgeTransport } = await import("../src/bridge.ts")
const { closeContextMenu, GlobalContextMenu, contextMenuOpen } = await import("../src/components/ContextMenu.tsx")
const { DisclosureIconButton } = await import("../src/components/a11y/DisclosureIconButton.tsx")
const { MenuTriggerButton, MenuTriggerIconButton } = await import("../src/components/a11y/MenuTriggerButton.tsx")
const { AttachmentList } = await import("../src/components/AttachmentList.tsx")
const { Collections } = await import("../src/components/Collections.tsx")
const { ConflictsModal } = await import("../src/components/ConflictsModal.tsx")
const { BatchActionBar } = await import("../src/components/BatchActionBar.tsx")
const { DeskInspector } = await import("../src/components/DeskInspector.tsx")
const { PaperRowList, MinimalPaperGrid } = await import("../src/components/DigestCardGrid.tsx")
const { Reader } = await import("../src/components/Reader.tsx")
const { collectionsSignal, itemsSignal } = await import("../src/library-data.ts")
const {
  companionOpen,
  conflictsModalOpen,
  deskOrderedKeys,
  selectedCollectionKey,
  selectedItemKeys,
  studioItemKey,
  studioPdfState,
} = await import("../src/state.ts")

type AnyVNode = VNode<Record<string, unknown>>

function renderForwardRef(component: unknown, props: Record<string, unknown>, ref: unknown = null): AnyVNode {
  const fn = (component as { render?: (p: Record<string, unknown>, r: unknown) => AnyVNode }).render
  assert.equal(typeof fn, "function", "Expected forwardRef component to have a render function")
  return fn!(props, ref)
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
    return this.childNodes.map((c) => c.textContent).join("")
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
  className = ""
  tabIndex = 0
  disabled = false
  type = ""
  style: Record<string, unknown> = {
    setProperty(name: string, value: string) {
      this[name] = value
    },
    removeProperty(name: string) {
      delete this[name]
    },
  }
  onclick: unknown = null
  onkeydown: unknown = null
  onmousedown: unknown = null
  oninput: unknown = null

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

  get isConnected(): boolean {
    return true
  }

  contains(other: unknown): boolean {
    if (other === this) return true
    for (const child of this.childNodes) {
      if (child instanceof MiniElement && child.contains(other)) return true
      if (child === other) return true
    }
    return false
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
  }

  getAttribute(name: string): string | null {
    const key = name.toLowerCase()
    if (key === "class") return this.className || this.attrs.get("class") || null
    return this.attrs.get(key) ?? null
  }

  hasAttribute(name: string): boolean {
    return this.attrs.has(name.toLowerCase())
  }

  removeAttribute(name: string): void {
    this.attrs.delete(name.toLowerCase())
  }

  addEventListener(type: string, listener: (ev: unknown) => void): void {
    const key = type.toLowerCase()
    let set = this.listeners.get(key)
    if (!set) {
      set = new Set()
      this.listeners.set(key, set)
    }
    set.add(listener)
  }

  removeEventListener(type: string, listener: (ev: unknown) => void): void {
    this.listeners.get(type.toLowerCase())?.delete(listener)
  }

  click(): void {
    const ev = {
      type: "click",
      target: this,
      currentTarget: this,
      preventDefault: () => undefined,
      stopPropagation: () => undefined,
    }
    for (const listener of [...(this.listeners.get("click") ?? [])]) {
      listener.call(this, ev)
    }
  }

  dispatchKeyDown(init: { key: string; shiftKey?: boolean; ctrlKey?: boolean; metaKey?: boolean; altKey?: boolean }): {
    defaultPrevented: boolean
    propagationStopped: boolean
  } {
    let defaultPrevented = false
    let propagationStopped = false
    const ev = {
      type: "keydown",
      key: init.key,
      shiftKey: Boolean(init.shiftKey),
      ctrlKey: Boolean(init.ctrlKey),
      metaKey: Boolean(init.metaKey),
      altKey: Boolean(init.altKey),
      isComposing: false,
      target: this,
      currentTarget: this as MiniElement | null,
      preventDefault: () => {
        defaultPrevented = true
      },
      stopPropagation: () => {
        propagationStopped = true
      },
    }
    let cur: MiniElement | null = this
    while (cur && !propagationStopped) {
      ev.currentTarget = cur
      for (const listener of [...(cur.listeners.get("keydown") ?? [])]) {
        listener.call(cur, ev)
      }
      cur = cur.parentNode
    }
    return { defaultPrevented, propagationStopped }
  }

  focus(): void {
    const doc = (globalThis as Record<string, unknown>).document as { activeElement?: unknown } | undefined
    if (doc) doc.activeElement = this
  }

  getBoundingClientRect(): DOMRect {
    return {
      x: 100,
      y: 100,
      left: 100,
      top: 100,
      right: 1380,
      bottom: 130,
      width: 1280,
      height: 30,
      toJSON: () => ({}),
    } as DOMRect
  }

  querySelectorAll(selector: string): MiniElement[] {
    const out: MiniElement[] = []
    const walk = (node: MiniNode) => {
      for (const child of node.childNodes) {
        if (child instanceof MiniElement) {
          if (matchesSimpleSelector(child, selector)) out.push(child)
          walk(child)
        }
      }
    }
    walk(this)
    return out
  }
}

function matchesSimpleSelector(el: MiniElement, selector: string): boolean {
  if (selector === "button" || selector === "aside") return el.localName === selector
  if (selector === '[role="menu"]') return el.getAttribute("role") === "menu"
  if (selector === '[role="menuitem"]') return el.getAttribute("role") === "menuitem"
  if (selector.startsWith(".")) {
    const cls = selector.slice(1)
    return el.className.split(/\s+/).includes(cls)
  }
  return false
}

async function flush(): Promise<void> {
  for (let i = 0; i < 4; i += 1) {
    await new Promise((resolve) => setTimeout(resolve, 0))
  }
}

function withMiniDocument<T>(fn: (root: MiniElement) => Promise<T> | T): Promise<T> | T {
  const prevDoc = (globalThis as Record<string, unknown>).document
  const body = new MiniElement("body")
  const root = new MiniElement("div")
  body.appendChild(root)
  ;(globalThis as Record<string, unknown>).document = {
    body,
    documentElement: body,
    activeElement: null,
    createElement: (tag: string) => new MiniElement(tag),
    createElementNS: (_ns: string, tag: string) => new MiniElement(tag),
    createTextNode: (text: string) => new MiniText(text),
    addEventListener: () => undefined,
    removeEventListener: () => undefined,
  }
  const cleanup = () => {
    render(null, root as unknown as Element)
    ;(globalThis as Record<string, unknown>).document = prevDoc
  }
  try {
    const result = fn(root)
    if (result && typeof (result as Promise<T>).finally === "function") {
      return (result as Promise<T>).finally(cleanup)
    }
    cleanup()
    return result
  } catch (error) {
    cleanup()
    throw error
  }
}

test("MenuTriggerButton enforces aria-haspopup=menu, reactive aria-expanded, omits aria-controls while closed, and supports radix and native surfaces", () => {
  const radixClosed = renderForwardRef(MenuTriggerButton, {
    expanded: false,
    controls: "quick-cite-menu",
    size: "1",
    variant: "soft",
    children: "Quick Cite",
  })
  assert.equal(radixClosed.props.type, "button")
  assert.equal(radixClosed.props["aria-haspopup"], "menu")
  assert.equal(radixClosed.props["aria-expanded"], false)
  assert.equal(radixClosed.props["aria-controls"], undefined)
  assert.equal("aria-pressed" in radixClosed.props, false)

  const radixOpen = renderForwardRef(MenuTriggerButton, {
    expanded: true,
    controls: "quick-cite-menu",
    size: "1",
    variant: "soft",
    children: "Quick Cite",
  })
  assert.equal(radixOpen.props["aria-haspopup"], "menu")
  assert.equal(radixOpen.props["aria-expanded"], true)
  assert.equal(radixOpen.props["aria-controls"], "quick-cite-menu")

  const nativeClosed = renderForwardRef(MenuTriggerButton, {
    as: "native",
    className: "batch-btn",
    expanded: false,
    controls: "batch-tags-menu",
    children: "# Tags",
  })
  assert.equal(nativeClosed.type, "button")
  assert.equal(nativeClosed.props.type, "button")
  assert.equal(nativeClosed.props.className, "batch-btn")
  assert.equal(nativeClosed.props["aria-haspopup"], "menu")
  assert.equal(nativeClosed.props["aria-expanded"], false)
  assert.equal(nativeClosed.props["aria-controls"], undefined)

  const nativeOpen = renderForwardRef(MenuTriggerButton, {
    as: "native",
    className: "batch-btn",
    expanded: true,
    controls: "batch-tags-menu",
    children: "# Tags",
  })
  assert.equal(nativeOpen.type, "button")
  assert.equal(nativeOpen.props["aria-haspopup"], "menu")
  assert.equal(nativeOpen.props["aria-expanded"], true)
  assert.equal(nativeOpen.props["aria-controls"], "batch-tags-menu")
})

test("MenuTriggerIconButton requires label and enforces menu ARIA attributes", () => {
  const closed = renderForwardRef(MenuTriggerIconButton, {
    label: "Sort & Filter",
    expanded: false,
    controls: "desk-filter-menu",
    children: "icon",
  })
  assert.equal(closed.props.label, "Sort & Filter")
  assert.equal(closed.props["aria-haspopup"], "menu")
  assert.equal(closed.props["aria-expanded"], false)
  assert.equal(closed.props["aria-controls"], undefined)

  const open = renderForwardRef(MenuTriggerIconButton, {
    label: "Sort & Filter",
    expanded: true,
    controls: "desk-filter-menu",
    children: "icon",
  })
  assert.equal(open.props["aria-haspopup"], "menu")
  assert.equal(open.props["aria-expanded"], true)
  assert.equal(open.props["aria-controls"], "desk-filter-menu")
})

test("DisclosureIconButton sets label and aria-expanded without aria-pressed", () => {
  const collapsed = renderForwardRef(DisclosureIconButton, {
    label: "Toggle Inspector",
    title: "Toggle Inspector (⌘I)",
    expanded: false,
    children: "icon",
  })
  assert.equal(collapsed.props.label, "Toggle Inspector")
  assert.equal(collapsed.props.title, "Toggle Inspector (⌘I)")
  assert.equal(collapsed.props["aria-expanded"], false)
  assert.equal("aria-pressed" in collapsed.props, false)

  const expanded = renderForwardRef(DisclosureIconButton, {
    label: "Toggle Companion",
    expanded: true,
    controls: "companion-panel",
    children: "icon",
  })
  assert.equal(expanded.props.label, "Toggle Companion")
  assert.equal(expanded.props["aria-expanded"], true)
  assert.equal(expanded.props["aria-controls"], "companion-panel")
  assert.equal("aria-pressed" in expanded.props, false)
})

test("ConflictsModal renders localized aside landmark label and aria-current=true only on active conflict button", async () => {
  const prevLang = languagePref.value
  const prevOpen = conflictsModalOpen.value
  const prevTransport = getBridgeTransport()

  let inboundListener: ((msg: unknown) => void) | null = null
  setBridgeTransport({
    kind: "mock",
    isAvailable: () => true,
    post: (request) => {
      const req = request as { id: string; method: string }
      if (req.method === "sync.listConflicts") {
        queueMicrotask(() => {
          inboundListener?.({
            kind: "reply",
            response: {
              id: req.id,
              ok: true,
              result: {
                conflicts: [
                  {
                    id: "c-1",
                    kind: "note",
                    entityKey: "note-1",
                    itemKey: "item-1",
                    title: "Paper Alpha",
                    localSummary: "Local v1",
                    remoteSummary: "Remote v2",
                    localContent: "local alpha",
                    remoteContent: "remote alpha",
                    updatedAt: 1000,
                  },
                  {
                    id: "c-2",
                    kind: "note",
                    entityKey: "note-2",
                    itemKey: "item-2",
                    title: "Paper Beta",
                    localSummary: "Local v3",
                    remoteSummary: "Remote v4",
                    localContent: "local beta",
                    remoteContent: "remote beta",
                    updatedAt: 2000,
                  },
                ],
              },
            },
          })
        })
      }
    },
    onMessage: (listener) => {
      inboundListener = listener
      return () => {
        inboundListener = null
      }
    },
  })

  try {
    languagePref.value = "en"
    conflictsModalOpen.value = true

    await withMiniDocument(async (root) => {
      render(h(ConflictsModal, null), root as unknown as Element)
      await flush()

      const aside = root.querySelectorAll("aside")[0]
      assert.ok(aside, "Expected <aside class='conflicts-list'> to render")
      assert.equal(aside.getAttribute("aria-label"), t("syncConflictsList"))
      assert.ok((aside.getAttribute("aria-label") ?? "").trim().length > 0)

      const buttons = aside.querySelectorAll("button")
      assert.equal(buttons.length, 2)
      assert.equal(buttons[0]!.getAttribute("aria-current"), "true")
      assert.equal(buttons[1]!.getAttribute("aria-current"), null)

      // Selecting the second conflict moves aria-current="true"
      buttons[1]!.click()
      await flush()

      assert.equal(buttons[0]!.getAttribute("aria-current"), null)
      assert.equal(buttons[1]!.getAttribute("aria-current"), "true")

      // Verify zh-Hans localization is also non-empty
      languagePref.value = "zh-Hans"
      render(h(ConflictsModal, null), root as unknown as Element)
      await flush()
      assert.equal(aside.getAttribute("aria-label"), "同步冲突列表")
    })
  } finally {
    conflictsModalOpen.value = prevOpen
    languagePref.value = prevLang
    setBridgeTransport(prevTransport)
  }
})

test("BatchActionBar and DeskInspector menu triggers synchronize aria-expanded and aria-controls with ContextMenu", async () => {
  const prevItems = itemsSignal.value
  const prevCols = collectionsSignal.value
  const prevOrdered = deskOrderedKeys.value
  const prevSelected = selectedItemKeys.value
  const prevColKey = selectedCollectionKey.value
  const prevLang = languagePref.value

  const sampleItem = {
    key: "item-a",
    title: "Test Paper",
    authors: ["Ada Lovelace"],
    year: 2025,
    venue: "NeurIPS",
    kind: "conferencePaper",
    tags: ["ml"],
    collectionKeys: ["col-1"],
    abstract: "",
    doi: null,
    arxiv: null,
    url: "",
    citeKey: "lovelace2025",
    dateAdded: "2025-01-01",
    dateModified: "2025-01-01",
    starred: false,
    readStatus: "unread",
    recent: false,
    trashedAt: null,
    attachments: [],
    notes: [],
  } as unknown as (typeof itemsSignal.value)[number]

  try {
    languagePref.value = "en"
    itemsSignal.value = [sampleItem]
    collectionsSignal.value = [{ key: "col-1", name: "Reading", parentKey: null }]
    deskOrderedKeys.value = ["item-a"]
    selectedItemKeys.value = new Set(["item-a"])
    selectedCollectionKey.value = "all"
    closeContextMenu()

    await withMiniDocument(async (root) => {
      render(h(BatchActionBar, null), root as unknown as Element)
      const buttons = root.querySelectorAll("button")
      const collectionsBtn = buttons.find((b) => b.textContent.includes(t("batchCollections")))
      const tagsBtn = buttons.find((b) => b.textContent.includes(t("batchTags")))
      assert.ok(collectionsBtn && tagsBtn, "Expected Collections and Tags batch menu buttons")

      assert.equal(collectionsBtn.getAttribute("aria-haspopup"), "menu")
      assert.equal(collectionsBtn.getAttribute("aria-expanded"), "false")
      assert.equal(collectionsBtn.getAttribute("aria-controls"), null)
      assert.equal(tagsBtn.getAttribute("aria-haspopup"), "menu")
      assert.equal(tagsBtn.getAttribute("aria-expanded"), "false")
      assert.equal(tagsBtn.getAttribute("aria-controls"), null)

      tagsBtn.click()
      render(h(BatchActionBar, null), root as unknown as Element)
      assert.equal(tagsBtn.getAttribute("aria-expanded"), "true")
      assert.equal(tagsBtn.getAttribute("aria-controls"), "batch-tags-menu")
      assert.equal(collectionsBtn.getAttribute("aria-expanded"), "false")
      assert.equal(collectionsBtn.getAttribute("aria-controls"), null)

      closeContextMenu()
      render(h(BatchActionBar, null), root as unknown as Element)
      assert.equal(tagsBtn.getAttribute("aria-expanded"), "false")
      assert.equal(tagsBtn.getAttribute("aria-controls"), null)
    })

    await withMiniDocument(async (root) => {
      render(h(DeskInspector, { item: sampleItem }), root as unknown as Element)
      const citeBtn = root.querySelectorAll("button").find((b) => b.textContent.includes(t("quickCite")))
      assert.ok(citeBtn, "Expected Quick Cite menu trigger in DeskInspector")
      assert.equal(citeBtn.getAttribute("aria-haspopup"), "menu")
      assert.equal(citeBtn.getAttribute("aria-expanded"), "false")
      assert.equal(citeBtn.getAttribute("aria-controls"), null)

      citeBtn.click()
      render(h(DeskInspector, { item: sampleItem }), root as unknown as Element)
      assert.equal(citeBtn.getAttribute("aria-expanded"), "true")
      assert.equal(citeBtn.getAttribute("aria-controls"), "inspector-cite-menu")

      closeContextMenu()
      render(h(DeskInspector, { item: sampleItem }), root as unknown as Element)
      assert.equal(citeBtn.getAttribute("aria-expanded"), "false")
      assert.equal(citeBtn.getAttribute("aria-controls"), null)
    })
  } finally {
    closeContextMenu()
    itemsSignal.value = prevItems
    collectionsSignal.value = prevCols
    deskOrderedKeys.value = prevOrdered
    selectedItemKeys.value = prevSelected
    selectedCollectionKey.value = prevColKey
    languagePref.value = prevLang
  }
})

test("Reader exposes descriptive zoom menu label, menu trigger states, and disclosure-only companion toggle", async () => {
  const prevLang = languagePref.value
  const prevItems = itemsSignal.value
  const prevStudioItemKey = studioItemKey.value
  const prevPdfState = studioPdfState.value
  const prevCompanion = companionOpen.value

  const sampleItem = {
    key: "reader-item",
    title: "Attention Is All You Need",
    authors: ["Ashish Vaswani"],
    year: 2017,
    venue: "NeurIPS",
    kind: "conferencePaper",
    tags: [],
    collectionKeys: [],
    abstract: "",
    doi: null,
    arxiv: null,
    url: "",
    citeKey: "vaswani2017",
    dateAdded: "2025-01-01",
    dateModified: "2025-01-01",
    starred: false,
    readStatus: "reading",
    recent: false,
    trashedAt: null,
    attachments: [
      { key: "pdf-1", title: "Main Paper", filename: "main.pdf", contentType: "application/pdf", kind: "pdf" },
      { key: "pdf-2", title: "Appendix", filename: "appendix.pdf", contentType: "application/pdf", kind: "pdf" },
    ],
    notes: [],
  } as unknown as (typeof itemsSignal.value)[number]

  try {
    languagePref.value = "en"
    itemsSignal.value = [sampleItem]
    studioItemKey.value = sampleItem.key
    studioPdfState.value = {
      ...prevPdfState,
      phase: "ready",
      scale: 1.25,
      pageCount: 12,
      currentPage: 1,
    }
    companionOpen.value = false
    closeContextMenu()

    await withMiniDocument(async (root) => {
      render(h(Reader, { standalone: false }), root as unknown as Element)
      const buttons = root.querySelectorAll("button")

      const zoomBtn = buttons.find((b) => b.textContent.includes("125%"))
      assert.ok(zoomBtn, "Expected zoom menu button in Reader")
      assert.equal(zoomBtn.getAttribute("aria-haspopup"), "menu")
      assert.equal(zoomBtn.getAttribute("aria-expanded"), "false")
      assert.equal(zoomBtn.getAttribute("aria-label"), `125% — ${t("viewAndPaperMenu")}`)
      assert.ok(zoomBtn.getAttribute("aria-label")!.startsWith("125%"))

      const attachmentBtn = buttons.find((b) => b.textContent.includes("Main Paper"))
      assert.ok(attachmentBtn, "Expected attachment picker button in Reader")
      assert.equal(attachmentBtn.getAttribute("aria-haspopup"), "menu")
      assert.equal(attachmentBtn.getAttribute("aria-expanded"), "false")

      const citeBtn = buttons.find((b) => b.textContent.includes(t("quickCite")))
      assert.ok(citeBtn, "Expected quick cite button in Reader")
      assert.equal(citeBtn.getAttribute("aria-haspopup"), "menu")
      assert.equal(citeBtn.getAttribute("aria-expanded"), "false")

      const companionBtn = buttons.find((b) => b.getAttribute("aria-label") === t("companionToggle"))
      assert.ok(companionBtn, "Expected companion toggle button in Reader")
      assert.equal(companionBtn.getAttribute("aria-expanded"), "false")
      assert.equal(companionBtn.getAttribute("aria-pressed"), null)

      // Open zoom menu -> aria-expanded flips to true with matching aria-controls
      zoomBtn.click()
      render(h(Reader, { standalone: false }), root as unknown as Element)
      assert.equal(zoomBtn.getAttribute("aria-expanded"), "true")
      assert.equal(zoomBtn.getAttribute("aria-controls"), "reader-view-paper-menu")
      assert.equal(citeBtn.getAttribute("aria-expanded"), "false")

      closeContextMenu()
      companionOpen.value = true
      render(h(Reader, { standalone: false }), root as unknown as Element)
      assert.equal(zoomBtn.getAttribute("aria-expanded"), "false")
      assert.equal(zoomBtn.getAttribute("aria-controls"), null)
      assert.equal(companionBtn.getAttribute("aria-expanded"), "true")
      assert.equal(companionBtn.getAttribute("aria-pressed"), null)
    })
  } finally {
    closeContextMenu()
    itemsSignal.value = prevItems
    studioItemKey.value = prevStudioItemKey
    studioPdfState.value = prevPdfState
    companionOpen.value = prevCompanion
    languagePref.value = prevLang
  }
})

test("TopicDesk uses MenuTriggerIconButton for filter menu and DisclosureIconButton without aria-pressed for inspector toggle", () => {
  const source = readFileSync(new URL("../src/components/TopicDesk.tsx", import.meta.url), "utf8")
  assert.match(source, /<MenuTriggerIconButton[\s\S]*?onClick=\{openFilterMenu\}/)
  assert.match(source, /<DisclosureIconButton[\s\S]*?expanded=\{inspectorVisible\}[\s\S]*?onClick=\{toggleDeskInspector\}/)
  assert.doesNotMatch(source, /aria-pressed=\{inspectorVisible\}/)
})

test("Collections NavRow and SidebarTagPanel expose overflow triggers, support Shift+F10 and ContextMenu, and restore focus on Escape", async () => {
  const prevItems = itemsSignal.value
  const prevCols = collectionsSignal.value
  const prevColKey = selectedCollectionKey.value
  const prevLang = languagePref.value

  const sampleItem = {
    key: "col-item-1",
    title: "DUET Paper",
    authors: ["H. Lee"],
    year: 2025,
    venue: "NeurIPS",
    kind: "conferencePaper",
    tags: ["TTA"],
    collectionKeys: ["col-tta"],
    abstract: "",
    doi: null,
    arxiv: null,
    url: "",
    citeKey: "lee2025",
    dateAdded: "2025-01-01",
    dateModified: "2025-01-01",
    starred: false,
    readStatus: "unread",
    recent: false,
    trashedAt: null,
    attachments: [],
    notes: [],
  } as unknown as (typeof itemsSignal.value)[number]

  try {
    languagePref.value = "en"
    itemsSignal.value = [sampleItem]
    collectionsSignal.value = [{ key: "col-tta", name: "Test-Time Adaptation", parentKey: null }]
    selectedCollectionKey.value = "all"
    closeContextMenu()

    await withMiniDocument(async (root) => {
      const rerender = () => {
        render(h("div", null, h(Collections, null), h(GlobalContextMenu, null)), root as unknown as Element)
      }
      rerender()

      // 1. User collection overflow button & ARIA attributes
      const colMoreBtn = root
        .querySelectorAll("button")
        .find((b) => b.getAttribute("aria-label") === t("collectionActionsAria", "Test-Time Adaptation"))
      assert.ok(colMoreBtn, "Expected overflow button for user collection")
      assert.equal(colMoreBtn.getAttribute("aria-haspopup"), "menu")
      assert.equal(colMoreBtn.getAttribute("aria-expanded"), "false")
      assert.equal(colMoreBtn.getAttribute("aria-controls"), null)

      // "all" row also exposes an overflow button
      const allMoreBtn = root
        .querySelectorAll("button")
        .find((b) => b.getAttribute("aria-label") === t("collectionActionsAria", t("allPapers")))
      assert.ok(allMoreBtn, "Expected overflow button for All Papers row")
      assert.equal(allMoreBtn.getAttribute("aria-haspopup"), "menu")

      // Click overflow button on collection -> opens menu with collection actions
      colMoreBtn.focus()
      colMoreBtn.click()
      rerender()
      await flush()

      assert.equal(colMoreBtn.getAttribute("aria-expanded"), "true")
      const menuId = colMoreBtn.getAttribute("aria-controls")
      assert.ok(menuId, "Expected aria-controls when collection menu is open")
      const menuItems = root.querySelectorAll('[role="menuitem"]').map((el) => el.textContent)
      assert.ok(menuItems.includes(t("newSubcollectionDots")))
      assert.ok(menuItems.includes(t("renameDots")))
      assert.ok(menuItems.includes(t("bindAutoExportBib")))
      assert.ok(menuItems.includes(t("deleteCollectionDots")))

      // Escape restores focus to colMoreBtn
      const activeInMenu = (globalThis as Record<string, unknown>).document as { activeElement: MiniElement }
      activeInMenu.activeElement.dispatchKeyDown({ key: "Escape" })
      rerender()
      await flush()
      assert.equal(contextMenuOpen.value, false)
      assert.equal(colMoreBtn.getAttribute("aria-expanded"), "false")
      assert.equal(activeInMenu.activeElement, colMoreBtn)

      // Shift+F10 on the collection nav-row button opens menu and restores focus to nav-row on Escape
      const colRowBtn = root
        .querySelectorAll("button")
        .find((b) => b.getAttribute("data-collection") === "col-tta")
      assert.ok(colRowBtn, "Expected collection nav-row button")
      colRowBtn.focus()
      const shiftRes = colRowBtn.dispatchKeyDown({ key: "F10", shiftKey: true })
      assert.equal(shiftRes.defaultPrevented, true)
      rerender()
      await flush()
      assert.equal(contextMenuOpen.value, true)
      assert.equal(colMoreBtn.getAttribute("aria-expanded"), "true")

      activeInMenu.activeElement.dispatchKeyDown({ key: "Escape" })
      rerender()
      await flush()
      assert.equal(contextMenuOpen.value, false)
      assert.equal(activeInMenu.activeElement, colRowBtn)

      // 2. SidebarTagPanel: open popover and verify tag overflow trigger + ContextMenu key
      const tagsToggle = root.querySelectorAll(".tag-panel-toggle")[0]
      assert.ok(tagsToggle, "Expected Tags panel toggle button")
      tagsToggle.click()
      rerender()
      await flush()

      const docBody = ((globalThis as Record<string, unknown>).document as { body: MiniElement }).body
      const tagMoreBtn = docBody
        .querySelectorAll("button")
        .find((b) => b.getAttribute("aria-label") === t("tagActionsAria", "TTA"))
      assert.ok(tagMoreBtn, "Expected overflow button for TTA tag")
      assert.equal(tagMoreBtn.getAttribute("aria-haspopup"), "menu")
      assert.equal(tagMoreBtn.getAttribute("aria-expanded"), "false")

      const tagBtn = docBody.querySelectorAll(".tag-filter")[0]
      assert.ok(tagBtn, "Expected .tag-filter button")
      tagBtn.focus()
      const ctxRes = tagBtn.dispatchKeyDown({ key: "ContextMenu" })
      assert.equal(ctxRes.defaultPrevented, true)
      rerender()
      await flush()

      assert.equal(contextMenuOpen.value, true)
      assert.equal(tagMoreBtn.getAttribute("aria-expanded"), "true")
      assert.ok(tagMoreBtn.getAttribute("aria-controls"))
      const tagMenuItems = docBody.querySelectorAll('[role="menuitem"]').map((el) => el.textContent)
      assert.ok(tagMenuItems.includes(t("renameTagAction")))
      assert.ok(tagMenuItems.includes(t("mergeTagAction")))
      assert.ok(tagMenuItems.includes(t("deleteTagAction")))

      activeInMenu.activeElement.dispatchKeyDown({ key: "Escape" })
      rerender()
      await flush()
      assert.equal(contextMenuOpen.value, false)
      assert.equal(activeInMenu.activeElement, tagBtn)
    })
  } finally {
    closeContextMenu()
    itemsSignal.value = prevItems
    collectionsSignal.value = prevCols
    selectedCollectionKey.value = prevColKey
    languagePref.value = prevLang
  }
})

test("AttachmentList exposes overflow triggers, supports Shift+F10 and ContextMenu, and restores focus on Escape", async () => {
  const prevLang = languagePref.value
  const sampleItem = {
    key: "att-item-1",
    title: "DUET Paper",
    authors: ["H. Lee"],
    year: 2025,
    venue: "NeurIPS",
    kind: "conferencePaper",
    tags: [],
    collectionKeys: [],
    abstract: "",
    doi: null,
    arxiv: null,
    url: "",
    citeKey: "lee2025",
    dateAdded: "2025-01-01",
    dateModified: "2025-01-01",
    starred: false,
    readStatus: "unread",
    recent: false,
    trashedAt: null,
    primaryAttachmentKey: "pdf-1",
    attachments: [
      {
        key: "pdf-1",
        title: "Full Text PDF",
        filename: "paper.pdf",
        contentType: "application/pdf",
        kind: "pdf",
        localState: "present",
      },
      {
        key: "pdf-2",
        title: "Appendix PDF",
        filename: "appendix.pdf",
        contentType: "application/pdf",
        kind: "pdf",
        localState: "present",
      },
    ],
    notes: [],
  } as unknown as (typeof itemsSignal.value)[number]

  try {
    languagePref.value = "en"
    closeContextMenu()

    await withMiniDocument(async (root) => {
      const rerender = () => {
        render(
          h("div", null, h(AttachmentList, { item: sampleItem, mode: "desk" }), h(GlobalContextMenu, null)),
          root as unknown as Element,
        )
      }
      rerender()

      const moreBtn = root
        .querySelectorAll("button")
        .find((b) => b.getAttribute("aria-label") === t("attachmentActionsAria", "Appendix PDF"))
      assert.ok(moreBtn, "Expected overflow button for Appendix PDF")
      assert.equal(moreBtn.getAttribute("aria-haspopup"), "menu")
      assert.equal(moreBtn.getAttribute("aria-expanded"), "false")
      assert.equal(moreBtn.getAttribute("aria-controls"), null)

      moreBtn.focus()
      moreBtn.click()
      rerender()
      await flush()

      assert.equal(moreBtn.getAttribute("aria-expanded"), "true")
      assert.ok(moreBtn.getAttribute("aria-controls"))
      const menuItems = root.querySelectorAll('[role="menuitem"]').map((el) => el.textContent)
      assert.ok(menuItems.includes(t("attachSetPrimary")))
      assert.ok(menuItems.includes(t("attachRename")))
      assert.ok(menuItems.includes(t("revealInFinder")))
      assert.ok(menuItems.includes(t("attachDelete")))

      const doc = (globalThis as Record<string, unknown>).document as { activeElement: MiniElement }
      doc.activeElement.dispatchKeyDown({ key: "Escape" })
      rerender()
      await flush()
      assert.equal(contextMenuOpen.value, false)
      assert.equal(doc.activeElement, moreBtn)

      // Shift+F10 on the attachment main button opens menu and restores focus on Escape
      const attMainBtns = root.querySelectorAll(".att-row-main")
      assert.equal(attMainBtns.length, 2)
      attMainBtns[1]!.focus()
      const shiftRes = attMainBtns[1]!.dispatchKeyDown({ key: "F10", shiftKey: true })
      assert.equal(shiftRes.defaultPrevented, true)
      rerender()
      await flush()
      assert.equal(contextMenuOpen.value, true)
      assert.equal(moreBtn.getAttribute("aria-expanded"), "true")

      doc.activeElement.dispatchKeyDown({ key: "Escape" })
      rerender()
      await flush()
      assert.equal(contextMenuOpen.value, false)
      assert.equal(doc.activeElement, attMainBtns[1])
    })
  } finally {
    closeContextMenu()
    languagePref.value = prevLang
  }
})

test("PaperRowList and MinimalPaperGrid expose overflow triggers, support Shift+F10 and ContextMenu, and restore focus on Escape", async () => {
  const prevLang = languagePref.value
  const sampleItem = {
    key: "paper-1",
    title: "DUET: Dual-Perspective Test-Time Adaptation",
    authors: ["H. Lee", "M. Choi"],
    year: 2025,
    venue: "NeurIPS",
    kind: "conferencePaper",
    tags: ["TTA"],
    collectionKeys: [],
    abstract: "",
    doi: null,
    arxiv: null,
    url: "",
    citeKey: "lee2025duet",
    dateAdded: "2025-01-01",
    dateModified: "2025-01-01",
    starred: false,
    readStatus: "unread",
    recent: false,
    trashedAt: null,
    attachments: [],
    notes: [],
  } as unknown as (typeof itemsSignal.value)[number]

  try {
    languagePref.value = "en"
    closeContextMenu()

    // PaperRowList
    await withMiniDocument(async (root) => {
      const rerender = () => {
        render(
          h(
            "div",
            null,
            h(PaperRowList, {
              groups: [{ id: "all", label: "All", items: [sampleItem] }],
              orderedKeys: [sampleItem.key],
            }),
            h(GlobalContextMenu, null),
          ),
          root as unknown as Element,
        )
      }
      rerender()

      const moreBtn = root
        .querySelectorAll("button")
        .find((b) => b.getAttribute("aria-label") === t("paperActionsAria", sampleItem.title))
      assert.ok(moreBtn, "Expected overflow button in PaperRow")
      assert.equal(moreBtn.getAttribute("aria-haspopup"), "menu")
      assert.equal(moreBtn.getAttribute("aria-expanded"), "false")
      assert.equal(moreBtn.getAttribute("data-grid-col"), "4")

      // Click overflow button -> opens paper context menu
      moreBtn.focus()
      moreBtn.click()
      rerender()
      await flush()
      assert.equal(moreBtn.getAttribute("aria-expanded"), "true")
      assert.ok(moreBtn.getAttribute("aria-controls"))

      const doc = (globalThis as Record<string, unknown>).document as { activeElement: MiniElement }
      doc.activeElement.dispatchKeyDown({ key: "Escape" })
      rerender()
      await flush()
      assert.equal(contextMenuOpen.value, false)
      assert.equal(doc.activeElement, moreBtn)

      // Shift+F10 on title button opens menu and restores focus to title button
      const titleBtn = root.querySelectorAll(".paper-row-title-btn")[0]!
      titleBtn.focus()
      const shiftRes = titleBtn.dispatchKeyDown({ key: "F10", shiftKey: true })
      assert.equal(shiftRes.defaultPrevented, true)
      rerender()
      await flush()
      assert.equal(contextMenuOpen.value, true)
      assert.equal(moreBtn.getAttribute("aria-expanded"), "true")

      doc.activeElement.dispatchKeyDown({ key: "Escape" })
      rerender()
      await flush()
      assert.equal(contextMenuOpen.value, false)
      assert.equal(doc.activeElement, titleBtn)
    })

    // MinimalPaperGrid
    await withMiniDocument(async (root) => {
      const rerender = () => {
        render(
          h(
            "div",
            null,
            h(MinimalPaperGrid, {
              groups: [{ id: "all", label: "All", items: [sampleItem] }],
              orderedKeys: [sampleItem.key],
            }),
            h(GlobalContextMenu, null),
          ),
          root as unknown as Element,
        )
      }
      rerender()

      const cardMoreBtn = root
        .querySelectorAll("button")
        .find((b) => b.getAttribute("aria-label") === t("paperActionsAria", sampleItem.title))
      assert.ok(cardMoreBtn, "Expected overflow button in MinimalCard")
      assert.equal(cardMoreBtn.getAttribute("aria-haspopup"), "menu")
      assert.equal(cardMoreBtn.getAttribute("aria-expanded"), "false")

      const cardTitleBtn = root.querySelectorAll(".minimal-card-title-btn")[0]!
      cardTitleBtn.focus()
      const ctxRes = cardTitleBtn.dispatchKeyDown({ key: "ContextMenu" })
      assert.equal(ctxRes.defaultPrevented, true)
      rerender()
      await flush()
      assert.equal(contextMenuOpen.value, true)
      assert.equal(cardMoreBtn.getAttribute("aria-expanded"), "true")
      assert.ok(cardMoreBtn.getAttribute("aria-controls"))

      const doc = (globalThis as Record<string, unknown>).document as { activeElement: MiniElement }
      doc.activeElement.dispatchKeyDown({ key: "Escape" })
      rerender()
      await flush()
      assert.equal(contextMenuOpen.value, false)
      assert.equal(doc.activeElement, cardTitleBtn)
    })
  } finally {
    closeContextMenu()
    languagePref.value = prevLang
  }
})
