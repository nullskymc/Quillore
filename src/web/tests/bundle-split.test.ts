import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import { existsSync, readdirSync, readFileSync } from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"
import { MarkdownNoteDocument } from "../src/markdown/note-document.ts"

const webRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
const distDir = path.join(webRoot, "dist")
const indexHtmlPath = path.join(distDir, "index.html")
const assetsDir = path.join(distDir, "assets")

function ensureBuiltDist(): string {
  if (!existsSync(indexHtmlPath)) {
    execFileSync("npx", ["vite", "build"], { cwd: webRoot, stdio: "pipe" })
  }
  return readFileSync(indexHtmlPath, "utf8")
}

function extractEntryAssets(html: string): { scripts: string[]; stylesheets: string[] } {
  const scripts = [...html.matchAll(/<script[^>]+src="([^"]+)"/g)].map((m) => m[1]!)
  const stylesheets = [
    ...[...html.matchAll(/<link[^>]+rel="stylesheet"[^>]+href="([^"]+)"/g)].map((m) => m[1]!),
    ...[...html.matchAll(/<link[^>]+href="([^"]+)"[^>]+rel="stylesheet"/g)].map((m) => m[1]!),
  ]
  return {
    scripts: [...new Set(scripts)],
    stylesheets: [...new Set(stylesheets)],
  }
}

test("note-label helper stays lightweight and formats note titles via MarkdownNoteDocument.compactLabel", () => {
  const noteLabelSource = readFileSync(path.join(webRoot, "src/components/note-label.ts"), "utf8")
  assert.equal(noteLabelSource.includes("NotionNoteEditor"), false)
  assert.equal(noteLabelSource.includes("CompanionPane"), false)
  assert.ok(noteLabelSource.includes("../markdown/note-document"))
  assert.ok(noteLabelSource.includes("../i18n"))

  const label = MarkdownNoteDocument.compactLabel(
    {
      key: "N1",
      title: "Method Notes",
      markdown: "# Method Notes\n\nBody text",
      updatedAt: "2026-01-01T00:00:00Z",
    },
    "Paper Title",
    "Notes",
  )
  assert.equal(label, "Method Notes")
})

test("eager entry assets in dist/index.html exclude reader, editor, markdown, and KaTeX bundles", () => {
  const html = ensureBuiltDist()
  const { scripts, stylesheets } = extractEntryAssets(html)

  assert.ok(scripts.length > 0, "dist/index.html should reference an entry script")
  assert.ok(stylesheets.length > 0, "dist/index.html should reference an entry stylesheet")

  const eagerJs = scripts
    .map((href) => readFileSync(path.join(distDir, href.replace(/^\.\//, "")), "utf8"))
    .join("\n")

  const forbiddenJsPatterns: Array<[string, RegExp]> = [
    ["@codemirror/view", /@codemirror\/view|cm-editor/i],
    ["katex", /KaTeX_Main|katex-display|\bkatex\b/i],
    ["marked", /markedjs|marked-tokenizer|\bmarked\b/i],
    ["dompurify", /dompurify|DOMPurify/],
  ]

  for (const [label, pattern] of forbiddenJsPatterns) {
    assert.equal(
      pattern.test(eagerJs),
      false,
      `Eager entry JS in dist/index.html must not pull in ${label}`,
    )
  }

  const eagerCss = stylesheets
    .map((href) => readFileSync(path.join(distDir, href.replace(/^\.\//, "")), "utf8"))
    .join("\n")

  const forbiddenCssPatterns: Array<[string, RegExp]> = [
    ["KaTeX styles", /KaTeX_Main|\.katex-display/],
    ["note editor styles", /\.lm-editor-host|\.notion-note/],
    ["Radix utility padding/margin classes", /\.rt-r-p-1\b|\.rt-r-m-1\b/],
  ]

  for (const [label, pattern] of forbiddenCssPatterns) {
    assert.equal(
      pattern.test(eagerCss),
      false,
      `Eager entry CSS in dist/index.html must exclude ${label}`,
    )
  }
})

test("build emits split Reader and NotionNoteEditor chunks with woff2-only KaTeX fonts", () => {
  ensureBuiltDist()
  const assets = readdirSync(assetsDir)

  const readerJs = assets.find((f) => /^Reader-.*\.js$/.test(f))
  const readerCss = assets.find((f) => /^Reader-.*\.css$/.test(f))
  const editorJs = assets.find((f) => /^NotionNoteEditor-.*\.js$/.test(f))
  const editorCss = assets.find((f) => /^NotionNoteEditor-.*\.css$/.test(f))

  assert.ok(readerJs, "Expected separate Reader JS chunk")
  assert.ok(readerCss, "Expected separate Reader CSS chunk")
  assert.ok(editorJs, "Expected separate NotionNoteEditor JS chunk")
  assert.ok(editorCss, "Expected separate NotionNoteEditor CSS chunk")

  const editorCssContent = readFileSync(path.join(assetsDir, editorCss), "utf8")
  assert.ok(editorCssContent.includes("KaTeX_Main"), "Split editor CSS should include KaTeX rules")
  assert.ok(editorCssContent.includes(".woff2"), "Split editor CSS should keep .woff2 font URLs")
  assert.equal(editorCssContent.includes(".woff)"), false, "Split editor CSS must strip .woff font URLs")
  assert.equal(editorCssContent.includes(".ttf)"), false, "Split editor CSS must strip .ttf font URLs")
  assert.equal(
    editorCssContent.includes("body{counter-reset:"),
    false,
    "Split editor CSS must strip KaTeX body counter-reset",
  )

  const katexWoff2 = assets.filter((f) => /^KaTeX_.*\.woff2$/.test(f))
  const katexLegacy = assets.filter((f) => /^KaTeX_.*\.(?:woff|ttf)$/.test(f))
  assert.ok(katexWoff2.length > 0, "Expected KaTeX .woff2 font assets")
  assert.deepEqual(katexLegacy, [], "Expected zero KaTeX .woff or .ttf font assets")
})
