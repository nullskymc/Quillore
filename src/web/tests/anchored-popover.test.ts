import assert from "node:assert/strict"
import test from "node:test"
import { h, render, createRef } from "preact"
import {
  computeAnchoredPosition,
  handlePopoverKeyDown,
  handlePopoverPointerDown,
  restorePopoverTriggerFocus,
  type PopoverElementLike,
  type PopoverKeyEventLike,
} from "../src/components/anchored-position.ts"
import { DisclosureButton } from "../src/components/AriaPrimitives.tsx"

function makeKeyEvent(
  key: string,
  opts: { isComposing?: boolean; defaultPrevented?: boolean } = {},
) {
  let defaultPrevented = Boolean(opts.defaultPrevented)
  let propagationStopped = false
  const event: PopoverKeyEventLike = {
    key,
    isComposing: Boolean(opts.isComposing),
    get defaultPrevented() {
      return defaultPrevented
    },
    preventDefault() {
      defaultPrevented = true
    },
    stopPropagation() {
      propagationStopped = true
    },
  }
  return {
    event,
    get defaultPrevented() {
      return defaultPrevented
    },
    get propagationStopped() {
      return propagationStopped
    },
  }
}

class FakeEl implements PopoverElementLike {
  isConnected = true
  focusCount = 0
  children: FakeEl[] = []
  parent: FakeEl | null = null
  classes = new Set<string>()

  constructor(classNames: string[] = []) {
    for (const cls of classNames) this.classes.add(cls)
  }

  appendChild(child: FakeEl): FakeEl {
    child.parent = this
    this.children.push(child)
    return child
  }

  focus(): void {
    this.focusCount += 1
  }

  contains(node: unknown): boolean {
    if (node === this) return true
    for (const child of this.children) {
      if (child.contains(node)) return true
    }
    return false
  }

  closest(selector: string): FakeEl | null {
    const className = selector.startsWith(".") ? selector.slice(1) : null
    let cur: FakeEl | null = this
    while (cur) {
      if (className && cur.classes.has(className)) return cur
      cur = cur.parent
    }
    return null
  }
}

test("computeAnchoredPosition places overlay on preferred side when space is available", () => {
  const bottomStart = computeAnchoredPosition({
    anchorRect: { left: 100, top: 200, right: 124, bottom: 224 },
    overlaySize: { width: 280, height: 180 },
    viewport: { width: 1200, height: 800 },
    preferredSide: "bottom",
    align: "start",
    offset: 6,
    padding: 12,
  })
  assert.deepEqual(bottomStart, { left: 100, top: 230, side: "bottom", flipped: false })

  const topEnd = computeAnchoredPosition({
    anchorRect: { left: 900, top: 740, right: 1180, bottom: 772 },
    overlaySize: { width: 340, height: 220 },
    viewport: { width: 1200, height: 800 },
    preferredSide: "top",
    align: "end",
    offset: 8,
    padding: 12,
  })
  assert.deepEqual(topEnd, { left: 840, top: 512, side: "top", flipped: false })

  const rightEnd = computeAnchoredPosition({
    anchorRect: { left: 12, top: 700, right: 240, bottom: 740 },
    overlaySize: { width: 300, height: 260 },
    viewport: { width: 1200, height: 800 },
    preferredSide: "right",
    align: "end",
    offset: 8,
    padding: 12,
  })
  assert.deepEqual(rightEnd, { left: 248, top: 480, side: "right", flipped: false })
})

test("computeAnchoredPosition flips bottom to top near the bottom viewport edge", () => {
  const result = computeAnchoredPosition({
    anchorRect: { left: 860, top: 680, right: 884, bottom: 704 },
    overlaySize: { width: 280, height: 220 },
    viewport: { width: 1200, height: 760 },
    preferredSide: "bottom",
    align: "start",
    offset: 6,
    padding: 12,
  })
  assert.equal(result.side, "top")
  assert.equal(result.flipped, true)
  assert.equal(result.top, 680 - 6 - 220)
  assert.equal(result.left, 860)
})

test("computeAnchoredPosition flips top to bottom near the top viewport edge (wiki hover card)", () => {
  const result = computeAnchoredPosition({
    anchorRect: { left: 960, top: 24, right: 1080, bottom: 42 },
    overlaySize: { width: 280, height: 110 },
    viewport: { width: 1120, height: 700 },
    preferredSide: "top",
    align: "start",
    offset: 8,
    padding: 12,
  })
  assert.equal(result.side, "bottom")
  assert.equal(result.flipped, true)
  assert.equal(result.top, 42 + 8)
  // Clamped against right viewport edge: 1120 - 280 - 12 = 828
  assert.equal(result.left, 828)
})

