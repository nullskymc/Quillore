import assert from "node:assert/strict"
import test from "node:test"
import { h } from "preact"

const storage = new Map<string, string>()
;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = ""
;(globalThis as Record<string, unknown>).localStorage = {
  getItem: (key: string) => storage.get(key) ?? null,
  setItem: (key: string, value: string) => {
    storage.set(key, String(value))
  },
  removeItem: (key: string) => {
    storage.delete(key)
  },
  clear: () => storage.clear(),
}
;(globalThis as Record<string, unknown>).window = {
  setTimeout: globalThis.setTimeout,
  clearTimeout: globalThis.clearTimeout,
  confirm: () => true,
  addEventListener: () => {},
  removeEventListener: () => {},
  matchMedia: () => ({ matches: false, addEventListener: () => {}, removeEventListener: () => {} }),
}
;(globalThis as Record<string, unknown>).document = {
  documentElement: { lang: "en", style: {} },
}

const {
  extractVisibleTextFromChildren,
  hasVisibleLabelInName,
  normalizeVisibleLabel,
  resolveLabelInName,
} = await import("../src/components/a11y/label-in-name.ts")
const { MenuTriggerButton } = await import("../src/components/a11y/MenuTriggerButton.tsx")
const { resolveToolbarAriaLabel } = await import("../src/components/a11y/ToolbarActionButton.tsx")
const {
  clearSelectedTagsAriaLabel,
  hitPageAriaLabel,
  languagePref,
  readPaperAriaLabel,
  restorePaperAriaLabel,
  t,
} = await import("../src/i18n.ts")

type AnyVNode = {
  type: unknown
  props: Record<string, unknown>
}

function renderForwardRef(component: unknown, props: Record<string, unknown>): AnyVNode {
  const fn = component as {
    render?: (p: Record<string, unknown>, ref: unknown) => AnyVNode
    (p: Record<string, unknown>, ref?: unknown): AnyVNode
  }
  return typeof fn.render === "function" ? fn.render(props, null) : fn(props, null)
}

test("resolveLabelInName enforces WCAG 2.2 SC 2.5.3 (G208/G211) and avoids F96", () => {
  // Prefixes visible alphanumeric/percentage text when absent from accessible label
  assert.equal(resolveLabelInName("Zoom & Paper Tone", h("span", null, "100%")), "100% — Zoom & Paper Tone")
  assert.equal(resolveLabelInName("缩放与纸面设置", h("span", null, "125%")), "125% — 缩放与纸面设置")
  assert.equal(resolveLabelInName("Zoom & Paper Tone", [h("span", null, "125%"), h("svg", null)], "125%"), "125% — Zoom & Paper Tone")

  // Keeps label untouched when it already contains the visible text (G211/G208)
  assert.equal(resolveLabelInName("Quick Cite", h("span", null, "Quick Cite")), "Quick Cite")
  assert.equal(resolveLabelInName("Code block", "Code"), "Code block")
  assert.equal(resolveLabelInName("代码块", "代码"), "代码块")

  // Keeps icon/symbol-only controls descriptive without prepending decorative glyphs
  assert.equal(resolveLabelInName("Bullet list", "•"), "Bullet list")
  assert.equal(resolveLabelInName("Inline code", "</>"), "Inline code")

  // Skips aria-hidden child subtrees when extracting visible text
  const hiddenAndVisible = [
    h("span", { "aria-hidden": "true" }, "ICON"),
    h("span", null, "100%"),
  ]
  assert.equal(extractVisibleTextFromChildren(hiddenAndVisible), "100%")
  assert.equal(resolveLabelInName("Zoom & Paper Tone", hiddenAndVisible), "100% — Zoom & Paper Tone")

  // Empty label falls back cleanly to visible text
  assert.equal(resolveLabelInName("   ", h("span", null, "100%")), "100%")

  // Toolbar helper delegates to shared resolveLabelInName
  assert.equal(resolveToolbarAriaLabel("Heading 1", "H1"), "H1 — Heading 1")
  assert.equal(normalizeVisibleLabel(" ↗ p.4 "), "p.4")
})

