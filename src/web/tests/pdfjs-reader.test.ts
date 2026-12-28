import assert from "node:assert/strict"
import test from "node:test"
import { h, options, render } from "preact"
import {
  applyTextLayerFindHighlights,
  arePageSetsEqual,
  clampScale,
  clientRectsToPdfPointRects,
  clientRectsToPdfPointRectsWithViewport,
  computeAnchoredScrollOffset,
  computeDisplayDimensions,
  computeEffectiveRotation,
  computeFitWidthScale,
  computeRenderWindow,
  computeSelectionAnchorBox,
  computeWheelZoomScale,
  createBoundedPool,
  DEFAULT_PDF_WORKER_CONCURRENCY,
  extractPdfPageTexts,
  findMatchesAcrossPages,
  findSpanMatchesInTextLayer,
  FIT_RESIZE_DEBOUNCE_MS,
  FIT_SCALE_EPSILON,
  formatZoomPercent,
  isZoomWheelEvent,
  joinPageTextItems,
  MAX_PDF_SCALE,
  MIN_PDF_SCALE,
  normalizePdfOutline,
  normalizeWheelDeltaY,
  pickActivePage,
  projectPdfRectToViewportBox,
  reconcileActiveMatchIndex,
  resolveSelectionAnchorRect,
  shouldCommitFitScale,
  stepMatchIndex,
  stepScale,
  type PdfDocumentTextSource,
  type PdfJsViewportLike,
  type PdfPageTextEntry,
  type PdfSearchMatch,
  type TextLayerSpanLike,
} from "../src/lib/pdfJsHelpers.ts"
import { pdfPointsToUnitRects, unitRectToViewportPx } from "../src/lib/pdfMode.ts"

test("zoom helpers clamp within 50%-300%, step cleanly, and compute fit-width", () => {
  assert.equal(clampScale(0.1), MIN_PDF_SCALE)
  assert.equal(clampScale(5.5), MAX_PDF_SCALE)
  assert.equal(clampScale(Number.NaN), 1)
  assert.equal(stepScale(1, "in"), 1.15)
  assert.equal(stepScale(1, "out"), 0.85)
  assert.equal(stepScale(MIN_PDF_SCALE, "out"), MIN_PDF_SCALE)
  assert.equal(stepScale(MAX_PDF_SCALE, "in"), MAX_PDF_SCALE)
  assert.equal(formatZoomPercent(1.25), "125%")
  assert.equal(formatZoomPercent(0.2), "50%")

  // 800px viewport - 48px padding = 752px; 752 / 612 = 1.229
  assert.equal(computeFitWidthScale(800, 612, 48), 1.229)
  assert.equal(computeFitWidthScale(3000, 612, 48), MAX_PDF_SCALE)
  assert.equal(computeFitWidthScale(200, 612, 48), MIN_PDF_SCALE)
})

test("shouldCommitFitScale ignores sub-epsilon jitter, commits above-epsilon deltas, and respects clamped bounds", () => {
  assert.equal(FIT_RESIZE_DEBOUNCE_MS, 150)
  assert.equal(FIT_SCALE_EPSILON, 0.005)

  // Sub-epsilon jitter (e.g. 1-2px container wobble on a 612pt page) is ignored
  assert.equal(shouldCommitFitScale(1, 1), false)
  assert.equal(shouldCommitFitScale(1, 1.002), false)
  assert.equal(shouldCommitFitScale(1, 1.004), false)
  assert.equal(shouldCommitFitScale(1, 0.996), false)

  // At-epsilon and above-epsilon changes commit cleanly (including 1.005 boundary)
  assert.equal(shouldCommitFitScale(1, 1.005), true)
  assert.equal(shouldCommitFitScale(1, 0.995), true)
  assert.equal(shouldCommitFitScale(1, 1.02), true)
  assert.equal(shouldCommitFitScale(1.229, 1.15), true)

  // Clamped scale bounds: values already pinned at MIN_PDF_SCALE / MAX_PDF_SCALE do not thrash
  assert.equal(shouldCommitFitScale(MIN_PDF_SCALE, 0.2), false)
  assert.equal(shouldCommitFitScale(MIN_PDF_SCALE, MIN_PDF_SCALE + 0.004), false)
  assert.equal(shouldCommitFitScale(MIN_PDF_SCALE, MIN_PDF_SCALE + 0.005), true)
  assert.equal(shouldCommitFitScale(MAX_PDF_SCALE, 4.5), false)
  assert.equal(shouldCommitFitScale(MAX_PDF_SCALE, MAX_PDF_SCALE - 0.004), false)
  assert.equal(shouldCommitFitScale(2.5, 4.5), true)

  // Non-finite inputs and custom epsilon
  assert.equal(shouldCommitFitScale(1, Number.NaN), false)
  assert.equal(shouldCommitFitScale(1, Number.POSITIVE_INFINITY), false)
  assert.equal(shouldCommitFitScale(Number.NaN, 1), true)
  assert.equal(shouldCommitFitScale(1, 1.002, 0.001), true)
  assert.equal(shouldCommitFitScale(1, 1, 0), false)
})

test("computeRenderWindow includes visible pages plus 1-page buffer clamped to document bounds", () => {
  assert.deepEqual([...computeRenderWindow([1], 10, 1)].sort((a, b) => a - b), [1, 2])
  assert.deepEqual([...computeRenderWindow([5], 10, 1)].sort((a, b) => a - b), [4, 5, 6])
  assert.deepEqual([...computeRenderWindow([10], 10, 1)].sort((a, b) => a - b), [9, 10])
  assert.deepEqual([...computeRenderWindow([2, 3], 10, 1)].sort((a, b) => a - b), [1, 2, 3, 4])
  assert.deepEqual([...computeRenderWindow([1], 0, 1)], [])
})

test("pickActivePage selects highest intersection ratio and breaks ties toward lower page", () => {
  const ratios = new Map<number, number>([
    [3, 0.45],
    [4, 0.85],
    [5, 0.2],
  ])
  assert.equal(pickActivePage(ratios, 1), 4)

  const tied = new Map<number, number>([
    [6, 0.5],
    [5, 0.5],
  ])
  assert.equal(pickActivePage(tied, 1), 5)

  assert.equal(pickActivePage(new Map(), 2), 2)
})

test("findMatchesAcrossPages searches case-insensitively across sorted pages and steps with wrap-around", () => {
  const pages = [
    { page: 3, text: "Transfer Learning with LoRA and lora adapters." },
    { page: 1, text: "Introduction to LoRA for tool-calling agents." },
    { page: 2, text: "No matches on this page." },
  ]
  const matches = findMatchesAcrossPages(pages, "lora")
  assert.equal(matches.length, 3)
  assert.deepEqual(
    matches.map((m) => ({ page: m.page, indexInPage: m.indexInPage, matchIndex: m.matchIndex })),
    [
      { page: 1, indexInPage: 0, matchIndex: 0 },
      { page: 3, indexInPage: 0, matchIndex: 1 },
      { page: 3, indexInPage: 1, matchIndex: 2 },
    ],
  )

  assert.equal(stepMatchIndex(0, 3, "next"), 1)
  assert.equal(stepMatchIndex(2, 3, "next"), 0)
  assert.equal(stepMatchIndex(0, 3, "prev"), 2)
  assert.equal(stepMatchIndex(-1, 3, "next"), 0)
  assert.equal(stepMatchIndex(-1, 3, "prev"), 2)
  assert.equal(stepMatchIndex(0, 0, "next"), -1)
  assert.deepEqual(findMatchesAcrossPages(pages, "   "), [])
})

test("clientRectsToPdfPointRects filters degenerate boxes, clamps bounds, and round-trips with pdfPointsToUnitRects", () => {
  const vw = 918 // 612 * 1.5
  const vh = 1188 // 792 * 1.5
  const rects = clientRectsToPdfPointRects(
    [
      { left: 0, top: 0, width: 0, height: 12 }, // degenerate -> filtered
      { left: -10, top: 150, width: 310, height: 24 }, // clamped left to 0 -> width 300
      { left: 100, top: 200, width: 400, height: 20 },
    ],
    vw,
    vh,
    612,
    792,
  )
  assert.equal(rects.length, 2)
  // First valid box: left=0..300 (0..200pt), top=150..174 (y2=792-100=692, y1=792-116=676)
  assert.deepEqual(rects[0], [0, 676, 200, 692])

  // Round-trip back to viewport px
  const units = pdfPointsToUnitRects(rects, 612, 792)
  const projected = unitRectToViewportPx(units[1], vw, vh)
  assert.ok(Math.abs(projected.left - 100) < 0.1)
  assert.ok(Math.abs(projected.top - 200) < 0.1)
  assert.ok(Math.abs(projected.width - 400) < 0.1)
  assert.ok(Math.abs(projected.height - 20) < 0.1)
})

