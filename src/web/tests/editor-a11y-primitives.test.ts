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
      setTimeout: globalThis.setTimeout.bind(globalThis),
      clearTimeout: globalThis.clearTimeout.bind(globalThis),
    },
  })
}

const { languagePref, t } = await import("../src/i18n.ts")
const { resolveToolbarAccessibleName, ToolbarActionButton } = await import(
  "../src/components/a11y/ToolbarActionButton.tsx"
)
const { buildEditorContentAttributes } = await import("../src/components/a11y/editor-combobox.ts")
const { deriveCheckboxAriaLabel, shouldCheckboxIgnoreEvent } = await import("../src/components/a11y/checkbox-a11y.ts")
const { addDescribedById, createHoverFocusTooltipController, removeDescribedById } = await import(
  "../src/components/a11y/useHoverFocusTooltip.ts"
)

type AnyVNode = VNode<Record<string, unknown>>

test("ToolbarActionButton preserves visible text labels (H1, H2, H3, 1., page link) in en and zh", () => {
  const prevLang = languagePref.value
  try {
    for (const lang of ["en", "zh-Hans"] as const) {
      languagePref.value = lang

      const h1 = ToolbarActionButton({ label: t("fmtHeading1"), children: "H1" }) as AnyVNode
      const h2 = ToolbarActionButton({ label: t("fmtHeading2"), children: "H2" }) as AnyVNode
      const h3 = ToolbarActionButton({ label: t("fmtHeading3"), children: "H3" }) as AnyVNode
      const ol = ToolbarActionButton({ label: t("fmtNumberedList"), children: "1." }) as AnyVNode
      const page = ToolbarActionButton({
        label: t("fmtInsertPageLink", 3),
        children: ["↗ p.", 3],
      }) as AnyVNode
      const bullet = ToolbarActionButton({ label: t("fmtBulletList"), children: "•" }) as AnyVNode
      const math = ToolbarActionButton({ label: t("fmtMathBlock"), children: "Σ" }) as AnyVNode

      assert.ok(String(h1.props["aria-label"]).includes("H1"), `Expected H1 in ${lang} aria-label`)
      assert.ok(String(h2.props["aria-label"]).includes("H2"), `Expected H2 in ${lang} aria-label`)
      assert.ok(String(h3.props["aria-label"]).includes("H3"), `Expected H3 in ${lang} aria-label`)
      assert.ok(String(ol.props["aria-label"]).includes("1."), `Expected 1. in ${lang} aria-label`)
      assert.ok(String(page.props["aria-label"]).includes("p.3"), `Expected p.3 in ${lang} aria-label`)

      // Decorative symbols should not pollute the accessible name
      assert.equal(bullet.props["aria-label"], t("fmtBulletList"))
      assert.equal(math.props["aria-label"], t("fmtMathBlock"))

      // Tooltip title stays concise
      assert.equal(h1.props.title, t("fmtHeading1"))
      assert.equal(ol.props.title, t("fmtNumberedList"))
    }

    // Labels that already contain the visible text stay unchanged
    assert.equal(resolveToolbarAccessibleName("Bold", "B"), "Bold")
    assert.equal(resolveToolbarAccessibleName("Code block", "Code"), "Code block")
    assert.equal(resolveToolbarAccessibleName("代码块", "代码"), "代码块")
    assert.equal(resolveToolbarAccessibleName("Table", "Table"), "Table")
    assert.equal(resolveToolbarAccessibleName("表格", "表格"), "表格")
  } finally {
    languagePref.value = prevLang
  }
})

test("buildEditorContentAttributes adds combobox attributes when expanded and clears them when closed", () => {
  const closed = buildEditorContentAttributes("Markdown note editor", null)
  assert.deepEqual(closed, { "aria-label": "Markdown note editor" })

  const collapsed = buildEditorContentAttributes("Markdown note editor", {
    expanded: false,
    controls: "notion-slash-listbox",
    activeDescendant: "notion-slash-option-h1",
  })
  assert.deepEqual(collapsed, { "aria-label": "Markdown note editor" })

  const open = buildEditorContentAttributes("Markdown note editor", {
    expanded: true,
    controls: "notion-slash-listbox",
    activeDescendant: "notion-slash-option-h1",
    autocomplete: "list",
  })
  assert.deepEqual(open, {
    "aria-label": "Markdown note editor",
    role: "combobox",
    "aria-expanded": "true",
    "aria-autocomplete": "list",
    "aria-controls": "notion-slash-listbox",
    "aria-activedescendant": "notion-slash-option-h1",
  })
})

test("deriveCheckboxAriaLabel strips inline markdown and falls back for empty task lines", () => {
  assert.equal(deriveCheckboxAriaLabel("Check **ablations** and [[Vaswani2017]]"), "Check ablations and Vaswani2017")
  assert.equal(deriveCheckboxAriaLabel("Read [section 3](https://example.com) `eval`"), "Read section 3 eval")
  assert.equal(deriveCheckboxAriaLabel("   "), "Task item")
})

