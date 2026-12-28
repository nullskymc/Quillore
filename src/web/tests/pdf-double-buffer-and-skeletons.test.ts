import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"
import { h } from "preact"
import {
  commitOffscreenToLiveCanvas,
  computeBufferDimensions,
  getCappedDevicePixelRatio,
  MAX_PDF_CANVAS_DPR,
  releaseCanvasBuffer,
  type CanvasBufferLike,
} from "../src/lib/pdfCanvasBuffer.ts"
import {
  CommandPaletteSearchSkeleton,
  LibraryBootSkeleton,
  ModalOverlaySkeleton,
  NoteEditorSkeleton,
  OnboardingSkeleton,
  PdfStageSkeleton,
  StandaloneReaderSkeleton,
  TopicDeskSearchSkeleton,
} from "../src/components/LoadingSkeletons.tsx"

const TESTS_DIR = path.dirname(fileURLToPath(import.meta.url))
const WEB_SRC_DIR = path.resolve(TESTS_DIR, "../src")

type FakeVNode = {
  type?: unknown
  props?: Record<string, unknown>
}

function collectNodes(node: unknown, out: FakeVNode[] = []): FakeVNode[] {
  if (node == null || typeof node === "boolean" || typeof node === "string" || typeof node === "number") {
    return out
  }
  if (Array.isArray(node)) {
    for (const child of node) collectNodes(child, out)
    return out
  }
  if (typeof node === "object") {
    const vnode = node as FakeVNode
    if (typeof vnode.type === "function") {
      const rendered = (vnode.type as (props: Record<string, unknown>) => unknown)(vnode.props ?? {})
      collectNodes(rendered, out)
      return out
    }
    out.push(vnode)
    if (vnode.props && "children" in vnode.props) {
      collectNodes(vnode.props.children, out)
    }
  }
  return out
}

function collectText(node: unknown): string {
  if (node == null || typeof node === "boolean") return ""
  if (typeof node === "string" || typeof node === "number") return String(node)
  if (Array.isArray(node)) return node.map(collectText).join("")
  if (typeof node === "object") {
    const vnode = node as FakeVNode
    if (typeof vnode.type === "function") {
      return collectText((vnode.type as (props: Record<string, unknown>) => unknown)(vnode.props ?? {}))
    }
    if (vnode.props && "children" in vnode.props) {
      return collectText(vnode.props.children)
    }
  }
  return ""
}

test("pdfCanvasBuffer caps DPR at 3 and computes safe integer buffer dimensions", () => {
  assert.equal(MAX_PDF_CANVAS_DPR, 3)
  assert.equal(getCappedDevicePixelRatio(undefined), 1)
  assert.equal(getCappedDevicePixelRatio(0), 1)
  assert.equal(getCappedDevicePixelRatio(-2), 1)
  assert.equal(getCappedDevicePixelRatio(Number.NaN), 1)
  assert.equal(getCappedDevicePixelRatio(1.5), 1.5)
  assert.equal(getCappedDevicePixelRatio(2), 2)
  assert.equal(getCappedDevicePixelRatio(4.5), 3)

  assert.deepEqual(computeBufferDimensions(612, 792, 2), { width: 1224, height: 1584 })
  assert.deepEqual(computeBufferDimensions(612, 792, 5), { width: 1836, height: 2376 })
  assert.deepEqual(computeBufferDimensions(0, 0, 2), { width: 1, height: 1 })
})

test("commitOffscreenToLiveCanvas copies bitmap synchronously and frees offscreen buffer", () => {
  const drawCalls: Array<{ image: CanvasBufferLike; dx: number; dy: number }> = []
  const offscreen: CanvasBufferLike = {
    width: 1200,
    height: 1600,
    getContext: () => ({ drawImage: () => {} }),
  }
  const liveCanvas: CanvasBufferLike = {
    width: 600,
    height: 800,
    getContext: () => ({
      drawImage(image, dx, dy) {
        drawCalls.push({ image, dx, dy })
      },
    }),
  }

  const ok = commitOffscreenToLiveCanvas(offscreen, liveCanvas)
  assert.equal(ok, true)
  assert.equal(liveCanvas.width, 1200)
  assert.equal(liveCanvas.height, 1600)
  assert.equal(drawCalls.length, 1)
  assert.equal(drawCalls[0].image, offscreen)
  assert.equal(drawCalls[0].dx, 0)
  assert.equal(drawCalls[0].dy, 0)
  // Offscreen buffer pixel memory is released immediately after copy
  assert.equal(offscreen.width, 0)
  assert.equal(offscreen.height, 0)
})