test("normalizePdfOutline resolves nested destinations and tolerates missing/failing targets", async () => {
  const raw = [
    {
      title: "1. Introduction",
      dest: "intro",
      items: [
        { title: "1.1 Motivation", dest: "motiv", items: [] },
        { title: "1.2 Broken Link", dest: "broken", items: [] },
      ],
    },
    { title: "   ", dest: null, items: [] },
  ]
  const out = await normalizePdfOutline(raw, async (dest) => {
    if (dest === "intro") return 1
    if (dest === "motiv") return 2
    throw new Error("bad dest")
  })
  assert.deepEqual(out, [
    {
      title: "1. Introduction",
      page: 1,
      children: [
        { title: "1.1 Motivation", page: 2, children: [] },
        { title: "1.2 Broken Link", page: null, children: [] },
      ],
    },
    { title: "Untitled", page: null, children: [] },
  ])
})

test("computeEffectiveRotation and computeDisplayDimensions compose intrinsic /Rotate with user rotation", () => {
  assert.equal(computeEffectiveRotation(undefined, 0), 0)
  assert.equal(computeEffectiveRotation(90, 0), 90)
  assert.equal(computeEffectiveRotation(90, 90), 180)
  assert.equal(computeEffectiveRotation(90, 270), 0)
  assert.equal(computeEffectiveRotation(270, -90), 180)
  assert.equal(computeEffectiveRotation(180, 180), 0)

  assert.deepEqual(computeDisplayDimensions(612, 792, 0), { width: 612, height: 792 })
  assert.deepEqual(computeDisplayDimensions(612, 792, 90), { width: 792, height: 612 })
  assert.deepEqual(computeDisplayDimensions(612, 792, 180), { width: 612, height: 792 })
  assert.deepEqual(computeDisplayDimensions(612, 792, 270), { width: 792, height: 612 })
})

test("projectPdfRectToViewportBox supports convertToViewportRectangle and normalizes rotated corners", () => {
  const viewportWithRect: PdfJsViewportLike = {
    width: 792,
    height: 612,
    convertToViewportRectangle: ([x1, y1, x2, y2]) => [792 - y1, x1, 792 - y2, x2],
    convertToPdfPoint: (vx, vy) => [vy, 792 - vx],
  }
  const box = projectPdfRectToViewportBox([72, 600, 300, 620], viewportWithRect)
  assert.deepEqual(box, { left: 172, top: 72, width: 20, height: 228 })

  // Clamping and degenerate filtering with viewport inverse transform
  const rects = clientRectsToPdfPointRectsWithViewport(
    [
      { left: 10, top: 10, width: 0.5, height: 10 }, // degenerate -> filtered
      { left: 172, top: 72, width: 20, height: 228 },
    ],
    viewportWithRect,
  )
  assert.deepEqual(rects, [[72, 600, 300, 620]])
})

test("findSpanMatchesInTextLayer maps cross-span matches and preserves activeMatchIndexInPage parity", () => {
  const spans = ["Transfer", "Learning with", "LoRA", "", "and", "LoRA adapters"]
  const joined = joinPageTextItems(spans)
  assert.equal(joined, "Transfer Learning with LoRA and LoRA adapters")

  // Cross-span match ("with LoRA") is match 0; verify all overlapping spans highlight
  const cross = findSpanMatchesInTextLayer(spans, "with lora", 0)
  assert.equal(cross.matchCount, 1)
  assert.deepEqual(cross.matchedSpanIndices, [1, 2])
  assert.deepEqual(cross.activeSpanIndices, [1, 2])

  // Verify parity with findMatchesAcrossPages when a page has both cross-span and single-span matches
  const pageSpans = ["Intro to", "LoRA", "and", "LoRA", "tuning with", "LoRA adapters"]
  const pageMatches = findMatchesAcrossPages([{ page: 1, text: joinPageTextItems(pageSpans) }], "lora")
  assert.equal(pageMatches.length, 3)

  // Multi-span query: "to LoRA" (cross-span, indexInPage 0) and later single-span query
  const multiSpans = ["Alpha", "Beta", "Gamma", "Alpha Beta", "Delta"]
  const across = findMatchesAcrossPages([{ page: 1, text: joinPageTextItems(multiSpans) }], "alpha beta")
  assert.equal(across.length, 2)
  assert.equal(across[0]!.indexInPage, 0)
  assert.equal(across[1]!.indexInPage, 1)

  const activeFirst = findSpanMatchesInTextLayer(multiSpans, "alpha beta", 0)
  assert.equal(activeFirst.matchCount, 2)
  assert.deepEqual(activeFirst.matchedSpanIndices, [0, 1, 3])
  assert.deepEqual(activeFirst.activeSpanIndices, [0, 1])

  const activeSecond = findSpanMatchesInTextLayer(multiSpans, "alpha beta", 1)
  assert.equal(activeSecond.matchCount, 2)
  assert.deepEqual(activeSecond.matchedSpanIndices, [0, 1, 3])
  assert.deepEqual(activeSecond.activeSpanIndices, [3])

  // PDF.js frequently emits standalone whitespace spans (" ") between text runs
  const withSpaceSpans = ["Transfer Learning", " ", "with LoRA adapters"]
  assert.equal(joinPageTextItems(withSpaceSpans), "Transfer Learning with LoRA adapters")
  const spaceSpanMatch = findSpanMatchesInTextLayer(withSpaceSpans, "learning with lora", 0)
  assert.equal(spaceSpanMatch.matchCount, 1)
  assert.deepEqual(spaceSpanMatch.matchedSpanIndices, [0, 1, 2])
  assert.deepEqual(spaceSpanMatch.activeSpanIndices, [0, 1, 2])
})

test("applyTextLayerFindHighlights updates DOM span classes, skips markedContent wrappers, and scrolls active span", () => {
  function makeSpan(text: string, initialClasses: string[] = [], nestedSpan = false): TextLayerSpanLike & {
    classes: Set<string>
    scrolled: boolean
  } {
    const classes = new Set<string>(initialClasses)
    const span = {
      textContent: text,
      classes,
      scrolled: false,
      classList: {
        contains: (token: string) => classes.has(token),
        add: (...tokens: string[]) => {
          for (const t of tokens) classes.add(t)
        },
        remove: (...tokens: string[]) => {
          for (const t of tokens) classes.delete(t)
        },
      },
      querySelector: (sel: string) => (nestedSpan && sel === "span" ? {} : null),
      scrollIntoView: () => {
        span.scrolled = true
      },
    }
    return span
  }

  const wrapper = makeSpan("Alpha Beta Gamma", ["markedContent", "pdf-js-find-match"], true)
  const s0 = makeSpan("Alpha", ["pdf-js-find-match-active"])
  const s1 = makeSpan("Beta")
  const s2 = makeSpan("Gamma")
  const s3 = makeSpan("Alpha Beta")

  const container = {
    querySelectorAll: () => [wrapper, s0, s1, s2, s3],
  }

  const res = applyTextLayerFindHighlights(container, "alpha beta", 0)
  assert.equal(res.matchCount, 2)
  assert.equal(wrapper.classes.has("pdf-js-find-match"), false)
  assert.equal(s0.classes.has("pdf-js-find-match"), true)
  assert.equal(s0.classes.has("pdf-js-find-match-active"), true)
  assert.equal(s1.classes.has("pdf-js-find-match"), true)
  assert.equal(s1.classes.has("pdf-js-find-match-active"), true)
  assert.equal(s2.classes.has("pdf-js-find-match"), false)
  assert.equal(s3.classes.has("pdf-js-find-match"), true)
  assert.equal(s3.classes.has("pdf-js-find-match-active"), false)
  assert.equal(s0.scrolled, true)
  assert.equal(s1.scrolled, false)

  // Stepping to activeIndexInPage=1 moves active class & scroll to s3
  s0.scrolled = false
  applyTextLayerFindHighlights(container, "alpha beta", 1)
  assert.equal(s0.classes.has("pdf-js-find-match-active"), false)
  assert.equal(s1.classes.has("pdf-js-find-match-active"), false)
  assert.equal(s3.classes.has("pdf-js-find-match-active"), true)
  assert.equal(s3.scrolled, true)

  // Clearing query removes all classes
  applyTextLayerFindHighlights(container, "  ", null)
  for (const s of [wrapper, s0, s1, s2, s3]) {
    assert.equal(s.classes.has("pdf-js-find-match"), false)
    assert.equal(s.classes.has("pdf-js-find-match-active"), false)
  }
})

