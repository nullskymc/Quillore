import assert from "node:assert/strict"
import test from "node:test"
import type { VNode } from "preact"
import type { EditorView } from "@codemirror/view"
import {
  attachDescribedBy,
  createHoverFocusTooltipController,
  detachDescribedBy,
} from "../src/components/a11y/useHoverFocusTooltip.ts"
import { resolveToolbarAriaLabel, ToolbarActionButton } from "../src/components/a11y/ToolbarActionButton.tsx"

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

const { Compartment, EditorState } = await import("@codemirror/state")
const { EditorView: EditorViewRuntime } = await import("@codemirror/view")
const { languagePref, t } = await import("../src/i18n.ts")
const { buildEditorContentAttributes, buildEditorContentExtensions } = await import(
  "../src/components/LiveMarkdownEditor.tsx"
)
const { CheckboxWidget, LinkWidget, resolveCheckboxAriaLabel } = await import(
  "../src/markdown/live-preview-widgets.ts"
)

type AnyVNode = VNode<Record<string, unknown>>

class MockElement {
  tagName: string
  type = ""
  className = ""
  checked = false
  tabIndex = -1
  textContent = ""
  href = ""
  attrs = new Map<string, string>()
  listeners = new Map<string, Array<(ev: unknown) => void>>()
  children: MockElement[] = []
  classList = {
    add: (...names: string[]) => {
      const set = new Set(this.className.split(/\s+/).filter(Boolean))
      for (const n of names) set.add(n)
      this.className = [...set].join(" ")
    },
  }

  constructor(tag: string) {
    this.tagName = tag.toUpperCase()
  }

  setAttribute(name: string, value: string): void {
    this.attrs.set(name.toLowerCase(), String(value))
  }

  getAttribute(name: string): string | null {
    return this.attrs.get(name.toLowerCase()) ?? null
  }

  getAttributeNS(_ns: string, name: string): string | null {
    return this.getAttribute(name)
  }

  removeAttribute(name: string): void {
    this.attrs.delete(name.toLowerCase())
  }

  addEventListener(type: string, fn: (ev: unknown) => void): void {
    const list = this.listeners.get(type) ?? []
    list.push(fn)
    this.listeners.set(type, list)
  }

  dispatch(type: string, event: Record<string, unknown> = {}): void {
    for (const fn of this.listeners.get(type) ?? []) {
      fn(event)
    }
  }

  appendChild(child: MockElement): MockElement {
    this.children.push(child)
    return child
  }

  querySelectorAll<T = MockElement>(selector: string): T[] {
    const found: MockElement[] = []
    const walk = (node: MockElement) => {
      for (const child of node.children) {
        if (selector.includes("a[href]") && child.tagName === "A" && child.getAttribute("href")) {
          found.push(child)
        }
        walk(child)
      }
    }
    walk(this)
    return found as unknown as T[]
  }
}

function withMockDocument<T>(fn: () => T): T {
  const prevDoc = (globalThis as Record<string, unknown>).document
  const mockDoc = {
    activeElement: null,
    createElement: (tag: string) => new MockElement(tag),
  }
  ;(globalThis as Record<string, unknown>).document = mockDoc
  try {
    return fn()
  } finally {
    ;(globalThis as Record<string, unknown>).document = prevDoc
  }
}

