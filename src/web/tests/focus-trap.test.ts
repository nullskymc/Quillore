import assert from "node:assert/strict"
import test from "node:test"
import { createFocusTrap, getActiveTrapCount, getFocusableElements } from "../src/components/focus-trap.ts"

class MockElement {
  tagName: string
  attrs = new Map<string, string>()
  children: MockElement[] = []
  parentElement: MockElement | null = null
  ownerDocument: MockDocument
  disabled = false
  focusCount = 0
  selectCount = 0
  style: { display?: string; visibility?: string } = {}

  constructor(doc: MockDocument, tagName: string, attrs?: Record<string, string>, withInertSupport = true) {
    this.ownerDocument = doc
    this.tagName = tagName.toUpperCase()
    if (attrs) {
      for (const [key, value] of Object.entries(attrs)) {
        this.setAttribute(key, value)
      }
    }
    if (withInertSupport) {
      Object.defineProperty(this, "inert", {
        configurable: true,
        enumerable: true,
        get: () => this.attrs.has("inert"),
        set: (value: boolean) => {
          if (value) this.attrs.set("inert", "")
          else this.attrs.delete("inert")
        },
      })
    }
  }

  get isConnected(): boolean {
    let cur: MockElement | null = this
    while (cur) {
      if (cur === this.ownerDocument.body) return true
      cur = cur.parentElement
    }
    return false
  }

  appendChild(child: MockElement): MockElement {
    if (child.parentElement) child.parentElement.removeChild(child)
    child.parentElement = this
    this.children.push(child)
    return child
  }

  removeChild(child: MockElement): MockElement {
    const idx = this.children.indexOf(child)
    if (idx !== -1) this.children.splice(idx, 1)
    child.parentElement = null
    return child
  }

  remove(): void {
    this.parentElement?.removeChild(this)
  }

  contains(other: MockElement | null): boolean {
    let cur: MockElement | null = other
    while (cur) {
      if (cur === this) return true
      cur = cur.parentElement
    }
    return false
  }

  setAttribute(name: string, value: string): void {
    const lower = name.toLowerCase()
    this.attrs.set(lower, value)
    if (lower === "disabled") this.disabled = true
  }

  getAttribute(name: string): string | null {
    return this.attrs.get(name.toLowerCase()) ?? null
  }

  hasAttribute(name: string): boolean {
    return this.attrs.has(name.toLowerCase())
  }

  removeAttribute(name: string): void {
    const lower = name.toLowerCase()
    this.attrs.delete(lower)
    if (lower === "disabled") this.disabled = false
  }

  matchesSingle(selector: string): boolean {
    const s = selector.trim()
    if (s === "main") return this.tagName === "MAIN"
    if (s === "[role='main']") return this.getAttribute("role") === "main"
    if (s === "[hidden]") return this.hasAttribute("hidden")
    if (s === "[inert]") return this.hasAttribute("inert")
    if (s === "a[href]") return this.tagName === "A" && this.hasAttribute("href")
    if (s === "button:not(:disabled)") return this.tagName === "BUTTON" && !this.disabled && !this.hasAttribute("disabled")
    if (s === "input:not(:disabled):not([type='hidden'])") {
      return this.tagName === "INPUT" && !this.disabled && !this.hasAttribute("disabled") && this.getAttribute("type") !== "hidden"
    }
    if (s === "select:not(:disabled)") return this.tagName === "SELECT" && !this.disabled && !this.hasAttribute("disabled")
    if (s === "textarea:not(:disabled)") return this.tagName === "TEXTAREA" && !this.disabled && !this.hasAttribute("disabled")
    if (s === "[tabindex]:not([tabindex='-1'])") {
      return this.hasAttribute("tabindex") && this.getAttribute("tabindex") !== "-1"
    }
    return false
  }

  matches(selectorList: string): boolean {
    return selectorList.split(",").some((part) => this.matchesSingle(part))
  }

  closest(selectorList: string): MockElement | null {
    let cur: MockElement | null = this
    while (cur) {
      if (cur.matches(selectorList)) return cur
      cur = cur.parentElement
    }
    return null
  }