test("arePageSetsEqual compares set identity, sizes, and page membership accurately", () => {
  const emptyA = new Set<number>()
  const emptyB = new Set<number>()
  assert.equal(arePageSetsEqual(emptyA, emptyA), true)
  assert.equal(arePageSetsEqual(emptyA, emptyB), true)

  const pages = new Set<number>([1, 2, 3])
  assert.equal(arePageSetsEqual(pages, pages), true)
  assert.equal(arePageSetsEqual(pages, new Set<number>([3, 1, 2])), true)

  // Different sizes
  assert.equal(arePageSetsEqual(pages, new Set<number>([1, 2])), false)
  assert.equal(arePageSetsEqual(new Set<number>([1, 2]), pages), false)
  assert.equal(arePageSetsEqual(emptyA, new Set<number>([1])), false)

  // Same size, mismatched page numbers
  assert.equal(arePageSetsEqual(new Set<number>([1, 2, 3]), new Set<number>([1, 2, 4])), false)
  assert.equal(arePageSetsEqual(new Set<number>([2]), new Set<number>([5])), false)
})

function buildMinimalMultiPagePdf(pageCount: number): Uint8Array {
  const kids: string[] = []
  for (let i = 0; i < pageCount; i += 1) {
    kids.push(`${3 + i} 0 R`)
  }
  const objects = [
    "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n",
    `2 0 obj\n<< /Type /Pages /Kids [${kids.join(" ")}] /Count ${pageCount} >>\nendobj\n`,
  ]
  for (let i = 0; i < pageCount; i += 1) {
    objects.push(
      `${3 + i} 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>\nendobj\n`,
    )
  }
  let pdf = "%PDF-1.4\n"
  const offsets = [0]
  for (const obj of objects) {
    offsets.push(pdf.length)
    pdf += obj
  }
  const xrefPos = pdf.length
  pdf += `xref\n0 ${objects.length + 1}\n0000000000 65535 f \n`
  for (let i = 1; i < offsets.length; i += 1) {
    pdf += String(offsets[i]).padStart(10, "0") + " 00000 n \n"
  }
  pdf += `trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n${xrefPos}\n%%EOF\n`
  return new Uint8Array(Buffer.from(pdf, "ascii"))
}

test("PdfJsStage bails out on unchanged threshold events, memoizes PdfJsPage, and cleans up slots on attachment switch", async () => {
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
    attributes = new Map<string, string>()
    dataset: Record<string, string> = {}
    style: Record<string, unknown> = { setProperty() {} }
    clientWidth = 800
    clientHeight = 1000
    private _innerHTML = ""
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
    get innerHTML(): string {
      return this._innerHTML
    }
    set innerHTML(value: string) {
      this._innerHTML = String(value)
      for (const child of this.childNodes) child.parentNode = null
      this.childNodes = []
    }
    setAttribute(name: string, value: string): void {
      const str = String(value)
      this.attributes.set(name, str)
      if (name.startsWith("data-")) {
        const key = name.slice(5).replace(/-([a-z])/g, (_, ch: string) => ch.toUpperCase())
        this.dataset[key] = str
      }
    }
    getAttribute(name: string): string | null {
      return this.attributes.get(name) ?? null
    }
    removeAttribute(name: string): void {
      this.attributes.delete(name)
      if (name.startsWith("data-")) {
        const key = name.slice(5).replace(/-([a-z])/g, (_, ch: string) => ch.toUpperCase())
        delete this.dataset[key]
      }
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
    remove(): void {
      this.parentNode?.removeChild(this)
    }
    addEventListener(): void {}
    removeEventListener(): void {}
    scrollIntoView(): void {}
    querySelector(): null {
      return null
    }
    querySelectorAll(): never[] {
      return []
    }
    getContext(): null {
      return null
    }
  }

  type MockIOEntry = { target: MiniElement; isIntersecting: boolean; intersectionRatio: number }
  const observerInstances: MockIntersectionObserver[] = []
  class MockIntersectionObserver {
    callback: (entries: MockIOEntry[], observer: MockIntersectionObserver) => void
    observed = new Set<MiniElement>()
    constructor(callback: (entries: MockIOEntry[], observer: MockIntersectionObserver) => void) {
      this.callback = callback
      observerInstances.push(this)
    }
    observe(el: MiniElement): void {
      this.observed.add(el)
    }
    unobserve(el: MiniElement): void {
      this.observed.delete(el)
    }
    disconnect(): void {
      this.observed.clear()
    }
    trigger(entries: MockIOEntry[]): void {
      this.callback(entries, this)
    }
  }

  class MockResizeObserver {
    observe(): void {}
    disconnect(): void {}
  }

  const g = globalThis as Record<string, unknown>
  const prevGlobals = {
    __QUILLORE_DEV_PDF__: g.__QUILLORE_DEV_PDF__,
    document: g.document,
    window: g.window,
    IntersectionObserver: g.IntersectionObserver,
    ResizeObserver: g.ResizeObserver,
    requestAnimationFrame: g.requestAnimationFrame,
    cancelAnimationFrame: g.cancelAnimationFrame,
    fetch: g.fetch,
  }
  let prevRenderHook: ((vnode: unknown) => void) | undefined
  let hookInstalled = false

  const pdf50 = buildMinimalMultiPagePdf(50)
  const pdf3 = buildMinimalMultiPagePdf(3)

  g.__QUILLORE_DEV_PDF__ = false
  g.document = {
    documentElement: new MiniElement("html"),
    body: new MiniElement("body"),
    activeElement: null,
    createElement: (tag: string) => new MiniElement(tag),
    createElementNS: (_ns: string, tag: string) => new MiniElement(tag),
    createTextNode: (data: string) => new MiniText(data),
    addEventListener() {},
    removeEventListener() {},
  }
  g.window = {
    devicePixelRatio: 1,
    addEventListener() {},
    removeEventListener() {},
    dispatchEvent() {},
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    getSelection: () => null,
  }
  g.IntersectionObserver = MockIntersectionObserver
  g.ResizeObserver = MockResizeObserver
  g.requestAnimationFrame = (cb: () => void) => setTimeout(cb, 0)
  g.cancelAnimationFrame = (id: ReturnType<typeof setTimeout>) => clearTimeout(id)
  g.fetch = async (input: string | URL) => {
    const url = String(input)
    const bytes = url.includes("DOC-3") ? pdf3 : pdf50
    return new Response(bytes, { status: 200 })
  }

  const { setAssetBase } = await import("../src/lib/assetUrl.ts")
  setAssetBase("http://127.0.0.1")

  const container = new MiniElement("div")
  try {
    const { PdfJsStage } = await import("../src/components/PdfJsStage.tsx")

    let stageRenders = 0
    const renderedPageNumbers: number[] = []
    prevRenderHook = (options as Record<string, unknown>).__r as ((vnode: unknown) => void) | undefined
    hookInstalled = true
    ;(options as Record<string, unknown>).__r = (vnode: { type?: unknown; props?: { pageNum?: number } }) => {
      if (typeof vnode.type === "function") {
        if (vnode.type.name === "PdfJsStage") {
          stageRenders += 1
        } else if (vnode.type.name === "PdfJsPage" && typeof vnode.props?.pageNum === "number") {
          renderedPageNumbers.push(vnode.props.pageNum)
        }
      }
      if (prevRenderHook) prevRenderHook(vnode)
    }

    render(
      h(PdfJsStage, {
        attachmentKey: "DOC-50",
        initialPage: 1,
        scale: 1,
        findQuery: "",
        annotations: [],
        onStateChange: () => {},
        onFindResult: () => {},
      }),
      container as unknown as Element,
    )

    // Wait for 50-page PDF to load and register all slots in IntersectionObserver
    for (let i = 0; i < 60; i += 1) {
      const latest = observerInstances[observerInstances.length - 1]
      if (latest && latest.observed.size === 50) break
      await new Promise((r) => setTimeout(r, 25))
    }
    await new Promise((r) => setTimeout(r, 40))

    const io50 = observerInstances[observerInstances.length - 1]
    assert.ok(io50, "IntersectionObserver should be created for ready PDF")
    assert.equal(io50.observed.size, 50)

    const slotsByPage = new Map<number, MiniElement>()
    for (const el of io50.observed) {
      slotsByPage.set(Number(el.dataset.page), el)
    }

    // Establish initial visible set {1, 2} with page 1 active
    io50.trigger([
      { target: slotsByPage.get(1)!, isIntersecting: true, intersectionRatio: 0.9 },
      { target: slotsByPage.get(2)!, isIntersecting: true, intersectionRatio: 0.1 },
    ])
    await new Promise((r) => setTimeout(r, 20))

    // 1. Repeated threshold callbacks with identical visible page set {1, 2} and active page 1
    // must bail out completely: 0 PdfJsStage renders and 0 PdfJsPage renders.
    stageRenders = 0
    renderedPageNumbers.length = 0
    for (const ratio of [0.75, 0.5, 0.75, 0.9, 1.0, 0.85]) {
      io50.trigger([
        { target: slotsByPage.get(1)!, isIntersecting: true, intersectionRatio: ratio },
        { target: slotsByPage.get(2)!, isIntersecting: true, intersectionRatio: 0.25 },
      ])
      await new Promise((r) => setTimeout(r, 10))
    }
    assert.equal(stageRenders, 0, "Unchanged visiblePages thresholds must not re-render PdfJsStage")
    assert.equal(renderedPageNumbers.length, 0, "Unchanged visiblePages thresholds must not re-render any PdfJsPage")

    // 2. Transient empty intersection (vis.size === 0) must preserve visiblePages without re-rendering
    io50.trigger([
      { target: slotsByPage.get(1)!, isIntersecting: false, intersectionRatio: 0 },
      { target: slotsByPage.get(2)!, isIntersecting: false, intersectionRatio: 0 },
    ])
    await new Promise((r) => setTimeout(r, 10))
    assert.equal(stageRenders, 0, "Transient empty intersection must not clear visiblePages or re-render PdfJsStage")
    assert.equal(renderedPageNumbers.length, 0)

    // 3. Shifting visible pages to {3, 4} re-renders PdfJsStage once and skips unaffected pages (6..50)
    io50.trigger([
      { target: slotsByPage.get(3)!, isIntersecting: true, intersectionRatio: 0.8 },
      { target: slotsByPage.get(4)!, isIntersecting: true, intersectionRatio: 0.2 },
    ])
    await new Promise((r) => setTimeout(r, 25))
    assert.equal(stageRenders, 1, "Shifting visiblePages should re-render PdfJsStage once")
    const uniqueRendered = new Set(renderedPageNumbers)
    assert.ok(uniqueRendered.has(1), "Page 1 should re-render when leaving render window")
    assert.ok(uniqueRendered.has(4), "Page 4 should re-render when entering render window")
    assert.ok(uniqueRendered.has(5), "Page 5 should re-render when entering render window")
    for (let p = 6; p <= 50; p += 1) {
      assert.equal(uniqueRendered.has(p), false, `Unaffected page ${p} must be skipped by memo(PdfJsPage)`)
    }

    // 4. Switching attachmentKey unmounts old PdfJsPage slots via slotRef(null) so no stale DOM nodes remain
    const observerCountBeforeSwitch = observerInstances.length
    render(
      h(PdfJsStage, {
        attachmentKey: "DOC-3",
        initialPage: 1,
        scale: 1,
        findQuery: "",
        annotations: [],
        onStateChange: () => {},
        onFindResult: () => {},
      }),
      container as unknown as Element,
    )
    for (let i = 0; i < 60; i += 1) {
      if (observerInstances.length > observerCountBeforeSwitch && observerInstances[observerInstances.length - 1]!.observed.size === 3) {
        break
      }
      await new Promise((r) => setTimeout(r, 25))
    }
    const io3 = observerInstances[observerInstances.length - 1]!
    assert.equal(io3.observed.size, 3, "Switching attachmentKey must clear stale slot refs and observe only new pages")
    for (const el of io3.observed) {
      const p = Number(el.dataset.page)
      assert.notEqual(el, slotsByPage.get(p), `Page ${p} slot after attachmentKey switch must be a fresh DOM node`)
    }
  } finally {
    render(null, container as unknown as Element)
    if (hookInstalled) {
      ;(options as Record<string, unknown>).__r = prevRenderHook
    }
    setAssetBase(null)
    for (const [key, value] of Object.entries(prevGlobals)) {
      if (value === undefined) delete g[key]
      else g[key] = value
    }
  }
})