test("ToolbarActionButton preserves visible text labels (H1, H2, H3, 1., p.N) in en and zh", () => {
  const prevLang = languagePref.value
  try {
    languagePref.value = "en"
    assert.equal(resolveToolbarAriaLabel(t("fmtHeading1"), "H1"), "H1 — Heading 1")
    assert.equal(resolveToolbarAriaLabel(t("fmtHeading2"), "H2"), "H2 — Heading 2")
    assert.equal(resolveToolbarAriaLabel(t("fmtHeading3"), "H3"), "H3 — Heading 3")
    assert.equal(resolveToolbarAriaLabel(t("fmtNumberedList"), "1."), "1. — Numbered list")
    assert.equal(resolveToolbarAriaLabel(t("fmtBold"), "B"), "Bold")
    assert.equal(resolveToolbarAriaLabel(t("fmtCodeBlock"), "Code"), "Code block")
    assert.equal(resolveToolbarAriaLabel(t("fmtTable"), "Table"), "Table")
    assert.equal(resolveToolbarAriaLabel(t("fmtInsertPageLink", 3), ["↗ p.", 3]), "p.3 — Insert link to PDF page 3")
    // Pure symbol glyphs remain unchanged
    assert.equal(resolveToolbarAriaLabel(t("fmtBulletList"), "•"), "Bullet list")
    assert.equal(resolveToolbarAriaLabel(t("fmtChecklist"), "☑"), "Checklist")
    assert.equal(resolveToolbarAriaLabel(t("fmtQuote"), "❝"), "Quote")
    assert.equal(resolveToolbarAriaLabel(t("fmtMathBlock"), "Σ"), "Math block")
    assert.equal(resolveToolbarAriaLabel(t("fmtInlineCode"), "</>"), "Inline code")
    assert.equal(resolveToolbarAriaLabel(t("fmtCitePaper"), "[[]]"), "Cite paper")

    const h1VNode = ToolbarActionButton({ label: t("fmtHeading1"), children: "H1" }) as AnyVNode
    assert.equal(h1VNode.props["aria-label"], "H1 — Heading 1")
    assert.equal(h1VNode.props.title, "Heading 1")

    languagePref.value = "zh-Hans"
    assert.equal(resolveToolbarAriaLabel(t("fmtHeading1"), "H1"), "H1 — 一级标题")
    assert.equal(resolveToolbarAriaLabel(t("fmtHeading2"), "H2"), "H2 — 二级标题")
    assert.equal(resolveToolbarAriaLabel(t("fmtHeading3"), "H3"), "H3 — 三级标题")
    assert.equal(resolveToolbarAriaLabel(t("fmtNumberedList"), "1."), "1. — 有序列表")
    assert.equal(resolveToolbarAriaLabel(t("fmtBold"), "B"), "B — 加粗")
    assert.equal(resolveToolbarAriaLabel(t("fmtCodeBlock"), "代码"), "代码块")
    assert.equal(resolveToolbarAriaLabel(t("fmtTable"), "表格"), "表格")
    assert.equal(resolveToolbarAriaLabel(t("fmtInsertPageLink", 5), ["↗ p.", 5]), "p.5 — 插入第 5 页跳转链接")
  } finally {
    languagePref.value = prevLang
  }
})

test("buildEditorContentAttributes sets combobox ARIA attributes when expanded and clears them when closed", () => {
  assert.deepEqual(buildEditorContentAttributes("Markdown note editor"), {
    "aria-label": "Markdown note editor",
  })

  assert.deepEqual(buildEditorContentAttributes("Markdown note editor", { expanded: false, controlsId: "notion-slash-listbox" }), {
    "aria-label": "Markdown note editor",
  })

  assert.deepEqual(
    buildEditorContentAttributes("Markdown note editor", {
      expanded: true,
      controlsId: "notion-slash-listbox",
      activeDescendantId: "notion-slash-option-h1",
      autocomplete: "list",
    }),
    {
      "aria-label": "Markdown note editor",
      role: "combobox",
      "aria-expanded": "true",
      "aria-autocomplete": "list",
      "aria-controls": "notion-slash-listbox",
      "aria-activedescendant": "notion-slash-option-h1",
    },
  )
})