test("MenuTriggerButton applies Label in Name guardrails for label and aria-label in English and Chinese", () => {
  const prevLang = languagePref.value
  try {
    languagePref.value = "en"
    const zoomEn = renderForwardRef(MenuTriggerButton, {
      expanded: false,
      controls: "reader-view-paper-menu",
      label: t("viewAndPaperMenu"),
      visibleLabel: "100%",
      children: [h("span", null, "100%")],
    })
    assert.equal(zoomEn.props["aria-label"], "100% — Zoom & Paper Tone")
    assert.ok(hasVisibleLabelInName("100%", String(zoomEn.props["aria-label"])))
    assert.equal("label" in zoomEn.props, false, "label prop must not leak to DOM element")
    assert.equal("visibleLabel" in zoomEn.props, false, "visibleLabel prop must not leak to DOM element")

    // Also guards direct aria-label callers against F96 mismatches
    const directAria = renderForwardRef(MenuTriggerButton, {
      as: "native",
      expanded: false,
      "aria-label": t("viewAndPaperMenu"),
      children: [h("span", null, "150%")],
    })
    assert.equal(directAria.props["aria-label"], "150% — Zoom & Paper Tone")
    assert.ok(hasVisibleLabelInName("150%", String(directAria.props["aria-label"])))

    // Preserves native text content when neither label nor aria-label is provided (G211)
    const nativeTextOnly = renderForwardRef(MenuTriggerButton, {
      expanded: false,
      children: [h("span", null, t("quickCite"))],
    })
    assert.equal(nativeTextOnly.props["aria-label"], undefined)

    languagePref.value = "zh-Hans"
    const zoomZh = renderForwardRef(MenuTriggerButton, {
      expanded: false,
      controls: "reader-view-paper-menu",
      label: t("viewAndPaperMenu"),
      visibleLabel: "125%",
      children: [h("span", null, "125%")],
    })
    assert.equal(zoomZh.props["aria-label"], "125% — 缩放与纸面设置")
    assert.ok(String(zoomZh.props["aria-label"]).startsWith("125%"))
    assert.ok(hasVisibleLabelInName("125%", String(zoomZh.props["aria-label"])))
  } finally {
    languagePref.value = prevLang
  }
})

test("Library grid action aria-labels satisfy WCAG 2.2 SC 2.5.3 in English and Chinese", () => {
  const prevLang = languagePref.value
  const sampleTitle = "Attention Is All You Need"
  try {
    for (const lang of ["en", "zh-Hans"] as const) {
      languagePref.value = lang

      // Hit-page pills render visible text "p.{page}"
      const hitLabel = hitPageAriaLabel(sampleTitle, 4)
      assert.ok(hitLabel.startsWith("p.4"), `[${lang}] hitPageAriaLabel must start with p.4, got: ${hitLabel}`)
      assert.ok(hasVisibleLabelInName("p.4", hitLabel), `[${lang}] hitPageAriaLabel must contain visible text p.4`)
      assert.ok(hitLabel.includes(sampleTitle), `[${lang}] hitPageAriaLabel must include paper title`)

      // Trash restore buttons render visible text t("restoreFromTrash")
      const visibleRestore = t("restoreFromTrash")
      const restoreLabel = restorePaperAriaLabel(sampleTitle)
      assert.ok(
        restoreLabel.startsWith(visibleRestore),
        `[${lang}] restorePaperAriaLabel must start with "${visibleRestore}", got: ${restoreLabel}`,
      )
      assert.ok(
        hasVisibleLabelInName(visibleRestore, restoreLabel),
        `[${lang}] restorePaperAriaLabel must contain contiguous visible text "${visibleRestore}"`,
      )
      assert.ok(restoreLabel.includes(sampleTitle), `[${lang}] restorePaperAriaLabel must include paper title`)

      // Read buttons render visible text t("rowReadAction") ("Read →" / "阅读 →")
      const visibleRead = t("rowReadAction")
      const readLabel = readPaperAriaLabel(sampleTitle)
      assert.ok(
        hasVisibleLabelInName(visibleRead, readLabel),
        `[${lang}] readPaperAriaLabel must contain visible text "${normalizeVisibleLabel(visibleRead)}"`,
      )

      // Tag clear button renders visible count <span>{activeTags.length}</span>
      for (const count of [1, 2, 10]) {
        const clearTagsLabel = clearSelectedTagsAriaLabel(count)
        assert.ok(
          hasVisibleLabelInName(String(count), clearTagsLabel),
          `[${lang}] clearSelectedTagsAriaLabel(${count}) must contain visible count "${count}", got: ${clearTagsLabel}`,
        )
      }
    }
  } finally {
    languagePref.value = prevLang
  }
})