// ---------------------------------------------------------------------------
// Preact DOM tests for PdfJsPage text layer role, keyboard selection & Escape
// ---------------------------------------------------------------------------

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

  contains(other: unknown): boolean {
    if (!other) return false
    if (other === this) return true
    let cur = (other as MiniNode).parentNode
    while (cur) {
      if (cur === this) return true
      cur = cur.parentNode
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
  tagName: string
  nodeName: string
  ownerDocument: MiniDocument
  attrs = new Map<string, string>()
  dataset: Record<string, string> = {}
  style: Record<string, unknown> = {
    setProperty: (k: string, v: string) => {
      this.style[k] = v
    },
  }
  listeners = new Map<string, Set<(event: any) => void>>()
  onclick: unknown = null
  onkeydown: unknown = null
  onkeyup: unknown = null
  onmousedown: unknown = null
  onmouseup: unknown = null
  classList = {
    contains: (token: string) => this._className.split(/\s+/).includes(token),
    add: (...tokens: string[]) => {
      const set = new Set(this._className.split(/\s+/).filter(Boolean))
      for (const tok of tokens) set.add(tok)
      this.className = [...set].join(" ")
    },
    remove: (...tokens: string[]) => {
      const set = new Set(this._className.split(/\s+/).filter(Boolean))
      for (const tok of tokens) set.delete(tok)
      this.className = [...set].join(" ")
    },
  }
  tabIndex = -1
  disabled = false
  type = ""
  width = 0
  height = 0
  rect = { left: 0, top: 0, width: 612, height: 792 }
  private _className = ""

  constructor(tagName: string, ownerDocument: MiniDocument) {
    super(1)
    this.tagName = tagName.toUpperCase()
    this.nodeName = this.tagName
    this.ownerDocument = ownerDocument
  }

  get className(): string {
    return this._className
  }

  set className(value: string) {
    this._className = String(value ?? "")
    this.attrs.set("class", this._className)
  }

  set innerHTML(value: string) {
    for (const child of this.childNodes) child.parentNode = null
    this.childNodes = []
    if (value) {
      this.appendChild(new MiniText(value))
    }
  }

  get innerHTML(): string {
    return this.textContent
  }

  appendChild<T extends MiniNode>(child: T): T {
    if (child.parentNode) child.parentNode.removeChild(child)
    child.parentNode = this
    this.childNodes.push(child)
    return child
  }

  insertBefore<T extends MiniNode>(child: T, ref: MiniNode | null): T {
    if (child.parentNode) child.parentNode.removeChild(child)
    child.parentNode = this
    if (!ref) {
      this.childNodes.push(child)
      return child
    }
    const idx = this.childNodes.indexOf(ref)
    if (idx === -1) this.childNodes.push(child)
    else this.childNodes.splice(idx, 0, child)
    return child
  }

  removeChild<T extends MiniNode>(child: T): T {
    const idx = this.childNodes.indexOf(child)
    if (idx !== -1) this.childNodes.splice(idx, 1)
    child.parentNode = null
    return child
  }

  setAttribute(name: string, value: string): void {
    const key = name.toLowerCase()
    const str = String(value)
    this.attrs.set(key, str)
    if (key === "class") this._className = str
    if (key === "tabindex") this.tabIndex = Number(str)
    if (key === "disabled") this.disabled = true
    if (key.startsWith("data-")) {
      const prop = key.slice(5).replace(/-([a-z])/g, (_, c: string) => c.toUpperCase())
      this.dataset[prop] = str
    }
  }

  getAttribute(name: string): string | null {
    const key = name.toLowerCase()
    if (key === "class") return this._className || null
    if (key === "tabindex") return this.attrs.get(key) ?? (this.tabIndex >= 0 ? String(this.tabIndex) : null)
    return this.attrs.get(key) ?? null
  }

  removeAttribute(name: string): void {
    const key = name.toLowerCase()
    this.attrs.delete(key)
    if (key === "class") this._className = ""
    if (key === "disabled") this.disabled = false
  }

  addEventListener(type: string, fn: (event: any) => void): void {
    let set = this.listeners.get(type)
    if (!set) {
      set = new Set()
      this.listeners.set(type, set)
    }
    set.add(fn)
  }

  removeEventListener(type: string, fn: (event: any) => void): void {
    this.listeners.get(type)?.delete(fn)
  }

  dispatchEvent(event: {
    type: string
    bubbles?: boolean
    key?: string
    shiftKey?: boolean
    altKey?: boolean
    ctrlKey?: boolean
    metaKey?: boolean
    defaultPrevented?: boolean
    preventDefault?: () => void
    stopPropagation?: () => void
  }): boolean {
    let stopped = false
    const ev = {
      defaultPrevented: false,
      target: this,
      currentTarget: this,
      preventDefault() {
        this.defaultPrevented = true
      },
      stopPropagation() {
        stopped = true
      },
      ...event,
    }
    let cur: MiniElement | null = this
    while (cur) {
      ev.currentTarget = cur
      for (const fn of cur.listeners.get(ev.type) ?? []) {
        fn.call(cur, ev)
      }
      if (stopped || ev.bubbles === false) break
      cur = cur.parentNode
    }
    return !ev.defaultPrevented
  }

  focus(): void {
    this.ownerDocument.activeElement = this
  }

  getBoundingClientRect() {
    return this.rect
  }

  getContext() {
    return {}
  }

  matchesSelector(selector: string): boolean {
    if (selector.startsWith(".")) {
      const cls = selector.slice(1)
      return this._className.split(/\s+/).includes(cls)
    }
    if (selector === "button:not(:disabled)") {
      return this.tagName === "BUTTON" && !this.disabled
    }
    if (selector === "button") {
      return this.tagName === "BUTTON"
    }
    return this.tagName === selector.toUpperCase()
  }

  closest(selector: string): MiniElement | null {
    let cur: MiniElement | null = this
    while (cur) {
      if (cur.matchesSelector(selector)) return cur
      cur = cur.parentNode
    }
    return null
  }

  querySelector(selector: string): MiniElement | null {
    for (const child of this.childNodes) {
      if (child instanceof MiniElement) {
        if (child.matchesSelector(selector)) return child
        const nested = child.querySelector(selector)
        if (nested) return nested
      }
    }
    return null
  }

  querySelectorAll(selector: string): MiniElement[] {
    const out: MiniElement[] = []
    const walk = (node: MiniElement) => {
      for (const child of node.childNodes) {
        if (child instanceof MiniElement) {
          if (child.matchesSelector(selector)) out.push(child)
          walk(child)
        }
      }
    }
    walk(this)
    return out
  }
}

class MiniDocument {
  activeElement: MiniElement | null = null
  listeners = new Map<string, Set<(event: any) => void>>()
  documentElement: MiniElement & { lang?: string }
  body: MiniElement

  constructor() {
    this.documentElement = new MiniElement("html", this)
    this.body = new MiniElement("body", this)
    this.documentElement.appendChild(this.body)
  }

  createElement(tag: string): MiniElement {
    return new MiniElement(tag, this)
  }

  createElementNS(_ns: string, tag: string): MiniElement {
    return new MiniElement(tag, this)
  }

  createTextNode(text: string): MiniText {
    return new MiniText(text)
  }

  addEventListener(type: string, fn: (event: any) => void): void {
    let set = this.listeners.get(type)
    if (!set) {
      set = new Set()
      this.listeners.set(type, set)
    }
    set.add(fn)
  }

  removeEventListener(type: string, fn: (event: any) => void): void {
    this.listeners.get(type)?.delete(fn)
  }

  dispatchEvent(event: { type: string }): void {
    for (const fn of this.listeners.get(event.type) ?? []) {
      fn(event)
    }
  }
}

async function flushMicrotasks(ticks = 6): Promise<void> {
  for (let i = 0; i < ticks; i += 1) {
    await new Promise((resolve) => setTimeout(resolve, 0))
  }
}

function makeMockPdfDoc() {
  const viewport = {
    width: 612,
    height: 792,
    scale: 1,
    convertToViewportRectangle: ([x1, y1, x2, y2]: [number, number, number, number]): [number, number, number, number] => [
      x1,
      792 - y2,
      x2,
      792 - y1,
    ],
    convertToPdfPoint: (vx: number, vy: number): [number, number] => [vx, 792 - vy],
  }
  return {
    getPage: async () => ({
      rotate: 0,
      getViewport: () => viewport,
      render: () => ({ cancel: () => {}, promise: Promise.resolve() }),
      getTextContent: async () => ({ items: [{ str: "Attention is all you need." }] }),
    }),
  }
}

function makeMockPdfJs() {
  return {
    TextLayer: class {
      container: MiniElement
      constructor(opts: { container: MiniElement }) {
        this.container = opts.container
      }
      async render() {
        const span = this.container.ownerDocument.createElement("span")
        span.textContent = "Attention is all you need."
        this.container.appendChild(span)
      }
    },
  }
}

if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = ""
}
if (typeof (globalThis as Record<string, unknown>).requestAnimationFrame === "undefined") {
  ;(globalThis as Record<string, unknown>).requestAnimationFrame = (cb: () => void) => setTimeout(cb, 0)
  ;(globalThis as Record<string, unknown>).cancelAnimationFrame = (id: ReturnType<typeof setTimeout>) =>
    clearTimeout(id)
}

