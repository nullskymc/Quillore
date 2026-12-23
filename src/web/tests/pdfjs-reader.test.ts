import assert from "node:assert/strict"
import test from "node:test"
import {
  clampScale,
  clientRectsToPdfPointRects,
  computeFitWidthScale,
  computeRenderWindow,
  findMatchesAcrossPages,
  formatZoomPercent,
  MAX_PDF_SCALE,
  MIN_PDF_SCALE,
  normalizePdfOutline,
  pickActivePage,
  stepMatchIndex,
  stepScale,
} from "../src/lib/pdfJsHelpers.ts"
import { pdfPointsToUnitRects, unitRectToViewportPx } from "../src/lib/pdfMode.ts"
import type { MessageKey } from "../src/i18n.ts"

if (typeof globalThis.window === "undefined") {
  Object.defineProperty(globalThis, "window", {
    configurable: true,
    value: {
      localStorage: {
        getItem: () => null,
        setItem: () => undefined,
      },
    },
  })
}

const { languagePref, t } = await import("../src/i18n.ts")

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

test("PdfJsStage i18n keys resolve to non-empty localized text in zh-Hans and en", () => {
  const prevLang = languagePref.value
  const newKeys: readonly MessageKey[] = [
    "pdfControlsAria",
    "pdfPageTextAria",
    "pdfPrevPageTitle",
    "pdfPrevPageShort",
    "pdfNextPageTitle",
    "pdfNextPageShort",
    "pdfCurrentPageAria",
    "pdfFitWidthTitle",
    "pdfFindPlaceholder",
    "pdfPrevMatch",
    "pdfNextMatch",
    "pdfRenderError",
    "pdfOutlineAria",
    "pdfOutlineHeading",
    "pdfCloseOutlineAria",
    "pdfLoading",
  ]
  const reusedKeys: readonly MessageKey[] = [
    "zoomOut",
    "zoomIn",
    "fitWidth",
    "findInPdfLabel",
    "saving",
    "highlight",
    "hideOutline",
    "showOutline",
    "outline",
    "noOutlineInPdf",
  ]

  try {
    languagePref.value = "en"
    const enValues = new Map<MessageKey, string>()
    for (const key of [...newKeys, ...reusedKeys]) {
      const value = key === "pdfPageTextAria" ? t(key, 3) : t(key)
      assert.ok(value.trim().length > 0, `Expected non-empty en label for ${key}`)
      assert.notEqual(value, key, `Expected translated en label for ${key}`)
      enValues.set(key, value)
    }
    assert.equal(t("pdfPageTextAria", 3), "PDF page 3 text")

    languagePref.value = "zh-Hans"
    for (const key of [...newKeys, ...reusedKeys]) {
      const value = key === "pdfPageTextAria" ? t(key, 3) : t(key)
      assert.ok(value.trim().length > 0, `Expected non-empty zh-Hans label for ${key}`)
      assert.notEqual(value, key, `Expected translated zh-Hans label for ${key}`)
      assert.notEqual(value, enValues.get(key), `Expected distinct zh-Hans translation for ${key}`)
    }
    assert.equal(t("pdfPageTextAria", 3), "PDF 第 3 页文本")
  } finally {
    languagePref.value = prevLang
  }
})
