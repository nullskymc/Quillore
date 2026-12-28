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

const { computeAnchoredPosition, isRectVisibleInContainer } = await import("../src/components/anchored-position.ts")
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

  querySelectorAll(selector: string): MiniElement[] {
    const results: MiniElement[] = []
    const isFocusableQuery = selector.includes("button:not([disabled])")
    const walk = (node: MiniElement) => {
      for (const child of node.childNodes) {
        if (!(child instanceof MiniElement)) continue
        if (isFocusableQuery && child.matchesFocusableSelector()) {
          results.push(child)
        }
        walk(child)
      }
    }
    walk(this)
    return results
  }

  private matchesFocusableSelector(): boolean {
    const tag = this.localName
    const isDisabled = this.disabled || this.hasAttribute("disabled")
    if ((tag === "a" || tag === "area") && this.hasAttribute("href")) return true
    if (tag === "button" && !isDisabled) return true
    if (tag === "input" && !isDisabled && this.getAttribute("type") !== "hidden") return true
    if ((tag === "select" || tag === "textarea") && !isDisabled) return true
    if (tag === "iframe" || tag === "object" || tag === "embed") return true
    if (this.hasAttribute("contenteditable") && this.getAttribute("contenteditable") !== "false") return true
    if (this.hasAttribute("tabindex") || this.tabIndex < 0) return true
    return false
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
    const doc = (globalThis as { document?: { activeElement?: unknown } }).document
    if (doc) {
      doc.activeElement = this
    }
  }
}

interface MiniEnv {
  body: MiniElement
  root: MiniElement
  doc: { activeElement: MiniElement | null; body: MiniElement }
  dispatchBubbleKeyDown: (target: MiniElement, event: ReturnType<typeof makeKeyEvent>["event"]) => void
  dispatchCapturePointerDown: (target: MiniElement) => void
  windowEscapeCalls: () => number
}