test("PdfJsPage exposes role=region with aria-label on text layer, captures keyboard selections, and scopes selectionchange", async () => {
  const doc = new MiniDocument()
  let currentSelection: {
    isCollapsed: boolean
    rangeCount: number
    anchorNode: MiniNode | null
    toString: () => string
    getRangeAt: (idx: number) => {
      commonAncestorContainer: MiniNode
      getClientRects: () => Array<{ left: number; top: number; width: number; height: number }>
    }
    removeAllRanges: () => void
  } | null = null

  const prevDoc = (globalThis as Record<string, unknown>).document
  const prevWin = (globalThis as Record<string, unknown>).window
  const prevNode = (globalThis as Record<string, unknown>).Node

  ;(globalThis as Record<string, unknown>).document = doc
  ;(globalThis as Record<string, unknown>).Node = MiniNode
  ;(globalThis as Record<string, unknown>).window = {
    devicePixelRatio: 1,
    localStorage: { getItem: () => "en", setItem: () => {} },
    getSelection: () => currentSelection,
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
  }

  try {
    const { h, render } = await import("preact")
    const { languagePref, t } = await import("../src/i18n.ts")
    const { PdfJsPage, SELECTION_CHANGE_DEBOUNCE_MS } = await import("../src/components/PdfJsStage.tsx")
    const prevLang = languagePref.value
    languagePref.value = "en"

    const root = doc.createElement("div")
    doc.body.appendChild(root)

    const captured: Array<{ pageNum: number; text: string } | null> = []
    const pdfDoc = makeMockPdfDoc()
    const pdfjs = makeMockPdfJs()

    const renderTwoPages = (pendingPage: number | null) => {
      render(
        h("div", null, [
          h(PdfJsPage, {
            key: "p1",
            pdfjs,
            doc: pdfDoc,
            pageNum: 1,
            scale: 1,
            rotation: 0,
            shouldRender: true,
            defaultDims: { pdfWidth: 612, pdfHeight: 792, intrinsicRotation: 0 },
            annotations: [],
            focusedAnnotationKey: null,
            findQuery: "",
            activeMatchIndexInPage: null,
            hasPendingSelection: pendingPage === 1,
            onMeasured: () => {},
            onSelectionCaptured: (sel) => captured.push(sel ? { pageNum: sel.pageNum, text: sel.text } : null),
            registerSlot: () => {},
          }),
          h(PdfJsPage, {
            key: "p2",
            pdfjs,
            doc: pdfDoc,
            pageNum: 2,
            scale: 1,
            rotation: 0,
            shouldRender: true,
            defaultDims: { pdfWidth: 612, pdfHeight: 792, intrinsicRotation: 0 },
            annotations: [],
            focusedAnnotationKey: null,
            findQuery: "",
            activeMatchIndexInPage: null,
            hasPendingSelection: pendingPage === 2,
            onMeasured: () => {},
            onSelectionCaptured: (sel) => captured.push(sel ? { pageNum: sel.pageNum, text: sel.text } : null),
            registerSlot: () => {},
          }),
        ]),
        root as unknown as Element,
      )
    }

    renderTwoPages(null)
    await flushMicrotasks()

    const textLayers = root.querySelectorAll(".pdf-js-text-layer")
    assert.equal(textLayers.length, 2)
    assert.equal(textLayers[0]!.getAttribute("role"), "region")
    assert.equal(textLayers[0]!.getAttribute("aria-label"), t("pdfPageTextAria", 1))
    assert.equal(textLayers[0]!.tabIndex, 0)
    assert.equal(textLayers[1]!.getAttribute("role"), "region")
    assert.equal(textLayers[1]!.getAttribute("aria-label"), t("pdfPageTextAria", 2))

    // Focus page 2 text layer and simulate keyboard selection with Shift+ArrowRight
    const page2Span = textLayers[1]!.querySelector("span")!
    textLayers[1]!.focus()
    currentSelection = {
      isCollapsed: false,
      rangeCount: 1,
      anchorNode: page2Span,
      toString: () => "Attention is all",
      getRangeAt: () => ({
        commonAncestorContainer: page2Span,
        getClientRects: () => [{ left: 72, top: 100, width: 160, height: 16 }],
      }),
      removeAllRanges: () => {
        currentSelection = null
      },
    }

    textLayers[1]!.dispatchEvent({ type: "keyup", key: "ArrowRight", shiftKey: true, bubbles: true })
    assert.deepEqual(captured, [{ pageNum: 2, text: "Attention is all" }])
    // Focus must remain in the text layer while extending a Shift selection
    assert.equal(doc.activeElement, textLayers[1])

    // Re-render with page 2 owning pendingSelection and verify debounced document selectionchange
    // updates from page 2 without inactive page 1 overwriting it.
    renderTwoPages(2)
    await flushMicrotasks()
    captured.length = 0
    currentSelection = {
      ...currentSelection,
      toString: () => "Attention is all you need.",
    }
    doc.dispatchEvent({ type: "selectionchange" })
    await new Promise((resolve) => setTimeout(resolve, SELECTION_CHANGE_DEBOUNCE_MS + 40))
    assert.deepEqual(captured, [{ pageNum: 2, text: "Attention is all you need." }])

    // Moving focus into .pdf-js-highlight-bar must NOT clear pendingSelection even if selection collapses
    captured.length = 0
    const toolbar = doc.createElement("div")
    toolbar.className = "pdf-js-highlight-bar"
    const toolbarBtn = doc.createElement("button")
    toolbar.appendChild(toolbarBtn)
    doc.body.appendChild(toolbar)
    toolbarBtn.focus()
    currentSelection = {
      ...currentSelection,
      isCollapsed: true,
      rangeCount: 0,
      toString: () => "",
    }
    doc.dispatchEvent({ type: "selectionchange" })
    await new Promise((resolve) => setTimeout(resolve, SELECTION_CHANGE_DEBOUNCE_MS + 40))
    assert.deepEqual(captured, [])

    render(null, root as unknown as Element)
    languagePref.value = prevLang
  } finally {
    ;(globalThis as Record<string, unknown>).document = prevDoc
    ;(globalThis as Record<string, unknown>).window = prevWin
    ;(globalThis as Record<string, unknown>).Node = prevNode
  }
})

