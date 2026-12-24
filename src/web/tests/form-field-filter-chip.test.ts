import assert from "node:assert/strict"
import test from "node:test"
import { h, render } from "preact"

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

const { languagePref, t } = await import("../src/i18n.ts")
const { FilterChip } = await import("../src/components/AriaPrimitives.tsx")
const { ModalAlert } = await import("../src/components/ModalDialog.tsx")
const { composeDescribedBy, FormField, InlineBanner } = await import(
  "../src/components/settings/SettingsPrimitives.tsx"
)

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
    if (this instanceof MiniText) return this.data
    return this.childNodes.map((n) => n.textContent).join("")
  }
}

class MiniText extends MiniNode {
  data: string
  constructor(data: string) {
    super(3)
    this.data = data
  }
}

class MiniElement extends MiniNode {
  localName: string
  attrs = new Map<string, string>()
  listeners = new Map<string, Set<(ev: unknown) => void>>()
  className = ""
  id = ""
  htmlFor = ""
  type = ""
  disabled = false
  onclick: unknown = null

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
    if (key === "id") this.id = String(value)
    if (key === "for") this.htmlFor = String(value)
    if (key === "class") this.className = String(value)
    if (key === "type") this.type = String(value)
  }

  getAttribute(name: string): string | null {
    const key = name.toLowerCase()
    if (key === "id" && this.id) return this.id
    if (key === "for" && this.htmlFor) return this.htmlFor
    if (key === "class" && this.className) return this.className
    if (key === "type" && this.type) return this.type
    return this.attrs.get(key) ?? null
  }

  removeAttribute(name: string): void {
    const key = name.toLowerCase()
    this.attrs.delete(key)
    if (key === "id") this.id = ""
    if (key === "for") this.htmlFor = ""
    if (key === "class") this.className = ""
    if (key === "type") this.type = ""
  }

  addEventListener(type: string, listener: (ev: unknown) => void): void {
    let set = this.listeners.get(type)
    if (!set) {
      set = new Set()
      this.listeners.set(type, set)
    }
    set.add(listener)
  }

  removeEventListener(type: string, listener: (ev: unknown) => void): void {
    this.listeners.get(type)?.delete(listener)
  }

  dispatch(type: string, event: Record<string, unknown> = {}): void {
    const set = this.listeners.get(type)
    if (!set) return
    event.type = type
    event.currentTarget = this
    for (const listener of [...set]) listener.call(this, event)
  }
}

function findAll(root: MiniElement, predicate: (el: MiniElement) => boolean, out: MiniElement[] = []): MiniElement[] {
  if (predicate(root)) out.push(root)
  for (const child of root.children) findAll(child, predicate, out)
  return out
}

function withMiniDocument<T>(fn: (root: MiniElement) => T): T {
  const prevDoc = (globalThis as Record<string, unknown>).document
  const miniDoc = {
    createElement: (tag: string) => new MiniElement(tag),
    createElementNS: (_ns: string, tag: string) => new MiniElement(tag),
    createTextNode: (text: string) => new MiniText(text),
  }
  ;(globalThis as Record<string, unknown>).document = miniDoc
  const root = new MiniElement("div")
  try {
    return fn(root)
  } finally {
    render(null, root as unknown as Element)
    ;(globalThis as Record<string, unknown>).document = prevDoc
  }
}

test("composeDescribedBy filters empty values and joins valid IDs", () => {
  assert.equal(composeDescribedBy(null, undefined, false, "", "   "), undefined)
  assert.equal(composeDescribedBy("hint-1"), "hint-1")
  assert.equal(composeDescribedBy("hint-1", null, "err-1", false, "banner-1"), "hint-1 err-1 banner-1")
})

test("FormField associates label htmlFor, keeps hint and sibling buttons outside label, and omits aria-invalid when pristine", () => {
  withMiniDocument((root) => {
    render(
      h(
        FormField,
        {
          label: "Local directory",
          hint: "Choose a synced folder.",
        },
        (controlProps) =>
          h("div", { className: "s-input-row" }, [
            h("input", { ...controlProps, type: "text", className: "s-input" }),
            h("button", { type: "button", className: "tool-btn" }, "Choose Folder…"),
          ]),
      ),
      root as unknown as Element,
    )

    const fieldDiv = root.children[0]
    assert.equal(fieldDiv?.localName, "div")
    assert.equal(fieldDiv?.getAttribute("class"), "s-field")

    const label = findAll(root, (el) => el.localName === "label")[0]
    const input = findAll(root, (el) => el.localName === "input")[0]
    const button = findAll(root, (el) => el.localName === "button")[0]
    const hint = findAll(root, (el) => el.getAttribute("class") === "s-field-hint")[0]

    assert.ok(label, "Expected explicit <label>")
    assert.ok(input, "Expected <input>")
    assert.ok(button, "Expected sibling <button>")
    assert.ok(hint, "Expected hint element")

    // Label wraps only label text — neither input, button, nor hint is nested inside <label>
    assert.equal(label.textContent, "Local directory")
    assert.equal(findAll(label, (el) => el.localName === "input").length, 0)
    assert.equal(findAll(label, (el) => el.localName === "button").length, 0)
    assert.equal(findAll(label, (el) => el.getAttribute("class") === "s-field-hint").length, 0)

    const inputId = input.getAttribute("id")
    const hintId = hint.getAttribute("id")
    assert.ok(inputId && inputId.length > 0, "Expected non-empty generated input id")
    assert.equal(label.getAttribute("for"), inputId)
    assert.ok(hintId && hintId.length > 0, "Expected non-empty generated hint id")
    assert.equal(input.getAttribute("aria-describedby"), hintId)

    // Pristine input must not set aria-invalid="false"
    assert.equal(input.getAttribute("aria-invalid"), null)
  })
})

