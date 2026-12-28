import assert from "node:assert/strict"
import { readdirSync, readFileSync } from "node:fs"
import { join, relative, resolve } from "node:path"
import test from "node:test"
import { h, render, type VNode } from "preact"
import { resolveCopyableHeadingAttrs } from "../src/components/a11y/copyable-heading.ts"
import {
  clampPaneValue,
  computePaneResizerKeyAction,
  computePaneResizerStepValue,
} from "../src/components/a11y/pane-resizer-math.ts"

if (typeof globalThis.window === "undefined") {
  Object.defineProperty(globalThis, "window", {
    configurable: true,
    value: {
      localStorage: {
        getItem: () => null,
        setItem: () => undefined,
      },
    },
  })
}

const { HIGHLIGHT_COLORS, ZOTERO_COLORS, highlightColorOptionByHex } = await import("../src/annotation-geometry.ts")
const { languagePref, t } = await import("../src/i18n.ts")
const { AccessibleIconButton } = await import("../src/components/a11y/AccessibleIconButton.tsx")
const { HighlightColorPicker } = await import("../src/components/a11y/HighlightColorPicker.tsx")
const { MAIN_CONTENT_ID, SkipLink } = await import("../src/components/a11y/SkipLink.tsx")
const { ToolbarActionButton } = await import("../src/components/a11y/ToolbarActionButton.tsx")
const { usePaneResizeDrag } = await import("../src/components/a11y/usePaneResizeDrag.ts")
const { CopyField, SettingRow, StatusPill } = await import("../src/components/settings/SettingsPrimitives.tsx")

test("clampPaneValue clamps values within [min, max] and handles inverted bounds", () => {
  assert.equal(clampPaneValue(250, 200, 380), 250)
  assert.equal(clampPaneValue(120, 200, 380), 200)
  assert.equal(clampPaneValue(500, 200, 380), 380)
  assert.equal(clampPaneValue(Number.NaN, 200, 380), 200)
  assert.equal(clampPaneValue(250, 300, 200), 300)
})

test("computePaneResizerKeyAction steps, clamps, and resets for left-edge pane (sidebar)", () => {
  const base = { value: 256, min: 200, max: 380, step: 16, largeStep: 64, invertHorizontal: false }

  assert.deepEqual(computePaneResizerKeyAction({ ...base, key: "ArrowRight" }), { kind: "change", value: 272 })
  assert.deepEqual(computePaneResizerKeyAction({ ...base, key: "ArrowLeft" }), { kind: "change", value: 240 })
  assert.deepEqual(computePaneResizerKeyAction({ ...base, key: "ArrowRight", shiftKey: true }), {
    kind: "change",
    value: 320,
  })
  assert.deepEqual(computePaneResizerKeyAction({ ...base, key: "ArrowLeft", shiftKey: true }), {
    kind: "change",
    value: 200,
  })
  assert.deepEqual(computePaneResizerKeyAction({ ...base, value: 372, key: "ArrowRight" }), {
    kind: "change",
    value: 380,
  })
  assert.deepEqual(computePaneResizerKeyAction({ ...base, key: "Home" }), { kind: "change", value: 200 })
  assert.deepEqual(computePaneResizerKeyAction({ ...base, key: "End" }), { kind: "change", value: 380 })
  assert.deepEqual(computePaneResizerKeyAction({ ...base, key: "Enter" }), { kind: "reset" })
  assert.equal(computePaneResizerKeyAction({ ...base, key: "Tab" }), null)
})

test("computePaneResizerKeyAction inverts horizontal arrows for right-edge panes (inspector/companion)", () => {
  const inspector = { value: 50, min: 28, max: 68, step: 2, largeStep: 8, invertHorizontal: true }

  // Moving separator left widens the right-hand pane; moving right narrows it.
  assert.deepEqual(computePaneResizerKeyAction({ ...inspector, key: "ArrowLeft" }), { kind: "change", value: 52 })
  assert.deepEqual(computePaneResizerKeyAction({ ...inspector, key: "ArrowRight" }), { kind: "change", value: 48 })
  assert.deepEqual(computePaneResizerKeyAction({ ...inspector, key: "ArrowLeft", shiftKey: true }), {
    kind: "change",
    value: 58,
  })
  assert.deepEqual(computePaneResizerKeyAction({ ...inspector, value: 66, key: "ArrowLeft", shiftKey: true }), {
    kind: "change",
    value: 68,
  })
  assert.deepEqual(computePaneResizerKeyAction({ ...inspector, key: "Home" }), { kind: "change", value: 28 })
  assert.deepEqual(computePaneResizerKeyAction({ ...inspector, key: "End" }), { kind: "change", value: 68 })
  assert.deepEqual(computePaneResizerKeyAction({ ...inspector, key: "Enter" }), { kind: "reset" })
})

test("resolveCopyableHeadingAttrs builds heading classes, default labels, and custom overrides", () => {
  const defaultAttrs = resolveCopyableHeadingAttrs({
    text: "Attention Is All You Need",
    className: "desk-insp-title",
    defaultTitle: "Copy",
    defaultAriaLabel: "Copy title: Attention Is All You Need",
  })
  assert.equal(defaultAttrs.headingClassName, "copyable-heading desk-insp-title")
  assert.equal(defaultAttrs.buttonClassName, "copyable-heading-btn")
  assert.equal(defaultAttrs.buttonTitle, "Copy")
  assert.equal(defaultAttrs.buttonAriaLabel, "Copy title: Attention Is All You Need")

  const zhAttrs = resolveCopyableHeadingAttrs({
    text: "Attention Is All You Need",
    className: "overview-title",
    defaultTitle: "复制",
    defaultAriaLabel: "复制标题：Attention Is All You Need",
  })
  assert.equal(zhAttrs.headingClassName, "copyable-heading overview-title")
  assert.equal(zhAttrs.buttonTitle, "复制")
  assert.equal(zhAttrs.buttonAriaLabel, "复制标题：Attention Is All You Need")

  const customAttrs = resolveCopyableHeadingAttrs({
    text: "Custom",
    title: "Copy custom",
    ariaLabel: "Custom ARIA label",
    defaultTitle: "Copy",
    defaultAriaLabel: "Copy title: Custom",
  })
  assert.equal(customAttrs.headingClassName, "copyable-heading")
  assert.equal(customAttrs.buttonTitle, "Copy custom")
  assert.equal(customAttrs.buttonAriaLabel, "Custom ARIA label")
})

