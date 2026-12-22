import assert from "node:assert/strict"
import test from "node:test"
import { h, render } from "preact"

if (typeof (globalThis as Record<string, unknown>).window === "undefined") {
  ;(globalThis as Record<string, unknown>).window = {}
}
if (typeof (globalThis as Record<string, unknown>).requestAnimationFrame === "undefined") {
  ;(globalThis as Record<string, unknown>).requestAnimationFrame = (cb: () => void) => setTimeout(cb, 0)
  ;(globalThis as Record<string, unknown>).cancelAnimationFrame = (id: ReturnType<typeof setTimeout>) => clearTimeout(id)
}

const { useEffect, useState } = await import("preact/hooks")
const { languagePref } = await import("../src/i18n.ts")
const {
  formatErrorDiagnostics,
  formatErrorMessage,
  PaneErrorBoundary,
  PaneErrorFallback,
} = await import("../src/components/PaneErrorBoundary.tsx")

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

  get lastChild(): MiniNode | null {
    return this.childNodes[this.childNodes.length - 1] ?? null
  }

  get nextSibling(): MiniNode | null {
    if (!this.parentNode) return null
    const idx = this.parentNode.childNodes.indexOf(this)
    return idx >= 0 ? (this.parentNode.childNodes[idx + 1] ?? null) : null
  }

  get previousSibling(): MiniNode | null {
    if (!this.parentNode) return null
    const idx = this.parentNode.childNodes.indexOf(this)
    return idx > 0 ? (this.parentNode.childNodes[idx - 1] ?? null) : null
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

  get nodeValue(): string {
    return this.data
  }

  set nodeValue(value: string) {
    this.data = String(value)
  }
}

class MiniElement extends MiniNode {
  tagName: string
  nodeName: string
  namespaceURI = "http://www.w3.org/1999/xhtml"
  onclick: unknown = null
  attributes = new Map<string, string>()
  style: Record<string, string> = {}
  private listeners = new Map<string, Set<(event: unknown) => void>>()

  constructor(tagName: string) {
    super(1)
    this.tagName = tagName.toUpperCase()
    this.nodeName = this.tagName
  }

  get className(): string {
    return this.attributes.get("class") ?? ""
  }

  set className(value: string) {
    if (value) this.attributes.set("class", String(value))
    else this.attributes.delete("class")
  }

  setAttribute(name: string, value: string): void {
    this.attributes.set(name, String(value))
  }

  getAttribute(name: string): string | null {
    return this.attributes.get(name) ?? null
  }

  removeAttribute(name: string): void {
    this.attributes.delete(name)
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
    if (idx === -1) return this.appendChild(node)
    node.parentNode = this
    this.childNodes.splice(idx, 0, node)
    return node
  }