test("buildEditorContentExtensions omits cmPlaceholder when combobox is expanded and restores it when closed", () => {
  const collectContentAttrs = (state: InstanceType<typeof EditorState>): Record<string, string> => {
    const merged: Record<string, string> = {}
    for (const entry of state.facet(EditorViewRuntime.contentAttributes)) {
      if (entry && typeof entry === "object") {
        Object.assign(merged, entry)
      }
    }
    return merged
  }

  const compartment = new Compartment()
  const placeholderEn = "Write notes… Type / for blocks"
  const placeholderZh = "输入正文，键入 / 插入标题"

  let state = EditorState.create({
    extensions: [
      compartment.of(buildEditorContentExtensions("Markdown note editor", { expanded: false }, placeholderEn)),
    ],
  })
  assert.deepEqual(collectContentAttrs(state), {
    "aria-label": "Markdown note editor",
    "aria-placeholder": placeholderEn,
  })

  // Opening the slash/wiki combobox removes aria-placeholder while role="combobox" is active
  state = state.update({
    effects: compartment.reconfigure(
      buildEditorContentExtensions(
        "Markdown note editor",
        {
          expanded: true,
          controlsId: "notion-slash-listbox",
          activeDescendantId: "notion-slash-option-h1",
          autocomplete: "list",
        },
        placeholderEn,
      ),
    ),
  }).state
  const expandedAttrs = collectContentAttrs(state)
  assert.equal(expandedAttrs.role, "combobox")
  assert.equal(expandedAttrs["aria-expanded"], "true")
  assert.equal("aria-placeholder" in expandedAttrs, false)

  // Closing the combobox restores aria-placeholder and updates when placeholderText changes
  state = state.update({
    effects: compartment.reconfigure(
      buildEditorContentExtensions("Markdown note editor", { expanded: false }, placeholderZh),
    ),
  }).state
  assert.deepEqual(collectContentAttrs(state), {
    "aria-label": "Markdown note editor",
    "aria-placeholder": placeholderZh,
  })

  // Empty or omitted placeholderText does not register aria-placeholder
  state = state.update({
    effects: compartment.reconfigure(buildEditorContentExtensions("Markdown note editor", { expanded: false }, "")),
  }).state
  assert.deepEqual(collectContentAttrs(state), {
    "aria-label": "Markdown note editor",
  })
})

test("CheckboxWidget derives task aria-label, supports Space/Enter/change/mousedown toggle, and keeps ignoreEvent selective", () => {
  assert.equal(resolveCheckboxAriaLabel("Check **ablations** via [[Vaswani2017]]"), "Check ablations via Vaswani2017")
  assert.equal(resolveCheckboxAriaLabel("See [p.3](quillore://open?item=1&page=3)"), "See p.3")
  assert.equal(resolveCheckboxAriaLabel("   "), "Toggle task")

  withMockDocument(() => {
    const dispatches: Array<{ from: number; to: number; insert: string }> = []
    const posMap = new WeakMap<object, number>()
    const mockView = {
      state: { doc: { length: 100 } },
      posAtDOM(dom: object) {
        return posMap.get(dom) ?? 0
      },
      dispatch(spec: { changes: { from: number; to: number; insert: string } }) {
        dispatches.push(spec.changes)
      },
      dom: { querySelector: () => null, querySelectorAll: () => [] },
    } as unknown as EditorView

    // Space key toggles unchecked -> checked (base pos 8 + bracketOffset 2 = 10)
    const w1 = new CheckboxWidget(false, 2, "Verify ablations")
    const el1 = w1.toDOM(mockView) as unknown as MockElement
    posMap.set(el1, 8)
    assert.equal(el1.getAttribute("aria-label"), "Verify ablations")
    assert.equal(el1.tabIndex, 0)

    let spacePrevented = false
    let spaceStopped = false
    el1.dispatch("keydown", {
      key: " ",
      preventDefault: () => {
        spacePrevented = true
      },
      stopPropagation: () => {
        spaceStopped = true
      },
    })
    assert.equal(spacePrevented, true)
    assert.equal(spaceStopped, true)
    // Subsequent change event in same widget lifecycle does not double-toggle
    el1.dispatch("change", {})
    assert.deepEqual(dispatches, [{ from: 10, to: 13, insert: "[x]" }])

    // Enter key toggles checked -> unchecked (base pos 20 + bracketOffset 2 = 22)
    const w2 = new CheckboxWidget(true, 2, "Link papers")
    const el2 = w2.toDOM(mockView) as unknown as MockElement
    posMap.set(el2, 20)
    el2.dispatch("keydown", {
      key: "Enter",
      preventDefault: () => {},
      stopPropagation: () => {},
    })
    assert.deepEqual(dispatches[1], { from: 22, to: 25, insert: "[ ]" })

    // Change event toggles when triggered directly (base pos 28 + bracketOffset 2 = 30)
    const w3 = new CheckboxWidget(false, 2, "Direct change")
    const el3 = w3.toDOM(mockView) as unknown as MockElement
    posMap.set(el3, 28)
    el3.dispatch("change", {})
    assert.deepEqual(dispatches[2], { from: 30, to: 33, insert: "[x]" })

    // Selective ignoreEvent allows Space, Enter, Tab, mouse/focus events while letting CM handle other keys
    assert.equal(w1.ignoreEvent({ type: "keydown", key: " " } as KeyboardEvent), true)
    assert.equal(w1.ignoreEvent({ type: "keydown", key: "Enter" } as KeyboardEvent), true)
    assert.equal(w1.ignoreEvent({ type: "keydown", key: "Tab" } as KeyboardEvent), true)
    assert.equal(w1.ignoreEvent({ type: "mousedown" } as Event), true)
    assert.equal(w1.ignoreEvent({ type: "change" } as Event), true)
    assert.equal(w1.ignoreEvent({ type: "focus" } as Event), true)
    assert.equal(w1.ignoreEvent({ type: "keydown", key: "ArrowDown" } as KeyboardEvent), false)
    assert.equal(w1.ignoreEvent({ type: "keydown", key: "a" } as KeyboardEvent), false)
  })
})

