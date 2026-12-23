import test from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { resolve } from "node:path"

const WEB_SRC = resolve(import.meta.dirname, "../src")
const mainTsx = readFileSync(resolve(WEB_SRC, "main.tsx"), "utf8")
const radixThemeCss = readFileSync(resolve(WEB_SRC, "ui/radix-theme.css"), "utf8")
const stylesCss = readFileSync(resolve(WEB_SRC, "styles.css"), "utf8")
const markdownCss = readFileSync(resolve(WEB_SRC, "markdown/markdown.css"), "utf8")
const notionNoteCss = readFileSync(resolve(WEB_SRC, "components/notion-note.css"), "utf8")
const settingsCss = readFileSync(resolve(WEB_SRC, "components/settings/settings.css"), "utf8")
const liveMarkdownCss = readFileSync(resolve(WEB_SRC, "components/live-markdown.css"), "utf8")
const editingCss = readFileSync(resolve(WEB_SRC, "components/editing.css"), "utf8")
const annotationsCss = readFileSync(resolve(WEB_SRC, "components/annotations.css"), "utf8")
const readerInspectorCss = readFileSync(resolve(WEB_SRC, "components/reader-inspector.css"), "utf8")

type Rgb = [number, number, number]

function parseColor(value: string, bg: Rgb): Rgb {
  const hex = value.trim().match(/^#([0-9a-f]{6})$/i)
  if (hex) {
    const n = Number.parseInt(hex[1], 16)
    return [(n >> 16) & 255, (n >> 8) & 255, n & 255]
  }
  const rgba = value.trim().match(/^rgba?\(\s*([\d.]+)\s*,\s*([\d.]+)\s*,\s*([\d.]+)(?:\s*,\s*([\d.]+))?\s*\)$/i)
  if (rgba) {
    const r = Number(rgba[1])
    const g = Number(rgba[2])
    const b = Number(rgba[3])
    const a = rgba[4] !== undefined ? Number(rgba[4]) : 1
    return [
      Math.round(r * a + bg[0] * (1 - a)),
      Math.round(g * a + bg[1] * (1 - a)),
      Math.round(b * a + bg[2] * (1 - a)),
    ]
  }
  throw new Error(`Unsupported color format: ${value}`)
}

function relativeLuminance([r, g, b]: Rgb): number {
  const channel = (c: number) => {
    const s = c / 255
    return s <= 0.03928 ? s / 12.92 : ((s + 0.055) / 1.055) ** 2.4
  }
  return 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b)
}

function contrastRatio(fgRaw: string, bgHex: string): number {
  const bg = parseColor(bgHex, [0, 0, 0])
  const fg = parseColor(fgRaw, bg)
  const l1 = relativeLuminance(fg)
  const l2 = relativeLuminance(bg)
  return (Math.max(l1, l2) + 0.05) / (Math.min(l1, l2) + 0.05)
}

function extractBlock(css: string, startMarker: string): string {
  const idx = css.indexOf(startMarker)
  assert.notEqual(idx, -1, `Expected to find block starting with ${startMarker}`)
  const open = css.indexOf("{", idx)
  let depth = 0
  for (let i = open; i < css.length; i++) {
    if (css[i] === "{") depth++
    else if (css[i] === "}") {
      depth--
      if (depth === 0) return css.slice(open + 1, i)
    }
  }
  throw new Error(`Unclosed block for ${startMarker}`)
}

function getVar(block: string, name: string): string {
  const re = new RegExp(`${name}\\s*:\\s*([^;]+);`)
  const match = block.match(re)
  assert.ok(match, `Expected CSS variable ${name} in block`)
  return match[1].trim()
}

