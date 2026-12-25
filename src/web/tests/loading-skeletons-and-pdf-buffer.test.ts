import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"
import { h, render } from "preact"

const TESTS_DIR = path.dirname(fileURLToPath(import.meta.url))
const WEB_SRC_DIR = path.resolve(TESTS_DIR, "../src")

if (typeof globalThis.requestAnimationFrame === "undefined") {
  globalThis.requestAnimationFrame = ((cb: FrameRequestCallback) => {
    cb(0)
    return 1
  }) as typeof globalThis.requestAnimationFrame
}
if (typeof globalThis.cancelAnimationFrame === "undefined") {
  globalThis.cancelAnimationFrame = () => undefined
}

if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
}

if (typeof globalThis.window === "undefined") {
  Object.defineProperty(globalThis, "window", {
    configurable: true,
    writable: true,
    value: {
      devicePixelRatio: 2,
      location: { search: "" },
      localStorage: { getItem: () => null, setItem: () => undefined },
      setTimeout: globalThis.setTimeout.bind(globalThis),
      clearTimeout: globalThis.clearTimeout.bind(globalThis),
      matchMedia: () => ({ matches: false, addEventListener: () => {}, removeEventListener: () => {} }),
      getSelection: () => null,
    },
  })
}

if (typeof (globalThis as Record<string, unknown>).localStorage === "undefined") {
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    writable: true,
    value: { getItem: () => null, setItem: () => undefined },
  })
}

if (typeof (globalThis as Record<string, unknown>).document === "undefined") {
  ;(globalThis as Record<string, unknown>).document = {
    documentElement: { lang: "en", style: {} },
    addEventListener: () => {},
    removeEventListener: () => {},
  }
}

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
    const idx = this.parentNode.childNodes.indexOf(this)
    return idx >= 0 ? (this.parentNode.childNodes[idx + 1] ?? null) : null
  }
}

class FakeText extends FakeNode {
  data: string
  constructor(data: string) {
    super(3)
    this.data = data
  }
}

class FakeCanvasContext {
  clearCalls: Array<[number, number, number, number]> = []
  drawCalls: Array<{ source: unknown; x: number; y: number }> = []
  clearRect(x: number, y: number, w: number, h: number): void {
    this.clearCalls.push([x, y, w, h])
  }
  drawImage(source: unknown, x: number, y: number): void {
    this.drawCalls.push({ source, x, y })
  }
}

class FakeElement extends FakeNode {
  tagName: string
  className = ""
  attrs = new Map<string, string>()
  listeners = new Map<string, Set<(ev: unknown) => void>>()
  style: Record<string, string> & { setProperty: (k: string, v: string) => void }
  width = 0
  height = 0
  ctx = new FakeCanvasContext()
  onanimationend: ((ev: unknown) => void) | null = null

  constructor(tag: string) {
    super(1)
    this.tagName = tag.toUpperCase()
    const styleObj: Record<string, string> & { setProperty: (k: string, v: string) => void } = Object.assign(
      {},
      {
        setProperty(k: string, v: string) {
          styleObj[k] = v
        },
      },
    )
    this.style = styleObj
  }

  setAttribute(name: string, value: string): void {
    const k = name.toLowerCase()
    this.attrs.set(k, String(value))
    if (k === "class") this.className = String(value)
  }

  getAttribute(name: string): string | null {
    const k = name.toLowerCase()
    if (k === "class") return this.className
    return this.attrs.get(k) ?? null
  }

  removeAttribute(name: string): void {
    const k = name.toLowerCase()
    this.attrs.delete(k)
    if (k === "class") this.className = ""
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
    if (!ref) {
      this.childNodes.push(node)
      return node
    }
    const idx = this.childNodes.indexOf(ref)
    if (idx < 0) this.childNodes.push(node)
    else this.childNodes.splice(idx, 0, node)
    return node
  }

  removeChild<T extends FakeNode>(node: T): T {
    const idx = this.childNodes.indexOf(node)
    if (idx >= 0) this.childNodes.splice(idx, 1)
    node.parentNode = null
    return node
  }

  addEventListener(type: string, fn: (ev: unknown) => void): void {
    let set = this.listeners.get(type)
    if (!set) {
      set = new Set()
      this.listeners.set(type, set)
    }
    set.add(fn)
  }

  removeEventListener(type: string, fn: (ev: unknown) => void): void {
    this.listeners.get(type)?.delete(fn)
  }

  getContext(type: string): FakeCanvasContext | null {
    return type === "2d" ? this.ctx : null
  }

