import assert from "node:assert/strict"
import { readdirSync, readFileSync, statSync } from "node:fs"
import { join, relative, resolve } from "node:path"
import test from "node:test"
import type { EditorView } from "@codemirror/view"

if (typeof globalThis.window === "undefined") {
  ;(globalThis as unknown as { window: Record<string, unknown> }).window = {}
}

const { figureUrl, resolveFigureSrc, setAssetBase } = await import("../src/lib/assetUrl.ts")
const { ImageWidget } = await import("../src/markdown/live-preview-widgets.ts")
const { renderBlockMarkdownHtml, renderInlineMarkdownHtml } = await import("../src/markdown/render.ts")

const WEB_SRC = resolve(import.meta.dirname, "../src")
const COMPONENTS_DIR = resolve(WEB_SRC, "components")

function withAssetEnv(
  opts: { injectedBase?: string; assetBase?: string | null },
  fn: () => void,
): void {
  const win = globalThis.window as unknown as { __QUILLORE_ASSET_BASE__?: string }
  const prevInjected = win.__QUILLORE_ASSET_BASE__
  try {
    if (opts.injectedBase === undefined) {
      delete win.__QUILLORE_ASSET_BASE__
    } else {
      win.__QUILLORE_ASSET_BASE__ = opts.injectedBase
    }
    setAssetBase(opts.assetBase ?? null)
    fn()
  } finally {
    if (prevInjected === undefined) {
      delete win.__QUILLORE_ASSET_BASE__
    } else {
      win.__QUILLORE_ASSET_BASE__ = prevInjected
    }
    setAssetBase(null)
  }
}

function listSourceFiles(dir: string): string[] {
  const results: string[] = []
  for (const entry of readdirSync(dir)) {
    const fullPath = join(dir, entry)
    const stat = statSync(fullPath)
    if (stat.isDirectory()) {
      results.push(...listSourceFiles(fullPath))
    } else if (/\.(?:ts|tsx)$/.test(entry)) {
      results.push(fullPath)
    }
  }
  return results
}

test("figureUrl() returns canonical quillore:// by default and remaps under window.__QUILLORE_ASSET_BASE__ or setAssetBase()", () => {
  withAssetEnv({ injectedBase: undefined, assetBase: null }, () => {
    assert.equal(figureUrl("ann123"), "quillore://figure/ann123")
  })

  withAssetEnv({ injectedBase: "https://quillore-asset.local", assetBase: null }, () => {
    assert.equal(figureUrl("ann123"), "https://quillore-asset.local/figure/ann123")
  })

  withAssetEnv({ injectedBase: "https://quillore-asset.local///", assetBase: null }, () => {
    assert.equal(figureUrl("ann123"), "https://quillore-asset.local/figure/ann123")
  })

  withAssetEnv({ injectedBase: undefined, assetBase: "https://custom-host.local/" }, () => {
    assert.equal(figureUrl("ann123"), "https://custom-host.local/figure/ann123")
  })

  withAssetEnv({ injectedBase: "https://quillore-asset.local", assetBase: "https://ignored.local" }, () => {
    assert.equal(figureUrl("ann123"), "https://quillore-asset.local/figure/ann123")
  })
})

test("resolveFigureSrc() remaps quillore://figure/ URLs and leaves all other URLs unchanged", () => {
  const unchangedUrls = [
    "https://example.com/a.png",
    "http://example.com/b.jpg",
    "data:image/png;base64,iVBORw0KGgo=",
    "./images/chart.png",
    "/static/logo.svg",
    "quillore://open?item=K1&page=2",
    "quillore://cite/Wang%202021",
    "quillore://ingest?url=https%3A%2F%2Farxiv.org%2Fabs%2F1234",
    "",
  ]

  withAssetEnv({ injectedBase: undefined, assetBase: null }, () => {
    assert.equal(resolveFigureSrc("quillore://figure/ann123"), "quillore://figure/ann123")
    for (const url of unchangedUrls) {
      assert.equal(resolveFigureSrc(url), url)
    }
  })

  withAssetEnv({ injectedBase: "https://quillore-asset.local", assetBase: null }, () => {
    assert.equal(resolveFigureSrc("quillore://figure/ann123"), "https://quillore-asset.local/figure/ann123")
    for (const url of unchangedUrls) {
      assert.equal(resolveFigureSrc(url), url)
    }
  })
})

