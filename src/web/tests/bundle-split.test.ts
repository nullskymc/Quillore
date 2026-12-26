import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import { existsSync, readdirSync, readFileSync } from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"
import {
  ALLOWED_RADIX_COMPONENTS,
  extractRadixValueImports,
  findUnallowlistedRadixImports,
} from "../radix-css-prune.ts"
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

test("eager entry assets in dist/index.html exclude reader, editor, markdown, KaTeX, overlays, and fixtures bundles", () => {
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
    ["Settings", /settings-backdrop|settings-window/],
    ["ItemModals", /collection-modal-title|add-item-modal|edit-item-modal/],
    ["CommandPalette", /command-palette-results|palette-option-action-/],
    ["Onboarding", /onboarding\.inspect|onboarding\.chooseLocation/],
    ["BatchTagModal", /batch-tag-modal-title|batch-tag-suggestions/],
    ["ConflictsModal", /sync\.listConflicts|sync\.resolveConflict/],
    ["fixtures", /COLTTA00|COLSURV0|COLSFDA2/],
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
    ["settings styles", /\.settings-backdrop\b|\.settings-window\b|@keyframes settings-window-in\b/],
    ["Radix utility padding/margin classes", /\.rt-r-p-1\b|\.rt-r-m-1\b/],
    ["unused Radix Select styles", /\.rt-SelectTrigger\b/],
    ["unused Radix Switch styles", /\.rt-SwitchRoot\b/],
    ["unused Radix DataList styles", /\.rt-DataListRoot\b/],
    ["unused Radix Slider styles", /\.rt-SliderRoot\b/],
    ["unused Radix TextArea styles", /\.rt-TextAreaRoot\b/],
    ["unused Radix Progress styles", /\.rt-ProgressRoot\b/],
    ["unused Radix Card styles", /\.rt-Card\b/],
    ["unused Radix CheckboxCards styles", /\.rt-CheckboxCardsRoot\b/],
    ["unused Radix Table styles", /\.rt-TableRoot\b/],
  ]

  for (const [label, pattern] of forbiddenCssPatterns) {
    assert.equal(
      pattern.test(eagerCss),
      false,
      `Eager entry CSS in dist/index.html must exclude ${label}`,
    )
  }

  const requiredRadixSelectors: Array<[string, RegExp]> = [
    ["Radix Theme root", /\.radix-themes\b/],
    ["Radix reset", /\.rt-reset\b/],
    ["Radix Badge", /\.rt-Badge\b/],
    ["Radix BaseButton", /\.rt-BaseButton\b/],
    ["Radix Button", /\.rt-Button\b/],
    ["Radix IconButton", /\.rt-IconButton\b/],
    ["Radix SegmentedControl", /\.rt-SegmentedControlRoot\b/],
    ["Radix Separator", /\.rt-Separator\b/],
    ["Radix TextField", /\.rt-TextFieldRoot\b/],
  ]

  for (const [label, pattern] of requiredRadixSelectors) {
    assert.equal(
      pattern.test(eagerCss),
      true,
      `Eager entry CSS in dist/index.html must retain ${label}`,
    )
  }

  const eagerJsBytes = scripts.reduce(
    (sum, href) => sum + readFileSync(path.join(distDir, href.replace(/^\.\//, ""))).byteLength,
    0,
  )
  const eagerCssBytes = stylesheets.reduce(
    (sum, href) => sum + readFileSync(path.join(distDir, href.replace(/^\.\//, ""))).byteLength,
    0,
  )
  const eagerTotalBytes = eagerJsBytes + eagerCssBytes

  assert.ok(
    eagerJsBytes <= 400 * 1024,
    `Eager entry JS (${(eagerJsBytes / 1024).toFixed(1)} KB) exceeded 400.0 KB budget`,
  )
  assert.ok(
    eagerCssBytes <= 230 * 1024,
    `Eager entry CSS (${(eagerCssBytes / 1024).toFixed(1)} KB) exceeded 230.0 KB budget`,
  )
  assert.ok(
    eagerTotalBytes < 640 * 1024,
    `Eager entry bundle (${(eagerTotalBytes / 1024).toFixed(1)} KB) exceeded 640.0 KB budget`,
  )
})

test("all @radix-ui/themes imports across src/ and tests/ are allowlisted for CSS pruning", () => {
  const violations = findUnallowlistedRadixImports(
    [path.join(webRoot, "src"), path.join(webRoot, "tests")],
    ALLOWED_RADIX_COMPONENTS,
  )
  assert.deepEqual(
    violations,
    [],
    `Found @radix-ui/themes imports missing from RADIX_COMPONENT_CSS_PREFIXES in radix-css-prune.ts: ${violations
      .map((v) => `${path.relative(webRoot, v.file)} (${v.component})`)
      .join(", ")}`,
  )
})

test("Radix import-sync check flags unallowlisted component imports and ignores type-only imports", () => {
  const sample = `
    import type { SelectProps } from "@radix-ui/themes"
    import { Button, Select, Dialog as RadixDialog, type IconButtonProps } from "@radix-ui/themes"
  `
  const imported = extractRadixValueImports(sample, "sample.tsx")
  const unallowlisted = imported.filter((name) => !ALLOWED_RADIX_COMPONENTS.has(name))
  assert.deepEqual(unallowlisted, ["Select", "Dialog"])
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

test("build emits separate lazy chunks for Settings, ItemModals, CommandPalette, Onboarding, BatchTagModal, ConflictsModal, and fixtures", () => {
  ensureBuiltDist()
  const assets = readdirSync(assetsDir)

  const expectedJsChunks: Array<[string, RegExp, RegExp]> = [
    ["Settings", /^Settings-.*\.js$/, /settings-backdrop|settings-window/],
    ["ItemModals", /^ItemModals-.*\.js$/, /collection-modal-title|add-item-modal|edit-item-modal/],
    ["CommandPalette", /^CommandPalette-.*\.js$/, /command-palette-results|palette-option-action-/],
    ["Onboarding", /^Onboarding-.*\.js$/, /onboarding\.inspect|onboarding\.chooseLocation/],
    ["BatchTagModal", /^BatchTagModal-.*\.js$/, /batch-tag-modal-title|batch-tag-suggestions/],
    ["ConflictsModal", /^ConflictsModal-.*\.js$/, /sync\.listConflicts|sync\.resolveConflict/],
    ["fixtures", /^fixtures-.*\.js$/, /COLTTA00|COLSURV0|COLSFDA2/],
  ]

  for (const [label, filePattern, contentPattern] of expectedJsChunks) {
    const chunk = assets.find((f) => filePattern.test(f))
    assert.ok(chunk, `Expected separate lazy JS chunk for ${label}`)
    const content = readFileSync(path.join(assetsDir, chunk), "utf8")
    assert.ok(
      contentPattern.test(content),
      `Expected split ${label} chunk (${chunk}) to contain its module code`,
    )
  }

  const settingsCss = assets.find((f) => /^Settings-.*\.css$/.test(f))
  assert.ok(settingsCss, "Expected separate lazy CSS chunk for Settings")
  const settingsCssContent = readFileSync(path.join(assetsDir, settingsCss), "utf8")
  assert.ok(
    /\.settings-backdrop\b|\.settings-window\b/.test(settingsCssContent),
    `Expected split Settings CSS chunk (${settingsCss}) to contain settings.css rules`,
  )
})