test("LinkWidget triggers wiki hover callback on focus/blur as well as mouseenter/mouseleave with trigger source", () => {
  withMockDocument(() => {
    const events: Array<{ key: string | null; trigger?: string }> = []
    const widget = new LinkWidget(
      "Vaswani2017",
      "quillore://cite/Vaswani2017",
      "Vaswani2017",
      () => () => {},
      () => (key, _el, trigger) => events.push({ key, trigger }),
    )
    const a = widget.toDOM() as unknown as MockElement
    a.dispatch("focus")
    a.dispatch("blur")
    a.dispatch("mouseenter")
    a.dispatch("mouseleave")
    assert.deepEqual(events, [
      { key: "Vaswani2017", trigger: "focus" },
      { key: null, trigger: "focus" },
      { key: "Vaswani2017", trigger: "pointer" },
      { key: null, trigger: "pointer" },
    ])
  })
})

test("createHoverFocusTooltipController enforces openDelayMs for pointer hover, cancels on leave/scroll, and opens immediately on focus", () => {
  const anchor1 = new MockElement("a")
  const anchor2 = new MockElement("a")

  let latest: { title: string } | null = null
  const pendingTimers = new Map<number, { fn: () => void; ms: number }>()
  let nextTimerId = 1

  const ctrl = createHoverFocusTooltipController<{ title: string }>({
    id: "wiki-hover-tooltip",
    openDelayMs: 220,
    closeDelayMs: 160,
    onChange: (next) => {
      latest = next
    },
    setTimer: (fn, ms) => {
      const id = nextTimerId++
      pendingTimers.set(id, { fn, ms })
      return id as unknown as ReturnType<typeof setTimeout>
    },
    clearTimer: (handle) => {
      pendingTimers.delete(handle as unknown as number)
    },
  })

  // Quick pointer sweep: scheduleClose before openDelayMs cancels open and never mounts tooltip
  ctrl.open({ title: "Attention Is All You Need" }, anchor1)
  assert.equal(latest, null)
  assert.equal(anchor1.getAttribute("aria-describedby"), null)
  assert.equal(pendingTimers.size, 1)
  assert.equal([...pendingTimers.values()][0]!.ms, 220)

  ctrl.scheduleClose(anchor1)
  assert.equal(pendingTimers.size, 0)
  assert.equal(latest, null)

  // Scroll cancellation cancels pending open timer
  ctrl.open({ title: "Attention Is All You Need" }, anchor1)
  assert.equal(pendingTimers.size, 1)
  ctrl.cancelPendingOpen()
  assert.equal(pendingTimers.size, 0)
  assert.equal(latest, null)

  // Deliberate pointer hover opens after openDelayMs
  ctrl.open({ title: "Attention Is All You Need" }, anchor1)
  const [openTimerId, openTimer] = [...pendingTimers.entries()][0]!
  pendingTimers.delete(openTimerId)
  openTimer.fn()
  assert.deepEqual(latest, { title: "Attention Is All You Need" })
  assert.equal(anchor1.getAttribute("aria-describedby"), "wiki-hover-tooltip")

  // cancelPendingOpen while already open does not dismiss the open tooltip
  ctrl.cancelPendingOpen()
  assert.deepEqual(latest, { title: "Attention Is All You Need" })

  // Keyboard focus opens immediately without waiting for openDelayMs
  ctrl.dismiss()
  assert.equal(latest, null)
  ctrl.open({ title: "BERT" }, anchor2, { immediate: true })
  assert.equal(pendingTimers.size, 0)
  assert.deepEqual(latest, { title: "BERT" })
  assert.equal(anchor2.getAttribute("aria-describedby"), "wiki-hover-tooltip")
})