function makeKeyEvent(
  key: string,
  opts: { isComposing?: boolean; shiftKey?: boolean; ctrlKey?: boolean; metaKey?: boolean; altKey?: boolean } = {},
) {
  let defaultPrevented = false
  let propagationStopped = false
  const event = {
    key,
    isComposing: Boolean(opts.isComposing),
    shiftKey: Boolean(opts.shiftKey),
    ctrlKey: Boolean(opts.ctrlKey),
    metaKey: Boolean(opts.metaKey),
    altKey: Boolean(opts.altKey),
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

  const body = new MiniElement("body")
  const root = new MiniElement("div")
  body.appendChild(root)

  const miniDoc = {
    activeElement: null as MiniElement | null,
    body,
    documentElement: body,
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
    dispatchEvent(type: string, ev: unknown = {}) {
      const listeners = winBubble.get(type)
      if (listeners) {
        for (const fn of [...listeners]) {
          fn(ev)
        }
      }
    },
  }
  miniWin.addEventListener("keydown", windowEscapeListener)

  g.document = miniDoc
  g.window = miniWin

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
      body,
      root,
      doc: miniDoc,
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

test("AnchoredPopover automatically focuses first focusable descendant when initialFocusRef is omitted", async () => {
  await withMiniDom(async (env) => {
    const trigger = new MiniElement("button")
    const triggerRef = { current: trigger as unknown as HTMLButtonElement }
    const closeBtnRef = createRef<HTMLButtonElement>()
    const openBtnRef = createRef<HTMLButtonElement>()

    render(
      h(
        AnchoredPopover,
        {
          open: true,
          onClose: () => {},
          anchorRef: triggerRef,
          triggerRef,
          id: "ingest-queue-drawer",
          role: "region",
          ariaLabel: "Ingest queue",
        },
        h("div", null, h("button", { ref: closeBtnRef, type: "button" }, "Close"), h("button", { ref: openBtnRef, type: "button" }, "Open")),
      ),
      env.root as unknown as Element,
    )
    await flushEffects()

    const closeBtn = closeBtnRef.current as unknown as MiniElement
    const openBtn = openBtnRef.current as unknown as MiniElement
    assert.ok(closeBtn)
    assert.ok(openBtn)
    assert.equal(closeBtn.focusCount, 1)
    assert.equal(openBtn.focusCount, 0)
    assert.equal(env.doc.activeElement, closeBtn)
  })
})

test("AnchoredPopover falls back to focusing popover container with tabIndex=-1 when no focusable child exists", async () => {
  await withMiniDom(async (env) => {
    const trigger = new MiniElement("button")
    const triggerRef = { current: trigger as unknown as HTMLButtonElement }

    render(
      h(
        AnchoredPopover,
        {
          open: true,
          onClose: () => {},
          anchorRef: triggerRef,
          triggerRef,
          className: "empty-popover",
        },
        h("p", null, "No interactive controls"),
      ),
      env.root as unknown as Element,
    )
    await flushEffects()

    const popoverEl = env.body.children.find((el) =>
      el.children.some((child) => child.className.split(/\s+/).includes("empty-popover")),
    )
    assert.ok(popoverEl)
    assert.equal(popoverEl.tabIndex, -1)
    assert.equal(popoverEl.focusCount, 1)
    assert.equal(env.doc.activeElement, popoverEl)
  })
})

test("AnchoredPopover forward Tab from last control closes popover, focuses next control after trigger, and suppresses close-effect restore", async () => {
  await withMiniDom(async (env) => {
    const beforeBtn = new MiniElement("button")
    const trigger = new MiniElement("button")
    const afterBtn = new MiniElement("button")
    const host = new MiniElement("div")
    env.root.appendChild(beforeBtn)
    env.root.appendChild(trigger)
    env.root.appendChild(host)
    env.root.appendChild(afterBtn)

    const triggerRef = { current: trigger as unknown as HTMLButtonElement }
    const firstRef = createRef<HTMLInputElement>()
    const lastRef = createRef<HTMLButtonElement>()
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
            initialFocusRef: firstRef,
            className: "tag-popover",
          },
          h("input", { ref: firstRef }),
          h("button", { ref: lastRef, type: "button" }, "Last"),
        ),
        host as unknown as Element,
      )
    }

    renderPopover()
    await flushEffects()

    const firstEl = firstRef.current as unknown as MiniElement
    const lastEl = lastRef.current as unknown as MiniElement
    assert.equal(env.doc.activeElement, firstEl)

    // Mid-popover Tab on first control is not intercepted
    const midTab = makeKeyEvent("Tab")
    env.dispatchBubbleKeyDown(firstEl, midTab.event)
    assert.equal(midTab.defaultPrevented, false)
    assert.equal(open, true)
    assert.equal(closeCount, 0)

    // Move focus to last control and press Tab -> exits to afterBtn, skipping portaled popover
    lastEl.focus()
    const exitTab = makeKeyEvent("Tab")
    env.dispatchBubbleKeyDown(lastEl, exitTab.event)
    assert.equal(exitTab.defaultPrevented, true)
    assert.equal(closeCount, 1)
    assert.equal(open, false)
    assert.equal(env.doc.activeElement, afterBtn)
    assert.equal(afterBtn.focusCount, 1)

    // Commit closed state: close effect must NOT snap focus back to trigger
    renderPopover()
    await flushEffects()
    assert.equal(env.doc.activeElement, afterBtn)
    assert.equal(trigger.focusCount, 0)
  })
})

test("AnchoredPopover forward Tab falls back to trigger when no focusable element follows trigger", async () => {
  await withMiniDom(async (env) => {
    const trigger = new MiniElement("button")
    const host = new MiniElement("div")
    env.root.appendChild(trigger)
    env.root.appendChild(host)

    const triggerRef = { current: trigger as unknown as HTMLButtonElement }
    const onlyBtnRef = createRef<HTMLButtonElement>()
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
          },
          h("button", { ref: onlyBtnRef, type: "button" }, "Only"),
        ),
        host as unknown as Element,
      )
    }

    renderPopover()
    await flushEffects()

    const onlyBtn = onlyBtnRef.current as unknown as MiniElement
    assert.equal(env.doc.activeElement, onlyBtn)

    const tab = makeKeyEvent("Tab")
    env.dispatchBubbleKeyDown(onlyBtn, tab.event)
    assert.equal(tab.defaultPrevented, true)
    assert.equal(closeCount, 1)
    assert.equal(open, false)
    assert.equal(env.doc.activeElement, trigger)
    assert.equal(trigger.focusCount, 1)

    renderPopover()
    await flushEffects()
    assert.equal(env.doc.activeElement, trigger)
    assert.equal(trigger.focusCount, 1)
  })
})

