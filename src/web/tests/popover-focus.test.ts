import assert from "node:assert/strict"
import test from "node:test"
import { h, render } from "preact"
import {
  capturePopoverPreviousFocus,
  restorePopoverFocus,
  usePopoverFocusRestore,
  type PopoverDocumentLike,
  type PopoverFocusableLike,
  type PopoverModalStackLike,
} from "../src/components/popover-focus"

class FakeNode {
  parentNode: FakeNode | null = null
  childNodes: FakeNode[] = []
  nodeType = 1

  get firstChild(): FakeNode | null {
    return this.childNodes[0] ?? null
  }

  get nextSibling(): FakeNode | null {
    if (!this.parentNode) return null
    const idx = this.parentNode.childNodes.indexOf(this)
    return idx >= 0 ? (this.parentNode.childNodes[idx + 1] ?? null) : null
  }

  appendChild<T extends FakeNode>(child: T): T {
    return this.insertBefore(child, null)
  }

  insertBefore<T extends FakeNode>(child: T, before: FakeNode | null): T {
    if (child.parentNode) {
      child.parentNode.removeChild(child)
    }
    child.parentNode = this
    if (!before) {
      this.childNodes.push(child)
    } else {
      const idx = this.childNodes.indexOf(before)
      if (idx >= 0) this.childNodes.splice(idx, 0, child)
      else this.childNodes.push(child)
    }
    return child
  }

  removeChild<T extends FakeNode>(child: T): T {
    const idx = this.childNodes.indexOf(child)
    if (idx >= 0) this.childNodes.splice(idx, 1)
    child.parentNode = null
    return child
  }
}

class FakeText extends FakeNode {
  data: string
  constructor(data: string) {
    super()
    this.nodeType = 3
    this.data = data
  }
}

class FakeElement extends FakeNode implements PopoverFocusableLike {
  readonly tagName: string
  readonly id: string
  readonly namespaceURI = "http://www.w3.org/1999/xhtml"
  isConnected = true
  attrs = new Map<string, string>()
  focusCount = 0
  private readonly doc: FakeDocument

  constructor(doc: FakeDocument, tagName: string, id = "") {
    super()
    this.doc = doc
    this.tagName = tagName.toLowerCase()
    this.id = id
  }

  focus(): void {
    this.focusCount += 1
    this.doc.activeElement = this
  }

  setAttribute(name: string, value: string): void {
    this.attrs.set(name, value)
  }

  removeAttribute(name: string): void {
    this.attrs.delete(name)
  }

  getAttribute(name: string): string | null {
    return this.attrs.get(name) ?? null
  }

  closest(selector: string): FakeElement | null {
    let cur: FakeNode | null = this
    while (cur) {
      if (cur instanceof FakeElement) {
        if (selector === '[role="dialog"]' && cur.getAttribute("role") === "dialog") {
          return cur
        }
      }
      cur = cur.parentNode
    }
    return null
  }
}

class FakeDocument implements PopoverDocumentLike {
  activeElement: FakeElement | null = null

  createElement(tagName: string): FakeElement {
    return new FakeElement(this, tagName)
  }

  createElementNS(_ns: string, tagName: string): FakeElement {
    return new FakeElement(this, tagName)
  }

  createTextNode(text: string): FakeText {
    return new FakeText(text)
  }
}

function createFakeStack(size = 0): PopoverModalStackLike & { size: number } {
  return {
    size,
    getStackSize() {
      return this.size
    },
  }
}

function withFakeDom(fn: (doc: FakeDocument, root: FakeElement) => void): void {
  const prevDoc = (globalThis as { document?: unknown }).document
  const doc = new FakeDocument()
  const root = new FakeElement(doc, "div", "root")
  ;(globalThis as { document?: unknown }).document = doc
  try {
    fn(doc, root)
  } finally {
    render(null, root as unknown as Element)
    if (prevDoc === undefined) {
      delete (globalThis as { document?: unknown }).document
    } else {
      ;(globalThis as { document?: unknown }).document = prevDoc
    }
  }
}