test("canceling or failing before commit frees offscreen buffer without blanking live canvas", () => {
  const liveCanvas: CanvasBufferLike = {
    width: 900,
    height: 1200,
    getContext: () => null,
  }
  const offscreen: CanvasBufferLike = {
    width: 1500,
    height: 2000,
    getContext: () => ({ drawImage: () => {} }),
  }

  // Cancellation path: release offscreen directly, live canvas stays intact
  releaseCanvasBuffer(offscreen)
  assert.equal(offscreen.width, 0)
  assert.equal(offscreen.height, 0)
  assert.equal(liveCanvas.width, 900)
  assert.equal(liveCanvas.height, 1200)

  // Missing 2D context on live canvas: releases offscreen without blanking live canvas
  const offscreen2: CanvasBufferLike = {
    width: 1500,
    height: 2000,
    getContext: () => ({ drawImage: () => {} }),
  }
  const ok = commitOffscreenToLiveCanvas(offscreen2, liveCanvas)
  assert.equal(ok, false)
  assert.equal(offscreen2.width, 0)
  assert.equal(offscreen2.height, 0)
  assert.equal(liveCanvas.width, 900)
  assert.equal(liveCanvas.height, 1200)
})

test("all LoadingSkeletons preserve role=status, aria-live=polite, sr-only text, and decorative aria-hidden skeletons", () => {
  const cases = [
    { name: "LibraryBootSkeleton", vnode: h(LibraryBootSkeleton, { label: "Opening library..." }), expectedText: "Opening library..." },
    { name: "StandaloneReaderSkeleton", vnode: h(StandaloneReaderSkeleton, { label: "Loading..." }), expectedText: "Loading..." },
    { name: "NoteEditorSkeleton", vnode: h(NoteEditorSkeleton, { label: "Loading...", description: "Fetching note content." }), expectedText: "Loading..." },
    { name: "TopicDeskSearchSkeleton (list)", vnode: h(TopicDeskSearchSkeleton, { view: "list", label: "Searching..." }), expectedText: "Searching..." },
    { name: "TopicDeskSearchSkeleton (cards)", vnode: h(TopicDeskSearchSkeleton, { view: "cards", label: "Searching..." }), expectedText: "Searching..." },
    { name: "CommandPaletteSearchSkeleton", vnode: h(CommandPaletteSearchSkeleton, { label: "Searching..." }), expectedText: "Searching..." },
    { name: "PdfStageSkeleton", vnode: h(PdfStageSkeleton, { label: "Opening PDF..." }), expectedText: "Opening PDF..." },
    { name: "OnboardingSkeleton", vnode: h(OnboardingSkeleton, { label: "Loading..." }), expectedText: "Loading..." },
    { name: "ModalOverlaySkeleton", vnode: h(ModalOverlaySkeleton, { label: "Loading..." }), expectedText: "Loading..." },
  ]

  for (const entry of cases) {
    const nodes = collectNodes(entry.vnode)
    const statusRoot = nodes.find((n) => n.props?.role === "status")
    assert.ok(statusRoot, `${entry.name} must render a role="status" container`)
    assert.equal(statusRoot.props?.["aria-live"], "polite", `${entry.name} must set aria-live="polite"`)

    const srOnly = nodes.find((n) => String(n.props?.className ?? "").split(/\s+/).includes("sr-only"))
    assert.ok(srOnly, `${entry.name} must include a .sr-only status announcement`)
    assert.ok(collectText(srOnly).includes(entry.expectedText), `${entry.name} .sr-only text must include "${entry.expectedText}"`)

    const skeletonElements = nodes.filter((n) => String(n.props?.className ?? "").split(/\s+/).includes("skeleton"))
    assert.ok(skeletonElements.length >= 4, `${entry.name} must render structured .skeleton primitives`)
  }
})