test("AnchoredPopover backward Shift+Tab from first control or empty container closes popover and returns focus to trigger", async () => {
  await withMiniDom(async (env) => {
    const trigger = new MiniElement("button")
    const host = new MiniElement("div")
    env.root.appendChild(trigger)
    env.root.appendChild(host)

    const triggerRef = { current: trigger as unknown as HTMLButtonElement }
    const firstRef = createRef<HTMLInputElement>()
    const lastRef = createRef<HTMLButtonElement>()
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
            initialFocusRef: firstRef,
          },
          h("input", { ref: firstRef }),
          h("button", { ref: lastRef, type: "button" }, "Last"),
        ),
        host as unknown as Element,
      )
    }

    renderPopover()
    await flushEffects()

    const firstEl = firstRef.current as unknown as MiniElement
    const lastEl = lastRef.current as unknown as MiniElement

    // Shift+Tab from last control is not intercepted
    lastEl.focus()
    const midShiftTab = makeKeyEvent("Tab", { shiftKey: true })
    env.dispatchBubbleKeyDown(lastEl, midShiftTab.event)
    assert.equal(midShiftTab.defaultPrevented, false)
    assert.equal(open, true)
    assert.equal(closeCount, 0)

    // Shift+Tab from first control closes and returns focus to trigger
    firstEl.focus()
    const exitShiftTab = makeKeyEvent("Tab", { shiftKey: true })
    env.dispatchBubbleKeyDown(firstEl, exitShiftTab.event)
    assert.equal(exitShiftTab.defaultPrevented, true)
    assert.equal(closeCount, 1)
    assert.equal(open, false)
    assert.equal(env.doc.activeElement, trigger)
    assert.equal(trigger.focusCount, 1)

    renderPopover()
    await flushEffects()
    assert.equal(env.doc.activeElement, trigger)
    assert.equal(trigger.focusCount, 1)
  })
})

test("AnchoredPopover ignores Tab and Shift+Tab while a modal is active in modalStack", async () => {
  await withMiniDom(async (env) => {
    const trigger = new MiniElement("button")
    const afterBtn = new MiniElement("button")
    const host = new MiniElement("div")
    env.root.appendChild(trigger)
    env.root.appendChild(host)
    env.root.appendChild(afterBtn)

    const triggerRef = { current: trigger as unknown as HTMLButtonElement }
    const onlyBtnRef = createRef<HTMLButtonElement>()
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
        h("button", { ref: onlyBtnRef, type: "button" }, "Tag"),
      ),
      host as unknown as Element,
    )
    await flushEffects()

    const onlyBtn = onlyBtnRef.current as unknown as MiniElement
    onlyBtn.focus()

    const handle = modalStack.register({
      rootEl: modalRoot as unknown as Parameters<typeof modalStack.register>[0]["rootEl"],
      dialogEl: modalDialog as unknown as Parameters<typeof modalStack.register>[0]["dialogEl"],
      onClose: () => {},
    })
    try {
      onlyBtn.focus()
      const fwdTab = makeKeyEvent("Tab")
      env.dispatchBubbleKeyDown(onlyBtn, fwdTab.event)
      const backTab = makeKeyEvent("Tab", { shiftKey: true })
      env.dispatchBubbleKeyDown(onlyBtn, backTab.event)
      assert.equal(fwdTab.defaultPrevented, false)
      assert.equal(backTab.defaultPrevented, false)
      assert.equal(closeCount, 0)
      assert.equal(afterBtn.focusCount, 0)
      assert.equal(trigger.focusCount, 0)
    } finally {
      handle.unregister()
    }
  })
})

