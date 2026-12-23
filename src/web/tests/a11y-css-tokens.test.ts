import test from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { resolve } from "node:path"

const WEB_SRC = resolve(import.meta.dirname, "../src")
const stylesCss = readFileSync(resolve(WEB_SRC, "styles.css"), "utf8")
const notionNoteCss = readFileSync(resolve(WEB_SRC, "components/notion-note.css"), "utf8")
const liveMarkdownCss = readFileSync(resolve(WEB_SRC, "components/live-markdown.css"), "utf8")
const editingCss = readFileSync(resolve(WEB_SRC, "components/editing.css"), "utf8")
const annotationsCss = readFileSync(resolve(WEB_SRC, "components/annotations.css"), "utf8")
const readerInspectorCss = readFileSync(resolve(WEB_SRC, "components/reader-inspector.css"), "utf8")
const settingsCss = readFileSync(resolve(WEB_SRC, "components/settings/settings.css"), "utf8")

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

function contrastRatioRgb(fg: Rgb, bg: Rgb): number {
  const l1 = relativeLuminance(fg)
  const l2 = relativeLuminance(bg)
  return (Math.max(l1, l2) + 0.05) / (Math.min(l1, l2) + 0.05)
}

function contrastRatio(fgRaw: string, bgHex: string): number {
  const bg = parseColor(bgHex, [0, 0, 0])
  const fg = parseColor(fgRaw, bg)
  return contrastRatioRgb(fg, bg)
}

function hslToRgb(hDeg: number, sPct: number, lPct: number): Rgb {
  const h = (((hDeg % 360) + 360) % 360) / 360
  const s = sPct / 100
  const l = lPct / 100
  if (s === 0) {
    const v = Math.round(l * 255)
    return [v, v, v]
  }
  const q = l < 0.5 ? l * (1 + s) : l + s - l * s
  const p = 2 * l - q
  const hue2rgb = (t: number) => {
    let tt = t
    if (tt < 0) tt += 1
    if (tt > 1) tt -= 1
    if (tt < 1 / 6) return p + (q - p) * 6 * tt
    if (tt < 1 / 2) return q
    if (tt < 2 / 3) return p + (q - p) * (2 / 3 - tt) * 6
    return p
  }
  return [
    Math.round(hue2rgb(h + 1 / 3) * 255),
    Math.round(hue2rgb(h) * 255),
    Math.round(hue2rgb(h - 1 / 3) * 255),
  ]
}

