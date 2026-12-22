import assert from "node:assert/strict"
import test from "node:test"
import type { VNode } from "preact"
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
const { SettingRow } = await import("../src/components/settings/SettingsPrimitives.tsx")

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
