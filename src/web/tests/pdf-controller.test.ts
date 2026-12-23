import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"

// Minimal window stub so bridge.ts can initialize outside a browser DOM.
if (typeof (globalThis as { window?: unknown }).window === "undefined") {
  ;(globalThis as { window?: unknown }).window = {
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
  }
}

const {
  clearActivePdfController,
  createNativePdfController,
  createPdfJsController,
  getPdfController,
  getPdfControllerCapabilities,
  invokePdfController,
  setActivePdfController,
  setPdfControllerErrorReporter,
} = await import("../src/lib/pdfController.ts")

const {
  computeFitPageScale,
  createNavigationHistory,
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

test("getPdfControllerCapabilities reports true on native-pdfkit and false on PDF.js/unmounted hosts", () => {
  setActivePdfController(null)

  assert.deepEqual(
    getPdfControllerCapabilities({ platform: "macos", nativeBridgeAvailable: true }),
    { autoCrop: true, areaSelect: true },
  )
  assert.deepEqual(
    getPdfControllerCapabilities({ platform: "windows", nativeBridgeAvailable: true }),
    { autoCrop: false, areaSelect: false },
  )
  assert.deepEqual(
    getPdfControllerCapabilities({ platform: "linux", nativeBridgeAvailable: false }),
    { autoCrop: false, areaSelect: false },
  )

  const noop = () => {}
  const pdfJsCtrl = createPdfJsController({
    goToPage: noop,
    zoom: noop,
    setViewOptions: noop,
    focusAnnotation: noop,
    goBack: noop,
    goForward: noop,
  })
  setActivePdfController(pdfJsCtrl)
  try {
    assert.deepEqual(
      getPdfControllerCapabilities({ platform: "windows", nativeBridgeAvailable: true }),
      { autoCrop: false, areaSelect: false },
    )
  } finally {
    clearActivePdfController(pdfJsCtrl)
  }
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