  querySelectorAll(tag: string): FakeElement[] {
    const target = tag.toUpperCase()
    const out: FakeElement[] = []
    const walk = (el: FakeElement) => {
      for (const child of el.childNodes) {
        if (child instanceof FakeElement) {
          if (child.tagName === target) out.push(child)
          walk(child)
        }
      }
    }
    walk(this)
    return out
  }
}

async function flushAsync(ticks = 6): Promise<void> {
  for (let i = 0; i < ticks; i += 1) {
    await new Promise((resolve) => setTimeout(resolve, 0))
  }
}

test("computeCappedDpr, releaseCanvasBuffer, and commitOffscreenCanvasToVisible enforce DPR cap and memory cleanup", async () => {
  const { computeCappedDpr, releaseCanvasBuffer, commitOffscreenCanvasToVisible } = await import(
    "../src/components/PdfJsStage.tsx"
  )

  assert.equal(computeCappedDpr(1), 1)
  assert.equal(computeCappedDpr(2), 2)
  assert.equal(computeCappedDpr(4.5), 3)
  assert.equal(computeCappedDpr(0.5), 1)

  const offscreen = new FakeElement("canvas")
  offscreen.width = 1224
  offscreen.height = 1584
  const visible = new FakeElement("canvas")

  const committed = commitOffscreenCanvasToVisible(
    visible as unknown as Parameters<typeof commitOffscreenCanvasToVisible>[0],
    offscreen as unknown as HTMLCanvasElement,
    612,
    792,
    1224,
    1584,
  )
  assert.equal(committed, true)
  assert.equal(visible.width, 1224)
  assert.equal(visible.height, 1584)
  assert.equal(visible.style.width, "612px")
  assert.equal(visible.style.height, "792px")
  assert.deepEqual(visible.ctx.clearCalls, [[0, 0, 1224, 1584]])
  assert.equal(visible.ctx.drawCalls.length, 1)
  assert.equal(visible.ctx.drawCalls[0]?.source, offscreen)

  releaseCanvasBuffer(offscreen)
  assert.equal(offscreen.width, 0)
  assert.equal(offscreen.height, 0)
})