test("light and dark CSS tokens meet WCAG 2.2 AA contrast thresholds", () => {
  const tokensCss = readFileSync(resolve(WEB_SRC, "tokens.css"), "utf8")
  const lightRoot = extractBlock(tokensCss, ":root {")
  const darkMedia = extractBlock(tokensCss, "@media (prefers-color-scheme: dark)")
  const darkRoot = extractBlock(darkMedia, ":root {")

  const lightSurfaces = [
    getVar(lightRoot, "--reader"),
    getVar(lightRoot, "--list"),
    getVar(lightRoot, "--window"),
    getVar(lightRoot, "--raised-strong"),
  ]
  for (const token of ["--text-2", "--text-3", "--ok", "--warn"]) {
    const val = getVar(lightRoot, token)
    for (const surface of lightSurfaces) {
      const ratio = contrastRatio(val, surface)
      assert.ok(
        ratio >= 4.5,
        `Light ${token} (${val}) on ${surface} should be >= 4.5:1, got ${ratio.toFixed(2)}:1`,
      )
    }
  }

  const lightFocus = getVar(lightRoot, "--focus-ring")
  for (const surface of lightSurfaces) {
    const ratio = contrastRatio(lightFocus, surface)
    assert.ok(
      ratio >= 3.0,
      `Light --focus-ring (${lightFocus}) on ${surface} should be >= 3.0:1, got ${ratio.toFixed(2)}:1`,
    )
  }

  const darkSurfaces = [
    getVar(darkRoot, "--reader"),
    getVar(darkRoot, "--list"),
    getVar(darkRoot, "--window"),
    getVar(darkRoot, "--raised-strong"),
  ]
  for (const token of ["--text-2", "--text-3", "--ok", "--warn"]) {
    const val = getVar(darkRoot, token)
    for (const surface of darkSurfaces) {
      const ratio = contrastRatio(val, surface)
      assert.ok(
        ratio >= 4.5,
        `Dark ${token} (${val}) on ${surface} should be >= 4.5:1, got ${ratio.toFixed(2)}:1`,
      )
    }
  }

  const darkFocus = getVar(darkRoot, "--focus-ring")
  for (const surface of darkSurfaces) {
    const ratio = contrastRatio(darkFocus, surface)
    assert.ok(
      ratio >= 3.0,
      `Dark --focus-ring (${darkFocus}) on ${surface} should be >= 3.0:1, got ${ratio.toFixed(2)}:1`,
    )
  }
})

test("global focus ring and all 4 inputs/editors use high-contrast --focus-ring without suppressing outlines", () => {
  const globalFocus = extractBlock(stylesCss, ":focus-visible {")
  assert.match(globalFocus, /outline:\s*2px solid var\(--focus-ring\)/)
  assert.match(globalFocus, /box-shadow:\s*0 0 0 2px var\(--reader\)/)

  const paletteInput = extractBlock(stylesCss, ".palette-input {")
  assert.doesNotMatch(paletteInput, /outline:\s*(none|0)/)
  const paletteFocus = extractBlock(stylesCss, ".palette-input:focus-visible {")
  assert.match(paletteFocus, /var\(--focus-ring\)/)

  const pdfPageInput = extractBlock(stylesCss, ".pdf-page-input {")
  assert.doesNotMatch(pdfPageInput, /outline:\s*(none|0)/)
  const pdfPageFocus = extractBlock(stylesCss, ".pdf-page-input:focus-visible {")
  assert.match(pdfPageFocus, /var\(--focus-ring\)/)

  const notionTitle = extractBlock(notionNoteCss, ".notion-workspace .notion-title-input {")
  assert.doesNotMatch(notionTitle, /outline:\s*(none|0)/)
  const notionTitleFocus = extractBlock(notionNoteCss, ".notion-workspace .notion-title-input:focus-visible {")
  assert.match(notionTitleFocus, /var\(--focus-ring\)/)

  const cmEditor = extractBlock(liveMarkdownCss, ".lm-editor-host .cm-editor {")
  assert.doesNotMatch(cmEditor, /outline:\s*(none|0)/)
  const cmFocused = extractBlock(liveMarkdownCss, ".lm-editor-host .cm-editor.cm-focused,")
  assert.doesNotMatch(cmFocused, /outline:\s*(none|0)/)
  assert.match(cmFocused, /var\(--focus-ring\)/)
})

