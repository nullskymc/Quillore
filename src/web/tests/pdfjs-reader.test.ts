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
  computeSelectionAnchorBox,
  createBoundedPool,
  DEFAULT_PDF_WORKER_CONCURRENCY,
  extractPdfPageTexts,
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

