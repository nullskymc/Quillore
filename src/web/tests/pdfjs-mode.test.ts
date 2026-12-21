import assert from "node:assert/strict"
import test from "node:test"
import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"
import {
  pdfPointsToUnitRects,
  selectPdfRenderMode,
  unitRectToViewportPx,
  viewportPxToPdfPointRect,
} from "../src/lib/pdfMode.ts"

const here = path.dirname(fileURLToPath(import.meta.url))
const repo = path.resolve(here, "..", "..", "..")

test("selectPdfRenderMode preserves native PDFKit on macOS and selects PDF.js on Windows/Linux/headless", () => {
  assert.equal(selectPdfRenderMode({ platform: "macos", nativeBridgeAvailable: true }), "native-pdfkit")
  assert.equal(selectPdfRenderMode({ platform: "macos", nativeBridgeAvailable: false }), "pdfjs")
  assert.equal(selectPdfRenderMode({ platform: "windows", nativeBridgeAvailable: true }), "pdfjs")
  assert.equal(selectPdfRenderMode({ platform: "linux", nativeBridgeAvailable: true }), "pdfjs")
  assert.equal(selectPdfRenderMode({ platform: "mobile", nativeBridgeAvailable: false }), "pdfjs")
})

test("PDF.js normalized [0,1] annotation overlay matches golden annotations-normalized.json with zero drift", () => {
  const raw = fs.readFileSync(path.join(repo, "src", "protocol", "fixtures", "annotations-normalized.json"), "utf8")
  const fixture = JSON.parse(raw) as {
    cases: {
      name: string
      pageWidth: number
      pageHeight: number
      expectedStoredRects: number[][]
      derivedUnitRectsTopLeft: number[][]
    }[]
  }

  for (const c of fixture.cases) {
    const units = pdfPointsToUnitRects(c.expectedStoredRects, c.pageWidth, c.pageHeight)
    assert.deepEqual(units, c.derivedUnitRectsTopLeft, c.name)

    // Project onto a 1.5x scaled PDF.js canvas viewport and map back to PDF points
    const vw = c.pageWidth * 1.5
    const vh = c.pageHeight * 1.5
    units.forEach((u, idx) => {
      const box = unitRectToViewportPx(u, vw, vh)
      assert.ok(box.left >= 0 && box.top >= 0 && box.width > 0 && box.height > 0)
      const back = viewportPxToPdfPointRect(box, vw, vh, c.pageWidth, c.pageHeight)
      assert.deepEqual(back, c.expectedStoredRects[idx], c.name + " round-trip drift")
    })
  }
})