test("shouldCheckboxIgnoreEvent selectively ignores Space, Enter, Tab, and pointer/focus events", () => {
  assert.equal(shouldCheckboxIgnoreEvent({ type: "keydown", key: " " }), true)
  assert.equal(shouldCheckboxIgnoreEvent({ type: "keydown", key: "Enter" }), true)
  assert.equal(shouldCheckboxIgnoreEvent({ type: "keydown", key: "Tab" }), true)
  assert.equal(shouldCheckboxIgnoreEvent({ type: "keydown", key: "a" }), false)
  assert.equal(shouldCheckboxIgnoreEvent({ type: "mousedown" }), true)
  assert.equal(shouldCheckboxIgnoreEvent({ type: "click" }), true)
  assert.equal(shouldCheckboxIgnoreEvent({ type: "change" }), true)
  assert.equal(shouldCheckboxIgnoreEvent({ type: "focus" }), true)
  assert.equal(shouldCheckboxIgnoreEvent({ type: "blur" }), true)
})

test("createHoverFocusTooltipController links aria-describedby, supports hover-bridge cancelClose, and dismisses on Escape", () => {
  const makeFakeEl = () => {
    const attrs = new Map<string, string>()
    return {
      getAttribute: (name: string) => attrs.get(name) ?? null,
      setAttribute: (name: string, val: string) => {
        attrs.set(name, val)
      },
      removeAttribute: (name: string) => {
        attrs.delete(name)
      },
    } as unknown as HTMLElement
  }

  const elA = makeFakeEl()
  const elB = makeFakeEl()
  elA.setAttribute("aria-describedby", "existing-desc")

  addDescribedById(elA, "wiki-hover-tooltip")
  assert.equal(elA.getAttribute("aria-describedby"), "existing-desc wiki-hover-tooltip")
  removeDescribedById(elA, "wiki-hover-tooltip")
  assert.equal(elA.getAttribute("aria-describedby"), "existing-desc")

  let scheduledFn: (() => void) | null = null
  let nextTimerId = 1
  const changes: Array<string | null> = []

  const controller = createHoverFocusTooltipController<{ title: string }>({
    id: "wiki-hover-tooltip",
    closeDelayMs: 160,
    onChange: (next) => changes.push(next?.data.title ?? null),
    setTimer: (fn) => {
      scheduledFn = fn
      return nextTimerId++
    },
    clearTimer: () => {
      scheduledFn = null
    },
  })

  controller.show({ title: "Attention Is All You Need" }, elA)
  assert.equal(controller.getActive()?.data.title, "Attention Is All You Need")
  assert.equal(elA.getAttribute("aria-describedby"), "existing-desc wiki-hover-tooltip")

  // Moving pointer from anchor to card cancels pending close
  controller.scheduleClose(elA)
  assert.notEqual(scheduledFn, null)
  controller.cancelClose()
  assert.equal(scheduledFn, null)
  assert.notEqual(controller.getActive(), null)

  // Moving to another anchor cleans up previous anchor's aria-describedby
  controller.show({ title: "BERT" }, elB)
  assert.equal(elA.getAttribute("aria-describedby"), "existing-desc")
  assert.equal(elB.getAttribute("aria-describedby"), "wiki-hover-tooltip")

  // Stale leave from elA does not close elB's tooltip
  controller.scheduleClose(elA)
  assert.equal(scheduledFn, null)

  // Escape dismisses immediately and stops propagation
  let prevented = false
  let stopped = false
  const handled = controller.handleKeyDown({
    key: "Escape",
    preventDefault: () => {
      prevented = true
    },
    stopPropagation: () => {
      stopped = true
    },
  })
  assert.equal(handled, true)
  assert.equal(prevented, true)
  assert.equal(stopped, true)
  assert.equal(controller.getActive(), null)
  assert.equal(elB.getAttribute("aria-describedby"), null)

  // Scheduled close dismisses when timer fires
  controller.show({ title: "GPT-4" }, elB)
  controller.scheduleClose(elB)
  assert.notEqual(scheduledFn, null)
  scheduledFn!()
  assert.equal(controller.getActive(), null)
  assert.equal(elB.getAttribute("aria-describedby"), null)
  assert.deepEqual(changes, ["Attention Is All You Need", "BERT", null, "GPT-4", null])
})

test("New editor accessibility i18n keys resolve in en and zh", () => {
  const prevLang = languagePref.value
  try {
    languagePref.value = "en"
    assert.equal(t("noteTitleLabel"), "Note title")
    assert.equal(t("noteTabsAria"), "Notes and annotations")

    languagePref.value = "zh-Hans"
    assert.equal(t("noteTitleLabel"), "笔记标题")
    assert.equal(t("noteTabsAria"), "笔记与批注")
  } finally {
    languagePref.value = prevLang
  }
})