test("isRectVisibleInContainer detects overlap and out-of-bounds scroll states", () => {
  const container = { left: 100, top: 80, right: 500, bottom: 480, width: 400, height: 400 }
  assert.equal(isRectVisibleInContainer({ left: 120, top: 100, right: 140, bottom: 120, width: 20, height: 20 }, container), true)
  // Partially intersecting top edge is still visible
  assert.equal(isRectVisibleInContainer({ left: 120, top: 70, right: 140, bottom: 85, width: 20, height: 15 }, container), true)
  // Completely scrolled above container
  assert.equal(isRectVisibleInContainer({ left: 120, top: 40, right: 140, bottom: 80, width: 20, height: 40 }, container), false)
  // Completely scrolled below container
  assert.equal(isRectVisibleInContainer({ left: 120, top: 480, right: 140, bottom: 500, width: 20, height: 20 }, container), false)
  // Completely scrolled past right edge
  assert.equal(isRectVisibleInContainer({ left: 500, top: 100, right: 540, bottom: 120, width: 40, height: 20 }, container), false)
  // Zero-sized container (e.g. unmeasured test DOM) does not hide
  assert.equal(isRectVisibleInContainer({ left: 120, top: 100, right: 140, bottom: 120, width: 20, height: 20 }, { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 }), true)
})

test("AnchoredPopover supports virtual getAnchorRect, repositions on scroll, hides when null, and preserves focus when autoFocusOnOpen=false", async () => {
  await withMiniDom(async (env) => {
    const editorEl = new MiniElement("div")
    env.root.appendChild(editorEl)
    editorEl.focus()
    assert.equal(env.doc.activeElement, editorEl)

    let virtualRect: { left: number; top: number; right: number; bottom: number; width: number; height: number } | null = {
      left: 240,
      top: 180,
      right: 242,
      bottom: 200,
      width: 2,
      height: 20,
    }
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
            getAnchorRect: () => virtualRect,
            side: "bottom",
            align: "start",
            offset: 6,
            padding: 8,
            className: "virtual-caret-popover",
            role: "presentation",
            autoFocusOnOpen: false,
            restoreFocusOnClose: false,
          },
          h("button", { type: "button" }, "Heading 1"),
        ),
        env.root as unknown as Element,
      )
    }

    renderPopover()
    await flushEffects()

    const popoverEl = env.body.children.find((el) =>
      el.children.some((child) => child.className.split(/\s+/).includes("virtual-caret-popover")),
    )
    assert.ok(popoverEl)
    // Positioned below the virtual caret rect via compositor translate3d (200 + 6 = 206)
    assert.equal(popoverEl.style.left, "0px")
    assert.equal(popoverEl.style.top, "0px")
    assert.equal(popoverEl.style.transform, "translate3d(240px, 206px, 0)")
    assert.equal(popoverEl.getAttribute("data-side"), "bottom")
    // Does not steal focus from the editor when autoFocusOnOpen is false
    assert.equal(env.doc.activeElement, editorEl)
    assert.equal(popoverEl.focusCount, 0)

    // Scrolling moves virtual rect near bottom of viewport -> flips above caret
    virtualRect = { left: 240, top: 745, right: 242, bottom: 765, width: 2, height: 20 }
    ;(globalThis.window as unknown as { dispatchEvent: (t: string) => void }).dispatchEvent("scroll")
    await flushEffects()
    assert.equal(popoverEl.getAttribute("data-side"), "top")
    assert.equal(popoverEl.style.transform, "translate3d(240px, 709px, 0)") // 745 - 6 - 30 (MiniElement default height=30)

    // Scrolling anchor outside visible container returns null -> hides popover without pointer interception
    virtualRect = null
    ;(globalThis.window as unknown as { dispatchEvent: (t: string) => void }).dispatchEvent("scroll")
    await flushEffects()
    assert.equal(popoverEl.style.visibility, "hidden")
    assert.equal(popoverEl.style.pointerEvents, "none")

    // Scrolling back into view restores visibility and position
    virtualRect = { left: 300, top: 120, right: 302, bottom: 140, width: 2, height: 20 }
    ;(globalThis.window as unknown as { dispatchEvent: (t: string) => void }).dispatchEvent("scroll")
    await flushEffects()
    assert.equal(popoverEl.style.left, "0px")
    assert.equal(popoverEl.style.top, "0px")
    assert.equal(popoverEl.style.transform, "translate3d(300px, 146px, 0)")
    assert.notEqual(popoverEl.style.visibility, "hidden")

    // Closing with restoreFocusOnClose=false does not call focus() again on editor
    const focusBeforeClose = editorEl.focusCount
    open = false
    renderPopover()
    await flushEffects()
    assert.equal(editorEl.focusCount, focusBeforeClose)
    assert.equal(closeCount, 0)
  })
})

