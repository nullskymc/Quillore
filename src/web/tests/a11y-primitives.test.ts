import assert from "node:assert/strict"
import test from "node:test"
import type { VNode } from "preact"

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