test("skeleton shimmer animation uses only GPU-composited properties and respects prefers-reduced-motion", () => {
  const stylesCss = fs.readFileSync(path.join(WEB_SRC_DIR, "styles.css"), "utf8")
  const annotationsCss = fs.readFileSync(path.join(WEB_SRC_DIR, "components/annotations.css"), "utf8")

  const keyframesMatch = stylesCss.match(/@keyframes\s+skeleton-shimmer\s*\{[\s\S]*?\n\}/)
  assert.ok(keyframesMatch, "styles.css must define @keyframes skeleton-shimmer")
  const keyframesBody = keyframesMatch[0]
  assert.match(keyframesBody, /transform\s*:\s*translate3d/, "skeleton-shimmer must animate GPU-composited transform")
  assert.doesNotMatch(keyframesBody, /\b(width|height|background-position)\s*:/, "skeleton-shimmer must not animate layout-triggering properties")

  assert.match(
    stylesCss,
    /@media\s*\(\s*prefers-reduced-motion\s*:\s*reduce\s*\)\s*\{[\s\S]*?\.skeleton::after\s*\{[\s\S]*?animation\s*:\s*none/,
    "styles.css must disable .skeleton::after animation under prefers-reduced-motion: reduce",
  )
  assert.match(
    annotationsCss,
    /@media\s*\(\s*prefers-reduced-motion\s*:\s*reduce\s*\)\s*\{[\s\S]*?\.pdf-js-canvas\s*\{[\s\S]*?transition\s*:\s*none/,
    "annotations.css must disable .pdf-js-canvas transition under prefers-reduced-motion: reduce",
  )
})

test("NotionNoteEditor keeps toolbar mounted when not viewing annotations and preserves error states across views", () => {
  const noteEditorSrc = fs.readFileSync(path.join(WEB_SRC_DIR, "components/NotionNoteEditor.tsx"), "utf8")
  assert.match(noteEditorSrc, /\{!viewingAnnotations\s*\?\s*\(\s*<div[\s\S]*?className="notion-toolbar"/)
  assert.match(noteEditorSrc, /disabled=\{noteLoadState !== "ready"\}/)
  assert.match(noteEditorSrc, /noteLoadState === "loading"\s*\?\s*\(\s*<NoteEditorSkeleton/)
  assert.match(noteEditorSrc, /noteLoadState === "error"\s*\?\s*\(\s*<div className="notion-empty-state notion-error-state" role="alert">/)

  const appSrc = fs.readFileSync(path.join(WEB_SRC_DIR, "app.tsx"), "utf8")
  assert.match(appSrc, /<LibraryBootSkeleton/)
  assert.match(appSrc, /<StandaloneReaderSkeleton/)
  assert.match(appSrc, /<OnboardingSkeleton/)
  assert.match(appSrc, /readerLoadError\s*\?\s*\(\s*<PaneErrorFallback/)

  const companionSrc = fs.readFileSync(path.join(WEB_SRC_DIR, "components/CompanionPane.tsx"), "utf8")
  assert.match(companionSrc, /<NoteEditorSkeleton/)
  assert.match(companionSrc, /noteEditorLoadError\s*\?\s*\(\s*<PaneErrorFallback/)

  const pdfViewSrc = fs.readFileSync(path.join(WEB_SRC_DIR, "components/PdfView.tsx"), "utf8")
  assert.match(pdfViewSrc, /<PdfStageSkeleton/)
  assert.match(pdfViewSrc, /pdfJsLoadError\s*\?\s*\(\s*<PaneErrorFallback/)

  const pdfJsStageSrc = fs.readFileSync(path.join(WEB_SRC_DIR, "components/PdfJsStage.tsx"), "utf8")
  assert.match(pdfJsStageSrc, /<PdfStageSkeleton/)

  const deskSrc = fs.readFileSync(path.join(WEB_SRC_DIR, "components/TopicDesk.tsx"), "utf8")
  assert.match(deskSrc, /phase === "error" && totalItemsCount === 0[\s\S]*?desk-empty-error/)
  assert.match(deskSrc, /searchBusy\s*\?\s*\(\s*<TopicDeskSearchSkeleton/)

  const paletteSrc = fs.readFileSync(path.join(WEB_SRC_DIR, "components/CommandPalette.tsx"), "utf8")
  assert.match(paletteSrc, /loading && entries\.length === 0\s*\?\s*\(\s*<CommandPaletteSearchSkeleton/)
  assert.match(paletteSrc, /error\s*\?\s*\(\s*<ModalAlert className="palette-empty palette-error">/)
})