  querySelectorAll(selectorList: string): MockElement[] {
    const out: MockElement[] = []
    const walk = (node: MockElement) => {
      for (const child of node.children) {
        if (child.matches(selectorList)) out.push(child)
        walk(child)
      }
    }
    walk(this)
    return out
  }

  querySelector(selectorList: string): MockElement | null {
    return this.querySelectorAll(selectorList)[0] ?? null
  }

  focus(): void {
    this.focusCount += 1
    this.ownerDocument.activeElement = this
  }

  select(): void {
    this.selectCount += 1
  }
}

class MockDocument {
  body: MockElement
  activeElement: MockElement | null = null
  defaultView: { getComputedStyle: (el: MockElement) => { display: string; visibility: string } }
  private listeners = new Map<string, Set<(event: unknown) => void>>()
  private withInertSupport: boolean

  constructor(withInertSupport = true) {
    this.withInertSupport = withInertSupport
    this.defaultView = {
      getComputedStyle: (el: MockElement) => ({
        display: el.style.display ?? "block",
        visibility: el.style.visibility ?? "visible",
      }),
    }
    this.body = new MockElement(this, "body", undefined, withInertSupport)
    this.activeElement = this.body
  }

  createElement(tag: string, attrs?: Record<string, string>): MockElement {
    return new MockElement(this, tag, attrs, this.withInertSupport)
  }

  querySelector(selectorList: string): MockElement | null {
    return this.body.querySelector(selectorList)
  }

  addEventListener(type: string, listener: (event: unknown) => void): void {
    let set = this.listeners.get(type)
    if (!set) {
      set = new Set()
      this.listeners.set(type, set)
    }
    set.add(listener)
  }

  removeEventListener(type: string, listener: (event: unknown) => void): void {
    this.listeners.get(type)?.delete(listener)
  }

  dispatchKeyDown(key: string, opts: { shiftKey?: boolean } = {}): { defaultPrevented: boolean; propagationStopped: boolean } {
    const event = {
      key,
      shiftKey: Boolean(opts.shiftKey),
      defaultPrevented: false,
      propagationStopped: false,
      preventDefault() {
        this.defaultPrevented = true
      },
      stopPropagation() {
        this.propagationStopped = true
      },
    }
    for (const listener of [...(this.listeners.get("keydown") ?? [])]) {
      listener(event)
    }
    return event
  }

  dispatchFocusIn(target: MockElement): void {
    this.activeElement = target
    const event = { target }
    for (const listener of [...(this.listeners.get("focusin") ?? [])]) {
      listener(event)
    }
  }
}

function createAppFixture(withInertSupport = true) {
  const doc = new MockDocument(withInertSupport)
  const root = doc.createElement("div", { id: "app" })
  const appShell = doc.createElement("div", { class: "app browse" })
  const main = doc.createElement("main")
  const triggerBtn = doc.createElement("button")
  main.appendChild(triggerBtn)
  appShell.appendChild(main)
  root.appendChild(appShell)
  doc.body.appendChild(root)
  triggerBtn.focus()
  return { doc, root, appShell, main, triggerBtn }
}

test("getFocusableElements filters disabled, hidden, tabindex=-1, and invisible controls", () => {
  const { doc } = createAppFixture()
  const dialog = doc.createElement("div", { role: "dialog" })
  const closeBtn = doc.createElement("button")
  const disabledBtn = doc.createElement("button", { disabled: "" })
  const textInput = doc.createElement("input", { type: "text" })
  const hiddenInput = doc.createElement("input", { type: "hidden" })
  const hiddenBtn = doc.createElement("button", { hidden: "" })
  const displayNoneBtn = doc.createElement("button")
  displayNoneBtn.style.display = "none"
  const visibilityHiddenBtn = doc.createElement("button")
  visibilityHiddenBtn.style.visibility = "hidden"
  const negTab = doc.createElement("div", { tabindex: "-1" })
  const posTab = doc.createElement("div", { tabindex: "0" })
  const link = doc.createElement("a", { href: "https://example.com" })
  const select = doc.createElement("select")
  const textarea = doc.createElement("textarea")

  for (const el of [
    closeBtn,
    disabledBtn,
    textInput,
    hiddenInput,
    hiddenBtn,
    displayNoneBtn,
    visibilityHiddenBtn,
    negTab,
    posTab,
    link,
    select,
    textarea,
  ]) {
    dialog.appendChild(el)
  }

  const focusables = getFocusableElements(dialog as unknown as HTMLElement)
  assert.deepEqual(focusables, [closeBtn, textInput, posTab, link, select, textarea])
})