type AnyVNode = VNode<Record<string, unknown>>

function isVNode(node: unknown): node is AnyVNode {
  return Boolean(node && typeof node === "object" && "type" in node && "props" in node)
}

function collectVNodes(node: unknown, out: AnyVNode[] = []): AnyVNode[] {
  if (Array.isArray(node)) {
    for (const item of node) collectVNodes(item, out)
    return out
  }
  if (!isVNode(node)) return out
  out.push(node)
  const children = node.props?.children
  if (children !== undefined) collectVNodes(children, out)
  return out
}

function renderForwardRef(component: unknown, props: Record<string, unknown>, ref: unknown = null): AnyVNode {
  const fn = (component as { render?: (p: Record<string, unknown>, r: unknown) => AnyVNode }).render
  assert.equal(typeof fn, "function", "Expected forwardRef component to have a render function")
  return fn!(props, ref)
}

test("HIGHLIGHT_COLORS stays aligned with ZOTERO_COLORS and provides lookup by hex", () => {
  assert.equal(HIGHLIGHT_COLORS.length, ZOTERO_COLORS.length)
  assert.deepEqual(
    HIGHLIGHT_COLORS.map((entry) => entry.hex),
    [...ZOTERO_COLORS],
  )
  assert.equal(highlightColorOptionByHex("#FFD400")?.id, "yellow")
  assert.equal(highlightColorOptionByHex("#a28ae5")?.id, "purple")
  assert.equal(highlightColorOptionByHex("#000000"), undefined)
})

test("AccessibleIconButton sets aria-label, default title, and custom title", () => {
  const defaultVNode = renderForwardRef(AccessibleIconButton, {
    label: "Star Paper",
    "aria-pressed": false,
    children: "★",
  })
  assert.equal(defaultVNode.props["aria-label"], "Star Paper")
  assert.equal(defaultVNode.props.title, "Star Paper")
  assert.equal(defaultVNode.props.type, "button")
  assert.equal(defaultVNode.props["aria-pressed"], false)

  const customTitleVNode = renderForwardRef(AccessibleIconButton, {
    label: "Star Paper",
    title: "Star Paper (⌘S)",
    children: "★",
  })
  assert.equal(customTitleVNode.props["aria-label"], "Star Paper")
  assert.equal(customTitleVNode.props.title, "Star Paper (⌘S)")
})

test("ToolbarActionButton sets descriptive aria-label and hides decorative glyphs", () => {
  const vnode = ToolbarActionButton({
    label: "Bold",
    title: "Bold (⌘B)",
    className: "nt-btn nt-bold",
    children: "B",
  }) as AnyVNode

  assert.equal(vnode.type, "button")
  assert.equal(vnode.props.type, "button")
  assert.equal(vnode.props["aria-label"], "Bold")
  assert.equal(vnode.props.title, "Bold (⌘B)")

  const child = vnode.props.children as AnyVNode
  assert.equal(child.type, "span")
  assert.equal(child.props["aria-hidden"], "true")
  assert.equal(child.props.children, "B")
})

test("HighlightColorPicker renders distinct localized swatch labels and aria-pressed in en and zh", () => {
  const prevLang = languagePref.value
  try {
    languagePref.value = "en"
    let picked: string | null = null
    const enTree = HighlightColorPicker({
      label: t("highlightColorPickerAria"),
      selectedColor: "#5fb236",
      onSelect: (color) => {
        picked = color
      },
    }) as AnyVNode

    assert.equal(enTree.props.role, "group")
    assert.equal(enTree.props["aria-label"], "Highlight color")

    const enButtons = collectVNodes(enTree).filter((n) => n.type === "button")
    assert.equal(enButtons.length, 5)
    assert.deepEqual(
      enButtons.map((b) => b.props["aria-label"]),
      ["Highlight Yellow", "Highlight Red", "Highlight Green", "Highlight Blue", "Highlight Purple"],
    )
    assert.deepEqual(
      enButtons.map((b) => b.props.title),
      enButtons.map((b) => b.props["aria-label"]),
    )
    assert.deepEqual(
      enButtons.map((b) => b.props["aria-pressed"]),
      [false, false, true, false, false],
    )

    ;(enButtons[0].props.onClick as () => void)()
    assert.equal(picked, "#ffd400")

    languagePref.value = "zh-Hans"
    const zhTree = HighlightColorPicker({
      label: t("highlightColorPickerAria"),
      selectedColor: "#ffd400",
      onSelect: () => undefined,
    }) as AnyVNode

    assert.equal(zhTree.props["aria-label"], "高亮颜色")
    const zhButtons = collectVNodes(zhTree).filter((n) => n.type === "button")
    assert.deepEqual(
      zhButtons.map((b) => b.props["aria-label"]),
      ["使用黄色高亮", "使用红色高亮", "使用绿色高亮", "使用蓝色高亮", "使用紫色高亮"],
    )
    assert.deepEqual(
      zhButtons.map((b) => b.props["aria-pressed"]),
      [true, false, false, false, false],
    )
  } finally {
    languagePref.value = prevLang
  }
})