test("PdfHighlightBar is keyboard reachable via Tab, preserves pointer clicks, and Escape dismisses pendingSelection with focus restoration", async () => {
  const doc = new MiniDocument()
  let selectionCleared = false

  const prevDoc = (globalThis as Record<string, unknown>).document
  const prevWin = (globalThis as Record<string, unknown>).window
  const prevNode = (globalThis as Record<string, unknown>).Node

  ;(globalThis as Record<string, unknown>).document = doc
  ;(globalThis as Record<string, unknown>).Node = MiniNode
  ;(globalThis as Record<string, unknown>).window = {
    devicePixelRatio: 1,
    localStorage: { getItem: () => "en", setItem: () => {} },
    getSelection: () => ({
      isCollapsed: false,
      rangeCount: 1,
      anchorNode: null,
      toString: () => "Selected text",
      getRangeAt: () => ({ commonAncestorContainer: doc.body, getClientRects: () => [] }),
      removeAllRanges: () => {
        selectionCleared = true
      },
    }),
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
  }

  try {
    const { h, render } = await import("preact")
    const { useRef, useState } = await import("preact/hooks")
    const { PdfHighlightBar, PdfJsPage } = await import("../src/components/PdfJsStage.tsx")

    const root = doc.createElement("div")
    doc.body.appendChild(root)

    const clickedColors: string[] = []
    let createClicks = 0
    const pdfDoc = makeMockPdfDoc()
    const pdfjs = makeMockPdfJs()

    function Harness() {
      const barRef = useRef<HTMLDivElement | null>(null)
      const slotRef = useRef<HTMLDivElement | null>(null)
      const [pending, setPending] = useState<{
        pageNum: number
        text: string
        rects: [number, number, number, number][]
        pageHeight: number
      } | null>({
        pageNum: 1,
        text: "Selected text",
        rects: [[72, 676, 232, 692]],
        pageHeight: 792,
      })

      const dismiss = () => {
        setPending(null)
        window.getSelection?.()?.removeAllRanges?.()
        slotRef.current?.querySelector<HTMLElement>(".pdf-js-text-layer")?.focus()
      }

      const focusBar = () => {
        const btn = barRef.current?.querySelector<HTMLButtonElement>("button:not(:disabled)")
        if (!btn) return false
        btn.focus()
        return true
      }

      return h("div", null, [
        pending
          ? h(PdfHighlightBar, {
              barRef,
              selectedColor: "#ffd400",
              savingHighlight: false,
              onSelectColor: (c) => clickedColors.push(c),
              onCreateHighlight: () => {
                createClicks += 1
              },
              onDismiss: dismiss,
            })
          : null,
        h(PdfJsPage, {
          pdfjs,
          doc: pdfDoc,
          pageNum: 1,
          scale: 1,
          rotation: 0,
          shouldRender: true,
          defaultDims: { pdfWidth: 612, pdfHeight: 792, intrinsicRotation: 0 },
          annotations: [],
          focusedAnnotationKey: null,
          findQuery: "",
          activeMatchIndexInPage: null,
          hasPendingSelection: Boolean(pending),
          highlightBarRef: barRef,
          onMeasured: () => {},
          onSelectionCaptured: setPending,
          onFocusHighlightBar: focusBar,
          onDismissSelection: dismiss,
          registerSlot: (_p, el) => {
            slotRef.current = el
          },
        }),
      ])
    }

    render(h(Harness, null), root as unknown as Element)
    await flushMicrotasks()

    const textLayer = root.querySelector(".pdf-js-text-layer")!
    const highlightBar = root.querySelector(".pdf-js-highlight-bar")!
    assert.ok(highlightBar, "highlight bar should be rendered while pendingSelection is active")

    const barButtons = highlightBar.querySelectorAll("button")
    assert.ok(barButtons.length >= 2, "highlight bar should render color swatches and highlight button")

    // Pressing Tab from active page moves focus to the first button in the highlight toolbar
    textLayer.focus()
    const tabAllowed = textLayer.dispatchEvent({ type: "keydown", key: "Tab", bubbles: true })
    assert.equal(tabAllowed, false, "Tab should be intercepted to focus the highlight toolbar")
    assert.equal(doc.activeElement, barButtons[0])

    // Pointer mousedown + click on swatch and highlight button remain functional
    const mousedownAllowed = barButtons[0]!.dispatchEvent({ type: "mousedown", bubbles: true })
    assert.equal(mousedownAllowed, false, "mousedown on toolbar preserves active text selection")
    barButtons[0]!.dispatchEvent({ type: "click", bubbles: true })
    assert.equal(clickedColors.length, 1)

    const highlightBtn = barButtons[barButtons.length - 1]!
    highlightBtn.dispatchEvent({ type: "click", bubbles: true })
    assert.equal(createClicks, 1)

    // Pressing Escape inside the highlight bar dismisses pendingSelection and restores focus to the text layer
    barButtons[0]!.focus()
    const escAllowed = barButtons[0]!.dispatchEvent({ type: "keydown", key: "Escape", bubbles: true })
    assert.equal(escAllowed, false, "Escape should be handled by the highlight toolbar")
    await flushMicrotasks()

    assert.equal(root.querySelector(".pdf-js-highlight-bar"), null, "Escape should dismiss pendingSelection")
    assert.equal(selectionCleared, true)
    assert.equal(doc.activeElement, textLayer, "Escape should restore focus to the active text layer")

    render(null, root as unknown as Element)
  } finally {
    ;(globalThis as Record<string, unknown>).document = prevDoc
    ;(globalThis as Record<string, unknown>).window = prevWin
    ;(globalThis as Record<string, unknown>).Node = prevNode
  }
})