test("createFocusTrap moves initial focus to explicit target, traps Tab/Shift+Tab, and restores focus on close", () => {
  const { doc, root, appShell, triggerBtn } = createAppFixture()
  const backdrop = doc.createElement("div", { class: "modal-backdrop" })
  const dialog = doc.createElement("div", { class: "modal-window", role: "dialog", tabindex: "-1" })
  const closeBtn = doc.createElement("button")
  const input = doc.createElement("input", { type: "text" })
  const submitBtn = doc.createElement("button")
  dialog.appendChild(closeBtn)
  dialog.appendChild(input)
  dialog.appendChild(submitBtn)
  backdrop.appendChild(dialog)
  root.appendChild(backdrop)

  let escaped = false
  const cleanup = createFocusTrap({
    container: dialog as unknown as HTMLElement,
    initialFocus: () => input as unknown as HTMLElement,
    selectInitialFocus: true,
    onEscape: () => {
      escaped = true
    },
    documentRef: doc as unknown as Document,
  })

  // Initial focus moved to input and selected
  assert.equal(doc.activeElement, input)
  assert.equal(input.selectCount, 1)
  // Background marked inert
  assert.equal(appShell.hasAttribute("inert"), true)
  assert.equal(backdrop.hasAttribute("inert"), false)

  // Tab from last wraps to first
  submitBtn.focus()
  const tabWrap = doc.dispatchKeyDown("Tab")
  assert.equal(tabWrap.defaultPrevented, true)
  assert.equal(doc.activeElement, closeBtn)

  // Shift+Tab from first wraps to last
  const shiftTabWrap = doc.dispatchKeyDown("Tab", { shiftKey: true })
  assert.equal(shiftTabWrap.defaultPrevented, true)
  assert.equal(doc.activeElement, submitBtn)

  // Escape calls onEscape
  const esc = doc.dispatchKeyDown("Escape")
  assert.equal(esc.defaultPrevented, true)
  assert.equal(escaped, true)

  // Cleanup restores inert and returns focus to triggerBtn
  cleanup()
  assert.equal(appShell.hasAttribute("inert"), false)
  assert.equal(doc.activeElement, triggerBtn)
  assert.equal(getActiveTrapCount(), 0)
})

test("createFocusTrap respects busy escapeDisabled guard and dynamic focusable changes", () => {
  const { doc, root } = createAppFixture()
  const backdrop = doc.createElement("div", { class: "modal-backdrop" })
  const dialog = doc.createElement("div", { class: "modal-window", role: "dialog", tabindex: "-1" })
  const closeBtn = doc.createElement("button")
  dialog.appendChild(closeBtn)
  backdrop.appendChild(dialog)
  root.appendChild(backdrop)

  let busy = true
  let escapeCount = 0
  const cleanup = createFocusTrap({
    container: dialog as unknown as HTMLElement,
    onEscape: () => {
      escapeCount += 1
    },
    escapeDisabled: () => busy,
    documentRef: doc as unknown as Document,
  })

  // Initially only closeBtn exists (like ConflictsModal loading state)
  assert.equal(doc.activeElement, closeBtn)
  const singleTab = doc.dispatchKeyDown("Tab")
  assert.equal(singleTab.defaultPrevented, true)
  assert.equal(doc.activeElement, closeBtn)

  // Escape blocked while busy
  doc.dispatchKeyDown("Escape")
  assert.equal(escapeCount, 0)

  // Async load / tab switch adds new controls dynamically
  const textarea = doc.createElement("textarea")
  const saveBtn = doc.createElement("button")
  dialog.appendChild(textarea)
  dialog.appendChild(saveBtn)

  // Shift+Tab from closeBtn now wraps to the newly added saveBtn
  doc.dispatchKeyDown("Tab", { shiftKey: true })
  assert.equal(doc.activeElement, saveBtn)

  // Tab from saveBtn wraps back to closeBtn
  doc.dispatchKeyDown("Tab")
  assert.equal(doc.activeElement, closeBtn)

  // Once not busy, Escape works
  busy = false
  doc.dispatchKeyDown("Escape")
  assert.equal(escapeCount, 1)

  cleanup()
})

