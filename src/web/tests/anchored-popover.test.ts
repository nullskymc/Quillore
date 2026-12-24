import assert from "node:assert/strict"
import test from "node:test"
import { createRef, h, render } from "preact"

// Ensure preact/hooks effects flush deterministically in Node tests.
if (typeof (globalThis as Record<string, unknown>).requestAnimationFrame !== "function") {
  ;(globalThis as Record<string, unknown>).requestAnimationFrame = (cb: () => void) => {
    cb()
    return 0
  }
}
if (typeof (globalThis as Record<string, unknown>).cancelAnimationFrame !== "function") {
  ;(globalThis as Record<string, unknown>).cancelAnimationFrame = () => {}
}

const { computeAnchoredPosition } = await import("../src/components/anchored-position.ts")
const { AnchoredPopover } = await import("../src/components/AnchoredPopover.tsx")
const { DisclosureButton } = await import("../src/components/AriaPrimitives.tsx")
const { modalStack } = await import("../src/components/modal-focus.ts")

class MiniNode {
  nodeType: number
  parentNode: MiniElement | null = null
  childNodes: MiniNode[] = []
  isConnected = true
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
  contains(node: unknown): boolean {
    if (node === this) return true
    for (const child of this.childNodes) {
      if (child.contains(node)) return true
    }
    return false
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
  style: Record<string, string> = {}
  className = ""
  id = ""
  tabIndex = 0
  disabled = false
  onclick: unknown = null
  onkeydown: unknown = null
  focusCount = 0
  rect = { left: 100, top: 100, right: 180, bottom: 130, width: 80, height: 30 }

  constructor(tag: string) {
    super(1)
    this.localName = tag.toLowerCase()
  }

  get tagName(): string {
    return this.localName.toUpperCase()
  }

  get offsetWidth(): number {
    return this.rect.width
  }

  get offsetHeight(): number {
    return this.rect.height
  }

  get children(): MiniElement[] {
    return this.childNodes.filter((n): n is MiniElement => n instanceof MiniElement)
  }

  get parentElement(): MiniElement | null {
    return this.parentNode
  }

  querySelectorAll(_selector: string): MiniElement[] {
    return []
  }

  getBoundingClientRect() {
    return { ...this.rect }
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
    if (key === "class") this.className = String(value)
    if (key === "id") this.id = String(value)
    if (key === "tabindex") this.tabIndex = Number(value)
  }

  getAttribute(name: string): string | null {
    return this.attrs.get(name.toLowerCase()) ?? null
  }

  removeAttribute(name: string): void {
    this.attrs.delete(name.toLowerCase())
  }

  hasAttribute(name: string): boolean {
    return this.attrs.has(name.toLowerCase())
  }

  closest(selector: string): MiniElement | null {
    const classMatch = selector.startsWith(".") ? selector.slice(1) : null
    let cur: MiniElement | null = this
    while (cur) {
      if (classMatch && cur.className.split(/\s+/).includes(classMatch)) return cur
      cur = cur.parentNode
    }
    return null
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

  focus(): void {
    this.focusCount += 1
  }
}

interface MiniEnv {
  root: MiniElement
  dispatchBubbleKeyDown: (target: MiniElement, event: ReturnType<typeof makeKeyEvent>["event"]) => void
  dispatchCapturePointerDown: (target: MiniElement) => void
  windowEscapeCalls: () => number
}

function makeKeyEvent(key: string, opts: { isComposing?: boolean } = {}) {
  let defaultPrevented = false
  let propagationStopped = false
  const event = {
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

async function withMiniDom<T>(fn: (env: MiniEnv) => T | Promise<T>): Promise<T> {
  const g = globalThis as Record<string, unknown>
  const prevDoc = g.document
  const prevWin = g.window

  const docCapture = new Map<string, Set<(ev: unknown) => void>>()
  const docBubble = new Map<string, Set<(ev: unknown) => void>>()
  const winBubble = new Map<string, Set<(ev: unknown) => void>>()

  let windowEscapeCount = 0
  const windowEscapeListener = (ev: unknown) => {
    const keyEv = ev as { key?: string; defaultPrevented?: boolean }
    if (keyEv.key === "Escape" && !keyEv.defaultPrevented) {
      windowEscapeCount += 1
    }
  }

  const miniDoc = {
    activeElement: null as MiniElement | null,
    createElement: (tag: string) => new MiniElement(tag),
    createElementNS: (_ns: string, tag: string) => new MiniElement(tag),
    createTextNode: (text: string) => new MiniText(text),
    addEventListener(type: string, listener: (ev: unknown) => void, capture = false) {
      const map = capture ? docCapture : docBubble
      let set = map.get(type)
      if (!set) {
        set = new Set()
        map.set(type, set)
      }
      set.add(listener)
    },
    removeEventListener(type: string, listener: (ev: unknown) => void, capture = false) {
      const map = capture ? docCapture : docBubble
      map.get(type)?.delete(listener)
    },
  }

  const miniWin = {
    innerWidth: 1024,
    innerHeight: 768,
    addEventListener(type: string, listener: (ev: unknown) => void) {
      let set = winBubble.get(type)
      if (!set) {
        set = new Set()
        winBubble.set(type, set)
      }
      set.add(listener)
    },
    removeEventListener(type: string, listener: (ev: unknown) => void) {
      winBubble.get(type)?.delete(listener)
    },
  }
  miniWin.addEventListener("keydown", windowEscapeListener)

  g.document = miniDoc
  g.window = miniWin
  const root = new MiniElement("div")

  const dispatchBubbleKeyDown = (target: MiniElement, event: ReturnType<typeof makeKeyEvent>["event"]) => {
    let stopped = false
    const origStop = event.stopPropagation.bind(event)
    event.stopPropagation = () => {
      stopped = true
      origStop()
    }
    // Bubble from target up through DOM ancestors
    let cur: MiniElement | null = target
    while (cur && !stopped) {
      const listeners = cur.listeners.get("keydown")
      if (listeners) {
        for (const fn of [...listeners]) {
          fn.call(cur, { ...event, type: "keydown", target, currentTarget: cur })
        }
      }
      cur = cur.parentNode
    }
    // Bubble to document
    if (!stopped) {
      const docListeners = docBubble.get("keydown")
      if (docListeners) {
        for (const fn of [...docListeners]) {
          fn({ ...event, type: "keydown", target, currentTarget: miniDoc })
        }
      }
    }
    // Bubble to window (simulates app.tsx desk selection handler)
    if (!stopped) {
      const winListeners = winBubble.get("keydown")
      if (winListeners) {
        for (const fn of [...winListeners]) {
          fn({ ...event, type: "keydown", target, currentTarget: miniWin })
        }
      }
    }
  }

  const dispatchCapturePointerDown = (target: MiniElement) => {
    const docListeners = docCapture.get("pointerdown")
    if (docListeners) {
      for (const fn of [...docListeners]) {
        fn({ target })
      }
    }
  }

  try {
    return await fn({
      root,
      dispatchBubbleKeyDown,
      dispatchCapturePointerDown,
      windowEscapeCalls: () => windowEscapeCount,
    })
  } finally {
    render(null, root as unknown as Element)
    g.document = prevDoc
    g.window = prevWin
  }
}

test("computeAnchoredPosition places on preferred side with start, center, and end alignment", () => {
  const anchor = { left: 200, top: 200, right: 260, bottom: 230, width: 60, height: 30 }
  const overlay = { width: 160, height: 100 }
  const viewport = { width: 1000, height: 800 }

  const bottomStart = computeAnchoredPosition({ anchor, overlay, viewport, side: "bottom", align: "start", offset: 6, padding: 8 })
  assert.deepEqual(bottomStart, { left: 200, top: 236, side: "bottom", flipped: false })

  const bottomCenter = computeAnchoredPosition({ anchor, overlay, viewport, side: "bottom", align: "center", offset: 6, padding: 8 })
  assert.deepEqual(bottomCenter, { left: 150, top: 236, side: "bottom", flipped: false })

  const topEnd = computeAnchoredPosition({ anchor, overlay, viewport, side: "top", align: "end", offset: 8, padding: 8 })
  assert.deepEqual(topEnd, { left: 100, top: 92, side: "top", flipped: false })

  const rightEnd = computeAnchoredPosition({ anchor, overlay, viewport, side: "right", align: "end", offset: 8, padding: 12 })
  assert.deepEqual(rightEnd, { left: 268, top: 130, side: "right", flipped: false })
})

test("computeAnchoredPosition flips opposite side when preferred side overflows", () => {
  const viewport = { width: 800, height: 600 }

  // Bottom overflows -> flips above anchor (e.g. CollectionEditor near bottom of inspector)
  const flippedUp = computeAnchoredPosition({
    anchor: { left: 120, top: 540, right: 150, bottom: 570, width: 30, height: 30 },
    overlay: { width: 240, height: 180 },
    viewport,
    side: "bottom",
    align: "start",
    offset: 6,
    padding: 8,
  })
  assert.equal(flippedUp.side, "top")
  assert.equal(flippedUp.flipped, true)
  assert.equal(flippedUp.top, 354)
  assert.equal(flippedUp.left, 120)

  // Top overflows -> flips below anchor (e.g. .wiki-hover-card near top of editor)
  const flippedDown = computeAnchoredPosition({
    anchor: { left: 600, top: 24, right: 680, bottom: 44, width: 80, height: 20 },
    overlay: { width: 280, height: 110 },
    viewport,
    side: "top",
    align: "start",
    offset: 8,
    padding: 12,
  })
  assert.equal(flippedDown.side, "bottom")
  assert.equal(flippedDown.flipped, true)
  assert.equal(flippedDown.top, 52)
  // Also clamped inside right viewport edge: 800 - 280 - 12 = 508
  assert.equal(flippedDown.left, 508)

  // Right overflows -> flips left (e.g. SidebarTagPanel on narrow window)
  const flippedLeft = computeAnchoredPosition({
    anchor: { left: 560, top: 300, right: 760, bottom: 340, width: 200, height: 40 },
    overlay: { width: 300, height: 200 },
    viewport,
    side: "right",
    align: "end",
    offset: 8,
    padding: 12,
  })
  assert.equal(flippedLeft.side, "left")
  assert.equal(flippedLeft.flipped, true)
  assert.equal(flippedLeft.left, 252)
  assert.equal(flippedLeft.top, 140)
})

test("computeAnchoredPosition clamps all four viewport edges including oversized overlays", () => {
  // Overlay near top-left corner and bottom-right corner
  const smallViewport = { width: 320, height: 240 }
  const res = computeAnchoredPosition({
    anchor: { left: 260, top: 200, right: 310, bottom: 230, width: 50, height: 30 },
    overlay: { width: 300, height: 220 },
    viewport: smallViewport,
    side: "right",
    align: "end",
    offset: 8,
    padding: 12,
  })
  assert.equal(res.left, 12)
  assert.equal(res.top, 12)
  assert.ok(res.left >= 12)
  assert.ok(res.top >= 12)

  // Normal overlay near left edge with center alignment
  const leftClamped = computeAnchoredPosition({
    anchor: { left: 4, top: 100, right: 24, bottom: 120, width: 20, height: 20 },
    overlay: { width: 200, height: 80 },
    viewport: { width: 600, height: 500 },
    side: "bottom",
    align: "center",
    offset: 6,
    padding: 10,
  })
  assert.equal(leftClamped.left, 10)
  assert.equal(leftClamped.top, 126)
})

const flushEffects = () => new Promise<void>((resolve) => setTimeout(resolve, 0))

test("AnchoredPopover lets inner control consume Escape first, then closes without leaking to window and restores focus", async () => {
  await withMiniDom(async (env) => {
    const trigger = new MiniElement("button")
    const triggerRef = { current: trigger as unknown as HTMLButtonElement }
    const inputRef = createRef<HTMLInputElement>()
    let open = true
    let query = "ml"
    let closeCount = 0

    const renderPopover = () => {
      render(
        h(
          AnchoredPopover,
          {
            open,
            onClose: () => {
              closeCount += 1
              open = false
            },
            anchorRef: triggerRef,
            triggerRef,
            initialFocusRef: inputRef,
            className: "tag-popover",
            ariaLabel: "Tags",
          },
          h("input", {
            ref: inputRef,
            value: query,
            onKeyDown: (ev: KeyboardEvent) => {
              if (ev.key === "Escape" && query) {
                ev.preventDefault()
                ev.stopPropagation()
                query = ""
              }
            },
          }),
        ),
        env.root as unknown as Element,
      )
    }

    renderPopover()
    await flushEffects()
    const inputEl = inputRef.current as unknown as MiniElement
    assert.ok(inputEl)
    assert.equal(inputEl.focusCount, 1)

    // First Escape clears query inside input and does not close popover or leak to window
    const firstEsc = makeKeyEvent("Escape")
    env.dispatchBubbleKeyDown(inputEl, firstEsc.event)
    assert.equal(query, "")
    assert.equal(open, true)
    assert.equal(closeCount, 0)
    assert.equal(firstEsc.defaultPrevented, true)
    assert.equal(firstEsc.propagationStopped, true)
    assert.equal(env.windowEscapeCalls(), 0)

    // Re-render with empty query, then press Escape again -> closes popover, stops leak, restores trigger focus
    renderPopover()
    await flushEffects()
    const secondEsc = makeKeyEvent("Escape")
    env.dispatchBubbleKeyDown(inputEl, secondEsc.event)
    assert.equal(closeCount, 1)
    assert.equal(open, false)
    assert.equal(secondEsc.defaultPrevented, true)
    assert.equal(secondEsc.propagationStopped, true)
    assert.equal(env.windowEscapeCalls(), 0)

    // Commit closed state to trigger focus restoration
    renderPopover()
    await flushEffects()
    assert.equal(trigger.focusCount, 1)
  })
})

test("AnchoredPopover ignores IME composing Escape, handles outside clicks with ignoreOutsideSelectors, and skips focus restore on outside click", async () => {
  await withMiniDom(async (env) => {
    const trigger = new MiniElement("button")
    const triggerRef = { current: trigger as unknown as HTMLButtonElement }
    const ctxMenu = new MiniElement("div")
    ctxMenu.className = "ctx-menu"
    const ctxItem = new MiniElement("button")
    ctxMenu.appendChild(ctxItem)
    const outsideEl = new MiniElement("div")

    let open = true
    let closeCount = 0

    const renderPopover = () => {
      render(
        h(
          AnchoredPopover,
          {
            open,
            onClose: () => {
              closeCount += 1
              open = false
            },
            anchorRef: triggerRef,
            triggerRef,
            ignoreOutsideSelectors: [".ctx-menu"],
            className: "tag-popover",
          },
          h("span", null, "Body"),
        ),
        env.root as unknown as Element,
      )
    }

    renderPopover()
    await flushEffects()

    // IME composing Escape is ignored
    const imeEsc = makeKeyEvent("Escape", { isComposing: true })
    env.dispatchBubbleKeyDown(env.root, imeEsc.event)
    assert.equal(closeCount, 0)
    assert.equal(open, true)

    // Click inside .ctx-menu is ignored
    env.dispatchCapturePointerDown(ctxItem)
    assert.equal(closeCount, 0)
    assert.equal(open, true)

    // Click truly outside closes popover WITHOUT stealing focus back to trigger
    env.dispatchCapturePointerDown(outsideEl)
    assert.equal(closeCount, 1)
    assert.equal(open, false)
    renderPopover()
    await flushEffects()
    assert.equal(trigger.focusCount, 0)
  })
})

test("AnchoredPopover ignores Escape and outside clicks while a modal is open in modalStack", async () => {
  await withMiniDom(async (env) => {
    const trigger = new MiniElement("button")
    const triggerRef = { current: trigger as unknown as HTMLButtonElement }
    const outsideEl = new MiniElement("div")
    const modalRoot = new MiniElement("div")
    const modalDialog = new MiniElement("div")
    modalRoot.appendChild(modalDialog)

    let closeCount = 0
    render(
      h(
        AnchoredPopover,
        {
          open: true,
          onClose: () => {
            closeCount += 1
          },
          anchorRef: triggerRef,
          triggerRef,
        },
        h("span", null, "Popover"),
      ),
      env.root as unknown as Element,
    )
    await flushEffects()

    const handle = modalStack.register({
      rootEl: modalRoot as unknown as Parameters<typeof modalStack.register>[0]["rootEl"],
      dialogEl: modalDialog as unknown as Parameters<typeof modalStack.register>[0]["dialogEl"],
      onClose: () => {},
    })
    try {
      const esc = makeKeyEvent("Escape")
      env.dispatchBubbleKeyDown(env.root, esc.event)
      env.dispatchCapturePointerDown(outsideEl)
      assert.equal(closeCount, 0)
    } finally {
      handle.unregister()
    }
  })
})

test("AnchoredPopover skips focus restoration when trigger is disconnected", async () => {
  await withMiniDom(async (env) => {
    const trigger = new MiniElement("button")
    const triggerRef = { current: trigger as unknown as HTMLButtonElement }
    let open = true

    const renderPopover = () => {
      render(
        h(
          AnchoredPopover,
          {
            open,
            onClose: () => {
              open = false
            },
            anchorRef: triggerRef,
            triggerRef,
          },
          h("span", null, "Drawer"),
        ),
        env.root as unknown as Element,
      )
    }

    renderPopover()
    await flushEffects()
    trigger.isConnected = false
    open = false
    renderPopover()
    await flushEffects()
    assert.equal(trigger.focusCount, 0)
  })
})

test("DisclosureButton forwards ref to the underlying button element", async () => {
  await withMiniDom((env) => {
    const buttonRef = createRef<HTMLButtonElement>()
    render(
      h(
        DisclosureButton,
        {
          ref: buttonRef,
          expanded: false,
          controls: "ingest-queue-drawer",
          className: "ingest-pill",
        },
        "Queue",
      ),
      env.root as unknown as Element,
    )
    const el = buttonRef.current as unknown as MiniElement | null
    assert.ok(el)
    assert.equal(el.tagName, "BUTTON")
    assert.equal(el.getAttribute("aria-expanded"), "false")
    assert.equal(el.getAttribute("aria-controls"), "ingest-queue-drawer")
  })
})
