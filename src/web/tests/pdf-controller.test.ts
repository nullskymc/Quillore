import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"

// Minimal window & rAF stubs so bridge.ts and preact/hooks initialize outside a browser DOM.
if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
}
if (typeof (globalThis as { window?: unknown }).window === "undefined") {
  ;(globalThis as { window?: unknown }).window = {
    devicePixelRatio: 1,
    location: { search: "" },
    addEventListener: () => {},
    removeEventListener: () => {},
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    getSelection: () => null,
  }
}
if (typeof (globalThis as Record<string, unknown>).requestAnimationFrame === "undefined") {
  ;(globalThis as Record<string, unknown>).requestAnimationFrame = (cb: () => void) => setTimeout(cb, 0)
  ;(globalThis as Record<string, unknown>).cancelAnimationFrame = (id: ReturnType<typeof setTimeout>) => clearTimeout(id)
}

const { effect } = await import("@preact/signals")
const { h, render } = await import("preact")

const {
  activePdfController,
  clearActivePdfController,
  createNativePdfController,
  createPdfJsController,
  getPdfController,
  invokePdfController,
  setActivePdfController,
  setPdfControllerErrorReporter,
} = await import("../src/lib/pdfController.ts")

const {
  computeFitPageScale,
  createNavigationHistory,
  extractDocumentPageTexts,
  MAX_PDF_SCALE,
  MIN_PDF_SCALE,
  normalizeRotation,
  recordHistoryJump,
  stepHistoryBack,
  stepHistoryForward,
} = await import("../src/lib/pdfJsHelpers.ts")

const here = path.dirname(fileURLToPath(import.meta.url))
const webSrc = path.resolve(here, "..", "src")

test("NativePdfController delegates all 6 commands to existing pdf.* bridge RPCs", async () => {
  const calls: Array<{ method: string; params?: Record<string, unknown> }> = []
  const ctrl = createNativePdfController(async (method, params) => {
    calls.push({ method, params })
    return { ok: true }
  })

  assert.equal(ctrl.kind, "native-pdfkit")
  assert.deepEqual(ctrl.capabilities, { autoCrop: true, areaSelect: true })
  await ctrl.goToPage(7)
  await ctrl.zoom({ action: "in" })
  await ctrl.zoom({ mode: "fit-page" })
  await ctrl.setViewOptions({ displayMode: "twoUp", paperTone: "smartDark", rotateDelta: 90, areaSelectMode: true })
  await ctrl.focusAnnotation("ANN123")
  await ctrl.goBack()
  await ctrl.goForward()

  assert.deepEqual(calls, [
    { method: "pdf.goToPage", params: { page: 7 } },
    { method: "pdf.zoom", params: { action: "in" } },
    { method: "pdf.zoom", params: { mode: "fit-page" } },
    {
      method: "pdf.setViewOptions",
      params: { displayMode: "twoUp", paperTone: "smartDark", rotateDelta: 90, areaSelectMode: true },
    },
    { method: "pdf.focusAnnotation", params: { key: "ANN123" } },
    { method: "pdf.goBack", params: undefined },
    { method: "pdf.goForward", params: undefined },
  ])
})

test("PdfJsController routes all 6 commands directly to PdfJsStage handlers", async () => {
  const log: string[] = []
  const ctrl = createPdfJsController({
    goToPage: (page) => {
      log.push(`goToPage:${page}`)
    },
    zoom: (cmd) => {
      log.push(`zoom:${"action" in cmd ? cmd.action : cmd.mode}`)
    },
    setViewOptions: (opts) => {
      log.push(`opts:${JSON.stringify(opts)}`)
    },
    focusAnnotation: (key) => {
      log.push(`focus:${key}`)
    },
    goBack: () => {
      log.push("back")
    },
    goForward: () => {
      log.push("forward")
    },
  })

  assert.equal(ctrl.kind, "pdfjs")
  assert.deepEqual(ctrl.capabilities, { autoCrop: false, areaSelect: false })
  await ctrl.goToPage(4)
  await ctrl.zoom({ action: "out" })
  await ctrl.zoom({ mode: "actual" })
  await ctrl.setViewOptions({ autoCrop: true })
  await ctrl.focusAnnotation("A1")
  await ctrl.goBack()
  await ctrl.goForward()

  assert.deepEqual(log, [
    "goToPage:4",
    "zoom:out",
    "zoom:actual",
    'opts:{"autoCrop":true}',
    "focus:A1",
    "back",
    "forward",
  ])
})