test("createFocusTrap falls back to dialog container when empty and to main landmark when trigger is disconnected", () => {
  const { doc, root, main, triggerBtn } = createAppFixture()
  const backdrop = doc.createElement("div", { class: "modal-backdrop" })
  const dialog = doc.createElement("div", { class: "modal-window", role: "dialog" })
  backdrop.appendChild(dialog)
  root.appendChild(backdrop)

  const cleanup = createFocusTrap({
    container: dialog as unknown as HTMLElement,
    documentRef: doc as unknown as Document,
  })

  assert.equal(doc.activeElement, dialog)
  assert.equal(dialog.getAttribute("tabindex"), "-1")

  // Tab on empty dialog keeps focus on dialog
  const ev = doc.dispatchKeyDown("Tab")
  assert.equal(ev.defaultPrevented, true)
  assert.equal(doc.activeElement, dialog)

  // Simulate transient context menu button being removed before close
  triggerBtn.remove()
  assert.equal(triggerBtn.isConnected, false)

  cleanup()
  assert.equal(doc.activeElement, main)
})

test("createFocusTrap falls back to aria-hidden='true' when inert is unsupported and supports nested modals", () => {
  const { doc, root, appShell, triggerBtn } = createAppFixture(false)
  const existingHidden = doc.createElement("div", { "aria-hidden": "true" })
  root.appendChild(existingHidden)

  const backdrop1 = doc.createElement("div", { class: "modal-backdrop" })
  const dialog1 = doc.createElement("div", { role: "dialog", tabindex: "-1" })
  const btn1 = doc.createElement("button")
  dialog1.appendChild(btn1)
  backdrop1.appendChild(dialog1)
  root.appendChild(backdrop1)

  let esc1 = 0
  const cleanup1 = createFocusTrap({
    container: dialog1 as unknown as HTMLElement,
    onEscape: () => {
      esc1 += 1
    },
    documentRef: doc as unknown as Document,
  })

  assert.equal(appShell.getAttribute("aria-hidden"), "true")
  assert.equal(doc.activeElement, btn1)

  // Open second modal on top of first
  const backdrop2 = doc.createElement("div", { class: "modal-backdrop" })
  const dialog2 = doc.createElement("div", { role: "dialog", tabindex: "-1" })
  const btn2 = doc.createElement("button")
  dialog2.appendChild(btn2)
  backdrop2.appendChild(dialog2)
  root.appendChild(backdrop2)

  let esc2 = 0
  const cleanup2 = createFocusTrap({
    container: dialog2 as unknown as HTMLElement,
    onEscape: () => {
      esc2 += 1
    },
    documentRef: doc as unknown as Document,
  })

  assert.equal(doc.activeElement, btn2)
  assert.equal(backdrop1.getAttribute("aria-hidden"), "true")
  assert.equal(appShell.getAttribute("aria-hidden"), "true")

  // Escape only triggers topmost modal
  doc.dispatchKeyDown("Escape")
  assert.equal(esc2, 1)
  assert.equal(esc1, 0)

  // Focusin outside topmost modal redirects inside dialog2
  doc.dispatchFocusIn(btn1)
  assert.equal(doc.activeElement, btn2)

  // Closing modal 2 restores modal 1 as active and keeps appShell hidden
  cleanup2()
  assert.equal(backdrop1.getAttribute("aria-hidden"), null)
  assert.equal(appShell.getAttribute("aria-hidden"), "true")

  // Closing modal 1 removes aria-hidden from appShell but preserves pre-existing aria-hidden="true"
  cleanup1()
  assert.equal(appShell.getAttribute("aria-hidden"), null)
  assert.equal(existingHidden.getAttribute("aria-hidden"), "true")
  assert.equal(doc.activeElement, triggerBtn)
})
