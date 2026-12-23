import assert from "node:assert/strict"
import test from "node:test"
import {
  capturePopoverPreviousFocus,
  createPopoverFocusController,
  restorePopoverFocus,
  type PopoverDocumentLike,
  type PopoverFocusElementLike,
  type PopoverModalStackLike,
} from "../src/components/popover-focus"

class FakeElement implements PopoverFocusElementLike {
  readonly id: string
  isConnected = true
  focusCount = 0
  private role: string | null
  private parent: FakeElement | null = null
  private readonly doc: FakeDocument

  constructor(doc: FakeDocument, id: string, opts?: { role?: string; parent?: FakeElement | null }) {
    this.doc = doc
    this.id = id
    this.role = opts?.role ?? null
    this.parent = opts?.parent ?? null
  }

  focus(): void {
    this.focusCount += 1
    this.doc.activeElement = this
  }

  closest(selector: string): FakeElement | null {
    if (selector !== '[role="dialog"]') return null
    let cur: FakeElement | null = this
    while (cur) {
      if (cur.role === "dialog") return cur
      cur = cur.parent
    }
    return null
  }
}

class FakeDocument implements PopoverDocumentLike {
  activeElement: FakeElement | null = null
}

class FakeModalStack implements PopoverModalStackLike {
  size = 0
  getStackSize(): number {
    return this.size
  }
}

test("restores focus to connected trigger on Escape or item commit", () => {
  const doc = new FakeDocument()
  const stack = new FakeModalStack()
  const trigger = new FakeElement(doc, "trigger")
  const searchInput = new FakeElement(doc, "search-input")

  trigger.focus()
  const controller = createPopoverFocusController({ doc, stack })

  // Popover opens and moves focus into inner search input.
  controller.onOpen()
  searchInput.focus()
  assert.equal(doc.activeElement, searchInput)

  // Popover unmounts on Escape or item commit (focus drops to body/null).
  doc.activeElement = null
  const restored = controller.onClose(trigger)
  assert.equal(restored, true)
  assert.equal(doc.activeElement, trigger)
  assert.equal(trigger.focusCount, 2)
})

test("prefers triggerRef over captured activeElement for WKWebView mouse clicks", () => {
  const doc = new FakeDocument()
  const stack = new FakeModalStack()
  const body = new FakeElement(doc, "body")
  const trigger = new FakeElement(doc, "trigger")
  const input = new FakeElement(doc, "input")

  // Simulate macOS WKWebView where clicking a button does not focus it.
  doc.activeElement = body
  const controller = createPopoverFocusController({ doc, stack })
  controller.onOpen()
  input.focus()

  // Dismiss via Escape: should focus trigger rather than body.
  doc.activeElement = body
  const restored = controller.onClose(trigger)
  assert.equal(restored, true)
  assert.equal(doc.activeElement, trigger)
  assert.equal(trigger.focusCount, 1)
  assert.equal(body.focusCount, 0)
})

test("suppresses focus restoration on outside pointer clicks and resets on next open", () => {
  const doc = new FakeDocument()
  const stack = new FakeModalStack()
  const trigger = new FakeElement(doc, "trigger")
  const outsideControl = new FakeElement(doc, "outside-control")
  const input = new FakeElement(doc, "input")

  trigger.focus()
  const controller = createPopoverFocusController({ doc, stack })
  controller.onOpen()
  input.focus()

  // Outside pointerdown suppresses focus restore so outside click keeps focus.
  controller.suppressNextRestore()
  outsideControl.focus()
  const restoredOnOutside = controller.onClose(trigger)
  assert.equal(restoredOnOutside, false)
  assert.equal(doc.activeElement, outsideControl)
  assert.equal(trigger.focusCount, 1)

  // Re-opening resets suppression so subsequent Escape restores focus.
  controller.onOpen()
  input.focus()
  doc.activeElement = null
  const restoredOnNextClose = controller.onClose(trigger)
  assert.equal(restoredOnNextClose, true)
  assert.equal(doc.activeElement, trigger)
  assert.equal(trigger.focusCount, 2)
})

test("falls back to captured element when trigger is detached and skips if both are detached", () => {
  const doc = new FakeDocument()
  const stack = new FakeModalStack()
  const fallback = new FakeElement(doc, "fallback")
  const trigger = new FakeElement(doc, "trigger")

  fallback.focus()
  const controller = createPopoverFocusController({ doc, stack })
  controller.onOpen()

  // Trigger detaches before close -> falls back to connected previousFocus.
  trigger.isConnected = false
  doc.activeElement = null
  const restoredFallback = controller.onClose(trigger)
  assert.equal(restoredFallback, true)
  assert.equal(doc.activeElement, fallback)
  assert.equal(trigger.focusCount, 0)

  // Both detached -> skips restoration without throwing.
  controller.onOpen()
  fallback.isConnected = false
  doc.activeElement = null
  const beforeFallbackCount = fallback.focusCount
  const restoredNone = controller.onClose(trigger)
  assert.equal(restoredNone, false)
  assert.equal(fallback.focusCount, beforeFallbackCount)
  assert.equal(doc.activeElement, null)
})

test("skips focus restoration when a modal dialog is active in modalStack", () => {
  const doc = new FakeDocument()
  const stack = new FakeModalStack()
  const trigger = new FakeElement(doc, "trigger")
  const modalInput = new FakeElement(doc, "modal-input")

  trigger.focus()
  const controller = createPopoverFocusController({ doc, stack })
  controller.onOpen()

  // Tag context menu opens a rename/merge modal dialog.
  stack.size = 1
  modalInput.focus()

  const restored = controller.onClose(trigger)
  assert.equal(restored, false)
  assert.equal(doc.activeElement, modalInput)
  assert.equal(trigger.focusCount, 1)
})

test("skips focus restoration when focus is inside another role=dialog", () => {
  const doc = new FakeDocument()
  const stack = new FakeModalStack()
  const trigger = new FakeElement(doc, "trigger")
  const otherDialog = new FakeElement(doc, "other-dialog", { role: "dialog" })
  const otherDialogInput = new FakeElement(doc, "other-dialog-input", { parent: otherDialog })

  trigger.focus()
  otherDialogInput.focus()

  const restored = restorePopoverFocus({
    trigger,
    previousFocus: trigger,
    doc,
    stack,
  })
  assert.equal(restored, false)
  assert.equal(doc.activeElement, otherDialogInput)
  assert.equal(trigger.focusCount, 1)
})

test("capturePopoverPreviousFocus ignores non-focusable activeElement", () => {
  const doc = { activeElement: {} as PopoverFocusElementLike }
  assert.equal(capturePopoverPreviousFocus(doc), null)
  assert.equal(capturePopoverPreviousFocus(null), null)
})