test("HighlightColorPicker supports custom filterSwatchAria labels and selectedColor=null toggle", () => {
  const prevLang = languagePref.value
  try {
    languagePref.value = "en"
    let activeColor: string | null = null
    const handleSelect = (hex: string) => {
      activeColor = activeColor === hex ? null : hex
    }

    const initialTree = HighlightColorPicker({
      className: "pdf-js-swatch-group",
      label: t("filterAnnotationsByColorAria"),
      selectedColor: activeColor,
      getSwatchLabel: (colorName) => t("filterSwatchAria", colorName),
      onSelect: handleSelect,
    }) as AnyVNode

    assert.equal(initialTree.props.className, "pdf-js-swatch-group")
    assert.equal(initialTree.props.role, "group")
    assert.equal(initialTree.props["aria-label"], t("filterAnnotationsByColorAria"))

    const initialButtons = collectVNodes(initialTree).filter((n) => n.type === "button")
    assert.equal(initialButtons.length, 5)
    assert.deepEqual(
      initialButtons.map((b) => b.props["aria-pressed"]),
      [false, false, false, false, false],
    )
    assert.deepEqual(
      initialButtons.map((b) => b.props["aria-label"]),
      HIGHLIGHT_COLORS.map((c) => t("filterSwatchAria", t(c.labelKey))),
    )

    // Clicking a swatch selects it; clicking the active swatch toggles back to null
    ;(initialButtons[2].props.onClick as () => void)()
    assert.equal(activeColor, "#5fb236")

    const activeTree = HighlightColorPicker({
      className: "pdf-js-swatch-group",
      label: t("filterAnnotationsByColorAria"),
      selectedColor: activeColor,
      getSwatchLabel: (colorName) => t("filterSwatchAria", colorName),
      onSelect: handleSelect,
    }) as AnyVNode
    const activeButtons = collectVNodes(activeTree).filter((n) => n.type === "button")
    assert.deepEqual(
      activeButtons.map((b) => b.props["aria-pressed"]),
      [false, false, true, false, false],
    )
    assert.equal(activeButtons[2].props.className, "pdf-js-swatch is-selected")

    ;(activeButtons[2].props.onClick as () => void)()
    assert.equal(activeColor, null)
  } finally {
    languagePref.value = prevLang
  }
})

test("NotionNoteEditor renders HighlightColorPicker instead of unstyled .ann-filter-dot buttons", () => {
  const source = readFileSync(new URL("../src/components/NotionNoteEditor.tsx", import.meta.url), "utf8")

  assert.match(source, /import\s+\{\s*HighlightColorPicker\s*\}\s+from\s+"\.\/a11y\/HighlightColorPicker"/)
  assert.match(source, /import\s+"\.\/annotations\.css"/)
  assert.doesNotMatch(source, /\bHIGHLIGHT_COLORS\b/)
  assert.doesNotMatch(source, /\bann-filter-dots?\b/)

  const pickers = [...source.matchAll(/<HighlightColorPicker[\s\S]*?\/>/g)].map((m) => m[0])
  const filterPicker = pickers.find((block) => block.includes('label={t("filterAnnotationsByColorAria")}'))
  assert.ok(filterPicker, "Expected NotionNoteEditor to render filter <HighlightColorPicker />")
  assert.match(filterPicker, /\bclassName="pdf-js-swatch-group"/)
  assert.match(filterPicker, /\blabel=\{t\("filterAnnotationsByColorAria"\)\}/)
  assert.match(filterPicker, /\bselectedColor=\{annColorFilter\}/)
  assert.match(filterPicker, /\bgetSwatchLabel=\{\(colorName\)\s*=>\s*t\("filterSwatchAria",\s*colorName\)\}/)
})

test("SettingRow renders <label htmlFor> when htmlFor is provided and <div> otherwise", () => {
  const withLabel = SettingRow({
    title: "Max Cache Limit",
    description: "Leave empty for unlimited.",
    htmlFor: "storage-max-cache-gb",
    children: null,
  }) as AnyVNode

  const labelNodes = collectVNodes(withLabel).filter((n) => n.type === "label")
  assert.equal(labelNodes.length, 1)
  assert.equal(labelNodes[0].props.htmlFor, "storage-max-cache-gb")
  assert.equal(labelNodes[0].props.className, "s-row-title")
  assert.equal(labelNodes[0].props.children, "Max Cache Limit")

  const withoutLabel = SettingRow({
    title: "Cache Policy",
    children: null,
  }) as AnyVNode

  assert.equal(collectVNodes(withoutLabel).filter((n) => n.type === "label").length, 0)
  const titleDivs = collectVNodes(withoutLabel).filter(
    (n) => n.type === "div" && n.props.className === "s-row-title",
  )
  assert.equal(titleDivs.length, 1)
  assert.equal(titleDivs[0].props.children, "Cache Policy")
})

test("StatusPill is non-live by default and emits role, aria-live, and aria-atomic when live is set", () => {
  const staticPill = StatusPill({
    tone: "ok",
    dot: true,
    children: "Connected",
  }) as AnyVNode

  assert.equal(staticPill.type, "span")
  assert.equal(staticPill.props.className, "s-pill ok")
  assert.equal(staticPill.props.role, undefined)
  assert.equal(staticPill.props["aria-live"], undefined)
  assert.equal(staticPill.props["aria-atomic"], undefined)

  const politePill = StatusPill({
    tone: "ok",
    live: "polite",
    children: "Saved",
  }) as AnyVNode

  assert.equal(politePill.props.role, "status")
  assert.equal(politePill.props["aria-live"], "polite")
  assert.equal(politePill.props["aria-atomic"], "true")

  const assertivePill = StatusPill({
    tone: "danger",
    live: "assertive",
    children: "Connection failed",
  }) as AnyVNode

  assert.equal(assertivePill.props.role, "alert")
  assert.equal(assertivePill.props["aria-live"], "assertive")
  assert.equal(assertivePill.props["aria-atomic"], "true")
})

test("PdfView loading states render PdfStageSkeleton with status/polite semantics and errors render alert", () => {
  const source = readFileSync(new URL("../src/components/PdfView.tsx", import.meta.url), "utf8")
  const skeletonTags = [...source.matchAll(/<PdfStageSkeleton\b[^>]*\/>/g)].map((m) => m[0])
  assert.equal(skeletonTags.length, 3)
  for (const tag of skeletonTags) {
    assert.ok(tag.includes('t("openingPdf")'))
  }

  const inlineTags = [...source.matchAll(/<div\s+className="pdf-status-inline"[^>]*>[\s\S]*?<\/div>/g)].map((m) => m[0])
  assert.equal(inlineTags.length, 1)
  assert.ok(inlineTags[0].includes("{message}"))
  assert.match(inlineTags[0], /\brole="alert"/)
})

