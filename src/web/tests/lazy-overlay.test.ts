import assert from "node:assert/strict"
import test from "node:test"
import { h, render, type ComponentType } from "preact"

const g = globalThis as Record<string, unknown>
g.__QUILLORE_DEV_PDF__ = false
if (typeof g.window === "undefined") {
  g.window = {
    localStorage: {
      getItem: () => null,
      setItem: () => {},
    },
  }
}
if (typeof g.requestAnimationFrame === "undefined") {
  g.requestAnimationFrame = (cb: () => void) => setTimeout(cb, 0)
  g.cancelAnimationFrame = (id: ReturnType<typeof setTimeout>) => clearTimeout(id)
}

const { setBridgeTransport } = await import("../src/bridge.ts")
const { DEFAULT_LOADING_SHELL_DELAY_MS, LazyOverlay } = await import("../src/components/LazyOverlay.tsx")
const { createPrefetchableLoader } = await import("../src/lib/chunk-prefetch.ts")
const { hasBlockingOverlay } = await import("../src/lib/blocking-overlay.ts")
const { commandPaletteOpen } = await import("../src/state.ts")
const { collectionsSignal, itemsSignal, libraryPhase, loadSampleFixtures } = await import("../src/library-data.ts")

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
    return this.childNodes.map((child) => child.textContent).join("")
  }

  set textContent(value: string) {
    for (const child of this.childNodes) child.parentNode = null
    this.childNodes = value ? [new MiniText(value)] : []
    if (this.childNodes[0] && this instanceof MiniElement) {
      this.childNodes[0].parentNode = this
    }
  }
}

class MiniText extends MiniNode {
  data: string

  constructor(data: string) {
    super(3)
    this.data = String(data)
  }
}

class MiniElement extends MiniNode {
  tagName: string
  attrs = new Map<string, string>()
  listeners = new Map<string, Set<(event: unknown) => void>>()
  style: Record<string, string> = {}
  onclick: ((event: unknown) => void) | null = null

  constructor(tagName: string) {
    super(1)
    this.tagName = tagName.toUpperCase()
  }

  get className(): string {
    return this.attrs.get("class") ?? ""
  }

  set className(value: string) {
    this.attrs.set("class", value)
  }

  setAttribute(name: string, value: string): void {
    this.attrs.set(name, String(value))
  }

  removeAttribute(name: string): void {
    this.attrs.delete(name)
  }

  getAttribute(name: string): string | null {
    return this.attrs.get(name) ?? null
  }

  appendChild<T extends MiniNode>(node: T): T {
    if (node.parentNode) node.parentNode.removeChild(node)
    node.parentNode = this
    this.childNodes.push(node)
    return node
  }

  insertBefore<T extends MiniNode>(node: T, ref: MiniNode | null): T {
    if (!ref) return this.appendChild(node)
    if (node.parentNode) node.parentNode.removeChild(node)
    const idx = this.childNodes.indexOf(ref)
    if (idx < 0) return this.appendChild(node)
    node.parentNode = this
    this.childNodes.splice(idx, 0, node)
    return node
  }