test("computeAnchoredPosition uses fallbackSides and clamps all four viewport edges", () => {
  // Narrow viewport where SidebarTagPanel cannot fit on the right of the sidebar.
  const narrowTagPopover = computeAnchoredPosition({
    anchorRect: { left: 10, top: 520, right: 230, bottom: 556 },
    overlaySize: { width: 300, height: 280 },
    viewport: { width: 420, height: 600 },
    preferredSide: "right",
    align: "end",
    offset: 8,
    padding: 12,
    fallbackSides: ["top", "left"],
  })
  assert.equal(narrowTagPopover.side, "top")
  assert.equal(narrowTagPopover.flipped, true)
  assert.ok(narrowTagPopover.left >= 12)
  assert.ok(narrowTagPopover.left + 300 <= 420 - 12)
  assert.ok(narrowTagPopover.top >= 12)
  assert.ok(narrowTagPopover.top + 280 <= 600 - 12)

  // Oversized overlay clamps cleanly to padding on both axes.
  const oversized = computeAnchoredPosition({
    anchorRect: { left: -20, top: -10, right: 40, bottom: 20 },
    overlaySize: { width: 400, height: 500 },
    viewport: { width: 320, height: 300 },
    preferredSide: "bottom",
    align: "start",
    offset: 6,
    padding: 12,
  })
  assert.equal(oversized.left, 12)
  assert.equal(oversized.top, 12)
})

test("handlePopoverKeyDown respects inner Escape priority, blocks window fallback, and ignores IME/modals", () => {
  // Simulate SidebarTagPanel search input clearing tagQuery on first Escape.
  let tagQuery = "transformer"
  let popoverClosed = 0
  let deskCleared = 0

  const firstEsc = makeKeyEvent("Escape")
  // Inner input handler runs first in target/bubble phase:
  if (firstEsc.event.key === "Escape" && tagQuery) {
    firstEsc.event.preventDefault()
    firstEsc.event.stopPropagation()
    tagQuery = ""
  }
  // Popover listener should NOT dismiss when inner control prevented default:
  const dismissedFirst = handlePopoverKeyDown(firstEsc.event, {
    onDismiss: () => {
      popoverClosed += 1
    },
  })
  assert.equal(tagQuery, "")
  assert.equal(dismissedFirst, false)
  assert.equal(popoverClosed, 0)

  // Second Escape with empty tagQuery bubbles to popover:
  const secondEsc = makeKeyEvent("Escape")
  const dismissedSecond = handlePopoverKeyDown(secondEsc.event, {
    onDismiss: () => {
      popoverClosed += 1
    },
  })
  // Downstream window handler (app.tsx) checks defaultPrevented:
  if (!secondEsc.event.defaultPrevented && !secondEsc.propagationStopped) {
    deskCleared += 1
  }
  assert.equal(dismissedSecond, true)
  assert.equal(popoverClosed, 1)
  assert.equal(secondEsc.defaultPrevented, true)
  assert.equal(secondEsc.propagationStopped, true)
  assert.equal(deskCleared, 0)

  // IME composition Escape must be ignored.
  const imeEsc = makeKeyEvent("Escape", { isComposing: true })
  assert.equal(
    handlePopoverKeyDown(imeEsc.event, {
      onDismiss: () => {
        popoverClosed += 1
      },
    }),
    false,
  )
  assert.equal(popoverClosed, 1)

  // Escape while a modal or context menu is open must be ignored.
  const modalEsc = makeKeyEvent("Escape")
  assert.equal(
    handlePopoverKeyDown(modalEsc.event, {
      isModalOpen: () => true,
      onDismiss: () => {
        popoverClosed += 1
      },
    }),
    false,
  )
  const menuEsc = makeKeyEvent("Escape")
  assert.equal(
    handlePopoverKeyDown(menuEsc.event, {
      isContextMenuOpen: () => true,
      onDismiss: () => {
        popoverClosed += 1
      },
    }),
    false,
  )
  assert.equal(popoverClosed, 1)
})