test("AccountSection announces Postgres save/test results via announcePolite without double-live StatusPill", () => {
  const source = readFileSync(new URL("../src/components/settings/AccountSection.tsx", import.meta.url), "utf8")
  const announceCalls = source.match(/\bannouncePolite\(/g) ?? []
  assert.ok(announceCalls.length >= 2, "Expected announcePolite calls in savePg and testPg")

  const pgPillMatch = source.match(/\{pgTestMsg \? <StatusPill([^>]*)>\{pgTestMsg\}<\/StatusPill> : null\}/)
  assert.ok(pgPillMatch, "Expected conditional pgTestMsg StatusPill")
  assert.doesNotMatch(pgPillMatch[1], /\blive=/)
})

class TestMiniNode {
  nodeType: number
  parentNode: TestMiniElement | null = null
  childNodes: TestMiniNode[] = []
  constructor(nodeType: number) {
    this.nodeType = nodeType
  }
  get firstChild(): TestMiniNode | null {
    return this.childNodes[0] ?? null
  }
  get nextSibling(): TestMiniNode | null {
    if (!this.parentNode) return null
    const idx = this.parentNode.childNodes.indexOf(this)
    return idx >= 0 ? (this.parentNode.childNodes[idx + 1] ?? null) : null
  }
}

class TestMiniText extends TestMiniNode {
  data: string
  constructor(data: string) {
    super(3)
    this.data = data
  }
}

class TestMiniElement extends TestMiniNode {
  localName: string
  attrs = new Map<string, string>()
  tabIndex = -1
  className = ""
  constructor(tag: string) {
    super(1)
    this.localName = tag.toLowerCase()
  }
  get tagName(): string {
    return this.localName.toUpperCase()
  }
  get children(): TestMiniElement[] {
    return this.childNodes.filter((n): n is TestMiniElement => n instanceof TestMiniElement)
  }
  appendChild<T extends TestMiniNode>(node: T): T {
    if (node.parentNode) node.parentNode.removeChild(node)
    node.parentNode = this
    this.childNodes.push(node)
    return node
  }
  insertBefore<T extends TestMiniNode>(node: T, ref: TestMiniNode | null): T {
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
  removeChild<T extends TestMiniNode>(node: T): T {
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
  addEventListener(): void {}
  removeEventListener(): void {}
}

function findMiniElements(root: TestMiniElement, tag: string, out: TestMiniElement[] = []): TestMiniElement[] {
  for (const child of root.children) {
    if (child.localName === tag) out.push(child)
    findMiniElements(child, tag, out)
  }
  return out
}

function withTestMiniDocument<T>(fn: (root: TestMiniElement) => T): T {
  const prevDoc = (globalThis as Record<string, unknown>).document
  ;(globalThis as Record<string, unknown>).document = {
    createElement: (tag: string) => new TestMiniElement(tag),
    createElementNS: (_ns: string, tag: string) => new TestMiniElement(tag),
    createTextNode: (text: string) => new TestMiniText(text),
  }
  const root = new TestMiniElement("div")
  try {
    return fn(root)
  } finally {
    render(null, root as unknown as Element)
    ;(globalThis as Record<string, unknown>).document = prevDoc
  }
}

test("CopyField sets tabIndex=0, role=region, and aria-label on code for custom and default labels", () => {
  const prevLang = languagePref.value
  try {
    languagePref.value = "en"
    withTestMiniDocument((root) => {
      render(h(CopyField, { value: "javascript:void(0)", codeLabel: "Browser One-Click Bookmarklet" }), root as unknown as Element)
      const codes = findMiniElements(root, "code")
      assert.equal(codes.length, 1)
      assert.equal(codes[0].tabIndex, 0)
      assert.equal(codes[0].getAttribute("role"), "region")
      assert.equal(codes[0].getAttribute("aria-label"), "Browser One-Click Bookmarklet")

      const buttons = findMiniElements(root, "button")
      assert.equal(buttons.length, 1)
      assert.equal(buttons[0].getAttribute("aria-label"), "Copy")
    })

    withTestMiniDocument((root) => {
      render(h(CopyField, { value: "export PATH=\"$HOME/.local/bin:$PATH\"" }), root as unknown as Element)
      const codes = findMiniElements(root, "code")
      assert.equal(codes.length, 1)
      assert.equal(codes[0].tabIndex, 0)
      assert.equal(codes[0].getAttribute("role"), "region")
      assert.equal(codes[0].getAttribute("aria-label"), "Code snippet")
    })

    languagePref.value = "zh-Hans"
    withTestMiniDocument((root) => {
      render(h(CopyField, { value: "/Users/test/Quillore" }), root as unknown as Element)
      const codes = findMiniElements(root, "code")
      assert.equal(codes.length, 1)
      assert.equal(codes[0].tabIndex, 0)
      assert.equal(codes[0].getAttribute("role"), "region")
      assert.equal(codes[0].getAttribute("aria-label"), "代码片段")
    })
  } finally {
    languagePref.value = prevLang
  }
})

test("All new accessibility i18n keys resolve to non-empty localized strings in en and zh", () => {
  const prevLang = languagePref.value
  const keys = [
    "deskSearchLabel",
    "commandPaletteSearchLabel",
    "findInPdfLabel",
    "goToPageLabel",
    "attachLinkUrlLabel",
    "attachLinkTitleLabel",
    "attachRenameLabel",
    "markdownNoteEditorLabel",
    "formattingToolbarAria",
    "highlightColorPickerAria",
    "resizeInspector",
    "resizeCompanion",
    "copyTitleAria",
    "codeSnippet",
    "cliPathCommandLabel",
    "skipToMainContent",
  ] as const

  try {
    languagePref.value = "en"
    for (const key of keys) {
      const value = t(key)
      assert.ok(value.trim().length > 0, `Expected non-empty en label for ${key}`)
    }
    languagePref.value = "zh-Hans"
    for (const key of keys) {
      const value = t(key)
      assert.ok(value.trim().length > 0, `Expected non-empty zh label for ${key}`)
    }
  } finally {
    languagePref.value = prevLang
  }
})

function collectSourceFiles(dir: string, out: string[] = []): string[] {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const fullPath = join(dir, entry.name)
    if (entry.isDirectory()) {
      collectSourceFiles(fullPath, out)
    } else if (entry.isFile() && /\.(ts|tsx)$/.test(entry.name)) {
      out.push(fullPath)
    }
  }
  return out
}

test("NotionNoteEditor uses AnchoredPopover for #notion-outline-menu without local window mousedown listener", () => {
  const source = readFileSync(new URL("../src/components/NotionNoteEditor.tsx", import.meta.url), "utf8")

  assert.match(source, /import\s+\{\s*AnchoredPopover\s*\}\s+from\s+"\.\/AnchoredPopover"/)
  const popoverMatch = source.match(/<AnchoredPopover[\s\S]*?id="notion-outline-menu"[\s\S]*?>/)
  assert.ok(popoverMatch, "Expected #notion-outline-menu to render via <AnchoredPopover>")
  assert.match(popoverMatch[0], /\banchorRef=\{outlineTriggerRef\}/)
  assert.match(popoverMatch[0], /\bside="bottom"/)
  assert.match(popoverMatch[0], /\balign="end"/)
  assert.match(popoverMatch[0], /\boffset=\{6\}/)
  assert.match(popoverMatch[0], /\brole="menu"/)
  assert.match(popoverMatch[0], /\bariaLabel=\{t\("noteOutline"\)\}/)
  assert.doesNotMatch(
    source,
    /window\.addEventListener\(\s*["']mousedown["']/,
    "NotionNoteEditor should rely on AnchoredPopover instead of a local window mousedown listener",
  )
})

test("No raw Radix IconButton usage exists outside AccessibleIconButton.tsx", () => {
  const srcRoot = resolve(import.meta.dirname, "../src")
  const allowedRelPath = "components/a11y/AccessibleIconButton.tsx"
  const violations: string[] = []

  for (const filePath of collectSourceFiles(srcRoot)) {
    const relPath = relative(srcRoot, filePath).replaceAll("\\", "/")
    if (relPath === allowedRelPath) continue
    const content = readFileSync(filePath, "utf8")
    if (/<IconButton\b/.test(content)) {
      violations.push(`${relPath}: contains raw <IconButton> JSX tag`)
    }
    if (/import\s*\{[^}]*\bIconButton\b[^}]*\}\s*from\s*["']@radix-ui\/themes["']/.test(content)) {
      violations.push(`${relPath}: imports raw IconButton from @radix-ui/themes`)
    }
  }

  assert.deepEqual(violations, [], `Found raw IconButton usage outside ${allowedRelPath}:\n${violations.join("\n")}`)
})

test("NotionNoteEditor contains no inline isZh UI string ternaries and all note i18n keys resolve in en and zh", () => {
  const source = readFileSync(new URL("../src/components/NotionNoteEditor.tsx", import.meta.url), "utf8")
  const ternaries = [...source.matchAll(/\bisZh\s*\?([^\n;]+)/g)]
  const disallowed = ternaries
    .map((match) => match[0].trim())
    .filter((expr) => !/^isZh\s*\?\s*\d+\s*:\s*\d+/.test(expr))

  assert.deepEqual(
    disallowed,
    [],
    `Found inline isZh UI string ternaries in NotionNoteEditor.tsx:\n${disallowed.join("\n")}`,
  )

  const prevLang = languagePref.value
  const noteKeys = [
    "noteOutline",
    "noteTableOfContents",
    "noteUntitledPlaceholder",
    "noteBodyPlaceholder",
    "notePlaceholderBold",
    "notePlaceholderItalic",
    "notePlaceholderStrikethrough",
    "notePlaceholderStrikeShort",
    "noteQuotedToast",
    "noteQuoteToNote",
    "noteSlashHeader",
    "noteSlashListboxAria",
    "noteWikiHeader",
    "noteWikiListboxAria",
    "noteWikiEmpty",
    "noteToolbarCode",
    "noteToolbarTable",
    "noteToolbarTableSnippet",
    "noteSlashTableSnippet",
    "noteReadingTemplate",
    "noteEmptyTitle",
    "noteEmptyDesc",
    "noteEmptyStartWriting",
    "noteEmptyInsertTemplate",
    "noteAnnotationsCount",
    "noteAnnotationsCountFiltered",
    "noteAnnotationsFooterHint",
    "noteStatsWords",
    "noteStatsWordsMinutes",
    "noteEditorFooterHint",
    "noteSlashH1Title",
    "noteSlashH1Desc",
    "noteSlashPageTitle",
    "noteSlashPageDesc",
  ] as const

  try {
    languagePref.value = "en"
    for (const key of noteKeys) {
      assert.ok(t(key, 1, 2).trim().length > 0, `Expected non-empty en string for ${key}`)
    }
    languagePref.value = "zh-Hans"
    for (const key of noteKeys) {
      assert.ok(t(key, 1, 2).trim().length > 0, `Expected non-empty zh string for ${key}`)
    }
  } finally {
    languagePref.value = prevLang
  }
})

type FakeListener = (event: unknown) => void

class FakeClassList {
  private set = new Set<string>()
  add(name: string): void {
    this.set.add(name)
  }
  remove(name: string): void {
    this.set.delete(name)
  }
  contains(name: string): boolean {
    return this.set.has(name)
  }
}

class FakeStyle {
  private props = new Map<string, string>()
  cursor = ""
  setCalls: Array<{ name: string; value: string }> = []
  setProperty(name: string, value: string): void {
    this.props.set(name, value)
    this.setCalls.push({ name, value })
  }
  getPropertyValue(name: string): string {
    return this.props.get(name) ?? ""
  }
  removeProperty(name: string): void {
    this.props.delete(name)
  }
}

class FakeTarget {
  classList = new FakeClassList()
  style = new FakeStyle()
  capturedPointers = new Set<number>()
  captureCalls: number[] = []
  releaseCalls: number[] = []
  throwOnCapture = false
  listeners = new Map<string, Set<FakeListener>>()

  addEventListener(type: string, fn: FakeListener): void {
    const bucket = this.listeners.get(type) ?? new Set<FakeListener>()
    bucket.add(fn)
    this.listeners.set(type, bucket)
  }
  removeEventListener(type: string, fn: FakeListener): void {
    this.listeners.get(type)?.delete(fn)
  }
  dispatch(type: string, event: unknown = {}): void {
    for (const fn of [...(this.listeners.get(type) ?? [])]) {
      fn(event)
    }
  }
  listenerCount(type: string): number {
    return this.listeners.get(type)?.size ?? 0
  }
  setPointerCapture(pointerId: number): void {
    this.captureCalls.push(pointerId)
    if (this.throwOnCapture) throw new Error("synthetic capture error")
    this.capturedPointers.add(pointerId)
  }
  hasPointerCapture(pointerId: number): boolean {
    return this.capturedPointers.has(pointerId)
  }
  releasePointerCapture(pointerId: number): void {
    this.releaseCalls.push(pointerId)
    this.capturedPointers.delete(pointerId)
  }
}

function withPaneResizeTestEnv<T>(
  fn: (env: {
    root: TestMiniElement
    win: FakeTarget
    bodyStyle: FakeStyle
    flushRaf: () => number
    pendingRafCount: () => number
    cancelledRafIds: number[]
  }) => T,
): T {
  const prevWindow = (globalThis as Record<string, unknown>).window
  const prevDocument = (globalThis as Record<string, unknown>).document
  const win = new FakeTarget()
  const bodyStyle = new FakeStyle()
  let nextRafId = 1
  const rafQueue = new Map<number, () => void>()
  const cancelledRafIds: number[] = []

  const fakeWindow = {
    localStorage: {
      getItem: () => null,
      setItem: () => undefined,
    },
    addEventListener: (type: string, fn: FakeListener) => win.addEventListener(type, fn),
    removeEventListener: (type: string, fn: FakeListener) => win.removeEventListener(type, fn),
    requestAnimationFrame: (cb: () => void) => {
      const id = nextRafId++
      rafQueue.set(id, cb)
      return id
    },
    cancelAnimationFrame: (id: number) => {
      if (rafQueue.delete(id)) {
        cancelledRafIds.push(id)
      }
    },
  }

  Object.defineProperty(globalThis, "window", {
    configurable: true,
    value: fakeWindow,
  })
  ;(globalThis as Record<string, unknown>).document = {
    body: { style: bodyStyle },
    createElement: (tag: string) => new TestMiniElement(tag),
    createElementNS: (_ns: string, tag: string) => new TestMiniElement(tag),
    createTextNode: (text: string) => new TestMiniText(text),
  }

  const root = new TestMiniElement("div")
  try {
    return fn({
      root,
      win,
      bodyStyle,
      flushRaf: () => {
        const entries = [...rafQueue.entries()]
        rafQueue.clear()
        for (const [, cb] of entries) cb()
        return entries.length
      },
      pendingRafCount: () => rafQueue.size,
      cancelledRafIds,
    })
  } finally {
    render(null, root as unknown as Element)
    Object.defineProperty(globalThis, "window", {
      configurable: true,
      value: prevWindow,
    })
    ;(globalThis as Record<string, unknown>).document = prevDocument
  }
}

function makePointerEvent(overrides: Partial<{
  button: number
  clientX: number
  pointerId: number
  currentTarget: unknown
  preventDefault: () => void
}> = {}): PointerEvent {
  return {
    button: 0,
    clientX: 400,
    pointerId: 1,
    currentTarget: null,
    preventDefault: () => undefined,
    ...overrides,
  } as unknown as PointerEvent
}

test("usePaneResizeDrag batches previews with rAF and commits once on pointerup", () => {
  withPaneResizeTestEnv(({ root, win, bodyStyle, flushRaf, pendingRafCount }) => {
    const container = new FakeTarget()
    container.style.setProperty("--companion-w", "480px")
    const resizer = new FakeTarget()
    const committed: number[] = []
    let dragHandler: ((event: PointerEvent) => void) | null = null

    function Harness() {
      const { onPointerDown } = usePaneResizeDrag({
        containerRef: { current: container as unknown as HTMLElement },
        cssVar: "--companion-w",
        initDrag: () => ({ initialValue: 480, state: undefined }),
        computeValue: (moveEvent, { startX, initialValue }) => initialValue + (startX - moveEvent.clientX),
        formatValue: (v) => `${v}px`,
        onCommit: (v) => committed.push(v),
      })
      dragHandler = onPointerDown
      return h("div", null)
    }

    render(h(Harness, null), root as unknown as Element)
    assert.ok(dragHandler)

    let prevented = false
    dragHandler!(
      makePointerEvent({
        clientX: 500,
        pointerId: 7,
        currentTarget: resizer,
        preventDefault: () => {
          prevented = true
        },
      }),
    )

    assert.equal(prevented, true)
    assert.deepEqual(resizer.captureCalls, [7])
    assert.equal(container.classList.contains("resizing"), true)
    assert.equal(resizer.classList.contains("active"), true)
    assert.equal(bodyStyle.cursor, "col-resize")

    container.style.setCalls = []
    win.dispatch("pointermove", makePointerEvent({ clientX: 480, pointerId: 7 }))
    win.dispatch("pointermove", makePointerEvent({ clientX: 460, pointerId: 7 }))
    win.dispatch("pointermove", makePointerEvent({ clientX: 440, pointerId: 7 }))

    // Multiple pointermove events coalesce into one pending animation frame with zero commits during drag.
    assert.equal(pendingRafCount(), 1)
    assert.equal(container.style.setCalls.length, 0)
    assert.deepEqual(committed, [])

    assert.equal(flushRaf(), 1)
    assert.deepEqual(container.style.setCalls, [{ name: "--companion-w", value: "540px" }])
    assert.equal(container.style.getPropertyValue("--companion-w"), "540px")
    assert.deepEqual(committed, [])

    // Another move without flushing rAF, then pointerup commits final value once and cleans up.
    win.dispatch("pointermove", makePointerEvent({ clientX: 420, pointerId: 7 }))
    assert.equal(pendingRafCount(), 1)
    win.dispatch("pointerup", makePointerEvent({ clientX: 420, pointerId: 7 }))

    assert.deepEqual(committed, [560])
    assert.equal(container.style.getPropertyValue("--companion-w"), "560px")
    assert.equal(pendingRafCount(), 0)
    assert.equal(container.classList.contains("resizing"), false)
    assert.equal(resizer.classList.contains("active"), false)
    assert.equal(bodyStyle.cursor, "")
    assert.deepEqual(resizer.releaseCalls, [7])
    assert.equal(win.listenerCount("pointermove"), 0)
    assert.equal(win.listenerCount("pointerup"), 0)
    assert.equal(win.listenerCount("pointercancel"), 0)
    assert.equal(win.listenerCount("blur"), 0)
    assert.equal(win.listenerCount("keydown"), 0)
    assert.equal(resizer.listenerCount("lostpointercapture"), 0)
  })
})

test("usePaneResizeDrag skips onCommit on pointerup without movement and ignores non-primary buttons", () => {
  withPaneResizeTestEnv(({ root, win, bodyStyle }) => {
    const container = new FakeTarget()
    container.style.setProperty("--sidebar-w", "256px")
    const resizer = new FakeTarget()
    const committed: number[] = []
    let dragHandler: ((event: PointerEvent) => void) | null = null

    function Harness() {
      const { onPointerDown } = usePaneResizeDrag({
        containerRef: { current: container as unknown as HTMLElement },
        cssVar: "--sidebar-w",
        initDrag: () => ({ initialValue: 256, state: undefined }),
        computeValue: (moveEvent, { startX, initialValue }) => initialValue + (moveEvent.clientX - startX),
        formatValue: (v) => `${v}px`,
        onCommit: (v) => committed.push(v),
      })
      dragHandler = onPointerDown
      return h("div", null)
    }

    render(h(Harness, null), root as unknown as Element)

    // Non-primary mouse button is ignored.
    dragHandler!(makePointerEvent({ button: 2, currentTarget: resizer }))
    assert.equal(container.classList.contains("resizing"), false)
    assert.equal(win.listenerCount("pointermove"), 0)

    // Primary button down then up without move does not commit.
    resizer.throwOnCapture = true
    dragHandler!(makePointerEvent({ button: 0, clientX: 256, pointerId: 3, currentTarget: resizer }))
    assert.equal(container.classList.contains("resizing"), true)
    assert.equal(bodyStyle.cursor, "col-resize")
    win.dispatch("pointerup", makePointerEvent({ clientX: 256, pointerId: 3 }))
    assert.deepEqual(committed, [])
    assert.equal(container.classList.contains("resizing"), false)
    assert.equal(bodyStyle.cursor, "")
  })
})

test("usePaneResizeDrag rolls back CSS value without committing on Escape, blur, pointercancel, lostpointercapture, and unmount", () => {
  const scenarios = ["escape", "blur", "pointercancel", "lostpointercapture", "unmount"] as const

  for (const scenario of scenarios) {
    withPaneResizeTestEnv(({ root, win, bodyStyle, flushRaf, pendingRafCount, cancelledRafIds }) => {
      const container = new FakeTarget()
      container.style.setProperty("--desk-inspector-w", "50%")
      const resizer = new FakeTarget()
      const committed: number[] = []
      let dragHandler: ((event: PointerEvent) => void) | null = null

      function Harness() {
        const { onPointerDown } = usePaneResizeDrag({
          containerRef: { current: container as unknown as HTMLElement },
          cssVar: "--desk-inspector-w",
          initDrag: () => ({ initialValue: 0.5, state: undefined }),
          computeValue: (moveEvent, { startX, initialValue }) => initialValue + (startX - moveEvent.clientX) / 1000,
          formatValue: (ratio) => `${Math.round(ratio * 1000) / 10}%`,
          onCommit: (v) => committed.push(v),
        })
        dragHandler = onPointerDown
        return h("div", null)
      }

      render(h(Harness, null), root as unknown as Element)
      dragHandler!(makePointerEvent({ clientX: 500, pointerId: 9, currentTarget: resizer }))
      win.dispatch("pointermove", makePointerEvent({ clientX: 400, pointerId: 9 }))
      flushRaf()
      assert.equal(container.style.getPropertyValue("--desk-inspector-w"), "60%")

      // Queue another pending rAF to verify it gets cancelled on abort.
      win.dispatch("pointermove", makePointerEvent({ clientX: 350, pointerId: 9 }))
      assert.equal(pendingRafCount(), 1)

      if (scenario === "escape") {
        let prevented = false
        let stopped = false
        win.dispatch("keydown", {
          key: "Escape",
          preventDefault: () => {
            prevented = true
          },
          stopPropagation: () => {
            stopped = true
          },
        })
        assert.equal(prevented, true)
        assert.equal(stopped, true)
      } else if (scenario === "blur") {
        win.dispatch("blur", {})
      } else if (scenario === "pointercancel") {
        win.dispatch("pointercancel", makePointerEvent({ pointerId: 9 }))
      } else if (scenario === "lostpointercapture") {
        resizer.dispatch("lostpointercapture", makePointerEvent({ pointerId: 9 }))
      } else {
        render(null, root as unknown as Element)
      }

      assert.deepEqual(committed, [], `Expected no commit on ${scenario}`)
      assert.equal(
        container.style.getPropertyValue("--desk-inspector-w"),
        "50%",
        `Expected CSS custom property rollback on ${scenario}`,
      )
      assert.equal(pendingRafCount(), 0, `Expected pending rAF cancelled on ${scenario}`)
      assert.ok(cancelledRafIds.length >= 1, `Expected cancelAnimationFrame called on ${scenario}`)
      assert.equal(container.classList.contains("resizing"), false, `Expected resizing class removed on ${scenario}`)
      assert.equal(resizer.classList.contains("active"), false, `Expected active class removed on ${scenario}`)
      assert.equal(bodyStyle.cursor, "", `Expected cursor cleared on ${scenario}`)
      assert.equal(win.listenerCount("pointermove"), 0, `Expected pointermove detached on ${scenario}`)
      assert.equal(win.listenerCount("pointerup"), 0, `Expected pointerup detached on ${scenario}`)
      assert.equal(win.listenerCount("pointercancel"), 0, `Expected pointercancel detached on ${scenario}`)
      assert.equal(win.listenerCount("blur"), 0, `Expected blur detached on ${scenario}`)
      assert.equal(win.listenerCount("keydown"), 0, `Expected keydown detached on ${scenario}`)
      assert.equal(resizer.listenerCount("lostpointercapture"), 0, `Expected lostpointercapture detached on ${scenario}`)
    })
  }
})

test("SkipLink renders localized anchor href/labels and focuses #main-content without mutating location.hash", () => {
  const prevLang = languagePref.value
  const prevDoc = (globalThis as Record<string, unknown>).document
  const prevLocation = (globalThis as Record<string, unknown>).location

  try {
    assert.equal(MAIN_CONTENT_ID, "main-content")

    languagePref.value = "en"
    const enVNode = SkipLink({}) as AnyVNode
    assert.equal(enVNode.type, "a")
    assert.equal(enVNode.props.className, "skip-link")
    assert.equal(enVNode.props.href, "#main-content")
    assert.equal(enVNode.props.children, "Skip to main content")

    languagePref.value = "zh-Hans"
    const zhVNode = SkipLink({}) as AnyVNode
    assert.equal(zhVNode.type, "a")
    assert.equal(zhVNode.props.href, "#main-content")
    assert.equal(zhVNode.props.children, "跳至主要内容")

    const customVNode = SkipLink({ targetId: "custom-main", label: "Jump to content" }) as AnyVNode
    assert.equal(customVNode.props.href, "#custom-main")
    assert.equal(customVNode.props.children, "Jump to content")

    let focusCount = 0
    const mockTarget = {
      focus: () => {
        focusCount += 1
      },
    }
    const mockLocation = { hash: "" }
    ;(globalThis as Record<string, unknown>).location = mockLocation
    ;(globalThis as Record<string, unknown>).document = {
      getElementById: (id: string) => (id === "main-content" ? mockTarget : null),
    }

    let prevented = false
    const onClick = enVNode.props.onClick as (event: { preventDefault: () => void }) => void
    onClick({
      preventDefault: () => {
        prevented = true
      },
    })

    assert.equal(prevented, true)
    assert.equal(focusCount, 1)
    assert.equal(mockLocation.hash, "")

    // Clicking when target element is absent (e.g., boot skeleton) must not throw.
    let customPrevented = false
    const onCustomClick = customVNode.props.onClick as (event: { preventDefault: () => void }) => void
    onCustomClick({
      preventDefault: () => {
        customPrevented = true
      },
    })
    assert.equal(customPrevented, true)
    assert.equal(focusCount, 1)
    assert.equal(mockLocation.hash, "")
  } finally {
    languagePref.value = prevLang
    ;(globalThis as Record<string, unknown>).document = prevDoc
    ;(globalThis as Record<string, unknown>).location = prevLocation
  }
})

test("computePaneResizerStepValue steps narrower/wider and respects invertHorizontal, largeStep, and bounds", () => {
  const sidebar = { value: 256, min: 200, max: 380, step: 16, largeStep: 64, invertHorizontal: false }
  assert.equal(computePaneResizerStepValue({ ...sidebar, direction: "wider" }), 272)
  assert.equal(computePaneResizerStepValue({ ...sidebar, direction: "narrower" }), 240)
  assert.equal(computePaneResizerStepValue({ ...sidebar, direction: "wider", large: true }), 320)
  assert.equal(computePaneResizerStepValue({ ...sidebar, direction: "narrower", large: true }), 200)

  const inspector = { value: 50, min: 28, max: 68, step: 2, largeStep: 8, invertHorizontal: true }
  assert.equal(computePaneResizerStepValue({ ...inspector, direction: "wider" }), 52)
  assert.equal(computePaneResizerStepValue({ ...inspector, direction: "narrower" }), 48)
  assert.equal(computePaneResizerStepValue({ ...inspector, value: 66, direction: "wider", large: true }), 68)
  assert.equal(computePaneResizerStepValue({ ...inspector, value: 30, direction: "narrower", large: true }), 28)
})

test("usePaneResizeDrag fires onClickWithoutDrag below threshold and ignores it on drag or cancel", () => {
  withPaneResizeTestEnv(({ root, win, flushRaf }) => {
    const container = new FakeTarget()
    container.style.setProperty("--sidebar-w", "256px")
    const resizer = new FakeTarget()
    const committed: number[] = []
    let clickCount = 0
    let dragHandler: ((event: PointerEvent) => void) | null = null

    function Harness() {
      const { onPointerDown } = usePaneResizeDrag({
        containerRef: { current: container as unknown as HTMLElement },
        cssVar: "--sidebar-w",
        initDrag: () => ({ initialValue: 256, state: undefined }),
        computeValue: (moveEvent, { startX, initialValue }) => initialValue + (moveEvent.clientX - startX),
        formatValue: (v) => `${v}px`,
        onCommit: (v) => committed.push(v),
        onClickWithoutDrag: () => {
          clickCount += 1
        },
      })
      dragHandler = onPointerDown
      return h("div", null)
    }

    render(h(Harness, null), root as unknown as Element)

    // Sub-threshold jitter (3px < 4px default) counts as click, not drag.
    dragHandler!(makePointerEvent({ button: 0, clientX: 256, pointerId: 1, currentTarget: resizer }))
    win.dispatch("pointermove", makePointerEvent({ clientX: 259, pointerId: 1 }))
    win.dispatch("pointerup", makePointerEvent({ clientX: 259, pointerId: 1 }))
    assert.deepEqual(committed, [])
    assert.equal(clickCount, 1)

    // Movement >= 4px starts drag and does NOT call onClickWithoutDrag.
    dragHandler!(makePointerEvent({ button: 0, clientX: 256, pointerId: 2, currentTarget: resizer }))
    win.dispatch("pointermove", makePointerEvent({ clientX: 264, pointerId: 2 }))
    flushRaf()
    win.dispatch("pointerup", makePointerEvent({ clientX: 264, pointerId: 2 }))
    assert.deepEqual(committed, [264])
    assert.equal(clickCount, 1)

    // Cancelled gesture does NOT call onClickWithoutDrag.
    dragHandler!(makePointerEvent({ button: 0, clientX: 264, pointerId: 3, currentTarget: resizer }))
    win.dispatch("pointercancel", makePointerEvent({ pointerId: 3 }))
    win.dispatch("pointerup", makePointerEvent({ clientX: 264, pointerId: 3 }))
    assert.equal(clickCount, 1)
  })
})