  removeChild<T extends MiniNode>(node: T): T {
    const idx = this.childNodes.indexOf(node)
    if (idx !== -1) {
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

  dispatchEvent(event: { type: string; target?: MiniElement; currentTarget?: MiniElement }): void {
    const evt = { ...event, target: event.target ?? this, currentTarget: this }
    for (const listener of this.listeners.get(event.type) ?? []) {
      listener.call(this, evt)
    }
  }

  click(): void {
    this.dispatchEvent({ type: "click" })
  }

  findAll(predicate: (el: MiniElement) => boolean): MiniElement[] {
    const out: MiniElement[] = []
    const walk = (node: MiniNode) => {
      if (node instanceof MiniElement) {
        if (predicate(node)) out.push(node)
        for (const child of node.childNodes) walk(child)
      }
    }
    walk(this)
    return out
  }

  find(predicate: (el: MiniElement) => boolean): MiniElement | null {
    return this.findAll(predicate)[0] ?? null
  }
}

function createTestDom() {
  const documentElement = new MiniElement("html")
  const doc = {
    documentElement,
    createElement(tag: string) {
      return new MiniElement(tag)
    },
    createElementNS(_ns: string, tag: string) {
      return new MiniElement(tag)
    },
    createTextNode(text: string) {
      return new MiniText(text)
    },
  }
  const prevDocument = (globalThis as Record<string, unknown>).document
  const prevRaf = (globalThis as Record<string, unknown>).requestAnimationFrame
  const prevCancelRaf = (globalThis as Record<string, unknown>).cancelAnimationFrame
  ;(globalThis as Record<string, unknown>).document = doc
  ;(globalThis as Record<string, unknown>).requestAnimationFrame = (cb: () => void) => setTimeout(cb, 0)
  ;(globalThis as Record<string, unknown>).cancelAnimationFrame = (id: ReturnType<typeof setTimeout>) => clearTimeout(id)
  const container = new MiniElement("div")
  return {
    container,
    cleanup() {
      render(null, container as unknown as Element)
      if (prevDocument === undefined) delete (globalThis as Record<string, unknown>).document
      else (globalThis as Record<string, unknown>).document = prevDocument
      if (prevRaf === undefined) delete (globalThis as Record<string, unknown>).requestAnimationFrame
      else (globalThis as Record<string, unknown>).requestAnimationFrame = prevRaf
      if (prevCancelRaf === undefined) delete (globalThis as Record<string, unknown>).cancelAnimationFrame
      else (globalThis as Record<string, unknown>).cancelAnimationFrame = prevCancelRaf
    },
  }
}

async function flushPreact(): Promise<void> {
  await new Promise((resolve) => setTimeout(resolve, 0))
  await new Promise((resolve) => setTimeout(resolve, 0))
}

function captureConsoleErrors(): { calls: unknown[][]; restore: () => void } {
  const calls: unknown[][] = []
  const orig = console.error
  console.error = (...args: unknown[]) => {
    calls.push(args)
  }
  return {
    calls,
    restore() {
      console.error = orig
    },
  }
}

test("PaneErrorBoundary catches render errors, logs diagnostics, isolates siblings, and recovers on retry", async () => {
  languagePref.value = "en"
  const dom = createTestDom()
  const logs = captureConsoleErrors()
  let shouldThrow = true
  let siblingClicks = 0

  function FlakyPane() {
    if (shouldThrow) throw new Error("Simulated PdfJsStage render crash")
    return h("div", { className: "recovered-pane" }, "PDF stage healthy")
  }

  function SiblingPane() {
    const [count, setCount] = useState(0)
    return h(
      "button",
      {
        type: "button",
        className: "sibling-btn",
        onClick: () => {
          siblingClicks += 1
          setCount((c) => c + 1)
        },
      },
      `Sibling ${count}`,
    )
  }

  try {
    render(
      h(
        "div",
        { className: "studio-body" },
        h(PaneErrorBoundary, { paneName: "PdfJsStage", children: h(FlakyPane, null) }),
        h(SiblingPane, null),
      ),
      dom.container as unknown as Element,
    )
    await flushPreact()

    const alert = dom.container.find((el) => el.getAttribute("role") === "alert")
    assert.ok(alert, "fallback should have role=alert")
    assert.equal(alert.getAttribute("data-error-pane"), "PdfJsStage")
    assert.match(alert.textContent, /This pane ran into an error/)

    const details = alert.find((el) => el.tagName === "DETAILS")
    assert.ok(details, "fallback should include collapsible diagnostics block")
    assert.match(details.textContent, /Simulated PdfJsStage render crash/)

    assert.equal(logs.calls.length, 1, "should log caught error once via console.error")
    assert.equal(logs.calls[0][0], "[Quillore ErrorBoundary:PdfJsStage]")

    // Sibling pane remains interactive while broken pane is isolated
    const siblingBtn = dom.container.find((el) => el.className === "sibling-btn")
    assert.ok(siblingBtn)
    siblingBtn.click()
    await flushPreact()
    assert.equal(siblingClicks, 1)
    assert.equal(siblingBtn.textContent, "Sibling 1")

    // Clicking Retry invokes resetError and recovers the pane
    shouldThrow = false
    const retryBtn = alert.find((el) => el.tagName === "BUTTON" && el.textContent === "Retry")
    assert.ok(retryBtn, "fallback should render Retry button")
    retryBtn.click()
    await flushPreact()

    assert.equal(dom.container.find((el) => el.getAttribute("role") === "alert"), null)
    const recovered = dom.container.find((el) => el.className === "recovered-pane")
    assert.ok(recovered)
    assert.equal(recovered.textContent, "PDF stage healthy")
  } finally {
    logs.restore()
    dom.cleanup()
  }
})

test("PaneErrorBoundary resets automatically when its key changes and runs unmount cleanup", async () => {
  languagePref.value = "en"
  const dom = createTestDom()
  const logs = captureConsoleErrors()
  const cleanedKeys: string[] = []

  function KeyedChild({ itemKey, crashOn }: { itemKey: string; crashOn: string }) {
    useEffect(() => {
      return () => {
        cleanedKeys.push(itemKey)
      }
    }, [itemKey])

    if (itemKey === crashOn) {
      throw new Error(`Crash on ${itemKey}`)
    }
    return h("div", { className: "active-item" }, `Loaded ${itemKey}`)
  }

  try {
    // Mount healthy item A first so its effect registers cleanup
    render(
      h(PaneErrorBoundary, {
        key: "item-a",
        paneName: "PdfView",
        children: h(KeyedChild, { itemKey: "item-a", crashOn: "item-b" }),
      }),
      dom.container as unknown as Element,
    )
    await flushPreact()
    assert.equal(dom.container.find((el) => el.className === "active-item")?.textContent, "Loaded item-a")

    // Switch to crashing item B — item A cleanup must run and boundary catches item B error
    render(
      h(PaneErrorBoundary, {
        key: "item-b",
        paneName: "PdfView",
        children: h(KeyedChild, { itemKey: "item-b", crashOn: "item-b" }),
      }),
      dom.container as unknown as Element,
    )
    await flushPreact()
    assert.deepEqual(cleanedKeys, ["item-a"])
    assert.ok(dom.container.find((el) => el.getAttribute("role") === "alert"))

    // Switch to healthy item C — boundary key changes and clears error automatically without clicking Retry
    render(
      h(PaneErrorBoundary, {
        key: "item-c",
        paneName: "PdfView",
        children: h(KeyedChild, { itemKey: "item-c", crashOn: "item-b" }),
      }),
      dom.container as unknown as Element,
    )
    await flushPreact()
    assert.equal(dom.container.find((el) => el.getAttribute("role") === "alert"), null)
    assert.equal(dom.container.find((el) => el.className === "active-item")?.textContent, "Loaded item-c")
  } finally {
    logs.restore()
    dom.cleanup()
  }
})

test("Root and modal variants render localized controls and invoke reload/dismiss callbacks", async () => {
  languagePref.value = "zh-Hans"
  const dom = createTestDom()
  const logs = captureConsoleErrors()
  let reloaded = 0
  let dismissed = 0

  function AlwaysThrows(): never {
    throw new Error("Root render boom")
  }

  try {
    render(
      h(PaneErrorBoundary, {
        paneName: "App",
        variant: "root",
        showReload: true,
        onReload: () => {
          reloaded += 1
        },
        children: h(AlwaysThrows, null),
      }),
      dom.container as unknown as Element,
    )
    await flushPreact()

    const alert = dom.container.find((el) => el.getAttribute("role") === "alert")
    assert.ok(alert)
    assert.match(alert.textContent, /应用界面遇到错误/)

    const reloadBtn = alert.find((el) => el.tagName === "BUTTON" && el.textContent === "重新加载窗口")
    assert.ok(reloadBtn, "root fallback should include localized reload button")
    reloadBtn.click()
    assert.equal(reloaded, 1)

    // Modal variant with onDismiss (used for SettingsPanel)
    render(
      h(PaneErrorBoundary, {
        key: "settings-modal",
        paneName: "SettingsPanel",
        variant: "modal",
        onDismiss: () => {
          dismissed += 1
        },
        children: h(AlwaysThrows, null),
      }),
      dom.container as unknown as Element,
    )
    await flushPreact()

    const modalAlert = dom.container.find((el) => el.getAttribute("role") === "alert")
    assert.ok(modalAlert)
    const closeBtn = modalAlert.find((el) => el.tagName === "BUTTON" && el.textContent === "关闭")
    assert.ok(closeBtn, "modal fallback should include localized close button")
    closeBtn.click()
    assert.equal(dismissed, 1)
  } finally {
    languagePref.value = "en"
    logs.restore()
    dom.cleanup()
  }
})

test("PaneErrorFallback supports dynamic import failure recovery UI and safe error formatting", async () => {
  languagePref.value = "en"
  const dom = createTestDom()
  let retries = 0

  try {
    render(
      h(PaneErrorFallback, {
        paneName: "PdfJsStage",
        title: "Unable to load the PDF renderer",
        description: "The PDF renderer module failed to load.",
        error: new Error("Failed to fetch dynamically imported module: PdfJsStage.js"),
        onRetry: () => {
          retries += 1
        },
      }),
      dom.container as unknown as Element,
    )
    await flushPreact()

    const alert = dom.container.find((el) => el.getAttribute("role") === "alert")
    assert.ok(alert)
    assert.match(alert.textContent, /Unable to load the PDF renderer/)
    assert.match(alert.textContent, /Failed to fetch dynamically imported module/)

    const retryBtn = alert.find((el) => el.tagName === "BUTTON" && el.textContent === "Retry")
    assert.ok(retryBtn)
    retryBtn.click()
    assert.equal(retries, 1)

    assert.equal(formatErrorMessage("custom string failure"), "custom string failure")
    assert.equal(formatErrorMessage(null), "Unknown error")
    assert.match(formatErrorDiagnostics(new Error("boom")), /boom/)
  } finally {
    dom.cleanup()
  }
})