test("getPdfController resolves native-pdfkit on macOS, null on Windows before mount, and registered PdfJsController after mount", () => {
  setActivePdfController(null)

  const macCtrl = getPdfController({ platform: "macos", nativeBridgeAvailable: true })
  assert.equal(macCtrl?.kind, "native-pdfkit")

  const winBeforeMount = getPdfController({ platform: "windows", nativeBridgeAvailable: true })
  assert.equal(winBeforeMount, null)

  const noop = () => {}
  const first = createPdfJsController({
    goToPage: noop,
    zoom: noop,
    setViewOptions: noop,
    focusAnnotation: noop,
    goBack: noop,
    goForward: noop,
  })
  const second = createPdfJsController({
    goToPage: noop,
    zoom: noop,
    setViewOptions: noop,
    focusAnnotation: noop,
    goBack: noop,
    goForward: noop,
  })

  setActivePdfController(first)
  assert.equal(getPdfController({ platform: "windows", nativeBridgeAvailable: true }), first)

  // Clearing an older controller does not clobber a newer mounted controller.
  setActivePdfController(second)
  clearActivePdfController(first)
  assert.equal(getPdfController({ platform: "windows", nativeBridgeAvailable: true }), second)

  clearActivePdfController(second)
  assert.equal(getPdfController({ platform: "windows", nativeBridgeAvailable: true }), null)
})

test("invokePdfController reports real controller errors instead of silently swallowing them", async () => {
  const reported: Array<{ action: string; message: string }> = []
  setPdfControllerErrorReporter((action, error) => {
    reported.push({ action, message: error instanceof Error ? error.message : String(error) })
  })

  const failing = createPdfJsController({
    goToPage: async () => {
      throw new Error("boom")
    },
    zoom: () => {},
    setViewOptions: () => {},
    focusAnnotation: () => {},
    goBack: () => {},
    goForward: () => {},
  })
  setActivePdfController(failing)

  try {
    await invokePdfController("goToPage", (ctrl) => ctrl.goToPage(3))
    assert.deepEqual(reported, [{ action: "goToPage", message: "boom" }])
  } finally {
    clearActivePdfController(failing)
    setPdfControllerErrorReporter(null)
  }
})

test("computeFitPageScale and normalizeRotation handle landscape, portrait, and bounds", () => {
  // 800x600 container with 48px padding -> 752x552 available; 612x792 page -> limited by height: 552/792 = 0.697
  assert.equal(computeFitPageScale(800, 600, 612, 792, 48), 0.697)
  assert.equal(computeFitPageScale(4000, 4000, 612, 792, 48), MAX_PDF_SCALE)
  assert.equal(computeFitPageScale(200, 200, 612, 792, 48), MIN_PDF_SCALE)

  assert.equal(normalizeRotation(0), 0)
  assert.equal(normalizeRotation(90), 90)
  assert.equal(normalizeRotation(-90), 270)
  assert.equal(normalizeRotation(450), 90)
  assert.equal(normalizeRotation(-180), 180)
  assert.equal(normalizeRotation(Number.NaN), 0)
})

test("PdfNavigationHistory tracks jumps, back/forward steps, and clears forward stack on new jump", () => {
  let hist = createNavigationHistory()
  assert.deepEqual(hist, { back: [], forward: [] })

  // Jump 1 -> 5 -> 12
  hist = recordHistoryJump(hist, 1, 5)
  hist = recordHistoryJump(hist, 5, 12)
  assert.deepEqual(hist, { back: [1, 5], forward: [] })

  // Step back from 12 -> 5
  const b1 = stepHistoryBack(hist, 12)
  assert.equal(b1.targetPage, 5)
  assert.deepEqual(b1.history, { back: [1], forward: [12] })

  // Step back from 5 -> 1
  const b2 = stepHistoryBack(b1.history, 5)
  assert.equal(b2.targetPage, 1)
  assert.deepEqual(b2.history, { back: [], forward: [12, 5] })

  // Step back when empty is a no-op
  const b3 = stepHistoryBack(b2.history, 1)
  assert.equal(b3.targetPage, null)

  // Step forward from 1 -> 5
  const f1 = stepHistoryForward(b2.history, 1)
  assert.equal(f1.targetPage, 5)
  assert.deepEqual(f1.history, { back: [1], forward: [12] })

  // New jump from 5 -> 20 clears forward stack
  const jumped = recordHistoryJump(f1.history, 5, 20)
  assert.deepEqual(jumped, { back: [1, 5], forward: [] })
})