test("restorePopoverFocus prefers connected triggerRef over captured fallback (e.g., macOS mouse click)", () => {
  const doc = new FakeDocument()
  const body = new FakeElement(doc, "body", "body")
  const trigger = new FakeElement(doc, "button", "trigger")
  const previous = new FakeElement(doc, "button", "previous")
  doc.activeElement = body

  const restored = restorePopoverFocus({
    trigger,
    fallback: previous,
    doc,
    modalStack: createFakeStack(0),
  })

  assert.equal(restored, true)
  assert.equal(doc.activeElement, trigger)
  assert.equal(trigger.focusCount, 1)
  assert.equal(previous.focusCount, 0)
})

test("restorePopoverFocus falls back to captured element when trigger is detached or null", () => {
  const doc = new FakeDocument()
  const trigger = new FakeElement(doc, "button", "trigger")
  trigger.isConnected = false
  const fallback = new FakeElement(doc, "button", "fallback")
  doc.activeElement = fallback

  const captured = capturePopoverPreviousFocus(doc)
  doc.activeElement = null

  const restored = restorePopoverFocus({
    trigger,
    fallback: captured,
    doc,
    modalStack: createFakeStack(0),
  })

  assert.equal(restored, true)
  assert.equal(doc.activeElement, fallback)
  assert.equal(trigger.focusCount, 0)
  assert.equal(fallback.focusCount, 1)
})

test("restorePopoverFocus skips detached trigger and detached fallback", () => {
  const doc = new FakeDocument()
  const trigger = new FakeElement(doc, "button", "trigger")
  const fallback = new FakeElement(doc, "button", "fallback")
  trigger.isConnected = false
  fallback.isConnected = false

  const restored = restorePopoverFocus({
    trigger,
    fallback,
    doc,
    modalStack: createFakeStack(0),
  })

  assert.equal(restored, false)
  assert.equal(trigger.focusCount, 0)
  assert.equal(fallback.focusCount, 0)
})

test("restorePopoverFocus skips restoration when a modal dialog is active on modalStack", () => {
  const doc = new FakeDocument()
  const trigger = new FakeElement(doc, "button", "trigger")
  const modalInput = new FakeElement(doc, "input", "modal-input")
  doc.activeElement = modalInput

  const restored = restorePopoverFocus({
    trigger,
    fallback: null,
    doc,
    modalStack: createFakeStack(1),
  })

  assert.equal(restored, false)
  assert.equal(doc.activeElement, modalInput)
  assert.equal(trigger.focusCount, 0)
})

test("restorePopoverFocus skips restoration when focus is inside another role=dialog", () => {
  const doc = new FakeDocument()
  const trigger = new FakeElement(doc, "button", "trigger")
  const otherDialog = new FakeElement(doc, "div", "other-dialog")
  otherDialog.setAttribute("role", "dialog")
  const otherInput = otherDialog.appendChild(new FakeElement(doc, "input", "other-input"))
  doc.activeElement = otherInput

  const restored = restorePopoverFocus({
    trigger,
    fallback: null,
    doc,
    modalStack: createFakeStack(0),
  })

  assert.equal(restored, false)
  assert.equal(doc.activeElement, otherInput)
  assert.equal(trigger.focusCount, 0)
})

test("usePopoverFocusRestore restores trigger focus on Escape or item commit", () => {
  withFakeDom((doc, root) => {
    const trigger = new FakeElement(doc, "button", "chip-add")
    const input = new FakeElement(doc, "input", "popover-input")
    const body = new FakeElement(doc, "body", "body")
    const stack = createFakeStack(0)
    const triggerRef = { current: trigger }

    function Harness({ open }: { open: boolean }) {
      usePopoverFocusRestore({ open, triggerRef, doc, modalStack: stack })
      return h("div", null, open ? h("span", null, "open") : null)
    }

    // Initial closed render should not focus trigger.
    doc.activeElement = body
    render(h(Harness, { open: false }), root as unknown as Element)
    assert.equal(trigger.focusCount, 0)

    // Open popover and move focus to inner input.
    render(h(Harness, { open: true }), root as unknown as Element)
    input.focus()
    assert.equal(doc.activeElement, input)

    // Close via Escape or item commit (popover unmounts -> focus drops to body before layout effect).
    doc.activeElement = body
    render(h(Harness, { open: false }), root as unknown as Element)
    assert.equal(doc.activeElement, trigger)
    assert.equal(trigger.focusCount, 1)
  })
})