test("AnchoredPopover applies shared base class, blocks pointer events while closing, and unmounts on root animationend", async () => {
  await withMiniDom(async (env) => {
    const trigger = new MiniElement("button")
    trigger.rect = { left: 100, top: 80, right: 160, bottom: 110, width: 60, height: 30 }
    env.root.appendChild(trigger)
    const triggerRef = { current: trigger as unknown as HTMLButtonElement }

    const renderPopover = (open: boolean) => {
      render(
        h(
          AnchoredPopover,
          {
            open,
            onClose: () => {},
            anchorRef: triggerRef,
            triggerRef,
            className: "pdf-js-highlight-bar-portal",
            autoFocusOnOpen: false,
            restoreFocusOnClose: false,
          },
          h("button", { type: "button", className: "inner-btn" }, "Highlight"),
        ),
        env.root as unknown as Element,
      )
    }

    renderPopover(true)
    await flushEffects()

    const popoverEl = env.body.children.find((el) =>
      el.children.some((child) => child.className.split(/\s+/).includes("pdf-js-highlight-bar-portal")),
    )
    assert.ok(popoverEl, "popover should mount in portal")
    assert.ok(
      popoverEl.className.split(/\s+/).includes("anchored-popover"),
      "AnchoredPopover must apply shared anchored-popover base class",
    )
    const surfaceEl = popoverEl.children[0]!
    assert.ok(
      surfaceEl.className.split(/\s+/).includes("anchored-popover-surface"),
      "AnchoredPopover must render inner anchored-popover-surface element for enter/exit animations",
    )
    assert.ok(surfaceEl.className.split(/\s+/).includes("pdf-js-highlight-bar-portal"))
    assert.equal(popoverEl.getAttribute("data-state"), "open")
    assert.equal(surfaceEl.getAttribute("data-state"), "open")
    assert.equal(popoverEl.getAttribute("aria-hidden"), null)
    assert.notEqual(popoverEl.style.pointerEvents, "none")

    // Close -> enters closing state, blocks pointer events immediately, marks aria-hidden
    renderPopover(false)
    await flushEffects()
    assert.equal(popoverEl.getAttribute("data-state"), "closing")
    assert.equal(surfaceEl.getAttribute("data-state"), "closing")
    assert.equal(popoverEl.getAttribute("aria-hidden"), "true")
    assert.equal(popoverEl.style.pointerEvents, "none")

    // Bubbled animationend from child must not unmount
    const innerBtn = surfaceEl.children[0]!
    for (const fn of [...(surfaceEl.listeners.get("animationend") ?? [])]) {
      fn.call(surfaceEl, { type: "animationend", target: innerBtn, currentTarget: surfaceEl })
    }
    await flushEffects()
    assert.ok(env.body.children.includes(popoverEl))

    // Surface animationend unmounts immediately without waiting for 300ms fallback
    for (const fn of [...(surfaceEl.listeners.get("animationend") ?? [])]) {
      fn.call(surfaceEl, { type: "animationend", target: surfaceEl, currentTarget: surfaceEl })
    }
    await flushEffects()
    assert.ok(!env.body.children.includes(popoverEl))
  })
})