test("Reader.tsx, app.tsx, and NotionNoteEditor.tsx do not call unsupported pdf.* bridge RPCs directly", () => {
  for (const rel of ["components/Reader.tsx", "app.tsx", "components/NotionNoteEditor.tsx"]) {
    const source = fs.readFileSync(path.join(webSrc, rel), "utf8")
    assert.equal(
      /callBridge\(\s*["']pdf\./.test(source),
      false,
      `${rel} must route PDF commands through PdfController instead of calling callBridge("pdf.*") directly`,
    )
  }
})

test("activePdfController signal reacts to setActivePdfController and clearActivePdfController", () => {
  setActivePdfController(null)
  const observed: Array<string | null> = []
  const dispose = effect(() => {
    observed.push(activePdfController.value ? activePdfController.value.kind : null)
  })

  const noop = () => {}
  const first = createPdfJsController({
    goToPage: noop,
    zoom: noop,
    setViewOptions: noop,
    focusAnnotation: noop,
    goBack: noop,
    goForward: noop,
  })
  const second = createPdfJsController({
    goToPage: noop,
    zoom: noop,
    setViewOptions: noop,
    focusAnnotation: noop,
    goBack: noop,
    goForward: noop,
  })

  try {
    assert.equal(activePdfController.value, null)
    setActivePdfController(first)
    assert.equal(activePdfController.value, first)

    setActivePdfController(second)
    assert.equal(activePdfController.value, second)

    // Clearing a stale controller must not reset activePdfController.
    clearActivePdfController(first)
    assert.equal(activePdfController.value, second)

    clearActivePdfController(second)
    assert.equal(activePdfController.value, null)

    assert.deepEqual(observed, [null, "pdfjs", "pdfjs", null])
  } finally {
    dispose()
    setActivePdfController(null)
  }
})

test("extractDocumentPageTexts returns empty array when superseded before getPage, during getTextContent, or on destroy error", async () => {
  // 1. Superseded before getPage(2)
  let generation = 1
  const requestedPages1: number[] = []
  const doc1 = {
    numPages: 3,
    async getPage(p: number) {
      requestedPages1.push(p)
      return {
        async getTextContent() {
          if (p === 1) generation += 1
          return { items: [{ str: `Page ${p}` }] }
        },
      }
    },
  }
  const gen1 = generation
  const res1 = await extractDocumentPageTexts(doc1, () => generation === gen1)
  assert.deepEqual(res1, [])
  assert.deepEqual(requestedPages1, [1])

  // 2. Superseded while getTextContent() is in flight
  let activeDoc: unknown = null
  let resolveText!: (value: { items: Array<{ str?: string }> }) => void
  const doc2 = {
    numPages: 2,
    async getPage() {
      return {
        getTextContent() {
          return new Promise<{ items: Array<{ str?: string }> }>((resolve) => {
            resolveText = resolve
          })
        },
      }
    },
  }
  activeDoc = doc2
  const gen2 = 10
  let currentGen2 = gen2
  const pending = extractDocumentPageTexts(doc2, () => currentGen2 === gen2 && activeDoc === doc2)
  await new Promise((r) => setTimeout(r, 0))
  currentGen2 += 1
  activeDoc = null
  resolveText({ items: [{ str: "Late page 1 text" }] })
  assert.deepEqual(await pending, [])

  // 3. Destroyed-document error after generation change returns [] instead of empty strings
  let currentGen3 = 20
  const gen3 = currentGen3
  const doc3 = {
    numPages: 2,
    async getPage(p: number) {
      if (p === 2) {
        currentGen3 += 1
        throw new Error("Worker was destroyed")
      }
      return {
        async getTextContent() {
          return { items: [{ str: "Page 1" }] }
        },
      }
    },
  }
  const res3 = await extractDocumentPageTexts(doc3, () => currentGen3 === gen3)
  assert.deepEqual(res3, [])

  // 4. Current document extracts all pages cleanly
  const doc4 = {
    numPages: 2,
    async getPage(p: number) {
      return {
        async getTextContent() {
          return { items: [{ str: `Hello` }, { str: `page ${p}` }] }
        },
      }
    },
  }
  const res4 = await extractDocumentPageTexts(doc4, () => true)
  assert.deepEqual(res4, [
    { page: 1, text: "Hello page 1" },
    { page: 2, text: "Hello page 2" },
  ])
})

test("PdfJsPage applies latest Find highlights only after textLayerInstance.render resolves without re-rendering canvas", async () => {
  class FakeNode {
    nodeType: number
    parentNode: FakeElement | null = null
    childNodes: FakeNode[] = []
    constructor(nodeType: number) {
      this.nodeType = nodeType
    }
    get firstChild(): FakeNode | null {
      return this.childNodes[0] ?? null
    }
    get nextSibling(): FakeNode | null {
      if (!this.parentNode) return null
      const i = this.parentNode.childNodes.indexOf(this)
      return i >= 0 ? (this.parentNode.childNodes[i + 1] ?? null) : null
    }
    get textContent(): string {
      if (this instanceof FakeText) return this.data
      return this.childNodes.map((c) => c.textContent).join("")
    }
    set textContent(v: string) {
      this.childNodes = v ? [new FakeText(v)] : []
    }
  }
  class FakeText extends FakeNode {
    data: string
    constructor(data: string) {
      super(3)
      this.data = String(data)
    }
    get nodeValue(): string {
      return this.data
    }
    set nodeValue(v: string) {
      this.data = String(v)
    }
  }
  class FakeElement extends FakeNode {
    tagName: string
    nodeName: string
    namespaceURI = "http://www.w3.org/1999/xhtml"
    width = 0
    height = 0
    attributes = new Map<string, string>()
    style: Record<string, unknown> = {
      setProperty(name: string, value: string) {
        this[name] = value
      },
      removeProperty(name: string) {
        delete this[name]
      },
    }
    classes = new Set<string>()
    constructor(tagName: string) {
      super(1)
      this.tagName = tagName.toUpperCase()
      this.nodeName = this.tagName
    }
    get className(): string {
      return [...this.classes].join(" ")
    }
    set className(v: string) {
      this.classes = new Set(String(v).split(/\s+/).filter(Boolean))
    }
    get innerHTML(): string {
      return ""
    }
    set innerHTML(_v: string) {
      for (const c of this.childNodes) c.parentNode = null
      this.childNodes = []
    }
    get classList() {
      return {
        contains: (token: string) => this.classes.has(token),
        add: (...tokens: string[]) => {
          for (const t of tokens) this.classes.add(t)
        },
        remove: (...tokens: string[]) => {
          for (const t of tokens) this.classes.delete(t)
        },
      }
    }
    setAttribute(name: string, value: string) {
      if (name === "class") this.className = value
      else this.attributes.set(name, String(value))
    }
    removeAttribute(name: string) {
      if (name === "class") this.classes.clear()
      else this.attributes.delete(name)
    }
    appendChild<T extends FakeNode>(node: T): T {
      if (node.parentNode) node.parentNode.removeChild(node)
      node.parentNode = this
      this.childNodes.push(node)
      return node
    }
    insertBefore<T extends FakeNode>(node: T, ref: FakeNode | null): T {
      if (node.parentNode) node.parentNode.removeChild(node)
      node.parentNode = this
      const idx = ref ? this.childNodes.indexOf(ref) : -1
      if (idx < 0) this.childNodes.push(node)
      else this.childNodes.splice(idx, 0, node)
      return node
    }
    removeChild<T extends FakeNode>(node: T): T {
      const idx = this.childNodes.indexOf(node)
      if (idx >= 0) {
        this.childNodes.splice(idx, 1)
        node.parentNode = null
      }
      return node
    }
    addEventListener() {}
    removeEventListener() {}
    getContext() {
      return {}
    }
    querySelector(sel: string): FakeElement | null {
      return this.querySelectorAll(sel)[0] ?? null
    }
    querySelectorAll(sel: string): FakeElement[] {
      const target = sel.toUpperCase()
      const out: FakeElement[] = []
      const walk = (node: FakeNode) => {
        for (const child of node.childNodes) {
          if (child instanceof FakeElement) {
            if (child.tagName === target) out.push(child)
            walk(child)
          }
        }
      }
      walk(this)
      return out
    }
    scrollIntoView() {}
  }

  const prevDocument = (globalThis as Record<string, unknown>).document
  ;(globalThis as Record<string, unknown>).document = {
    createElement: (tag: string) => new FakeElement(tag),
    createElementNS: (_ns: string, tag: string) => new FakeElement(tag),
    createTextNode: (text: string) => new FakeText(text),
    addEventListener: () => {},
    removeEventListener: () => {},
  }

  const { PdfJsPage } = await import("../src/components/PdfJsStage.tsx")
  const container = new FakeElement("div")

  let canvasRenderCalls = 0
  let resolveTextLayer!: () => void
  const createdSpans: FakeElement[] = []

  const fakePdfJs = {
    TextLayer: class {
      private host: FakeElement
      constructor(opts: { container: FakeElement }) {
        this.host = opts.container
      }
      render() {
        return new Promise<void>((resolve) => {
          resolveTextLayer = () => {
            for (const text of ["Alpha", "Beta", "Beta"]) {
              const span = new FakeElement("span")
              span.textContent = text
              this.host.appendChild(span)
              createdSpans.push(span)
            }
            resolve()
          }
        })
      }
      cancel() {}
    },
  }

  const fakeDoc = {
    async getPage() {
      return {
        rotate: 0,
        getViewport: ({ scale }: { scale: number }) => ({
          width: 612 * scale,
          height: 792 * scale,
          scale,
          convertToPdfPoint: (x: number, y: number) => [x, y],
        }),
        render: () => {
          canvasRenderCalls += 1
          return { cancel() {}, promise: Promise.resolve() }
        },
        getTextContent: async () => ({ items: [{ str: "Alpha" }, { str: "Beta" }, { str: "Beta" }] }),
      }
    },
  }

  const baseProps = {
    pdfjs: fakePdfJs,
    doc: fakeDoc,
    pageNum: 1,
    scale: 1,
    rotation: 0 as const,
    shouldRender: true,
    defaultDims: { pdfWidth: 612, pdfHeight: 792, intrinsicRotation: 0 as const },
    annotations: [],
    focusedAnnotationKey: null,
    onMeasured: () => {},
    onSelectionCaptured: () => {},
    registerSlot: () => {},
  }

  try {
    // Initial render starts with query="alpha", activeMatchIndexInPage=0
    render(
      h(PdfJsPage, { ...baseProps, findQuery: "alpha", activeMatchIndexInPage: 0 }),
      container as unknown as Element,
    )
    await new Promise((r) => setTimeout(r, 10))
    assert.equal(canvasRenderCalls, 1)
    assert.equal(typeof resolveTextLayer, "function")

    // User changes Find query and active match while textLayerInstance.render() is still in flight
    render(
      h(PdfJsPage, { ...baseProps, findQuery: "beta", activeMatchIndexInPage: 1 }),
      container as unknown as Element,
    )
    await new Promise((r) => setTimeout(r, 10))
    // Typing in Find must not re-render the PDF canvas
    assert.equal(canvasRenderCalls, 1)

    // Complete text layer render -> reactive highlight effect runs with latest query ("beta") & index (1)
    resolveTextLayer()
    await new Promise((r) => setTimeout(r, 20))
    assert.equal(createdSpans.length, 3)
    assert.equal(createdSpans[0].classes.has("pdf-js-find-match"), false)
    assert.equal(createdSpans[1].classes.has("pdf-js-find-match"), true)
    assert.equal(createdSpans[1].classes.has("pdf-js-find-match-active"), false)
    assert.equal(createdSpans[2].classes.has("pdf-js-find-match"), true)
    assert.equal(createdSpans[2].classes.has("pdf-js-find-match-active"), true)

    // Clearing findQuery removes all Find highlight classes
    render(
      h(PdfJsPage, { ...baseProps, findQuery: "", activeMatchIndexInPage: null }),
      container as unknown as Element,
    )
    await new Promise((r) => setTimeout(r, 10))
    for (const span of createdSpans) {
      assert.equal(span.classes.has("pdf-js-find-match"), false)
      assert.equal(span.classes.has("pdf-js-find-match-active"), false)
    }
    assert.equal(canvasRenderCalls, 1)
  } finally {
    render(null, container as unknown as Element)
    ;(globalThis as Record<string, unknown>).document = prevDocument
  }
})
