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
const { LazyOverlay } = await import("../src/components/LazyOverlay.tsx")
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
