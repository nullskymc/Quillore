import assert from "node:assert/strict"
import { readdirSync, readFileSync } from "node:fs"
import { join, relative, resolve } from "node:path"
import test from "node:test"
import { h, render, type VNode } from "preact"
import { resolveCopyableHeadingAttrs } from "../src/components/a11y/copyable-heading.ts"
import { clampPaneValue, computePaneResizerKeyAction } from "../src/components/a11y/pane-resizer-math.ts"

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
const { ToolbarActionButton } = await import("../src/components/a11y/ToolbarActionButton.tsx")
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

test("PdfView inline status containers expose status/polite for loading and alert for errors", () => {
  const source = readFileSync(new URL("../src/components/PdfView.tsx", import.meta.url), "utf8")
  const inlineTags = [...source.matchAll(/<div\s+className="pdf-status-inline"[^>]*>[\s\S]*?<\/div>/g)].map((m) => m[0])

  assert.equal(inlineTags.length, 4)

  const loadingTags = inlineTags.filter((tag) => tag.includes('t("openingPdf")'))
  assert.equal(loadingTags.length, 3)
  for (const tag of loadingTags) {
    assert.match(tag, /\brole="status"/)
    assert.match(tag, /\baria-live="polite"/)
  }

  const errorTags = inlineTags.filter((tag) => tag.includes("{message}"))
  assert.equal(errorTags.length, 1)
  assert.match(errorTags[0], /\brole="alert"/)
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