test("usePopoverFocusRestore suppresses focus restoration on outside pointer click and resets on reopen", () => {
  withFakeDom((doc, root) => {
    const trigger = new FakeElement(doc, "button", "tag-panel-toggle")
    const outsideTarget = new FakeElement(doc, "button", "outside-btn")
    const stack = createFakeStack(0)
    const triggerRef = { current: trigger }
    let suppressNextRestore: (() => void) | null = null

    function Harness({ open }: { open: boolean }) {
      const api = usePopoverFocusRestore({ open, triggerRef, doc, modalStack: stack })
      suppressNextRestore = api.suppressNextRestore
      return h("div", null)
    }

    render(h(Harness, { open: false }), root as unknown as Element)
    render(h(Harness, { open: true }), root as unknown as Element)

    // Outside pointerdown suppresses restore and focuses the outside target.
    outsideTarget.focus()
    suppressNextRestore!()
    render(h(Harness, { open: false }), root as unknown as Element)
    assert.equal(doc.activeElement, outsideTarget)
    assert.equal(trigger.focusCount, 0)

    // Reopen and close via Escape -> focus restoration works again.
    render(h(Harness, { open: true }), root as unknown as Element)
    doc.activeElement = null
    render(h(Harness, { open: false }), root as unknown as Element)
    assert.equal(doc.activeElement, trigger)
    assert.equal(trigger.focusCount, 1)
  })
})

test("usePopoverFocusRestore does not steal focus when modal opens before popover closes", () => {
  withFakeDom((doc, root) => {
    const trigger = new FakeElement(doc, "button", "tag-panel-toggle")
    const modalInput = new FakeElement(doc, "input", "rename-tag-input")
    const stack = createFakeStack(0)
    const triggerRef = { current: trigger }

    function Harness({ open }: { open: boolean }) {
      usePopoverFocusRestore({ open, triggerRef, doc, modalStack: stack })
      return h("div", null)
    }

    render(h(Harness, { open: false }), root as unknown as Element)
    render(h(Harness, { open: true }), root as unknown as Element)

    // A modal opens (e.g., Rename/Merge tag from tag context menu).
    stack.size = 1
    modalInput.focus()
    render(h(Harness, { open: false }), root as unknown as Element)

    assert.equal(doc.activeElement, modalInput)
    assert.equal(trigger.focusCount, 0)
  })
})

test("usePopoverFocusRestore safely handles detached trigger when component returns null", () => {
  withFakeDom((doc, root) => {
    const trigger = new FakeElement(doc, "button", "tag-panel-toggle")
    const stack = createFakeStack(0)
    const triggerRef: { current: FakeElement | null } = { current: trigger }

    function Harness({ open }: { open: boolean }) {
      usePopoverFocusRestore({ open, triggerRef, doc, modalStack: stack })
      return h("div", null)
    }

    trigger.focus()
    render(h(Harness, { open: false }), root as unknown as Element)
    render(h(Harness, { open: true }), root as unknown as Element)

    // Trigger becomes detached (e.g., SidebarTagPanel returns null or item changes).
    trigger.isConnected = false
    triggerRef.current = null
    doc.activeElement = null

    render(h(Harness, { open: false }), root as unknown as Element)
    assert.equal(doc.activeElement, null)
    assert.equal(trigger.focusCount, 1) // Only the initial trigger.focus()
  })
})