test("FormField composes hint, inline error, and external banner error IDs and toggles aria-invalid", () => {
  withMiniDocument((root) => {
    // 1. Pristine without hint: no aria-describedby and no aria-invalid
    render(
      h(FormField, { label: "Endpoint" }, (controlProps) => h("input", { ...controlProps, type: "text" })),
      root as unknown as Element,
    )
    let input = findAll(root, (el) => el.localName === "input")[0]!
    assert.equal(input.getAttribute("aria-describedby"), null)
    assert.equal(input.getAttribute("aria-invalid"), null)

    // 2. With hint + inline error + external banner error
    render(
      h("div", null, [
        h(
          FormField,
          {
            label: "Endpoint",
            hint: "URL of the sync server",
            error: "Invalid URL format",
            describedBy: "section-banner-err",
          },
          (controlProps) => h("input", { ...controlProps, type: "text" }),
        ),
        h(InlineBanner, { id: "section-banner-err", tone: "error" }, "Save failed"),
      ]),
      root as unknown as Element,
    )

    input = findAll(root, (el) => el.localName === "input")[0]!
    const hint = findAll(root, (el) => el.getAttribute("class") === "s-field-hint")[0]!
    const inlineErr = findAll(root, (el) => el.getAttribute("class") === "s-field-error")[0]!
    const banner = findAll(root, (el) => el.getAttribute("id") === "section-banner-err")[0]!

    assert.equal(inlineErr.getAttribute("role"), "alert")
    assert.equal(banner.getAttribute("role"), "alert")
    assert.equal(input.getAttribute("aria-invalid"), "true")
    assert.equal(
      input.getAttribute("aria-describedby"),
      `${hint.getAttribute("id")} ${inlineErr.getAttribute("id")} section-banner-err`,
    )

    // 3. External error only (no inline error): sets aria-invalid="true" and links banner ID only
    render(
      h(
        FormField,
        {
          label: "Endpoint",
          invalid: true,
          describedBy: "section-banner-err",
        },
        (controlProps) => h("input", { ...controlProps, type: "text" }),
      ),
      root as unknown as Element,
    )
    input = findAll(root, (el) => el.localName === "input")[0]!
    assert.equal(findAll(root, (el) => el.getAttribute("class") === "s-field-error").length, 0)
    assert.equal(input.getAttribute("aria-invalid"), "true")
    assert.equal(input.getAttribute("aria-describedby"), "section-banner-err")
  })
})

test("FormField generates distinct IDs across multiple instances", () => {
  withMiniDocument((root) => {
    render(
      h("div", null, [
        h(FormField, { label: "Field A", hint: "Hint A" }, (p) => h("input", p)),
        h(FormField, { label: "Field B", hint: "Hint B" }, (p) => h("input", p)),
      ]),
      root as unknown as Element,
    )

    const inputs = findAll(root, (el) => el.localName === "input")
    const labels = findAll(root, (el) => el.localName === "label")
    assert.equal(inputs.length, 2)
    assert.notEqual(inputs[0]!.getAttribute("id"), inputs[1]!.getAttribute("id"))
    assert.equal(labels[0]!.getAttribute("for"), inputs[0]!.getAttribute("id"))
    assert.equal(labels[1]!.getAttribute("for"), inputs[1]!.getAttribute("id"))
  })
})