function parsePercent(raw: string): number {
  const match = raw.trim().match(/^([\d.]+)%$/)
  assert.ok(match, `Expected percentage value, got ${raw}`)
  return Number(match[1])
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

function getVarWithFallback(block: string, fallbackBlock: string, name: string): string {
  const re = new RegExp(`${name}\\s*:\\s*([^;]+);`)
  const match = block.match(re) ?? fallbackBlock.match(re)
  assert.ok(match, `Expected CSS variable ${name} in block or fallback`)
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
    getVar(lightRoot, "--raised"),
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

  for (const token of ["--focus-ring", "--star", "--control-border"]) {
    const val = getVar(lightRoot, token)
    for (const surface of lightSurfaces) {
      const ratio = contrastRatio(val, surface)
      assert.ok(
        ratio >= 3.0,
        `Light ${token} (${val}) on ${surface} should be >= 3.0:1, got ${ratio.toFixed(2)}:1`,
      )
    }
  }

  const lightDangerRatio = contrastRatio(
    getVar(lightRoot, "--on-danger"),
    getVar(lightRoot, "--danger"),
  )
  assert.ok(
    lightDangerRatio >= 4.5,
    `Light --on-danger on --danger should be >= 4.5:1, got ${lightDangerRatio.toFixed(2)}:1`,
  )

  const lightOnAccent = getVar(lightRoot, "--on-accent")
  for (const trackToken of ["--control-border", "--accent"]) {
    const track = getVar(lightRoot, trackToken)
    const ratio = contrastRatio(lightOnAccent, track)
    assert.ok(
      ratio >= 4.5,
      `Light --on-accent (${lightOnAccent}) on ${trackToken} (${track}) should be >= 4.5:1, got ${ratio.toFixed(2)}:1`,
    )
  }

  const darkSurfaces = [
    getVar(darkRoot, "--reader"),
    getVar(darkRoot, "--list"),
    getVar(darkRoot, "--window"),
    getVar(darkRoot, "--raised"),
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

  for (const token of ["--focus-ring", "--star", "--control-border"]) {
    const val = getVar(darkRoot, token)
    for (const surface of darkSurfaces) {
      const ratio = contrastRatio(val, surface)
      assert.ok(
        ratio >= 3.0,
        `Dark ${token} (${val}) on ${surface} should be >= 3.0:1, got ${ratio.toFixed(2)}:1`,
      )
    }
  }

  const darkDangerRatio = contrastRatio(
    getVarWithFallback(darkRoot, lightRoot, "--on-danger"),
    getVar(darkRoot, "--danger"),
  )
  assert.ok(
    darkDangerRatio >= 4.5,
    `Dark --on-danger on --danger should be >= 4.5:1, got ${darkDangerRatio.toFixed(2)}:1`,
  )

  const darkOnAccent = getVar(darkRoot, "--on-accent")
  for (const trackToken of ["--control-border", "--accent"]) {
    const track = getVar(darkRoot, trackToken)
    const ratio = contrastRatio(darkOnAccent, track)
    assert.ok(
      ratio >= 4.5,
      `Dark --on-accent (${darkOnAccent}) on ${trackToken} (${track}) should be >= 4.5:1, got ${ratio.toFixed(2)}:1`,
    )
  }
})

test("all 360 dynamic HSL tag hues meet WCAG 2.2 AA 4.5:1 text contrast in light and dark themes", () => {
  const tokensCss = readFileSync(resolve(WEB_SRC, "tokens.css"), "utf8")
  const lightRoot = extractBlock(tokensCss, ":root {")
  const darkMedia = extractBlock(tokensCss, "@media (prefers-color-scheme: dark)")
  const darkRoot = extractBlock(darkMedia, ":root {")

  const themes = [
    { name: "light", block: lightRoot },
    { name: "dark", block: darkRoot },
  ]
  for (const { name, block } of themes) {
    const tagL = parsePercent(getVar(block, "--tag-l"))
    const tagBgL = parsePercent(getVar(block, "--tag-bg-l"))
    const tagS = parsePercent(getVar(block, "--tag-s"))
    for (let hue = 0; hue < 360; hue++) {
      const fg = hslToRgb(hue, tagS, tagL)
      const bg = hslToRgb(hue, tagS, tagBgL)
      const ratio = contrastRatioRgb(fg, bg)
      assert.ok(
        ratio >= 4.5,
        `${name} tag at hue ${hue} (s=${tagS}%, l=${tagL}% on bg l=${tagBgL}%) should be >= 4.5:1, got ${ratio.toFixed(2)}:1`,
      )
    }
  }

  const tagFilterCount = extractBlock(stylesCss, ".tag-filter-count {")
  assert.doesNotMatch(tagFilterCount, /\bopacity\s*:/)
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

  const settingsInputFocus = extractBlock(settingsCss, ".s-input:focus {")
  assert.doesNotMatch(settingsInputFocus, /outline:\s*(none|0)/)
  assert.match(settingsInputFocus, /outline:\s*2px solid var\(--focus-ring\)/)
  assert.match(settingsInputFocus, /outline-offset:\s*2px/)
  assert.match(settingsInputFocus, /box-shadow:\s*0 0 0 2px var\(--raised\)/)
})

test("unchecked switches and selection checkboxes use high-contrast --control-border", () => {
  const settingsSwitch = extractBlock(settingsCss, ".s-switch {")
  assert.match(settingsSwitch, /background:\s*var\(--control-border\)/)
  assert.doesNotMatch(settingsSwitch, /var\(--hairline-strong\)/)

  const settingsSwitchKnob = extractBlock(settingsCss, ".s-switch-knob {")
  assert.match(settingsSwitchKnob, /background:\s*var\(--on-accent\)/)

  const digestSelectBox = extractBlock(stylesCss, ".digest-select-box {")
  assert.match(digestSelectBox, /border:\s*1px solid var\(--control-border\)/)
  assert.doesNotMatch(digestSelectBox, /var\(--hairline-strong\)/)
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