test("createHoverFocusTooltipController manages aria-describedby, hover-bridge delay, and Escape dismissal", () => {
  const anchor1 = new MockElement("a")
  anchor1.setAttribute("aria-describedby", "existing-hint")
  const anchor2 = new MockElement("a")

  let latest: { title: string } | null = null
  const pendingTimers = new Map<number, () => void>()
  let nextTimerId = 1

  const ctrl = createHoverFocusTooltipController<{ title: string }>({
    id: "wiki-hover-tooltip",
    closeDelayMs: 160,
    onChange: (next) => {
      latest = next
    },
    setTimer: (fn) => {
      const id = nextTimerId++
      pendingTimers.set(id, fn)
      return id as unknown as ReturnType<typeof setTimeout>
    },
    clearTimer: (handle) => {
      pendingTimers.delete(handle as unknown as number)
    },
  })

  // Opening attaches aria-describedby without clobbering existing tokens
  ctrl.open({ title: "Attention Is All You Need" }, anchor1)
  assert.deepEqual(latest, { title: "Attention Is All You Need" })
  assert.equal(anchor1.getAttribute("aria-describedby"), "existing-hint wiki-hover-tooltip")

  // Moving pointer off anchor schedules close, hovering card cancels close
  ctrl.scheduleClose(anchor1)
  assert.equal(pendingTimers.size, 1)
  ctrl.cancelClose()
  assert.equal(pendingTimers.size, 0)
  assert.deepEqual(latest, { title: "Attention Is All You Need" })

  // Switching to anchor2 detaches from anchor1 and attaches to anchor2
  ctrl.open({ title: "BERT" }, anchor2)
  assert.equal(anchor1.getAttribute("aria-describedby"), "existing-hint")
  assert.equal(anchor2.getAttribute("aria-describedby"), "wiki-hover-tooltip")

  // Stale scheduleClose from anchor1 does not dismiss anchor2
  ctrl.scheduleClose(anchor1)
  assert.equal(pendingTimers.size, 0)

  // Escape dismisses immediately and cleans up aria-describedby
  let prevented = false
  let stopped = false
  const handled = ctrl.handleEscapeKey({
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
  assert.equal(latest, null)
  assert.equal(anchor2.getAttribute("aria-describedby"), null)

  // Helper edge cases
  attachDescribedBy(anchor2, "tip-1")
  attachDescribedBy(anchor2, "tip-1")
  assert.equal(anchor2.getAttribute("aria-describedby"), "tip-1")
  detachDescribedBy(anchor2, "tip-1")
  assert.equal(anchor2.getAttribute("aria-describedby"), null)
})

test("New note accessibility i18n keys resolve in both en and zh", () => {
  const prevLang = languagePref.value
  try {
    languagePref.value = "en"
    assert.equal(t("noteTitleLabel"), "Note title")
    assert.equal(t("noteTabsAria"), "Notes and annotations")

    languagePref.value = "zh-Hans"
    assert.equal(t("noteTitleLabel"), "笔记标题")
    assert.equal(t("noteTabsAria"), "笔记与批注标签页")
  } finally {
    languagePref.value = prevLang
  }
})