function delay(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

function buildNestedOutline(totalNodes: number): Array<Record<string, unknown>> {
  const roots: Array<Record<string, unknown>> = []
  let created = 0
  let sectionIdx = 0
  while (created < totalNodes) {
    sectionIdx += 1
    created += 1
    const rootId = created
    const children: Array<Record<string, unknown>> = []
    for (let c = 0; c < 4 && created < totalNodes; c += 1) {
      created += 1
      const childId = created
      const grandChildren: Array<Record<string, unknown>> = []
      if (c === 0 && created < totalNodes) {
        created += 1
        grandChildren.push({
          title: created % 17 === 0 ? "   " : `Section ${sectionIdx}.${c + 1}.1`,
          dest: created % 13 === 0 ? `broken-${created}` : `dest-${created}`,
          items: [],
        })
      }
      children.push({
        title: childId % 19 === 0 ? "" : `Section ${sectionIdx}.${c + 1}`,
        dest: childId % 11 === 0 ? null : childId % 13 === 0 ? `broken-${childId}` : `dest-${childId}`,
        items: grandChildren,
      })
    }
    roots.push({
      title: `Chapter ${sectionIdx}`,
      dest: `dest-${rootId}`,
      items: children,
    })
  }
  return roots
}

test("createBoundedPool enforces concurrency limit, runs tasks in parallel, and cancels queued work on abort", async () => {
  assert.equal(DEFAULT_PDF_WORKER_CONCURRENCY, 8)
  const pool = createBoundedPool(4)
  let inFlight = 0
  let maxInFlight = 0

  const results = await Promise.all(
    Array.from({ length: 16 }, (_, i) =>
      pool.run(async () => {
        inFlight += 1
        maxInFlight = Math.max(maxInFlight, inFlight)
        await delay(5)
        inFlight -= 1
        return i * 2
      }),
    ),
  )

  assert.equal(maxInFlight, 4, "pool must run up to the configured concurrency limit")
  assert.deepEqual(
    results,
    Array.from({ length: 16 }, (_, i) => i * 2),
  )

  // Cancellation stops queued tasks from starting
  const controller = new AbortController()
  const abortPool = createBoundedPool(2, controller.signal)
  let started = 0
  const promises = Array.from({ length: 10 }, () =>
    abortPool
      .run(async () => {
        started += 1
        await delay(10)
        return started
      })
      .catch((err: unknown) => err),
  )

  // Abort immediately after the first 2 tasks have started
  controller.abort()
  const settled = await Promise.all(promises)
  assert.equal(started, 2, "queued tasks must not start after AbortSignal aborts")
  const abortedErrors = settled.filter((r) => r instanceof Error && r.name === "AbortError")
  assert.equal(abortedErrors.length, 8)
})

test("normalizePdfOutline shares one bounded pool across a 200-node nested tree and matches sequential output", async () => {
  const raw = buildNestedOutline(200)
  const resolveMap = async (dest: unknown): Promise<number | null> => {
    const key = String(dest)
    if (key.startsWith("broken-")) throw new Error("broken destination")
    const num = Number(key.replace("dest-", ""))
    return Number.isFinite(num) ? num : null
  }

  const sequential = await normalizePdfOutline(raw, resolveMap, { concurrency: 1 })

  let inFlight = 0
  let maxInFlight = 0
  const pooled = await normalizePdfOutline(raw, async (dest) => {
    inFlight += 1
    maxInFlight = Math.max(maxInFlight, inFlight)
    await delay(2)
    inFlight -= 1
    return resolveMap(dest)
  })

  assert.ok(maxInFlight > 1, `expected concurrent outline resolution, got maxInFlight=${maxInFlight}`)
  assert.ok(maxInFlight <= DEFAULT_PDF_WORKER_CONCURRENCY, `maxInFlight ${maxInFlight} exceeded 8`)
  assert.deepEqual(pooled, sequential)
})

test("normalizePdfOutline stops queued destination lookups when AbortSignal aborts", async () => {
  const raw = buildNestedOutline(60)
  const controller = new AbortController()
  let started = 0

  const result = await normalizePdfOutline(
    raw,
    async (dest) => {
      started += 1
      if (started === 8) {
        controller.abort()
      }
      await delay(5)
      return Number(String(dest).replace("dest-", "")) || null
    },
    { concurrency: 8, signal: controller.signal },
  )

  assert.deepEqual(result, [])
  assert.ok(started <= 8, `expected abort to stop queued lookups, but ${started} started`)
})

test("extractPdfPageTexts extracts 200 pages with bounded concurrency, ascending order, error fallback, and incremental progress", async () => {
  const totalPages = 200
  let inFlight = 0
  let maxInFlight = 0

  const doc: PdfDocumentTextSource = {
    numPages: totalPages,
    async getPage(pageNumber: number) {
      inFlight += 1
      maxInFlight = Math.max(maxInFlight, inFlight)
      // Reverse latency pattern within each batch so later pages finish before earlier ones
      await delay((totalPages - pageNumber) % 4)
      if (pageNumber === 17) {
        inFlight -= 1
        throw new Error("corrupt page stream")
      }
      return {
        async getTextContent() {
          await delay(1)
          inFlight -= 1
          return {
            items: [{ str: `Page ${pageNumber}` }, { str: pageNumber % 25 === 0 ? "needle" : "body" }],
          }
        },
      }
    },
  }

  const progressCounts: number[] = []
  let firstMatchBatchCount: number | null = null

  const entries = await extractPdfPageTexts(doc, {
    concurrency: 8,
    onProgress: (snapshot, completed, total) => {
      assert.equal(total, totalPages)
      progressCounts.push(completed)
      // Every incremental snapshot must be strictly ascending by page number
      for (let i = 1; i < snapshot.length; i += 1) {
        assert.ok(snapshot[i - 1]!.page < snapshot[i]!.page)
      }
      if (firstMatchBatchCount === null && findMatchesAcrossPages(snapshot, "needle").length > 0) {
        firstMatchBatchCount = completed
      }
    },
  })

  assert.ok(maxInFlight > 1, `expected concurrent page extraction, got maxInFlight=${maxInFlight}`)
  assert.ok(maxInFlight <= 8, `maxInFlight ${maxInFlight} exceeded 8`)
  assert.equal(entries.length, totalPages)
  for (let i = 0; i < totalPages; i += 1) {
    assert.equal(entries[i]!.page, i + 1)
  }
  assert.equal(entries[16]!.text, "")
  assert.equal(entries[24]!.text, "Page 25 needle")
  assert.ok(progressCounts.length > 1, "expected multiple incremental progress batches")
  assert.ok(
    firstMatchBatchCount !== null && firstMatchBatchCount < totalPages,
    `expected first match to arrive before all ${totalPages} pages finished (got ${firstMatchBatchCount})`,
  )
})

test("extractPdfPageTexts stops queued page fetches when AbortSignal aborts", async () => {
  const controller = new AbortController()
  let getPageCalls = 0
  let getTextCalls = 0
  const progressSnapshots: PdfPageTextEntry[][] = []

  const doc: PdfDocumentTextSource = {
    numPages: 100,
    async getPage(pageNumber: number) {
      getPageCalls += 1
      if (getPageCalls === 8) {
        controller.abort()
      }
      await delay(5)
      return {
        async getTextContent() {
          getTextCalls += 1
          await delay(5)
          return { items: [{ str: `Page ${pageNumber}` }] }
        },
      }
    },
  }

  const entries = await extractPdfPageTexts(doc, {
    concurrency: 8,
    signal: controller.signal,
    onProgress: (snapshot) => {
      progressSnapshots.push(snapshot)
    },
  })

  assert.deepEqual(entries, [])
  assert.ok(getPageCalls <= 8, `expected queued getPage calls to stop on abort, got ${getPageCalls}`)
  assert.equal(getTextCalls, 0, "in-flight pages must not start getTextContent after abort")
  assert.equal(progressSnapshots.length, 0, "aborted extraction must not emit stale progress")
})

test("reconcileActiveMatchIndex preserves stepped match across progressive batches and gates announcements", () => {
  // Batch 1: pages 2 and 5 arrive (page 3 still in flight)
  const batch1 = findMatchesAcrossPages(
    [
      { page: 2, text: "alpha first" },
      { page: 5, text: "alpha second and alpha third" },
    ],
    "alpha",
  )
  assert.equal(batch1.length, 3)

  // Initial arrival selects index 0
  let activeIdx = reconcileActiveMatchIndex(null, batch1)
  assert.equal(activeIdx, 0)
  let activeMatch: PdfSearchMatch | null = batch1[activeIdx]!

  // User steps next during extraction -> now on page 5, indexInPage 0 (index 1)
  activeIdx = stepMatchIndex(activeIdx, batch1.length, "next")
  assert.equal(activeIdx, 1)
  activeMatch = batch1[activeIdx]!
  assert.equal(activeMatch.page, 5)
  assert.equal(activeMatch.indexInPage, 0)

  // Batch 2: slower page 3 finishes and inserts a match ahead of page 5, plus page 9 adds one after
  const batch2 = findMatchesAcrossPages(
    [
      { page: 2, text: "alpha first" },
      { page: 3, text: "alpha inserted earlier" },
      { page: 5, text: "alpha second and alpha third" },
      { page: 9, text: "alpha fourth" },
    ],
    "alpha",
  )
  assert.equal(batch2.length, 5)

  // Reconciled index shifts from 1 -> 2 so the user stays on the exact same page 5 match
  const reconciledIdx = reconcileActiveMatchIndex(activeMatch, batch2)
  assert.equal(reconciledIdx, 2)
  assert.equal(batch2[reconciledIdx]!.page, 5)
  assert.equal(batch2[reconciledIdx]!.indexInPage, 0)
  assert.equal(batch2[reconciledIdx]!.start, activeMatch.start)

  // Empty matches returns -1
  assert.equal(reconcileActiveMatchIndex(activeMatch, []), -1)
})

test("computeSelectionAnchorBox and resolveSelectionAnchorRect anchor highlight bar to live or projected selection and hide out-of-viewport", () => {

  // Computes normalized 0..1 union box across multi-line client rects
  const anchorBox = computeSelectionAnchorBox(
    [
      { left: 100, top: 200, width: 300, height: 20 },
      { left: 80, top: 224, width: 220, height: 20 },
      { left: 0, top: 0, width: 0, height: 0 }, // degenerate ignored
    ],
    800,
    1000,
  )
  assert.deepEqual(anchorBox, {
    left: 0.1, // 80 / 800
    top: 0.2, // 200 / 1000
    right: 0.5, // 400 / 800
    bottom: 0.244, // 244 / 1000
  })

  assert.equal(computeSelectionAnchorBox([], 800, 1000), null)
  assert.equal(computeSelectionAnchorBox([{ left: 0, top: 0, width: 0, height: 0 }], 800, 1000), null)

  const viewportRect = { left: 0, top: 50, right: 900, bottom: 750, width: 900, height: 700 }
  const slotRect = { left: 50, top: 100, right: 850, bottom: 1100, width: 800, height: 1000 }

  // Projects normalized anchorBox into live viewport coordinates when no live DOM range is active
  const projected = resolveSelectionAnchorRect({
    slotRect,
    viewportRect,
    anchorBox,
    liveRangeRect: null,
  })
  assert.deepEqual(projected, {
    left: 130,
    top: 300,
    right: 450,
    bottom: 344,
    width: 320,
    height: 44,
  })

  // Prefers live Range.getBoundingClientRect() when non-empty
  const liveRect = { left: 135, top: 302, right: 448, bottom: 342, width: 313, height: 40 }
  assert.deepEqual(
    resolveSelectionAnchorRect({
      slotRect,
      viewportRect,
      anchorBox,
      liveRangeRect: liveRect,
    }),
    liveRect,
  )

  // Returns null when the selection scrolls above the visible PDF viewport
  const scrolledAboveSlot = { left: 50, top: -400, right: 850, bottom: 600, width: 800, height: 1000 }
  assert.equal(
    resolveSelectionAnchorRect({
      slotRect: scrolledAboveSlot,
      viewportRect,
      anchorBox,
      liveRangeRect: null,
    }),
    null,
  )

  // Returns null when the selection scrolls below the visible PDF viewport
  const scrolledBelowSlot = { left: 50, top: 600, right: 850, bottom: 1600, width: 800, height: 1000 }
  assert.equal(
    resolveSelectionAnchorRect({
      slotRect: scrolledBelowSlot,
      viewportRect,
      anchorBox,
      liveRangeRect: null,
    }),
    null,
  )
})

test("wheel zoom helpers detect Ctrl/Cmd+wheel, normalize deltaMode, clamp scale, and preserve pointer scroll anchor", () => {
  assert.equal(isZoomWheelEvent({ ctrlKey: true, metaKey: false }), true)
  assert.equal(isZoomWheelEvent({ ctrlKey: false, metaKey: true }), true)
  assert.equal(isZoomWheelEvent({ ctrlKey: false, metaKey: false }), false)

  assert.equal(normalizeWheelDeltaY(-20, 0), -20)
  assert.equal(normalizeWheelDeltaY(-2, 1), -32)
  assert.equal(normalizeWheelDeltaY(1, 2), 240)
  assert.equal(normalizeWheelDeltaY(Number.NaN, 0), 0)

  // Negative deltaY zooms in, positive deltaY zooms out, clamped to [MIN_PDF_SCALE, MAX_PDF_SCALE]
  const zoomedIn = computeWheelZoomScale(1.0, -80, 0)
  assert.ok(zoomedIn > 1.0 && zoomedIn < MAX_PDF_SCALE, `Expected zoomedIn > 1.0, got ${zoomedIn}`)
  const zoomedOut = computeWheelZoomScale(1.0, 80, 0)
  assert.ok(zoomedOut < 1.0 && zoomedOut > MIN_PDF_SCALE, `Expected zoomedOut < 1.0, got ${zoomedOut}`)
  assert.equal(computeWheelZoomScale(MAX_PDF_SCALE, -240, 0), MAX_PDF_SCALE)
  assert.equal(computeWheelZoomScale(MIN_PDF_SCALE, 240, 0), MIN_PDF_SCALE)

  // Pointer-anchored scroll offset keeps content point (scroll + pointer) fixed under pointer after scale change
  const anchored = computeAnchoredScrollOffset({
    scrollLeft: 100,
    scrollTop: 400,
    pointerX: 200,
    pointerY: 150,
    prevScale: 1.0,
    nextScale: 1.5,
  })
  // contentX = 300 -> 300 * 1.5 - 200 = 250; contentY = 550 -> 550 * 1.5 - 150 = 675
  assert.equal(anchored.scrollLeft, 250)
  assert.equal(anchored.scrollTop, 675)

  // Clamps to >= 0 when zooming out near origin
  const clampedAnchor = computeAnchoredScrollOffset({
    scrollLeft: 0,
    scrollTop: 10,
    pointerX: 100,
    pointerY: 100,
    prevScale: 2.0,
    nextScale: 1.0,
  })
  assert.equal(clampedAnchor.scrollLeft, 0)
  assert.equal(clampedAnchor.scrollTop, 0)
})

test("applyTextLayerFindHighlights centers active match smoothly and respects prefers-reduced-motion", () => {
  const prevWindow = (globalThis as Record<string, unknown>).window
  const scrollCalls: Array<ScrollIntoViewOptions | undefined> = []

  const makeSpan = (text: string): TextLayerSpanLike => {
    const classes = new Set<string>()
    return {
      textContent: text,
      classList: {
        contains: (token: string) => classes.has(token),
        add: (...tokens: string[]) => tokens.forEach((t) => classes.add(t)),
        remove: (...tokens: string[]) => tokens.forEach((t) => classes.delete(t)),
      },
      querySelector: () => null,
      scrollIntoView: (opts?: ScrollIntoViewOptions) => {
        scrollCalls.push(opts)
      },
    }
  }

  try {
    ;(globalThis as Record<string, unknown>).window = {
      matchMedia: () => ({ matches: false }),
    }
    applyTextLayerFindHighlights({ querySelectorAll: () => [makeSpan("Attention mechanism")] }, "attention", 0)
    assert.deepEqual(scrollCalls[0], { block: "center", inline: "nearest", behavior: "smooth" })

    ;(globalThis as Record<string, unknown>).window = {
      matchMedia: (q: string) => ({ matches: q === "(prefers-reduced-motion: reduce)" }),
    }
    applyTextLayerFindHighlights({ querySelectorAll: () => [makeSpan("Attention mechanism")] }, "attention", 0)
    assert.deepEqual(scrollCalls[1], { block: "center", inline: "nearest", behavior: "auto" })
  } finally {
    ;(globalThis as Record<string, unknown>).window = prevWindow
  }
})

test("annotations.css defines compositor-only zoom HUD and arrival cues with prefers-reduced-motion overrides", async () => {
  const fs = await import("node:fs")
  const path = await import("node:path")
  const { fileURLToPath } = await import("node:url")
  const cssPath = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../src/components/annotations.css")
  const css = fs.readFileSync(cssPath, "utf8")

  // Zoom HUD must be non-interactive and transition only opacity/transform with design tokens
  assert.match(css, /\.pdf-js-zoom-hud\s*\{[\s\S]*?pointer-events:\s*none;/)
  assert.match(css, /\.pdf-js-zoom-hud\s*\{[\s\S]*?var\(--dur-fast\)/)
  assert.match(css, /\.pdf-js-zoom-hud\.is-visible\s*\{[\s\S]*?opacity:\s*1;/)

  // Arrival keyframes must animate only transform and opacity (no outline/box-shadow/width/height/background-color)
  for (const name of ["pdf-arrival-highlight-pulse", "pdf-arrival-find-pulse", "pdf-arrival-page-cue"]) {
    const match = css.match(new RegExp(`@keyframes\\s+${name}\\s*\\{([\\s\\S]*?)\\n\\}`))
    assert.ok(match, `Expected @keyframes ${name} in annotations.css`)
    const body = match[1]!
    assert.doesNotMatch(body, /\b(outline|box-shadow|width|height|background-color|background)\s*:/)
    assert.match(body, /\b(opacity|transform)\s*:/)
  }

  // Reduced motion block must disable arrival animations and zoom HUD transform/transition
  const reducedIdx = css.lastIndexOf("@media (prefers-reduced-motion: reduce)")
  assert.notEqual(reducedIdx, -1)
  const reducedBlock = css.slice(reducedIdx)
  assert.ok(reducedBlock.includes(".pdf-js-zoom-hud"))
  assert.ok(reducedBlock.includes(".pdf-js-highlight.is-focused"))
  assert.ok(reducedBlock.includes(".pdf-js-find-match-active"))
  assert.ok(reducedBlock.includes(".pdf-js-page-slot.is-arriving::after"))
  assert.match(reducedBlock, /animation:\s*none;/)
})