  removeChild<T extends MiniNode>(node: T): T {
    const idx = this.childNodes.indexOf(node)
    if (idx >= 0) {
      this.childNodes.splice(idx, 1)
      node.parentNode = null
    }
    return node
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

  click(): void {
    const event = { type: "click", target: this, currentTarget: this, preventDefault() {}, stopPropagation() {} }
    for (const listener of this.listeners.get("click") ?? []) {
      listener.call(this, event)
    }
  }

  mouseDown(): void {
    const event = { type: "mousedown", target: this, currentTarget: this, preventDefault() {}, stopPropagation() {} }
    for (const listener of this.listeners.get("mousedown") ?? []) {
      listener.call(this, event)
    }
  }

  findAll(predicate: (el: MiniElement) => boolean, out: MiniElement[] = []): MiniElement[] {
    if (predicate(this)) out.push(this)
    for (const child of this.childNodes) {
      if (child instanceof MiniElement) child.findAll(predicate, out)
    }
    return out
  }
}

function createMiniDocument() {
  return {
    createElement: (tag: string) => new MiniElement(tag),
    createElementNS: (_ns: string, tag: string) => new MiniElement(tag),
    createTextNode: (data: string) => new MiniText(data),
    createComment: (data: string) => new MiniText(data),
  }
}

function withDom(run: (root: MiniElement) => Promise<void> | void): Promise<void> {
  const prevDoc = g.document
  const doc = createMiniDocument()
  g.document = doc
  const root = new MiniElement("div")
  return Promise.resolve()
    .then(() => run(root))
    .finally(() => {
      render(null, root as unknown as Element)
      g.document = prevDoc
    })
}

async function flush(): Promise<void> {
  await Promise.resolve()
  await new Promise((resolve) => setTimeout(resolve, 25))
  await Promise.resolve()
  await new Promise((resolve) => setTimeout(resolve, 25))
}

test("LazyOverlay does not load while inactive, loads on first activation, and stays mounted after closing", async () => {
  await withDom(async (root) => {
    let loadCalls = 0
    let mountCount = 0

    function SampleOverlay({ label }: { label: string }) {
      mountCount += 1
      return h("div", { className: "sample-overlay" }, label)
    }

    const load = () => {
      loadCalls += 1
      return Promise.resolve(SampleOverlay as ComponentType<{ label: string }>)
    }

    // Inactive at startup: never triggers dynamic import
    render(
      h(LazyOverlay<{ label: string }>, {
        active: false,
        load,
        paneName: "SampleOverlay",
        componentProps: { label: "v1" },
      }),
      root as unknown as Element,
    )
    await flush()
    assert.equal(loadCalls, 0)
    assert.equal(root.textContent, "")

    // First activation: triggers import once and mounts overlay
    render(
      h(LazyOverlay<{ label: string }>, {
        active: true,
        load,
        paneName: "SampleOverlay",
        componentProps: { label: "open" },
      }),
      root as unknown as Element,
    )
    await flush()
    assert.equal(loadCalls, 1)
    assert.equal(root.textContent, "open")
    assert.equal(mountCount, 1)

    // Deactivation: keeps loaded component mounted so exit animations can run
    render(
      h(LazyOverlay<{ label: string }>, {
        active: false,
        load,
        paneName: "SampleOverlay",
        componentProps: { label: "closing" },
      }),
      root as unknown as Element,
    )
    await flush()
    assert.equal(loadCalls, 1)
    assert.equal(root.textContent, "closing")
  })
})

test("LazyOverlay renders PaneErrorFallback on chunk load error and recovers on retry", async () => {
  await withDom(async (root) => {
    const origError = console.error
    console.error = () => {}
    try {
      let attempt = 0
      let dismissed = false

      function RecoveredModal() {
        return h("div", { className: "recovered-modal" }, "Loaded OK")
      }

      const load = () => {
        attempt += 1
        if (attempt === 1) {
          return Promise.reject(new Error("chunk network failure"))
        }
        return Promise.resolve(RecoveredModal as ComponentType<Record<string, never>>)
      }

      render(
        h(LazyOverlay, {
          active: true,
          load,
          paneName: "TestModal",
          onDismiss: () => {
            dismissed = true
          },
        }),
        root as unknown as Element,
      )
      await flush()

      assert.equal(attempt, 1)
      const alertEl = root.findAll((el) => el.getAttribute("role") === "alert")[0]
      assert.ok(alertEl, "Expected PaneErrorFallback alert on chunk load error")
      assert.equal(alertEl.getAttribute("data-error-pane"), "TestModal")
      assert.ok(root.textContent.includes("chunk network failure"))

      const buttons = root.findAll((el) => el.tagName === "BUTTON")
      assert.ok(buttons.length >= 2, "Expected Retry and Close buttons in fallback")

      // Click Retry -> succeeds on second attempt
      buttons[0]!.click()
      await flush()
      assert.equal(attempt, 2)
      assert.equal(root.textContent, "Loaded OK")
      assert.equal(dismissed, false)
    } finally {
      console.error = origError
    }
  })
})

test("LazyOverlay clears load error when dismissed and retries cleanly on next activation", async () => {
  await withDom(async (root) => {
    const origError = console.error
    console.error = () => {}
    try {
      let attempt = 0
      let dismissed = false

      function SecondTryModal() {
        return h("div", null, "Second Try")
      }

      const load = () => {
        attempt += 1
        if (attempt === 1) return Promise.reject(new Error("transient chunk error"))
        return Promise.resolve(SecondTryModal as ComponentType<Record<string, never>>)
      }

      render(
        h(LazyOverlay, {
          active: true,
          load,
          paneName: "DismissableModal",
          onDismiss: () => {
            dismissed = true
          },
        }),
        root as unknown as Element,
      )
      await flush()
      assert.equal(attempt, 1)

      const buttons = root.findAll((el) => el.tagName === "BUTTON")
      // Second button is Close / onDismiss
      buttons[1]!.click()
      assert.equal(dismissed, true)

      // Deactivate after dismiss
      render(
        h(LazyOverlay, {
          active: false,
          load,
          paneName: "DismissableModal",
        }),
        root as unknown as Element,
      )
      await flush()
      assert.equal(root.textContent, "")

      // Reactivate -> retries cleanly and mounts
      render(
        h(LazyOverlay, {
          active: true,
          load,
          paneName: "DismissableModal",
        }),
        root as unknown as Element,
      )
      await flush()
      assert.equal(attempt, 2)
      assert.equal(root.textContent, "Second Try")
    } finally {
      console.error = origError
    }
  })
})

test("loadSampleFixtures populates sample data only in sample phase and never overwrites live data", async () => {
  const prevCollections = collectionsSignal.value
  const prevItems = itemsSignal.value
  const prevPhase = libraryPhase.value
  const prevWindow = g.window

  try {
    // 1. In browser preview (no bridge, dev pdf false, sample phase): populates empty signals
    collectionsSignal.value = []
    itemsSignal.value = []
    libraryPhase.value = "sample"

    await loadSampleFixtures()
    assert.ok(collectionsSignal.value.length > 0, "Expected sample collections to load")
    assert.ok(itemsSignal.value.length > 0, "Expected sample items to load")

    // 2. When libraryPhase is ready (live vault), loadSampleFixtures does not overwrite empty signals
    collectionsSignal.value = []
    itemsSignal.value = []
    libraryPhase.value = "ready"

    await loadSampleFixtures()
    assert.equal(collectionsSignal.value.length, 0)
    assert.equal(itemsSignal.value.length, 0)

    // 3. When native bridge is available, loadSampleFixtures returns immediately without loading
    collectionsSignal.value = []
    itemsSignal.value = []
    libraryPhase.value = "sample"
    setBridgeTransport({
      kind: "wkwebview",
      isAvailable: () => true,
      postMessage: () => {},
      onMessage: () => () => {},
    })

    await loadSampleFixtures()
    assert.equal(collectionsSignal.value.length, 0)
    assert.equal(itemsSignal.value.length, 0)
  } finally {
    setBridgeTransport(null)
    g.window = prevWindow
    collectionsSignal.value = prevCollections
    itemsSignal.value = prevItems
    libraryPhase.value = prevPhase
  }
})

test("LazyOverlay waits for shimmer delay before showing default modal skeleton and avoids flash on fast loads", async () => {
  assert.equal(DEFAULT_LOADING_SHELL_DELAY_MS, 120)

  await withDom(async (root) => {
    let resolveSlow!: (Component: ComponentType<Record<string, never>>) => void
    const slowLoad = () =>
      new Promise<ComponentType<Record<string, never>>>((resolve) => {
        resolveSlow = resolve
      })

    function SlowModal() {
      return h("div", { className: "slow-modal" }, "Slow Modal Ready")
    }

    render(
      h(LazyOverlay, {
        active: true,
        load: slowLoad,
        paneName: "SlowModal",
        loadingDelayMs: 60,
        loadingLabel: "Loading modal…",
      }),
      root as unknown as Element,
    )

    // Immediately after activation (before shimmer delay): waiting backdrop only, no skeleton card
    const waitingBackdrop = root.findAll((el) => el.getAttribute("data-lazy-overlay") === "SlowModal")[0]
    assert.ok(waitingBackdrop, "Expected pending backdrop wrapper during modal chunk load")
    assert.equal(waitingBackdrop.getAttribute("data-pending-state"), "waiting")
    assert.equal(root.findAll((el) => el.getAttribute("role") === "status").length, 0)

    // After shimmer delay elapses: visible modal skeleton with status semantics
    await new Promise((resolve) => setTimeout(resolve, 90))
    const visibleBackdrop = root.findAll((el) => el.getAttribute("data-lazy-overlay") === "SlowModal")[0]
    assert.ok(visibleBackdrop)
    assert.equal(visibleBackdrop.getAttribute("data-pending-state"), "visible")
    const statusEl = root.findAll((el) => el.getAttribute("role") === "status")[0]
    assert.ok(statusEl, "Expected role=status modal skeleton after shimmer delay")
    assert.equal(statusEl.getAttribute("aria-live"), "polite")
    assert.ok(statusEl.textContent.includes("Loading modal…"))
    assert.ok(root.findAll((el) => el.className.split(/\s+/).includes("skeleton")).length >= 4)

    // Resolving replaces the loading shell with the real modal
    resolveSlow(SlowModal as ComponentType<Record<string, never>>)
    await flush()
    assert.equal(root.textContent, "Slow Modal Ready")
    assert.equal(root.findAll((el) => el.getAttribute("data-lazy-overlay") === "SlowModal").length, 0)
  })

  // Fast / prefetched chunk resolving within shimmer delay never flashes skeleton
  await withDom(async (root) => {
    function FastModal() {
      return h("div", { className: "fast-modal" }, "Fast Modal Ready")
    }

    render(
      h(LazyOverlay, {
        active: true,
        load: () => Promise.resolve(FastModal as ComponentType<Record<string, never>>),
        paneName: "FastModal",
        loadingDelayMs: 120,
      }),
      root as unknown as Element,
    )

    assert.equal(root.findAll((el) => el.getAttribute("role") === "status").length, 0)
    await flush()
    assert.equal(root.textContent, "Fast Modal Ready")
    assert.equal(root.findAll((el) => el.getAttribute("role") === "status").length, 0)
  })
})

test("LazyOverlay Escape dismissal during pending load clears hasBlockingOverlay and cancels late mount", async () => {
  const prevWindow = g.window
  const prevPaletteOpen = commandPaletteOpen.value
  const keydownListeners = new Set<(event: KeyboardEvent) => void>()

  g.window = {
    ...(typeof prevWindow === "object" && prevWindow !== null ? prevWindow : {}),
    addEventListener(type: string, listener: (event: KeyboardEvent) => void) {
      if (type === "keydown") keydownListeners.add(listener)
    },
    removeEventListener(type: string, listener: (event: KeyboardEvent) => void) {
      if (type === "keydown") keydownListeners.delete(listener)
    },
  }

  try {
    await withDom(async (root) => {
      let resolveModal!: (Component: ComponentType<Record<string, never>>) => void
      let mountCount = 0

      function CancelledModal() {
        mountCount += 1
        return h("div", { className: "cancelled-modal" }, "Should Not Pop Open")
      }

      const load = () =>
        new Promise<ComponentType<Record<string, never>>>((resolve) => {
          resolveModal = resolve
        })

      commandPaletteOpen.value = true
      assert.equal(hasBlockingOverlay(), true)

      let dismissCount = 0
      const onDismiss = () => {
        dismissCount += 1
        commandPaletteOpen.value = false
      }

      render(
        h(LazyOverlay, {
          active: commandPaletteOpen.value,
          load,
          paneName: "CommandPalette",
          onDismiss,
          loadingDelayMs: 0,
        }),
        root as unknown as Element,
      )
      await flush()

      let prevented = false
      let stopped = false
      const escEvent = {
        key: "Escape",
        defaultPrevented: false,
        isComposing: false,
        preventDefault() {
          prevented = true
          this.defaultPrevented = true
        },
        stopPropagation() {
          stopped = true
        },
      } as unknown as KeyboardEvent

      for (const listener of keydownListeners) {
        listener(escEvent)
      }

      assert.equal(prevented, true)
      assert.equal(stopped, true)
      assert.equal(dismissCount, 1)
      assert.equal(commandPaletteOpen.value, false)
      assert.equal(hasBlockingOverlay(), false)

      // Re-render with active=false as app.tsx does when signal flips
      render(
        h(LazyOverlay, {
          active: commandPaletteOpen.value,
          load,
          paneName: "CommandPalette",
          onDismiss,
          loadingDelayMs: 0,
        }),
        root as unknown as Element,
      )
      await flush()

      // Even if the in-flight chunk resolves later, it must NOT pop open
      resolveModal(CancelledModal as ComponentType<Record<string, never>>)
      await flush()
      assert.equal(mountCount, 0)
      assert.equal(root.textContent, "")
    })
  } finally {
    commandPaletteOpen.value = prevPaletteOpen
    g.window = prevWindow
  }
})

test("LazyOverlay backdrop click dismisses pending modal shell", async () => {
  await withDom(async (root) => {
    let dismissCount = 0
    const neverLoad = () => new Promise<ComponentType<Record<string, never>>>(() => {})

    render(
      h(LazyOverlay, {
        active: true,
        load: neverLoad,
        paneName: "SettingsPanel",
        onDismiss: () => {
          dismissCount += 1
        },
        loadingDelayMs: 0,
      }),
      root as unknown as Element,
    )
    await flush()

    const backdrop = root.findAll((el) => el.getAttribute("data-lazy-overlay") === "SettingsPanel")[0]
    assert.ok(backdrop, "Expected pending modal backdrop")

    backdrop.mouseDown()
    backdrop.click()
    assert.equal(dismissCount, 1, "Backdrop mousedown+click should dismiss exactly once")
  })
})

test("createPrefetchableLoader deduplicates repeated prefetch/load calls and resets on failure", async () => {
  let importCalls = 0
  let shouldFail = true
  let resolveImport!: (value: string) => void

  const loader = createPrefetchableLoader<string>(() => {
    importCalls += 1
    if (shouldFail) {
      return Promise.reject(new Error("transient offline error"))
    }
    return new Promise<string>((resolve) => {
      resolveImport = resolve
    })
  })

  // Prefetch failure does not throw unhandled rejection and clears cached slot
  const failedPrefetch = await loader.prefetch()
  assert.equal(failedPrefetch, undefined)
  assert.equal(importCalls, 1)

  // Subsequent concurrent prefetch + load calls share a single import promise
  shouldFail = false
  const p1 = loader.prefetch()
  const p2 = loader.prefetch()
  const p3 = loader.load()
  assert.equal(importCalls, 2)

  resolveImport("ResolvedModule")
  const [r1, r2, r3] = await Promise.all([p1, p2, p3])
  assert.equal(r1, "ResolvedModule")
  assert.equal(r2, "ResolvedModule")
  assert.equal(r3, "ResolvedModule")

  // Further prefetch/load calls reuse the resolved promise without re-importing
  assert.equal(await loader.load(), "ResolvedModule")
  assert.equal(await loader.prefetch(), "ResolvedModule")
  assert.equal(importCalls, 2)
})