test("ImageWidget.toDOM() remaps figure URLs while keeping canonical src for widget equality", () => {
  const prevDocument = globalThis.document
  type MockEl = {
    tagName: string
    className: string
    src?: string
    alt?: string
    loading?: string
    children: MockEl[]
    appendChild: (child: MockEl) => MockEl
    addEventListener: () => void
  }
  const createEl = (tag: string): MockEl => {
    const el: MockEl = {
      tagName: tag.toUpperCase(),
      className: "",
      children: [],
      appendChild(child: MockEl) {
        el.children.push(child)
        return child
      },
      addEventListener() {},
    }
    return el
  }

  ;(globalThis as unknown as { document: { createElement: (tag: string) => MockEl } }).document = {
    createElement: createEl,
  }

  try {
    const mockView = {} as unknown as EditorView
    const widget = new ImageWidget("quillore://figure/ann123", "Figure p.1")
    const externalWidget = new ImageWidget("https://example.com/a.png", "External")

    withAssetEnv({ injectedBase: undefined, assetBase: null }, () => {
      const dom = widget.toDOM(mockView) as unknown as MockEl
      assert.equal(widget.src, "quillore://figure/ann123")
      assert.equal(dom.children[0].src, "quillore://figure/ann123")
    })

    withAssetEnv({ injectedBase: "https://quillore-asset.local", assetBase: null }, () => {
      const dom = widget.toDOM(mockView) as unknown as MockEl
      assert.equal(widget.src, "quillore://figure/ann123")
      assert.equal(widget.eq(new ImageWidget("quillore://figure/ann123", "Figure p.1")), true)
      assert.equal(dom.children[0].src, "https://quillore-asset.local/figure/ann123")

      const extDom = externalWidget.toDOM(mockView) as unknown as MockEl
      assert.equal(extDom.children[0].src, "https://example.com/a.png")
    })
  } finally {
    ;(globalThis as unknown as { document: unknown }).document = prevDocument
  }
})

test("Markdown block and inline rendering remap quillore://figure/ images under custom asset bases without altering external images or navigation links", () => {
  const markdown = [
    "![Figure p.1](quillore://figure/ann123) ([p.1](quillore://open?item=K1&page=1))",
    "",
    "![External](https://example.com/a.png)",
    "![Data](data:image/png;base64,AAAA)",
    "![Relative](./charts/plot.png)",
    "",
    "See [[Wang2021]] for details.",
  ].join("\n")

  const inline = "![Figure p.2](quillore://figure/ann456) and ![Ext](https://example.com/b.png)"

  withAssetEnv({ injectedBase: undefined, assetBase: null }, () => {
    const blockHtml = renderBlockMarkdownHtml(markdown)
    assert.match(blockHtml, /<img src="quillore:\/\/figure\/ann123" alt="Figure p\.1">/)
    assert.match(blockHtml, /<img src="https:\/\/example\.com\/a\.png" alt="External">/)
    assert.match(blockHtml, /<img src="data:image\/png;base64,AAAA" alt="Data">/)
    assert.match(blockHtml, /<img src="\.\/charts\/plot\.png" alt="Relative">/)
    assert.match(blockHtml, /href="quillore:\/\/open\?item=K1&page=1"/)
    assert.match(blockHtml, /href="quillore:\/\/cite\/Wang2021"/)

    const inlineHtml = renderInlineMarkdownHtml(inline)
    assert.match(inlineHtml, /<img src="quillore:\/\/figure\/ann456" alt="Figure p\.2">/)
    assert.match(inlineHtml, /<img src="https:\/\/example\.com\/b\.png" alt="Ext">/)
  })

  withAssetEnv({ injectedBase: "https://quillore-asset.local", assetBase: null }, () => {
    const blockHtml = renderBlockMarkdownHtml(markdown)
    assert.match(blockHtml, /<img src="https:\/\/quillore-asset\.local\/figure\/ann123" alt="Figure p\.1">/)
    assert.doesNotMatch(blockHtml, /src="quillore:\/\/figure\//)
    assert.match(blockHtml, /<img src="https:\/\/example\.com\/a\.png" alt="External">/)
    assert.match(blockHtml, /<img src="data:image\/png;base64,AAAA" alt="Data">/)
    assert.match(blockHtml, /<img src="\.\/charts\/plot\.png" alt="Relative">/)
    assert.match(blockHtml, /href="quillore:\/\/open\?item=K1&page=1"/)
    assert.match(blockHtml, /href="quillore:\/\/cite\/Wang2021"/)

    const inlineHtml = renderInlineMarkdownHtml(inline)
    assert.match(inlineHtml, /<img src="https:\/\/quillore-asset\.local\/figure\/ann456" alt="Figure p\.2">/)
    assert.doesNotMatch(inlineHtml, /src="quillore:\/\/figure\//)
    assert.match(inlineHtml, /<img src="https:\/\/example\.com\/b\.png" alt="Ext">/)
  })
})

test("static regression guard: no UI component under src/web/src/components/ hardcodes quillore://figure/", () => {
  const files = listSourceFiles(COMPONENTS_DIR)
  assert.ok(files.length > 0, "expected component files under src/web/src/components/")

  const violations: string[] = []
  for (const file of files) {
    const content = readFileSync(file, "utf8")
    if (content.includes("quillore://figure/")) {
      violations.push(relative(WEB_SRC, file))
    }
  }

  assert.deepEqual(
    violations,
    [],
    `Found hardcoded quillore://figure/ in UI components (use figureUrl() or resolveFigureSrc() from src/lib/assetUrl.ts): ${violations.join(", ")}`,
  )

  for (const componentFile of ["DigestCardGrid.tsx", "DeskInspector.tsx", "NotionNoteEditor.tsx"]) {
    const content = readFileSync(resolve(COMPONENTS_DIR, componentFile), "utf8")
    assert.ok(
      content.includes("figureUrl("),
      `Expected ${componentFile} to render figure images via figureUrl()`,
    )
  }
})
