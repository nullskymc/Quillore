import assert from "node:assert/strict"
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
const dispatchedWindowEvents: string[] = []

if (typeof globalThis.window === "undefined") {
  Object.defineProperty(globalThis, "window", {
    configurable: true,
    value: {
      location: { search: "" },
      localStorage: {
        getItem: () => null,
        setItem: () => undefined,
        removeItem: () => undefined,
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
      dispatchEvent: (event: { type?: string }) => {
        if (event?.type) dispatchedWindowEvents.push(event.type)
        const fns = event?.type ? windowListeners.get(event.type) : null
        if (fns) {
          for (const fn of [...fns]) fn(event)
        }
        return true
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
          fn.call(cur, {
            type,
            target: this,
            currentTarget: cur,
            preventDefault() {},
            stopPropagation() {},
            ...event,
          })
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

const {
  buildCommandContext,
  getAvailableCommands,
  matchCommands,
  parsePaletteDirectives,
  scoreCommand,
} = await import("../src/lib/commandRegistry.ts")
const { createNativePdfController, createPdfJsController, setActivePdfController } = await import(
  "../src/lib/pdfController.ts"
)
const { languagePref } = await import("../src/i18n.ts")
const { itemsSignal } = await import("../src/library-data.ts")
const {
  DEFAULT_STUDIO_PDF_STATE,
  commandPaletteOpen,
  companionOpen,
  companionTab,
  deskInspectorOpen,
  deskView,
  focusMode,
  outlineSidebarOpen,
  selectedCollectionKey,
  settingsOpen,
  standaloneMode,
  studioItemKey,
  studioPdfState,
} = await import("../src/state.ts")
const { CommandPalette } = await import("../src/components/CommandPalette.tsx")
const { editItemTarget } = await import("../src/edit-state.ts")

const SAMPLE_ITEMS = [
  {
    key: "PAPER2024",
    kind: "conferencePaper" as const,
    title: "Focus Attention Networks for Visual Recognition",
    authors: ["Alice Smith"],
    year: 2024,
    venue: "CVPR",
    abstract: "A focus mechanism for visual recognition.",
    tags: ["vision"],
    collections: [],
    attachments: [],
    notes: [],
    starred: false,
    addedAt: "2024-05-01T00:00:00Z",
    openedAt: "2024-05-02T00:00:00Z",
    trashedAt: null,
  },
  {
    key: "PAPER2021",
    kind: "journalArticle" as const,
    title: "Dark Matter Halos in Cosmological Simulations",
    authors: ["Bob Jones"],
    year: 2021,
    venue: "ApJ",
    abstract: "Simulating dark matter halos.",
    tags: ["astro"],
    collections: [],
    attachments: [],
    notes: [],
    starred: false,
    addedAt: "2021-03-01T00:00:00Z",
    openedAt: "2021-03-02T00:00:00Z",
    trashedAt: null,
  },
]

test("standalone Reader mode with ready PDF exposes full Reader command set and respects controller capabilities", () => {
  const prevLang = languagePref.value
  languagePref.value = "en"
  try {
    const pdfJsCtrl = createPdfJsController({
      goToPage: () => {},
      zoom: () => {},
      setViewOptions: () => {},
      focusAnnotation: () => {},
      goBack: () => {},
      goForward: () => {},
    })
    setActivePdfController(pdfJsCtrl)

    const ctx = buildCommandContext({
      isStandalone: true,
      studioItem: SAMPLE_ITEMS[0],
      pdfReady: true,
    })
    const ids = new Set(getAvailableCommands(ctx).map((c) => c.id))

    for (const expected of [
      "reader-find-in-pdf",
      "reader-toggle-outline",
      "reader-toggle-companion",
      "reader-companion-overview",
      "reader-companion-notes",
      "reader-zoom-in",
      "reader-zoom-out",
      "reader-zoom-actual",
      "reader-zoom-fit-width",
      "reader-zoom-fit-page",
      "reader-display-single",
      "reader-display-two-up",
      "reader-tone-warm-matte",
      "reader-tone-pure-white",
      "reader-tone-smart-dark",
      "reader-rotate-left",
      "reader-rotate-right",
      "reader-copy-bibtex",
      "reader-copy-cite-key",
      "reader-copy-pandoc",
      "reader-copy-agent-ref",
      "reader-edit-item",
      "sync-now",
    ]) {
      assert.ok(ids.has(expected), `Expected standalone ready-PDF command ${expected}`)
    }

    // PDF.js controller lacks autoCrop and areaSelect capabilities
    assert.equal(ids.has("reader-auto-crop"), false)
    assert.equal(ids.has("reader-area-select"), false)

    // Browse-only commands stay hidden in standalone Reader mode
    assert.equal(ids.has("toggle-inspector"), false)
    assert.equal(ids.has("view-cards"), false)
    assert.equal(ids.has("nav-recent-reads"), false)

    // Native PDFKit controller enables autoCrop and areaSelect
    const bridgeCalls: Array<{ method: string; params: Record<string, unknown> | undefined }> = []
    const nativeCtrl = createNativePdfController(async (method, params) => {
      bridgeCalls.push({ method, params })
    })
    setActivePdfController(nativeCtrl)

    const nativeCtx = buildCommandContext({
      isStandalone: true,
      studioItem: SAMPLE_ITEMS[0],
      pdfReady: true,
    })
    const nativeCmds = getAvailableCommands(nativeCtx)
    const nativeIds = new Set(nativeCmds.map((c) => c.id))
    assert.equal(nativeIds.has("reader-auto-crop"), true)
    assert.equal(nativeIds.has("reader-area-select"), true)

    nativeCmds.find((c) => c.id === "reader-auto-crop")!.run()
    nativeCmds.find((c) => c.id === "reader-area-select")!.run()
    assert.deepEqual(bridgeCalls, [
      { method: "pdf.setViewOptions", params: { autoCrop: true } },
      { method: "pdf.setViewOptions", params: { areaSelectMode: true } },
    ])
  } finally {
    setActivePdfController(null)
    languagePref.value = prevLang
  }
})

test("standalone Reader mode without ready PDF hides PDF-only actions while keeping item-level, companion, and sync commands", () => {
  const ctx = buildCommandContext({
    isStandalone: true,
    studioItem: SAMPLE_ITEMS[0],
    pdfReady: false,
    pdfCapabilities: { autoCrop: true, areaSelect: true },
  })
  const ids = new Set(getAvailableCommands(ctx).map((c) => c.id))

  // PDF-only commands must be hidden
  for (const hidden of [
    "reader-find-in-pdf",
    "reader-toggle-outline",
    "reader-zoom-in",
    "reader-zoom-out",
    "reader-zoom-actual",
    "reader-zoom-fit-width",
    "reader-zoom-fit-page",
    "reader-display-single",
    "reader-display-two-up",
    "reader-auto-crop",
    "reader-area-select",
    "reader-tone-warm-matte",
    "reader-tone-pure-white",
    "reader-tone-smart-dark",
    "reader-rotate-left",
    "reader-rotate-right",
  ]) {
    assert.equal(ids.has(hidden), false, `Expected PDF-only command ${hidden} to be hidden when PDF is not ready`)
  }

  // Item-level, companion, and sync commands remain available
  for (const visible of [
    "reader-toggle-companion",
    "reader-companion-overview",
    "reader-companion-notes",
    "reader-copy-bibtex",
    "reader-copy-cite-key",
    "reader-copy-pandoc",
    "reader-copy-agent-ref",
    "reader-edit-item",
    "sync-now",
  ]) {
    assert.ok(ids.has(visible), `Expected non-PDF command ${visible} to remain available`)
  }
})

test("browse mode exposes inspector, view layout, and virtual collection commands and hides Reader commands", () => {
  const ctx = buildCommandContext({
    isStandalone: false,
    selectedCollectionKey: "all",
    studioItem: null,
    pdfReady: false,
  })
  const cmds = getAvailableCommands(ctx)
  const ids = new Set(cmds.map((c) => c.id))

  for (const expected of [
    "new-item",
    "sync-now",
    "toggle-focus",
    "toggle-inspector",
    "view-list",
    "view-cards",
    "open-settings",
    "nav-all-papers",
    "nav-recent-reads",
    "nav-unfiled",
  ]) {
    assert.ok(ids.has(expected), `Expected browse command ${expected}`)
  }

  assert.equal(ids.has("reader-toggle-outline"), false)
  assert.equal(ids.has("reader-tone-smart-dark"), false)
})

test("bilingual scoring matches English and Chinese keywords deterministically in both locales", () => {
  const prevLang = languagePref.value
  try {
    for (const lang of ["en", "zh-Hans"] as const) {
      languagePref.value = lang
      const readerCmds = getAvailableCommands(
        buildCommandContext({
          isStandalone: true,
          studioItem: SAMPLE_ITEMS[0],
          pdfReady: true,
        }),
      )
      assert.equal(matchCommands(readerCmds, "dark")[0]?.command.id, "reader-tone-smart-dark")
      assert.equal(matchCommands(readerCmds, "深色")[0]?.command.id, "reader-tone-smart-dark")
      assert.equal(matchCommands(readerCmds, "outline")[0]?.command.id, "reader-toggle-outline")
      assert.equal(matchCommands(readerCmds, "目录")[0]?.command.id, "reader-toggle-outline")
      assert.equal(matchCommands(readerCmds, "bibtex")[0]?.command.id, "reader-copy-bibtex")

      const browseCmds = getAvailableCommands(
        buildCommandContext({
          isStandalone: false,
          selectedCollectionKey: "all",
          studioItem: null,
          pdfReady: false,
        }),
      )
      assert.equal(matchCommands(browseCmds, "settings")[0]?.command.id, "open-settings")
      assert.equal(matchCommands(browseCmds, "设置")[0]?.command.id, "open-settings")
      assert.equal(matchCommands(browseCmds, "cards")[0]?.command.id, "view-cards")
      assert.equal(matchCommands(browseCmds, "名片")[0]?.command.id, "view-cards")
      assert.equal(matchCommands(browseCmds, "inspector")[0]?.command.id, "toggle-inspector")
      assert.equal(matchCommands(browseCmds, "速览")[0]?.command.id, "toggle-inspector")
      assert.equal(matchCommands(browseCmds, "sync")[0]?.command.id, "sync-now")
      assert.equal(matchCommands(browseCmds, "同步")[0]?.command.id, "sync-now")
      assert.equal(matchCommands(browseCmds, "focus")[0]?.command.id, "toggle-focus")
      assert.equal(matchCommands(browseCmds, "专注")[0]?.command.id, "toggle-focus")
    }

    // Score ordering: exact > prefix > word-boundary > substring
    languagePref.value = "en"
    const browseCmds = getAvailableCommands(
      buildCommandContext({ isStandalone: false, selectedCollectionKey: "all", studioItem: null, pdfReady: false }),
    )
    const settingsCmd = browseCmds.find((c) => c.id === "open-settings")!
    assert.ok(scoreCommand(settingsCmd, "settings") > scoreCommand(settingsCmd, "sett"))
    assert.ok(scoreCommand(settingsCmd, "sett") > scoreCommand(settingsCmd, "etting"))
  } finally {
    languagePref.value = prevLang
  }
})

test("parsePaletteDirectives extracts year: filter cleanly", () => {
  assert.deepEqual(parsePaletteDirectives("year:2024"), { queryText: "", yearSpec: "2024" })
  assert.deepEqual(parsePaletteDirectives("attention year:2020-2024"), {
    queryText: "attention",
    yearSpec: "2020-2024",
  })
})

test("CommandPalette unified search surfaces commands with section headers, executes on Enter, respects year: and > mode", async () => {
  const prevOpen = commandPaletteOpen.value
  const prevStandalone = standaloneMode.value
  const prevItems = itemsSignal.value
  const prevView = deskView.value
  const prevInspector = deskInspectorOpen.value
  const prevSettings = settingsOpen.value
  const prevFocus = focusMode.value
  const prevCol = selectedCollectionKey.value
  const prevLang = languagePref.value
  const prevStudioKey = studioItemKey.value
  const prevPdfState = studioPdfState.value
  const prevOutline = outlineSidebarOpen.value
  const prevCompOpen = companionOpen.value
  const prevCompTab = companionTab.value
  const prevEditTarget = editItemTarget.value

  const { root, restore } = installMiniDocument()

  try {
    languagePref.value = "en"
    itemsSignal.value = SAMPLE_ITEMS
    standaloneMode.value = false
    deskView.value = "list"
    deskInspectorOpen.value = true
    settingsOpen.value = false
    focusMode.value = false
    selectedCollectionKey.value = "all"
    commandPaletteOpen.value = true

    render(h(CommandPalette, {}), root as unknown as Element)
    await new Promise((r) => setTimeout(r, 0))

    const getInput = () =>
      walkElements(root, (el) => el.localName === "input" && el.getAttribute("role") === "combobox")[0]!
    const getEntryRows = () =>
      walkElements(root, (el) => el.hasAttribute("data-palette-index"))
    const getRowHeaders = () =>
      walkElements(root, (el) => el.getAttribute("role") === "rowheader").map((el) => el.textContent)

    // 1. Typing "focus" without ">" matches both command (toggle-focus) and paper (PAPER2024)
    //    and renders both Commands and Papers section headers!
    const combobox = getInput()
    combobox.value = "focus"
    combobox.dispatch("input", { currentTarget: combobox })
    await new Promise((r) => setTimeout(r, 0))

    const focusRows = getEntryRows()
    assert.equal(focusRows[0]?.id, "palette-option-action-toggle-focus")
    assert.ok(
      focusRows.some((r) => r.id === "palette-option-paper-PAPER2024"),
      "Expected matching paper row alongside command match",
    )
    assert.deepEqual(getRowHeaders(), ["Commands", "Papers"])

    // 2. Typing "year:2024" skips commands and filters only 2024 papers
    combobox.value = "year:2024"
    combobox.dispatch("input", { currentTarget: combobox })
    await new Promise((r) => setTimeout(r, 0))

    const yearRows = getEntryRows()
    assert.equal(yearRows.length, 1)
    assert.equal(yearRows[0]?.id, "palette-option-paper-PAPER2024")
    assert.equal(
      yearRows.some((r) => r.id.startsWith("palette-option-action-")),
      false,
      "Pure year: filter must not return commands",
    )

    // 3. Typing "> cards" enters command-only mode, hides radiogroup and papers
    combobox.value = "> cards"
    combobox.dispatch("input", { currentTarget: combobox })
    await new Promise((r) => setTimeout(r, 0))

    assert.equal(
      walkElements(root, (el) => el.getAttribute("role") === "radiogroup").length,
      0,
      "Expected search mode radiogroup hidden in > command-only mode",
    )
    const cmdOnlyRows = getEntryRows()
    assert.equal(cmdOnlyRows[0]?.id, "palette-option-action-view-cards")
    assert.equal(
      cmdOnlyRows.every((r) => r.id.startsWith("palette-option-action-")),
      true,
    )

    // Press Enter to execute Switch to Cards View
    combobox.dispatch("keydown", { key: "Enter" })
    await new Promise((r) => setTimeout(r, 0))
    assert.equal(deskView.value, "cards")
    assert.equal(commandPaletteOpen.value, false)

    // 4. Re-open in standalone Reader mode with ready PDF, type "dark" without ">", press Enter
    const viewOptionCalls: Array<Record<string, unknown>> = []
    setActivePdfController(
      createPdfJsController({
        goToPage: () => {},
        zoom: () => {},
        setViewOptions: (opts) => {
          viewOptionCalls.push(opts as Record<string, unknown>)
        },
        focusAnnotation: () => {},
        goBack: () => {},
        goForward: () => {},
      }),
    )
    standaloneMode.value = true
    studioItemKey.value = "PAPER2021"
    studioPdfState.value = { ...DEFAULT_STUDIO_PDF_STATE, phase: "ready" }
    commandPaletteOpen.value = true

    render(h(CommandPalette, {}), root as unknown as Element)
    await new Promise((r) => setTimeout(r, 0))

    const readerInput = getInput()
    readerInput.value = "dark"
    readerInput.dispatch("input", { currentTarget: readerInput })
    await new Promise((r) => setTimeout(r, 0))

    const darkRows = getEntryRows()
    assert.equal(darkRows[0]?.id, "palette-option-action-reader-tone-smart-dark")
    assert.ok(darkRows.some((r) => r.id === "palette-option-paper-PAPER2021"))
    assert.deepEqual(getRowHeaders(), ["Commands", "Papers"])

    readerInput.dispatch("keydown", { key: "Enter" })
    await new Promise((r) => setTimeout(r, 0))
    assert.deepEqual(viewOptionCalls, [{ paperTone: "smartDark" }])
    assert.equal(commandPaletteOpen.value, false)
  } finally {
    setActivePdfController(null)
    commandPaletteOpen.value = prevOpen
    standaloneMode.value = prevStandalone
    itemsSignal.value = prevItems
    deskView.value = prevView
    deskInspectorOpen.value = prevInspector
    settingsOpen.value = prevSettings
    focusMode.value = prevFocus
    selectedCollectionKey.value = prevCol
    languagePref.value = prevLang
    studioItemKey.value = prevStudioKey
    studioPdfState.value = prevPdfState
    outlineSidebarOpen.value = prevOutline
    companionOpen.value = prevCompOpen
    companionTab.value = prevCompTab
    editItemTarget.value = prevEditTarget
    restore()
  }
})