test("compact interactive controls enforce 24x24 CSS px minimum pointer targets", () => {
  const sectionBtns = extractBlock(stylesCss, ".section-add-btn,\n.section-toggle {")
  assert.match(sectionBtns, /min-width:\s*var\(--target-min\)/)
  assert.match(sectionBtns, /min-height:\s*var\(--target-min\)/)

  const disclosure = extractBlock(stylesCss, ".disclosure {")
  assert.match(disclosure, /min-width:\s*var\(--target-min\)/)
  assert.match(disclosure, /min-height:\s*var\(--target-min\)/)

  const tagClear = extractBlock(stylesCss, ".tag-clear-btn {")
  assert.match(tagClear, /min-width:\s*var\(--target-min\)/)
  assert.match(tagClear, /min-height:\s*var\(--target-min\)/)

  const deskScope = extractBlock(stylesCss, ".desk-scope-btn {")
  assert.match(deskScope, /min-width:\s*var\(--target-min\)/)
  assert.match(deskScope, /min-height:\s*var\(--target-min\)/)

  const chipBtns = extractBlock(editingCss, ".chip-x, .tag-x, .chip-add {")
  assert.match(chipBtns, /min-width:\s*var\(--target-min,\s*24px\)/)
  assert.match(chipBtns, /min-height:\s*var\(--target-min,\s*24px\)/)

  const pdfSwatch = extractBlock(annotationsCss, ".pdf-js-swatch {")
  assert.match(pdfSwatch, /min-width:\s*var\(--target-min,\s*24px\)/)
  assert.match(pdfSwatch, /min-height:\s*var\(--target-min,\s*24px\)/)
  const pdfSwatchDot = extractBlock(annotationsCss, ".pdf-js-swatch-dot {")
  assert.match(pdfSwatchDot, /width:\s*14px/)
  assert.match(pdfSwatchDot, /height:\s*14px/)

  const pdfOutlineToggle = extractBlock(readerInspectorCss, ".pdf-outline-toggle {")
  assert.match(pdfOutlineToggle, /min-width:\s*var\(--target-min,\s*24px\)/)
  assert.match(pdfOutlineToggle, /min-height:\s*var\(--target-min,\s*24px\)/)
})

test("Radix Theme uses 100% scaling and ghost buttons + custom controls enforce --target-min", () => {
  assert.match(mainTsx, /<Theme[\s\S]*scaling="100%"/, "AppTheme must configure <Theme scaling=\"100%\">")

  const ghostIconBtn = extractBlock(radixThemeCss, ".radix-themes .rt-IconButton.rt-variant-ghost {")
  assert.match(ghostIconBtn, /min-width:\s*var\(--target-min\)/)
  assert.match(ghostIconBtn, /min-height:\s*var\(--target-min\)/)

  const ghostBtn = extractBlock(radixThemeCss, ".radix-themes .rt-Button.rt-variant-ghost {")
  assert.match(ghostBtn, /min-width:\s*var\(--target-min\)/)
  assert.match(ghostBtn, /min-height:\s*var\(--target-min\)/)

  const codeCopy = extractBlock(markdownCss, ".md .code-copy {")
  assert.match(codeCopy, /min-width:\s*var\(--target-min\)/)
  assert.match(codeCopy, /min-height:\s*var\(--target-min\)/)

  const mathCopy = extractBlock(markdownCss, ".md .math-copy {")
  assert.match(mathCopy, /min-width:\s*var\(--target-min\)/)
  assert.match(mathCopy, /min-height:\s*var\(--target-min\)/)

  const notionCopy = extractBlock(notionNoteCss, ".notion-workspace .notion-copy-btn {")
  assert.match(notionCopy, /min-width:\s*var\(--target-min\)/)
  assert.match(notionCopy, /min-height:\s*var\(--target-min\)/)

  const switchBtn = extractBlock(settingsCss, ".s-switch {")
  assert.match(switchBtn, /min-width:\s*var\(--target-min\)/)
  assert.match(switchBtn, /min-height:\s*var\(--target-min\)/)

  const paneResizer = extractBlock(stylesCss, "\n.pane-resizer {")
  assert.match(paneResizer, /min-width:\s*var\(--target-min\)/)
  assert.match(paneResizer, /min-height:\s*var\(--target-min\)/)

  const digestSelectBox = extractBlock(stylesCss, ".digest-select-box {")
  assert.match(digestSelectBox, /min-width:\s*var\(--target-min\)/)
  assert.match(digestSelectBox, /min-height:\s*var\(--target-min\)/)

  const tagBtn = extractBlock(stylesCss, "button.tag {")
  assert.match(tagBtn, /min-width:\s*var\(--target-min\)/)
  assert.match(tagBtn, /min-height:\s*var\(--target-min\)/)
})