test("PdfJsPage double-buffers zoom renders, keeps live canvas intact on cancel, and frees offscreen buffers", async () => {
  const prevDoc = (globalThis as Record<string, unknown>).document
  const prevWin = (globalThis as Record<string, unknown>).window
  const createdCanvases: FakeElement[] = []

  Object.defineProperty(globalThis, "window", {
    configurable: true,
    writable: true,
    value: {
      devicePixelRatio: 4, // should be capped to 3
      setTimeout: globalThis.setTimeout.bind(globalThis),
      clearTimeout: globalThis.clearTimeout.bind(globalThis),
      localStorage: { getItem: () => null, setItem: () => undefined },
      matchMedia: () => ({ matches: false, addEventListener: () => {}, removeEventListener: () => {} }),
      getSelection: () => null,
    },
  })

  ;(globalThis as Record<string, unknown>).document = {
    documentElement: { lang: "en", style: {} },
    createElement: (tag: string) => {
      const el = new FakeElement(tag)
      if (tag.toLowerCase() === "canvas") createdCanvases.push(el)
      return el
    },
    createElementNS: (_ns: string, tag: string) => new FakeElement(tag),
    createTextNode: (text: string) => new FakeText(text),
    addEventListener: () => {},
    removeEventListener: () => {},
  }

  const container = new FakeElement("div")
  try {
    const { PdfJsPage } = await import("../src/components/PdfJsStage.tsx")

    const pendingRenders: Array<{
      scale: number
      ctx: FakeCanvasContext
      cancelled: boolean
      resolve: () => void
      reject: (err: unknown) => void
    }> = []

    const fakeDoc = {
      getPage: async () => ({
        rotate: 0,
        getViewport: ({ scale }: { scale: number }) => ({
          width: Math.round(600 * scale),
          height: Math.round(800 * scale),
          scale,
        }),
        render: (params: { canvasContext: FakeCanvasContext; viewport: { scale: number } }) => {
          let resolve!: () => void
          let reject!: (err: unknown) => void
          const promise = new Promise<void>((res, rej) => {
            resolve = res
            reject = rej
          })
          const entry = {
            scale: params.viewport.scale,
            ctx: params.canvasContext,
            cancelled: false,
            resolve,
            reject,
          }
          pendingRenders.push(entry)
          return {
            promise,
            cancel: () => {
              entry.cancelled = true
              reject({ name: "RenderingCancelledException" })
            },
          }
        },
        getTextContent: async () => ({ items: [] }),
      }),
    }

    const baseProps = {
      pdfjs: {},
      doc: fakeDoc,
      pageNum: 1,
      rotation: 0 as const,
      shouldRender: true,
      defaultDims: { pdfWidth: 600, pdfHeight: 800, intrinsicRotation: 0 as const },
      annotations: [],
      focusedAnnotationKey: null,
      findQuery: "",
      activeMatchIndexInPage: null,
      onMeasured: () => {},
      onSelectionCaptured: () => {},
      registerSlot: () => {},
    }

    // 1. Initial render at scale 1.0
    render(h(PdfJsPage, { ...baseProps, scale: 1 }), container as unknown as Element)
    await flushAsync()

    const visibleCanvas = container.querySelectorAll("canvas")[0]
    assert.ok(visibleCanvas, "visible canvas should be mounted")
    assert.equal(pendingRenders.length, 1, "should start offscreen render for scale 1")

    const offscreen1 = createdCanvases.find((c) => c !== visibleCanvas)
    assert.ok(offscreen1, "should allocate an offscreen canvas buffer")
    assert.equal(pendingRenders[0]?.ctx, offscreen1.ctx, "page.render must draw onto offscreen canvas, not visible canvas")
    // DPR 4 capped to 3: 600 * 3 = 1800, 800 * 3 = 2400
    assert.equal(offscreen1.width, 1800)
    assert.equal(offscreen1.height, 2400)
    // Visible canvas has NOT been resized/cleared before render completes
    assert.equal(visibleCanvas.width, 0)
    assert.equal(visibleCanvas.className.includes("is-rendered"), false)

    // Complete first render
    pendingRenders[0]!.resolve()
    await flushAsync()

    assert.equal(visibleCanvas.width, 1800)
    assert.equal(visibleCanvas.height, 2400)
    assert.equal(visibleCanvas.ctx.drawCalls.length, 1)
    assert.equal(visibleCanvas.className.includes("is-rendered"), true)
    assert.equal(offscreen1.width, 0, "offscreen buffer must be released after commit")
    assert.equal(offscreen1.height, 0)

    // 2. Rapid zoom: 1.5 (cancelled mid-flight) -> 2.0 (completes)
    render(h(PdfJsPage, { ...baseProps, scale: 1.5 }), container as unknown as Element)
    await flushAsync()

    assert.equal(pendingRenders.length, 2)
    const offscreen2 = createdCanvases[createdCanvases.length - 1]
    assert.ok(offscreen2 && offscreen2 !== visibleCanvas)
    assert.equal(offscreen2.width, 2700)
    // Visible canvas keeps old 1800x2400 bitmap while scaling via CSS to 900x1200!
    assert.equal(visibleCanvas.width, 1800)
    assert.equal(visibleCanvas.style.width, "900px")
    assert.equal(visibleCanvas.style.height, "1200px")

    // Immediately zoom again to 2.0 before 1.5 finishes
    render(h(PdfJsPage, { ...baseProps, scale: 2 }), container as unknown as Element)
    await flushAsync()

    assert.equal(pendingRenders[1]?.cancelled, true, "stale 1.5 render must be cancelled")
    assert.equal(offscreen2.width, 0, "stale offscreen buffer must be freed on cancellation")
    assert.equal(offscreen2.height, 0)
    // Visible canvas STILL preserves its 1800x2400 bitmap (zero blank white flash!)
    assert.equal(visibleCanvas.width, 1800)
    assert.equal(visibleCanvas.style.width, "1200px")
    assert.equal(visibleCanvas.style.height, "1600px")

    // Complete 2.0 render
    assert.equal(pendingRenders.length, 3)
    const offscreen3 = createdCanvases[createdCanvases.length - 1]
    assert.ok(offscreen3 && offscreen3 !== visibleCanvas)
    pendingRenders[2]!.resolve()
    await flushAsync()

    assert.equal(visibleCanvas.width, 3600)
    assert.equal(visibleCanvas.height, 4800)
    assert.equal(visibleCanvas.ctx.drawCalls.length, 2)
    assert.equal(visibleCanvas.className.includes("is-rendered"), true)
    assert.equal(visibleCanvas.className.includes("is-swapping"), true)
    assert.equal(offscreen3.width, 0, "final offscreen buffer must be freed after commit")
    assert.equal(offscreen3.height, 0)
  } finally {
    render(null, container as unknown as Element)
    ;(globalThis as Record<string, unknown>).document = prevDoc
    Object.defineProperty(globalThis, "window", { configurable: true, writable: true, value: prevWin })
  }
})

