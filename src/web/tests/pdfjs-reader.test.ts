import assert from "node:assert/strict"
import test from "node:test"
import {
  applyTextLayerFindHighlights,
  clampScale,
  clientRectsToPdfPointRects,
  clientRectsToPdfPointRectsWithViewport,
  computeDisplayDimensions,
  computeEffectiveRotation,
  computeFitWidthScale,
  computeRenderWindow,
  findMatchesAcrossPages,
  findSpanMatchesInTextLayer,
  FIT_RESIZE_DEBOUNCE_MS,
  FIT_SCALE_EPSILON,
  formatZoomPercent,
  joinPageTextItems,
  MAX_PDF_SCALE,
  MIN_PDF_SCALE,
  normalizePdfOutline,
  pickActivePage,
  projectPdfRectToViewportBox,
  shouldCommitFitScale,
  stepMatchIndex,
  stepScale,
  type PdfJsViewportLike,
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