test("FormField required prop hides decorative asterisk and exposes required and aria-required", () => {
  withMiniDocument((root) => {
    render(
      h("div", null, [
        h(
          FormField,
          { label: "Optional field" },
          (controlProps) => h("input", { ...controlProps, type: "text" }),
        ),
        h(
          FormField,
          { label: "Title", variant: "modal", required: true, hint: "Enter a title" },
          (controlProps) => h("input", { ...controlProps, type: "text", className: "modal-input" }),
        ),
      ]),
      root as unknown as Element,
    )

    const fields = root.children[0]!.children
    assert.equal(fields.length, 2)

    // Optional default settings field
    const optionalField = fields[0]!
    const optionalLabel = findAll(optionalField, (el) => el.localName === "label")[0]!
    const optionalInput = findAll(optionalField, (el) => el.localName === "input")[0]!
    assert.equal(optionalField.getAttribute("class"), "s-field")
    assert.equal(optionalLabel.getAttribute("class"), "s-field-label")
    assert.equal(findAll(optionalLabel, (el) => el.localName === "span").length, 0)
    assert.equal(optionalInput.getAttribute("required"), null)
    assert.equal(optionalInput.getAttribute("aria-required"), null)

    // Required modal field
    const modalField = fields[1]!
    const modalLabel = findAll(modalField, (el) => el.localName === "label")[0]!
    const modalInput = findAll(modalField, (el) => el.localName === "input")[0]!
    const asterisk = findAll(modalLabel, (el) => el.localName === "span")[0]
    const hint = findAll(modalField, (el) => el.getAttribute("class") === "modal-hint")[0]

    assert.equal(modalField.getAttribute("class"), "modal-field")
    assert.equal(modalLabel.getAttribute("class"), "modal-label")
    assert.ok(asterisk, "Expected required asterisk span inside label")
    assert.equal(asterisk.getAttribute("class"), "modal-label-req")
    assert.equal(asterisk.getAttribute("aria-hidden"), "true")
    assert.equal(asterisk.textContent, "*")
    assert.equal(modalLabel.getAttribute("for"), modalInput.getAttribute("id"))
    assert.notEqual(modalInput.getAttribute("required"), null)
    assert.equal(modalInput.getAttribute("aria-required"), "true")
    assert.ok(hint, "Expected modal-hint element")
    assert.equal(modalInput.getAttribute("aria-describedby"), hint.getAttribute("id"))
  })
})

test("ModalAlert forwards id alongside role='alert' for div and p variants", () => {
  withMiniDocument((root) => {
    render(
      h("div", null, [
        h(ModalAlert, { id: "modal-err-div" }, "Title is required"),
        h(ModalAlert, { id: "modal-err-p", as: "p" }, "Name is required"),
        h(ModalAlert, { id: "modal-err-empty" }, ""),
      ]),
      root as unknown as Element,
    )

    const alerts = findAll(root, (el) => el.getAttribute("role") === "alert")
    assert.equal(alerts.length, 2)
    assert.equal(alerts[0]!.localName, "div")
    assert.equal(alerts[0]!.getAttribute("id"), "modal-err-div")
    assert.equal(alerts[1]!.localName, "p")
    assert.equal(alerts[1]!.getAttribute("id"), "modal-err-p")
  })
})

test("FilterChip renders localized remove-filter aria-label in en and zh and hides CloseIcon", () => {
  const prevLang = languagePref.value
  try {
    withMiniDocument((root) => {
      languagePref.value = "en"
      let removed = 0
      render(
        h("div", null, [
          h(
            FilterChip,
            {
              className: "tag-filter active",
              removeLabel: t("removeTagFilterAria", "machine-learning"),
              iconSize: 9,
              onClick: () => {
                removed += 1
              },
            },
            h("span", { className: "tag-filter-name" }, "machine-learning"),
          ),
          h(
            FilterChip,
            {
              className: "desk-tag-chip",
              removeLabel: t("removeYearFilterAria", 2024),
              iconSize: 10,
              onClick: () => {
                removed += 1
              },
            },
            h("span", null, "2024"),
          ),
        ]),
        root as unknown as Element,
      )

      const enButtons = findAll(root, (el) => el.localName === "button")
      assert.equal(enButtons.length, 2)
      assert.equal(enButtons[0]!.getAttribute("type"), "button")
      assert.equal(enButtons[0]!.getAttribute("aria-label"), "Remove tag filter: machine-learning")
      assert.equal(enButtons[0]!.textContent, "machine-learning")
      assert.equal(enButtons[1]!.getAttribute("aria-label"), "Remove year filter: 2024")
      assert.equal(enButtons[1]!.textContent, "2024")

      const svgs = findAll(root, (el) => el.localName === "svg")
      assert.equal(svgs.length, 2)
      assert.equal(svgs[0]!.getAttribute("aria-hidden"), "true")
      assert.equal(svgs[1]!.getAttribute("aria-hidden"), "true")

      enButtons[0]!.dispatch("click")
      assert.equal(removed, 1)

      // Chinese locale
      languagePref.value = "zh-Hans"
      render(
        h("div", null, [
          h(
            FilterChip,
            {
              className: "tag-filter active",
              removeLabel: t("removeTagFilterAria", "机器学习"),
            },
            h("span", { className: "tag-filter-name" }, "机器学习"),
          ),
          h(
            FilterChip,
            {
              className: "desk-tag-chip",
              removeLabel: t("removeYearFilterAria", 2024),
            },
            h("span", null, "2024"),
          ),
        ]),
        root as unknown as Element,
      )

      const zhButtons = findAll(root, (el) => el.localName === "button")
      assert.equal(zhButtons[0]!.getAttribute("aria-label"), "移除标签筛选：机器学习")
      assert.equal(zhButtons[1]!.getAttribute("aria-label"), "移除年份筛选：2024")
    })
  } finally {
    languagePref.value = prevLang
  }
})