test("NotionNoteEditor, app.tsx, TopicDesk, and CommandPalette render accessible skeletons and preserve error states", () => {
  const noteEditor = fs.readFileSync(path.join(WEB_SRC_DIR, "components/NotionNoteEditor.tsx"), "utf8")
  assert.match(noteEditor, /\{!viewingAnnotations\s*\?/, "NotionNoteEditor must keep .notion-toolbar mounted whenever not viewing annotations")
  assert.match(noteEditor, /disabled=\{noteLoadState !== "ready"\}/, "NotionNoteEditor toolbar buttons must be disabled while noteLoadState !== 'ready'")
  assert.match(noteEditor, /className="notion-loading-state"\s+role="status"\s+aria-live="polite"/)
  assert.match(noteEditor, /className="skeleton skeleton-line-title/)
  assert.match(noteEditor, /noteLoadState === "error"[\s\S]*role="alert"/)

  const appTsx = fs.readFileSync(path.join(WEB_SRC_DIR, "app.tsx"), "utf8")
  assert.match(appTsx, /gate === "boot"[\s\S]*className="library-gate library-gate-skeleton"\s+role="status"\s+aria-live="polite"/)
  assert.match(appTsx, /className="boot-skeleton-shell"/)
  assert.match(appTsx, /className="reader-skeleton-shell"/)
  assert.match(appTsx, /readerLoadError\s*\?\s*\(\s*<PaneErrorFallback/)

  const topicDesk = fs.readFileSync(path.join(WEB_SRC_DIR, "components/TopicDesk.tsx"), "utf8")
  assert.match(topicDesk, /filteredItems\.length === 0 && searchBusy/)
  assert.match(topicDesk, /desk-skeleton-grid/)
  assert.match(topicDesk, /desk-skeleton-list/)
  assert.match(topicDesk, /phase === "error" && totalItemsCount === 0[\s\S]*role="alert"/)

  const palette = fs.readFileSync(path.join(WEB_SRC_DIR, "components/CommandPalette.tsx"), "utf8")
  assert.match(palette, /loading && entries\.length === 0[\s\S]*className="palette-skeleton-list"\s+role="status"\s+aria-live="polite"/)
  assert.match(palette, /ModalAlert className="palette-empty palette-error"/)
})

test("shared skeleton and PDF canvas swap animations are GPU-composited and respect prefers-reduced-motion", () => {
  const stylesCss = fs.readFileSync(path.join(WEB_SRC_DIR, "styles.css"), "utf8")
  const shimmerBlock = stylesCss.match(/@keyframes\s+skeleton-shimmer\s*\{[\s\S]*?\n\}/)?.[0] ?? ""
  assert.ok(shimmerBlock.length > 0, "styles.css must define @keyframes skeleton-shimmer")
  assert.match(shimmerBlock, /transform\s*:\s*translateX\(-100%\)/)
  assert.match(shimmerBlock, /transform\s*:\s*translateX\(100%\)/)
  assert.doesNotMatch(shimmerBlock, /background-position|width|height/i, "skeleton-shimmer must only animate GPU-composited properties")

  const reducedStylesIdx = stylesCss.indexOf("@media (prefers-reduced-motion: reduce)")
  assert.notEqual(reducedStylesIdx, -1)
  assert.match(stylesCss.slice(reducedStylesIdx), /\.skeleton::after/)

  const annotationsCss = fs.readFileSync(path.join(WEB_SRC_DIR, "components/annotations.css"), "utf8")
  assert.match(annotationsCss, /\.pdf-js-canvas\s*\{[^}]*opacity\s*:\s*0/)
  assert.match(annotationsCss, /\.pdf-js-canvas\.is-rendered\s*\{[^}]*opacity\s*:\s*1/)
  assert.match(annotationsCss, /@keyframes\s+pdf-canvas-swap/)
  const reducedAnnIdx = annotationsCss.indexOf("@media (prefers-reduced-motion: reduce)")
  assert.notEqual(reducedAnnIdx, -1)
  assert.match(annotationsCss.slice(reducedAnnIdx), /\.pdf-js-canvas/)
  assert.match(annotationsCss.slice(reducedAnnIdx), /\.pdf-js-canvas\.is-swapping/)
})