test("useAnchoredPosition registers passive capture scroll listener, coalesces scroll/resize into one rAF per frame, and cancels pending rAF on close", async () => {
  await withMiniDom(async (env) => {
    const win = globalThis.window as unknown as {
      addEventListener: (type: string, fn: (ev: unknown) => void, options?: unknown) => void
      removeEventListener: (type: string, fn: (ev: unknown) => void, options?: unknown) => void
      dispatchEvent: (type: string, ev?: unknown) => void
      requestAnimationFrame?: (cb: () => void) => number
      cancelAnimationFrame?: (id: number) => void
    }

    const origAdd = win.addEventListener.bind(win)
    const origRemove = win.removeEventListener.bind(win)
    let scrollAddOptions: unknown = null
    let scrollRemoveOptions: unknown = null
    win.addEventListener = (type, fn, options) => {
      if (type === "scroll") scrollAddOptions = options
      origAdd(type, fn)
    }
    win.removeEventListener = (type, fn, options) => {
      if (type === "scroll") scrollRemoveOptions = options
      origRemove(type, fn)
    }

    const rafQueue = new Map<number, () => void>()
    const cancelledIds: number[] = []
    let nextRafId = 1
    win.requestAnimationFrame = (cb: () => void) => {
      const id = nextRafId++
      rafQueue.set(id, cb)
      return id
    }
    win.cancelAnimationFrame = (id: number) => {
      cancelledIds.push(id)
      rafQueue.delete(id)
    }

    let readCount = 0
    let rectTop = 180
    const getAnchorRect = () => {
      readCount += 1
      return { left: 200, top: rectTop, right: 260, bottom: rectTop + 20, width: 60, height: 20 }
    }

    const renderPopover = (open: boolean) => {
      render(
        h(
          AnchoredPopover,
          {
            open,
            onClose: () => {},
            getAnchorRect,
            side: "bottom",
            align: "start",
            offset: 6,
            padding: 8,
            className: "raf-coalesce-popover",
            autoFocusOnOpen: false,
            restoreFocusOnClose: false,
          },
          h("div", null, "Popover"),
        ),
        env.root as unknown as Element,
      )
    }

    renderPopover(true)
    await flushEffects()

    assert.deepEqual(scrollAddOptions, { capture: true, passive: true })
    const initialReads = readCount
    assert.ok(initialReads >= 1, "initial open should read geometry synchronously")
    assert.equal(rafQueue.size, 0)

    // Burst of 5 scroll events + 2 resize events within a single frame -> only 1 pending rAF, 0 sync reads
    rectTop = 260
    for (let i = 0; i < 5; i += 1) {
      win.dispatchEvent("scroll")
    }
    win.dispatchEvent("resize")
    win.dispatchEvent("resize")
    assert.equal(readCount, initialReads, "scroll/resize must not synchronously read geometry")
    assert.equal(rafQueue.size, 1, "multiple scroll/resize events must coalesce into a single rAF")

    // Flushing the single animation frame performs exactly one geometry read and updates transform
    const [firstId, firstCb] = [...rafQueue.entries()][0]!
    rafQueue.delete(firstId)
    firstCb()
    await flushEffects()
    assert.equal(readCount, initialReads + 1)

    const popoverEl = env.body.children.find((el) =>
      el.children.some((child) => child.className.split(/\s+/).includes("raf-coalesce-popover")),
    )!
    assert.equal(popoverEl.style.transform, "translate3d(200px, 286px, 0)")

    // Queue another scroll frame and close before it fires -> pending rAF must be cancelled
    rectTop = 320
    win.dispatchEvent("scroll")
    assert.equal(rafQueue.size, 1)
    const [pendingId] = [...rafQueue.keys()]
    renderPopover(false)
    await flushEffects()
    assert.ok(cancelledIds.includes(pendingId!), "closing popover must cancel pending rAF")
    assert.equal(rafQueue.size, 0)
    assert.deepEqual(scrollRemoveOptions, { capture: true })
    assert.equal(readCount, initialReads + 1, "cancelled rAF must not execute geometry read")
  })
})


