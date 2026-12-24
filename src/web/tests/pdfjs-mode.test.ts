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
import {
  clientRectsToPdfPointRectsWithViewport,
  computeDisplayDimensions,
  computeEffectiveRotation,
  projectPdfRectToViewportBox,
} from "../src/lib/pdfJsHelpers.ts"

const here = path.dirname(fileURLToPath(import.meta.url))
const repo = path.resolve(here, "..", "..", "..")

function buildMinimalPdf(opts: {
  mediaBox?: [number, number, number, number]
  cropBox?: [number, number, number, number]
  rotate?: number
} = {}): Uint8Array {
  const mediaBox = opts.mediaBox ?? [0, 0, 612, 792]
  const crop = opts.cropBox ? `/CropBox [${opts.cropBox.join(" ")}] ` : ""
  const rot = opts.rotate ? `/Rotate ${opts.rotate} ` : ""
  const objects = [
    "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n",
    "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n",
    `3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [${mediaBox.join(" ")}] ${crop}${rot}>>\nendobj\n`,
  ]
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

test("PageViewport transforms round-trip stored highlights with zero drift across 0/90/180/270 rotations", async () => {
  const pdfjs = await import("pdfjs-dist/legacy/build/pdf.mjs")
  const raw = fs.readFileSync(path.join(repo, "src", "protocol", "fixtures", "annotations-normalized.json"), "utf8")
  const fixture = JSON.parse(raw) as {
    cases: {
      name: string
      pageWidth: number
      pageHeight: number
      expectedStoredRects: [number, number, number, number][]
    }[]
  }

  for (const c of fixture.cases) {
    const task = pdfjs.getDocument({ data: buildMinimalPdf({ mediaBox: [0, 0, c.pageWidth, c.pageHeight] }) })
    const doc = await task.promise
    try {
      const page = await doc.getPage(1)
      for (const rot of [0, 90, 180, 270] as const) {
        const viewport = page.getViewport({ scale: 1.5, rotation: rot })
        for (const rect of c.expectedStoredRects) {
          const box = projectPdfRectToViewportBox(rect, viewport)
          assert.ok(box, `${c.name} rot=${rot} projection failed`)
          assert.ok(box.left >= 0 && box.top >= 0 && box.width > 0 && box.height > 0, `${c.name} rot=${rot} bounds`)
          const back = clientRectsToPdfPointRectsWithViewport([box], viewport)
          assert.equal(back.length, 1, `${c.name} rot=${rot} inverse count`)
          assert.deepEqual(back[0], rect, `${c.name} rot=${rot} round-trip drift`)
        }
      }
    } finally {
      await task.destroy()
    }
  }
})

test("intrinsic /Rotate and CropBox offsets combine with user rotation and round-trip highlights cleanly", async () => {
  const pdfjs = await import("pdfjs-dist/legacy/build/pdf.mjs")
  const cropBox: [number, number, number, number] = [36, 50, 612, 792]
  const task = pdfjs.getDocument({
    data: buildMinimalPdf({ mediaBox: [0, 0, 612, 792], cropBox, rotate: 90 }),
  })
  const doc = await task.promise
  try {
    const page = await doc.getPage(1)
    assert.equal(page.rotate, 90)

    const unrotated = page.getViewport({ scale: 1, rotation: 0 })
    assert.equal(unrotated.width, 576)
    assert.equal(unrotated.height, 742)

    const storedRect: [number, number, number, number] = [100.125, 420.5, 320.75, 438.25]
    for (const userRot of [0, 90, 180, 270] as const) {
      const effectiveRot = computeEffectiveRotation(page.rotate, userRot)
      const displayDims = computeDisplayDimensions(unrotated.width, unrotated.height, effectiveRot)
      const viewport = page.getViewport({ scale: 1.25, rotation: effectiveRot })

      assert.equal(Math.round(viewport.width), Math.round(displayDims.width * 1.25))
      assert.equal(Math.round(viewport.height), Math.round(displayDims.height * 1.25))

      const box = projectPdfRectToViewportBox(storedRect, viewport)
      assert.ok(box)
      assert.ok(box.left >= 0 && box.top >= 0 && box.width > 0 && box.height > 0)
      const [roundTripped] = clientRectsToPdfPointRectsWithViewport([box], viewport)
      assert.deepEqual(roundTripped, storedRect, `userRot=${userRot} effectiveRot=${effectiveRot}`)
    }
  } finally {
    await task.destroy()
  }
})