test("handlePopoverPointerDown ignores inside clicks, trigger clicks, .ctx-menu, and active modals", () => {
  const popover = new FakeEl(["tag-popover"])
  const popoverChild = popover.appendChild(new FakeEl(["tag-filter"]))
  const trigger = new FakeEl(["tag-panel-toggle"])
  const ctxMenu = new FakeEl(["ctx-menu"])
  const ctxItem = ctxMenu.appendChild(new FakeEl(["ctx-item"]))
  const outside = new FakeEl(["desk-row"])

  let dismissed = 0
  const baseOpts = {
    popoverEl: popover,
    anchorEl: trigger,
    triggerEl: trigger,
    ignoreOutsideSelectors: [".ctx-menu"],
    onDismiss: () => {
      dismissed += 1
    },
  }

  assert.equal(handlePopoverPointerDown(popoverChild, baseOpts), false)
  assert.equal(handlePopoverPointerDown(trigger, baseOpts), false)
  assert.equal(handlePopoverPointerDown(ctxItem, baseOpts), false)
  assert.equal(handlePopoverPointerDown(outside, { ...baseOpts, isModalOpen: () => true }), false)
  assert.equal(dismissed, 0)

  assert.equal(handlePopoverPointerDown(outside, baseOpts), true)
  assert.equal(dismissed, 1)
})

test("restorePopoverTriggerFocus restores on Escape and programmatic close, skips outside click, disconnected trigger, and active modals", () => {
  const trigger = new FakeEl(["chip-add"])

  assert.equal(restorePopoverTriggerFocus(trigger, { reason: "escape" }), true)
  assert.equal(trigger.focusCount, 1)

  assert.equal(restorePopoverTriggerFocus(trigger, { reason: "programmatic" }), true)
  assert.equal(trigger.focusCount, 2)

  assert.equal(restorePopoverTriggerFocus(trigger, { reason: "outside-pointer" }), false)
  assert.equal(trigger.focusCount, 2)

  assert.equal(restorePopoverTriggerFocus(trigger, { reason: "escape", isModalOpen: () => true }), false)
  assert.equal(trigger.focusCount, 2)

  trigger.isConnected = false
  assert.equal(restorePopoverTriggerFocus(trigger, { reason: "escape" }), false)
  assert.equal(trigger.focusCount, 2)
})

test("DisclosureButton forwards ref to the underlying button element", () => {
  const ref = createRef<HTMLButtonElement>()
  const vnode = h(DisclosureButton, {
    ref,
    expanded: false,
    controls: "ingest-queue-drawer",
    className: "ingest-pill",
    children: "Queue",
  })

  // Render into a minimal DOM node to verify Preact assigns ref.current to the button.
  class MiniBtn {
    nodeType = 1
    localName = "button"
    parentNode: MiniBtn | null = null
    childNodes: MiniBtn[] = []
    attrs = new Map<string, string>()
    get firstChild() {
      return this.childNodes[0] ?? null
    }
    get nextSibling() {
      if (!this.parentNode) return null
      const idx = this.parentNode.childNodes.indexOf(this)
      return idx >= 0 ? (this.parentNode.childNodes[idx + 1] ?? null) : null
    }
    appendChild(node: MiniBtn) {
      node.parentNode = this
      this.childNodes.push(node)
      return node
    }
    insertBefore(node: MiniBtn, refNode: MiniBtn | null) {
      node.parentNode = this
      const idx = refNode ? this.childNodes.indexOf(refNode) : -1
      if (idx < 0) this.childNodes.push(node)
      else this.childNodes.splice(idx, 0, node)
      return node
    }
    removeChild(node: MiniBtn) {
      const idx = this.childNodes.indexOf(node)
      if (idx >= 0) this.childNodes.splice(idx, 1)
      node.parentNode = null
      return node
    }
    setAttribute(name: string, val: string) {
      this.attrs.set(name, String(val))
    }
    removeAttribute(name: string) {
      this.attrs.delete(name)
    }
  }

  const prevDoc = globalThis.document
  const root = new MiniBtn()
  Object.defineProperty(globalThis, "document", {
    configurable: true,
    value: {
      createElement: () => new MiniBtn(),
      createElementNS: () => new MiniBtn(),
      createTextNode: () => new MiniBtn(),
    },
  })
  try {
    render(vnode, root as unknown as Element)
    assert.ok(ref.current, "Expected DisclosureButton to forward ref to button element")
    assert.equal((ref.current as unknown as MiniBtn).attrs.get("aria-controls"), "ingest-queue-drawer")
    render(null, root as unknown as Element)
  } finally {
    Object.defineProperty(globalThis, "document", {
      configurable: true,
      value: prevDoc,
    })
  }
})
