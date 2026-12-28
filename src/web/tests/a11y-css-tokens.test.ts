import test from "node:test"
import assert from "node:assert/strict"
import { readdirSync, readFileSync } from "node:fs"
import { join, relative, resolve } from "node:path"

const WEB_SRC = resolve(import.meta.dirname, "../src")
const mainTsx = readFileSync(resolve(WEB_SRC, "main.tsx"), "utf8")
const radixThemeCss = readFileSync(resolve(WEB_SRC, "ui/radix-theme.css"), "utf8")
const stylesCss = readFileSync(resolve(WEB_SRC, "styles.css"), "utf8")
const markdownCss = readFileSync(resolve(WEB_SRC, "markdown/markdown.css"), "utf8")
const notionNoteCss = readFileSync(resolve(WEB_SRC, "components/notion-note.css"), "utf8")
const settingsCss = readFileSync(resolve(WEB_SRC, "components/settings/settings.css"), "utf8")
const liveMarkdownCss = readFileSync(resolve(WEB_SRC, "components/live-markdown.css"), "utf8")
const editingCss = readFileSync(resolve(WEB_SRC, "components/editing.css"), "utf8")
const menusModalsCss = readFileSync(resolve(WEB_SRC, "components/menus-modals.css"), "utf8")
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

function hslToRgb(h: number, sPct: number, lPct: number): Rgb {
  const s = sPct / 100
  const l = lPct / 100
  const c = (1 - Math.abs(2 * l - 1)) * s
  const x = c * (1 - Math.abs(((h / 60) % 2) - 1))
  const m = l - c / 2
  let r = 0
  let g = 0
  let b = 0
  if (h < 60) [r, g, b] = [c, x, 0]
  else if (h < 120) [r, g, b] = [x, c, 0]
  else if (h < 180) [r, g, b] = [0, c, x]
  else if (h < 240) [r, g, b] = [0, x, c]
  else if (h < 300) [r, g, b] = [x, 0, c]
  else [r, g, b] = [c, 0, x]
  return [Math.round((r + m) * 255), Math.round((g + m) * 255), Math.round((b + m) * 255)]
}

function blendRgb(fg: Rgb, bg: Rgb, alpha: number): Rgb {
  return [
    Math.round(fg[0] * alpha + bg[0] * (1 - alpha)),
    Math.round(fg[1] * alpha + bg[1] * (1 - alpha)),
    Math.round(fg[2] * alpha + bg[2] * (1 - alpha)),
  ]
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

function getVarOrFallback(primaryBlock: string, fallbackBlock: string, name: string): string {
  const re = new RegExp(`${name}\\s*:\\s*([^;]+);`)
  const primary = primaryBlock.match(re)
  if (primary) return primary[1].trim()
  return getVar(fallbackBlock, name)
}

function parsePct(raw: string): number {
  const match = raw.trim().match(/^([\d.]+)%$/)
  assert.ok(match, `Expected percentage value, got ${raw}`)
  return Number(match[1])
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

  const lightOnDanger = getVar(lightRoot, "--on-danger")
  const lightDanger = getVar(lightRoot, "--danger")
  const lightDangerRatio = contrastRatio(lightOnDanger, lightDanger)
  assert.ok(
    lightDangerRatio >= 4.5,
    `Light --on-danger (${lightOnDanger}) on --danger (${lightDanger}) should be >= 4.5:1, got ${lightDangerRatio.toFixed(2)}:1`,
  )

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

  const lightControlBorder = getVar(lightRoot, "--control-border")
  const lightWell = getVar(lightRoot, "--well")
  for (const surface of lightSurfaces) {
    const surfaceRgb = parseColor(surface, [0, 0, 0])
    const wellRgb = parseColor(lightWell, surfaceRgb)
    const borderRgb = parseColor(lightControlBorder, wellRgb)
    const ratio = contrastRatioRgb(borderRgb, wellRgb)
    assert.ok(
      ratio >= 3.0,
      `Light --control-border (${lightControlBorder}) against --well (${lightWell}) on ${surface} should be >= 3.0:1, got ${ratio.toFixed(2)}:1`,
    )
  }

  const lightOnAccent = getVar(lightRoot, "--on-accent")
  for (const trackToken of ["--control-border", "--accent"]) {
    const track = getVar(lightRoot, trackToken)
    const ratio = contrastRatio(lightOnAccent, track)
    assert.ok(
      ratio >= 4.5,
      `Light --on-accent (${lightOnAccent}) on ${trackToken} (${track}) should be >= 4.5:1, got ${ratio.toFixed(2)}:1`,
    )
  }

  const lightStatusBound = getVar(lightRoot, "--status-bound")
  const lightWindowRgb = parseColor(getVar(lightRoot, "--window"), [0, 0, 0])
  const lightSidebarRgb = parseColor(getVar(lightRoot, "--sidebar"), lightWindowRgb)
  const lightHoverRgb = parseColor(getVar(lightRoot, "--hover"), lightSidebarRgb)
  const lightSelectedNavRgb = parseColor(getVar(lightRoot, "--selected-nav"), lightSidebarRgb)
  for (const [label, bgRgb] of [
    ["--window", lightWindowRgb],
    ["--sidebar", lightSidebarRgb],
    [":hover", lightHoverRgb],
    [".selected", lightSelectedNavRgb],
  ] as const) {
    const fgRgb = parseColor(lightStatusBound, bgRgb)
    const ratio = contrastRatioRgb(fgRgb, bgRgb)
    assert.ok(
      ratio >= 3.0,
      `Light --status-bound (${lightStatusBound}) on ${label} should be >= 3.0:1, got ${ratio.toFixed(2)}:1`,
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

  const darkOnDanger = getVarOrFallback(darkRoot, lightRoot, "--on-danger")
  const darkDanger = getVar(darkRoot, "--danger")
  const darkDangerRatio = contrastRatio(darkOnDanger, darkDanger)
  assert.ok(
    darkDangerRatio >= 4.5,
    `Dark --on-danger (${darkOnDanger}) on --danger (${darkDanger}) should be >= 4.5:1, got ${darkDangerRatio.toFixed(2)}:1`,
  )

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

  const darkControlBorder = getVar(darkRoot, "--control-border")
  const darkWell = getVar(darkRoot, "--well")
  for (const surface of darkSurfaces) {
    const surfaceRgb = parseColor(surface, [0, 0, 0])
    const wellRgb = parseColor(darkWell, surfaceRgb)
    const borderRgb = parseColor(darkControlBorder, wellRgb)
    const ratio = contrastRatioRgb(borderRgb, wellRgb)
    assert.ok(
      ratio >= 3.0,
      `Dark --control-border (${darkControlBorder}) against --well (${darkWell}) on ${surface} should be >= 3.0:1, got ${ratio.toFixed(2)}:1`,
    )
  }

  const darkOnAccent = getVar(darkRoot, "--on-accent")
  for (const trackToken of ["--control-border", "--accent"]) {
    const track = getVar(darkRoot, trackToken)
    const ratio = contrastRatio(darkOnAccent, track)
    assert.ok(
      ratio >= 4.5,
      `Dark --on-accent (${darkOnAccent}) on ${trackToken} (${track}) should be >= 4.5:1, got ${ratio.toFixed(2)}:1`,
    )
  }

  const darkStatusBound = getVarOrFallback(darkRoot, lightRoot, "--status-bound")
  const darkWindowRgb = parseColor(getVar(darkRoot, "--window"), [0, 0, 0])
  const darkSidebarRgb = parseColor(getVar(darkRoot, "--sidebar"), darkWindowRgb)
  const darkHoverRgb = parseColor(getVar(darkRoot, "--hover"), darkSidebarRgb)
  const darkSelectedNavRgb = parseColor(getVar(darkRoot, "--selected-nav"), darkSidebarRgb)
  for (const [label, bgRgb] of [
    ["--window", darkWindowRgb],
    ["--sidebar", darkSidebarRgb],
    [":hover", darkHoverRgb],
    [".selected", darkSelectedNavRgb],
  ] as const) {
    const fgRgb = parseColor(darkStatusBound, bgRgb)
    const ratio = contrastRatioRgb(fgRgb, bgRgb)
    assert.ok(
      ratio >= 3.0,
      `Dark --status-bound (${darkStatusBound}) on ${label} should be >= 3.0:1, got ${ratio.toFixed(2)}:1`,
    )
  }

  for (const theme of [
    { name: "Light", block: lightRoot },
    { name: "Dark", block: darkRoot },
  ] as const) {
    const windowRgb = parseColor(getVar(theme.block, "--window"), [0, 0, 0])
    const sidebarRgb = parseColor(getVar(theme.block, "--sidebar"), windowRgb)
    const listRgb = parseColor(getVar(theme.block, "--list"), [0, 0, 0])
    const readerRgb = parseColor(getVar(theme.block, "--reader"), [0, 0, 0])
    const raisedRgb = parseColor(getVar(theme.block, "--raised"), [0, 0, 0])
    const raisedStrongRgb = parseColor(getVar(theme.block, "--raised-strong"), [0, 0, 0])
    const hoverOverSidebarRgb = parseColor(getVar(theme.block, "--hover"), sidebarRgb)
    const selectedNavOverSidebarRgb = parseColor(getVar(theme.block, "--selected-nav"), sidebarRgb)
    const accentSoftRaw = getVar(theme.block, "--accent-soft")
    const accentSoftOverListRgb = parseColor(accentSoftRaw, listRgb)
    const accentSoftOverSidebarRgb = parseColor(accentSoftRaw, sidebarRgb)

    const accentRingRaw = getVar(theme.block, "--accent-ring")
    for (const [label, bgRgb] of [
      ["--reader", readerRgb],
      ["--list", listRgb],
      ["--window", windowRgb],
      ["--raised", raisedRgb],
      ["--raised-strong", raisedStrongRgb],
      ["--sidebar", sidebarRgb],
      ["--accent-soft on --list", accentSoftOverListRgb],
      ["--accent-soft on --sidebar", accentSoftOverSidebarRgb],
    ] as const) {
      const ringRgb = parseColor(accentRingRaw, bgRgb)
      const ratio = contrastRatioRgb(ringRgb, bgRgb)
      assert.ok(
        ratio >= 3.0,
        `${theme.name} --accent-ring (${accentRingRaw}) on ${label} should be >= 3.0:1, got ${ratio.toFixed(2)}:1`,
      )
    }

    const accentRgb = parseColor(getVar(theme.block, "--accent"), [0, 0, 0])
    const accentTextStrongRaw = getVar(theme.block, "--accent-text-strong")
    for (const [label, baseRgb] of [
      ["resting --sidebar", sidebarRgb],
      ["hovered --hover on --sidebar", hoverOverSidebarRgb],
    ] as const) {
      const avatarBgRgb = blendRgb(accentRgb, baseRgb, 0.18)
      const avatarFgRgb = parseColor(accentTextStrongRaw, avatarBgRgb)
      const ratio = contrastRatioRgb(avatarFgRgb, avatarBgRgb)
      assert.ok(
        ratio >= 4.5,
        `${theme.name} --accent-text-strong (${accentTextStrongRaw}) on 18% --accent over ${label} should be >= 4.5:1, got ${ratio.toFixed(2)}:1`,
      )
    }

    const warnTextStrongRaw = getVar(theme.block, "--warn-text-strong")
    for (const [label, bgRgb] of [
      ["--selected-nav on --sidebar", selectedNavOverSidebarRgb],
      ["resting --sidebar", sidebarRgb],
    ] as const) {
      const warnFgRgb = parseColor(warnTextStrongRaw, bgRgb)
      const ratio = contrastRatioRgb(warnFgRgb, bgRgb)
      assert.ok(
        ratio >= 4.5,
        `${theme.name} --warn-text-strong (${warnTextStrongRaw}) on ${label} should be >= 4.5:1, got ${ratio.toFixed(2)}:1`,
      )
    }
  }

  const signedInAvatar = extractBlock(stylesCss, ".sidebar-account.signed-in .sidebar-account-avatar {")
  assert.match(signedInAvatar, /color:\s*var\(--accent-text-strong\)/)

  const navCountWarn = extractBlock(stylesCss, ".nav-count.warn {")
  assert.match(navCountWarn, /color:\s*var\(--warn-text-strong\)/)

  const deskPillActive = extractBlock(stylesCss, ".desk-pill-btn.active {")
  assert.match(deskPillActive, /box-shadow:\s*inset 0 0 0 1px var\(--accent-ring\)/)

  const notesPillActive = extractBlock(notionNoteCss, ".notion-workspace .notes-pill.special.active {")
  assert.match(notesPillActive, /box-shadow:\s*inset 0 0 0 1px var\(--accent-ring\)/)
})

test("all 360 dynamic --tag-hue values meet 4.5:1 contrast in light and dark themes", () => {
  const tokensCss = readFileSync(resolve(WEB_SRC, "tokens.css"), "utf8")
  const lightRoot = extractBlock(tokensCss, ":root {")
  const darkMedia = extractBlock(tokensCss, "@media (prefers-color-scheme: dark)")
  const darkRoot = extractBlock(darkMedia, ":root {")

  const themes = [
    { name: "Light", block: lightRoot },
    { name: "Dark", block: darkRoot },
  ]
  for (const theme of themes) {
    const s = parsePct(getVar(theme.block, "--tag-s"))
    const l = parsePct(getVar(theme.block, "--tag-l"))
    const bgL = parsePct(getVar(theme.block, "--tag-bg-l"))
    for (let hue = 0; hue < 360; hue++) {
      const fg = hslToRgb(hue, s, l)
      const bg = hslToRgb(hue, s, bgL)
      const ratio = contrastRatioRgb(fg, bg)
      assert.ok(
        ratio >= 4.5,
        `${theme.name} tag hue ${hue} (hsl(${hue} ${s}% ${l}%) on ${bgL}%) should be >= 4.5:1, got ${ratio.toFixed(2)}:1`,
      )
    }
  }

  const tagFilterCount = extractBlock(stylesCss, ".tag-filter-count {")
  assert.doesNotMatch(tagFilterCount, /\bopacity\s*:/, ".tag-filter-count must not fade text with opacity")
})

test("unchecked switches and selection checkboxes use --control-border and high-contrast knob", () => {
  const switchTrack = extractBlock(settingsCss, ".s-switch {")
  assert.match(switchTrack, /background:\s*var\(--control-border\)/)
  assert.doesNotMatch(switchTrack, /var\(--hairline-strong\)/)

  const switchKnob = extractBlock(settingsCss, ".s-switch-knob {")
  assert.match(switchKnob, /background:\s*var\(--on-accent\)/)

  const selectBox = extractBlock(stylesCss, ".digest-select-box::before {")
  assert.match(selectBox, /border:\s*1px solid var\(--control-border\)/)
  assert.doesNotMatch(selectBox, /var\(--hairline-strong\)/)
})

test("shared control boundary tokens and all 8 form/toolbar selectors enforce WCAG 2.2 SC 1.4.11", () => {
  const tokensCss = readFileSync(resolve(WEB_SRC, "tokens.css"), "utf8")
  const lightRoot = extractBlock(tokensCss, ":root {")
  assert.equal(getVar(lightRoot, "--control-outline"), "inset 0 0 0 1px var(--control-border)")
  assert.equal(getVar(lightRoot, "--control-surface"), "var(--well)")

  const forcedColors = extractBlock(stylesCss, "@media (forced-colors: active)")
  assert.match(forcedColors, /border-color:\s*(ButtonBorder|CanvasText)/)
  for (const selector of [
    ".modal-input",
    ".modal-select",
    ".modal-textarea",
    ".modal-example-chip",
    ".modal-btn.secondary",
    ".s-input",
    ".tag-search",
    ".desk-search",
    ".desk-pill-btn",
    ".edit-field",
  ]) {
    assert.ok(
      forcedColors.includes(selector),
      `@media (forced-colors: active) should include ${selector}`,
    )
  }

  const auditedControls: Array<{ name: string; css: string; marker: string }> = [
    { name: ".modal-input/.modal-select/.modal-textarea", css: menusModalsCss, marker: ".modal-input,\n.modal-select,\n.modal-textarea {" },
    { name: ".modal-example-chip", css: menusModalsCss, marker: ".modal-example-chip {" },
    { name: ".modal-btn.secondary", css: menusModalsCss, marker: ".modal-btn.secondary {" },
    { name: ".s-input", css: settingsCss, marker: ".s-input {" },
    { name: ".tag-search", css: stylesCss, marker: "\n.tag-search {" },
    { name: ".desk-search", css: stylesCss, marker: "\n.desk-search {" },
    { name: ".desk-pill-btn", css: stylesCss, marker: "\n.desk-pill-btn {" },
    { name: ".edit-field", css: editingCss, marker: ".edit-field {" },
  ]

  for (const control of auditedControls) {
    const block = extractBlock(control.css, control.marker)
    assert.match(
      block,
      /var\(--control-(?:border|outline)\)/,
      `${control.name} must use --control-border or --control-outline`,
    )
    assert.doesNotMatch(
      block,
      /var\(--hairline(?:-strong)?\)/,
      `${control.name} must not use --hairline or --hairline-strong`,
    )
    assert.match(
      block,
      /border:\s*1px solid (?:transparent|var\(--control-border\))/,
      `${control.name} must preserve a 1px border for forced-colors compatibility`,
    )
  }

  const modalInputFocus = extractBlock(menusModalsCss, ".modal-input:focus,\n.modal-select:focus,\n.modal-textarea:focus {")
  assert.doesNotMatch(modalInputFocus, /outline:\s*(none|0)/)
  assert.match(modalInputFocus, /outline:\s*2px solid var\(--focus-ring\)/)

  const tagSearchFocus = extractBlock(stylesCss, ".tag-search:focus-within {")
  assert.match(tagSearchFocus, /var\(--focus-ring\)/)

  const deskSearchFocus = extractBlock(stylesCss, ".desk-search:focus-within {")
  assert.match(deskSearchFocus, /var\(--focus-ring\)/)

  const editFieldFocus = extractBlock(editingCss, ".edit-field:focus {")
  assert.doesNotMatch(editFieldFocus, /outline:\s*(none|0)/)
  assert.match(editFieldFocus, /outline:\s*2px solid var\(--focus-ring\)/)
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

  const copyFieldCodeFocus = extractBlock(settingsCss, ".s-copy-field code:focus-visible {")
  assert.match(copyFieldCodeFocus, /outline:\s*2px solid var\(--focus-ring\)/)
  assert.match(copyFieldCodeFocus, /outline-offset:\s*2px/)
  assert.match(copyFieldCodeFocus, /box-shadow:\s*inset 0 0 0 0\.5px var\(--hairline\),\s*0 0 0 2px var\(--reader\)/)

  const settingsInputFocus = extractBlock(settingsCss, ".s-input:focus {")
  assert.doesNotMatch(settingsInputFocus, /outline:\s*(none|0)/)
  assert.match(settingsInputFocus, /outline:\s*2px solid var\(--focus-ring\)/)
  assert.match(settingsInputFocus, /outline-offset:\s*2px/)
  assert.match(settingsInputFocus, /box-shadow:\s*0 0 0 2px var\(--raised\)/)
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
  const pdfSwatchHover = extractBlock(annotationsCss, ".pdf-js-swatch:hover {")
  assert.match(pdfSwatchHover, /background:\s*var\(--hover\)/)
  const pdfSwatchDot = extractBlock(annotationsCss, ".pdf-js-swatch-dot {")
  assert.match(pdfSwatchDot, /width:\s*14px/)
  assert.match(pdfSwatchDot, /height:\s*14px/)
  assert.match(pdfSwatchDot, /border:\s*1\.5px solid var\(--control-border\)/)

  const pdfOutlineToggle = extractBlock(readerInspectorCss, ".pdf-outline-toggle {")
  assert.match(pdfOutlineToggle, /min-width:\s*var\(--target-min,\s*24px\)/)
  assert.match(pdfOutlineToggle, /min-height:\s*var\(--target-min,\s*24px\)/)

  const cmScroller = extractBlock(liveMarkdownCss, ".lm-editor-host .cm-scroller {")
  assert.match(cmScroller, /line-height:\s*inherit/)

  const cmChecklistLine = extractBlock(liveMarkdownCss, ".lm-editor-host .cm-line:has(.cm-md-checkbox) {")
  assert.match(cmChecklistLine, /min-height:\s*var\(--target-min,\s*24px\)/)

  const cmCheckbox = extractBlock(liveMarkdownCss, ".lm-editor-host .cm-md-checkbox {")
  assert.match(cmCheckbox, /min-width:\s*var\(--target-min,\s*24px\)/)
  assert.match(cmCheckbox, /min-height:\s*var\(--target-min,\s*24px\)/)
  assert.match(cmCheckbox, /width:\s*var\(--target-min,\s*24px\)/)
  assert.match(cmCheckbox, /height:\s*var\(--target-min,\s*24px\)/)
  assert.match(cmCheckbox, /appearance:\s*none/)

  const cmCheckboxVisual = extractBlock(liveMarkdownCss, ".lm-editor-host .cm-md-checkbox::before {")
  assert.match(cmCheckboxVisual, /width:\s*14px/)
  assert.match(cmCheckboxVisual, /height:\s*14px/)

  const cmCheckboxFocus = extractBlock(liveMarkdownCss, ".lm-editor-host .cm-md-checkbox:focus-visible {")
  assert.doesNotMatch(cmCheckboxFocus, /outline:\s*(none|0)/)
  assert.match(cmCheckboxFocus, /outline:\s*2px solid var\(--focus-ring\)/)

  const cmForced = extractBlock(liveMarkdownCss, "@media (forced-colors: active)")
  assert.match(cmForced, /\.lm-editor-host \.cm-md-checkbox::before/)
  assert.match(cmForced, /background:\s*Canvas/)
  assert.match(cmForced, /border-color:\s*ButtonText/)
  assert.match(cmForced, /background:\s*Highlight/)
  assert.match(cmForced, /border-color:\s*HighlightText/)
  assert.match(cmForced, /outline:\s*2px solid Highlight/)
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
  assert.match(paneResizer, /touch-action:\s*none/)

  const deskInspectorResizer = extractBlock(stylesCss, "\n.desk-inspector-resizer {")
  assert.match(deskInspectorResizer, /min-width:\s*var\(--target-min\)/)
  assert.match(deskInspectorResizer, /min-height:\s*var\(--target-min\)/)
  assert.match(deskInspectorResizer, /touch-action:\s*none/)

  const companionResizer = extractBlock(stylesCss, "\n.companion-resizer {")
  assert.match(companionResizer, /touch-action:\s*none/)

  const paneResizerPopoverBtn = extractBlock(stylesCss, "\n.pr-pop button {")
  assert.match(paneResizerPopoverBtn, /min-width:\s*var\(--target-min\)/)
  assert.match(paneResizerPopoverBtn, /min-height:\s*var\(--target-min\)/)

  const digestSelectBox = extractBlock(stylesCss, ".digest-select-box {")
  assert.match(digestSelectBox, /min-width:\s*var\(--target-min\)/)
  assert.match(digestSelectBox, /min-height:\s*var\(--target-min\)/)

  const tagBtn = extractBlock(stylesCss, "button.tag {")
  assert.match(tagBtn, /min-width:\s*var\(--target-min\)/)
  assert.match(tagBtn, /min-height:\s*var\(--target-min\)/)
})

test("portaled .notion-outline-popover styles are unscoped from .notion-workspace and free of absolute positioning", () => {
  const notionHeader = extractBlock(notionNoteCss, ".notion-workspace .notion-header {")
  assert.match(notionHeader, /overflow:\s*hidden/, ".notion-header must preserve overflow: hidden for pill scrolling")

  const outlinePopover = extractBlock(notionNoteCss, "\n.notion-outline-popover {")
  assert.doesNotMatch(outlinePopover, /position:\s*absolute/)
  assert.doesNotMatch(outlinePopover, /(^|\n)\s*top\s*:/)
  assert.doesNotMatch(outlinePopover, /(^|\n)\s*right\s*:/)

  for (const forbidden of [
    ".notion-workspace .notion-outline-popover",
    ".notion-workspace .notion-outline-list",
    ".notion-workspace .notion-outline-item",
    ".notion-workspace .notion-popover-head",
    ".notion-workspace .notion-popover-kbd",
    ".notion-workspace .notion-popover {",
    ".notion-workspace .notion-popover-list",
    ".notion-workspace .notion-popover-item",
    ".notion-workspace .notion-popover-badge",
  ]) {
    assert.equal(
      notionNoteCss.includes(forbidden),
      false,
      `Expected ${forbidden} to be unscoped so portaled popovers render properly`,
    )
  }

  const notionPopover = extractBlock(notionNoteCss, "\n.notion-popover {")
  assert.doesNotMatch(notionPopover, /position:\s*absolute/)
  assert.doesNotMatch(notionPopover, /(^|\n)\s*left\s*:/)
  assert.doesNotMatch(notionPopover, /(^|\n)\s*right\s*:/)
  assert.doesNotMatch(notionPopover, /(^|\n)\s*bottom\s*:/)

  const annotationsCss = readFileSync(resolve(WEB_SRC, "components", "annotations.css"), "utf8")
  const highlightBar = extractBlock(annotationsCss, "\n.pdf-js-highlight-bar {")
  assert.doesNotMatch(highlightBar, /position:\s*absolute/)
  assert.doesNotMatch(highlightBar, /(^|\n)\s*top\s*:/)
  assert.doesNotMatch(highlightBar, /(^|\n)\s*left\s*:/)
  assert.doesNotMatch(highlightBar, /transform\s*:/)
})

test("tokens.css, styles.css, and component stylesheets enforce forced-colors surface borders with system colors", () => {
  const tokensCss = readFileSync(resolve(WEB_SRC, "tokens.css"), "utf8")
  const lightRoot = extractBlock(tokensCss, ":root {")
  assert.equal(getVar(lightRoot, "--surface-border"), "transparent")

  const tokensForced = extractBlock(tokensCss, "@media (forced-colors: active)")
  assert.match(tokensForced, /--focus-ring:\s*Highlight/)
  assert.match(tokensForced, /--control-border:\s*ButtonText/)
  assert.match(tokensForced, /--surface-border:\s*CanvasText/)
  assert.match(tokensForced, /--accent-ring:\s*Highlight/)
  assert.match(tokensForced, /--accent-text-strong:\s*Highlight/)
  assert.match(tokensForced, /--warn-text-strong:\s*CanvasText/)
  assert.match(tokensForced, /--status-bound:\s*Highlight/)
  assert.match(tokensForced, /CanvasText/)

  const floatingSurfaces: Array<{ name: string; css: string; marker: string }> = [
    { name: ".modal-window", css: menusModalsCss, marker: ".modal-window {" },
    { name: ".settings-window", css: settingsCss, marker: ".settings-window {" },
    { name: ".conflicts-modal", css: stylesCss, marker: ".conflicts-modal {" },
    { name: ".edit-pop", css: editingCss, marker: ".edit-pop {" },
    { name: ".edit-toast", css: editingCss, marker: ".edit-toast {" },
  ]
  for (const surface of floatingSurfaces) {
    const block = extractBlock(surface.css, surface.marker)
    assert.match(
      block,
      /border:\s*1px solid var\(--surface-border\)/,
      `${surface.name} must declare border: 1px solid var(--surface-border)`,
    )
  }

  const stylesForced = extractBlock(stylesCss, "@media (forced-colors: active)")
  assert.match(stylesForced, /:focus-visible/)
  assert.match(stylesForced, /Highlight/)
  assert.match(stylesForced, /CanvasText/)
  assert.match(stylesForced, /ButtonText/)
  assert.match(stylesForced, /\.tag-popover/)
  assert.match(stylesForced, /\.ctx-menu/)
  assert.match(stylesForced, /\.ingest-drawer/)
  assert.match(stylesForced, /\.wiki-hover-card/)

  const drawerForcedBlock = extractBlock(stylesForced, ".desk-inspector.is-drawer,\n  .companion-pane.is-drawer {")
  assert.match(drawerForcedBlock, /border-left:\s*1px solid CanvasText/)

  const bibDotForced = extractBlock(stylesForced, ".bib-bound-dot {")
  assert.match(bibDotForced, /background:\s*Highlight/)
  assert.match(bibDotForced, /border:\s*1px solid CanvasText/)
  assert.match(bibDotForced, /box-shadow:\s*none/)

  for (const deadSelector of [
    /\.control-field(?![a-zA-Z0-9_-])/,
    /\.control-search(?![a-zA-Z0-9_-])/,
    /\.control-button(?![a-zA-Z0-9_-])/,
    /\.modal(?![a-zA-Z0-9_-])/,
    /\.palette(?![a-zA-Z0-9_-])/,
  ]) {
    assert.doesNotMatch(
      stylesCss,
      deadSelector,
      `styles.css must not reference unused selector ${deadSelector}`,
    )
  }

  const notionForced = extractBlock(notionNoteCss, "@media (forced-colors: active)")
  assert.match(notionForced, /\.notion-outline-popover/)
  assert.match(notionForced, /Highlight/)
  assert.match(notionForced, /CanvasText/)
  assert.match(notionForced, /ButtonText/)
})

function walkSrcFiles(dir: string, ext: string, out: string[] = []): string[] {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const fullPath = join(dir, entry.name)
    if (entry.isDirectory()) {
      walkSrcFiles(fullPath, ext, out)
    } else if (fullPath.endsWith(ext)) {
      out.push(fullPath)
    }
  }
  return out.sort()
}

function stripCssComments(css: string): string {
  return css.replace(/\/\*[\s\S]*?\*\//g, "")
}

function extractAllForcedColorsBlocks(css: string): string[] {
  const clean = stripCssComments(css)
  const blocks: string[] = []
  const marker = /@media\s*\(\s*forced-colors\s*:\s*active\s*\)\s*\{/g
  let match: RegExpExecArray | null
  while ((match = marker.exec(clean)) !== null) {
    const openIdx = match.index + match[0].length - 1
    let depth = 1
    let i = openIdx + 1
    while (i < clean.length && depth > 0) {
      if (clean[i] === "{") depth++
      else if (clean[i] === "}") depth--
      i++
    }
    if (depth === 0) {
      blocks.push(clean.slice(openIdx + 1, i - 1))
    }
  }
  return blocks
}

function extractClassNamesFromCssBlock(block: string): string[] {
  const classes = new Set<string>()
  let i = 0
  let depth = 0
  let selectorBuf = ""
  while (i < block.length) {
    const ch = block[i]
    if (ch === "{") {
      if (depth === 0) {
        for (const m of selectorBuf.matchAll(/\.([a-zA-Z_-][a-zA-Z0-9_-]*)/g)) {
          classes.add(m[1])
        }
        selectorBuf = ""
      }
      depth++
    } else if (ch === "}") {
      depth = Math.max(0, depth - 1)
    } else if (depth === 0) {
      selectorBuf += ch
    }
    i++
  }
  return [...classes]
}

function addClassTokens(raw: string, out: Set<string>): void {
  for (const token of raw.split(/\s+/)) {
    if (/^[a-zA-Z_-][a-zA-Z0-9_-]*$/.test(token)) {
      out.add(token)
    }
  }
}

function extractStringTokensFromExpr(expr: string, out: Set<string>): void {
  let i = 0
  while (i < expr.length) {
    const ch = expr[i]
    if (ch === "/" && expr[i + 1] === "/") {
      while (i < expr.length && expr[i] !== "\n") i++
      continue
    }
    if (ch === "/" && expr[i + 1] === "*") {
      i += 2
      while (i < expr.length && !(expr[i] === "*" && expr[i + 1] === "/")) i++
      i += 2
      continue
    }
    if (ch === '"' || ch === "'") {
      const quote = ch
      let buf = ""
      i++
      while (i < expr.length && expr[i] !== quote) {
        if (expr[i] === "\\") {
          i += 2
          continue
        }
        buf += expr[i++]
      }
      i++
      addClassTokens(buf, out)
      continue
    }
    if (ch === "`") {
      let buf = ""
      i++
      while (i < expr.length && expr[i] !== "`") {
        if (expr[i] === "\\") {
          i += 2
          continue
        }
        if (expr[i] === "$" && expr[i + 1] === "{") {
          addClassTokens(buf, out)
          buf = ""
          i += 2
          let depth = 1
          const start = i
          while (i < expr.length && depth > 0) {
            if (expr[i] === "{") depth++
            else if (expr[i] === "}") depth--
            i++
          }
          extractStringTokensFromExpr(expr.slice(start, i - 1), out)
          continue
        }
        buf += expr[i++]
      }
      i++
      addClassTokens(buf, out)
      continue
    }
    i++
  }
}

function extractTsxClassNames(source: string, out: Set<string>): void {
  const attrRe = /\b(?:[a-zA-Z0-9_]*[Cc]lassName)\s*=\s*/g
  let match: RegExpExecArray | null
  while ((match = attrRe.exec(source)) !== null) {
    let i = match.index + match[0].length
    const ch = source[i]
    if (ch === '"' || ch === "'") {
      const quote = ch
      let buf = ""
      i++
      while (i < source.length && source[i] !== quote) {
        if (source[i] === "\\") {
          i += 2
          continue
        }
        buf += source[i++]
      }
      addClassTokens(buf, out)
    } else if (ch === "{") {
      i++
      let depth = 1
      const start = i
      let inQuote: string | null = null
      while (i < source.length && depth > 0) {
        const c = source[i]
        if (inQuote) {
          if (c === "\\") {
            i += 2
            continue
          }
          if (c === inQuote) inQuote = null
        } else {
          if (c === '"' || c === "'" || c === "`") inQuote = c
          else if (c === "{") depth++
          else if (c === "}") depth--
        }
        i++
      }
      extractStringTokensFromExpr(source.slice(start, i - 1), out)
    }
  }
}

test("every class selector inside @media (forced-colors: active) blocks exists in src/web/src TSX/TS or Radix primitives", () => {
  const tsxClasses = new Set<string>()
  for (const file of [...walkSrcFiles(WEB_SRC, ".tsx"), ...walkSrcFiles(WEB_SRC, ".ts")]) {
    extractTsxClassNames(readFileSync(file, "utf8"), tsxClasses)
  }

  const missing: string[] = []
  let checkedCount = 0
  for (const cssFile of walkSrcFiles(WEB_SRC, ".css")) {
    const rel = relative(WEB_SRC, cssFile)
    const css = readFileSync(cssFile, "utf8")
    for (const block of extractAllForcedColorsBlocks(css)) {
      for (const cls of extractClassNamesFromCssBlock(block)) {
        checkedCount++
        if (cls.startsWith("rt-")) continue
        if (!tsxClasses.has(cls)) {
          missing.push(`${rel}: .${cls}`)
        }
      }
    }
  }

  assert.ok(checkedCount > 0, "Expected at least one class selector inside @media (forced-colors: active) blocks")
  assert.deepEqual(
    missing,
    [],
    `Found forced-colors class selectors with no matching TSX usage or Radix primitive:\n${missing.join("\n")}`,
  )
})

test("notion popover keyboard hint and active badge meet 4.5:1 contrast in light and dark themes", () => {
  const tokensCss = readFileSync(resolve(WEB_SRC, "tokens.css"), "utf8")
  const lightRoot = extractBlock(tokensCss, ":root {")
  const darkMedia = extractBlock(tokensCss, "@media (prefers-color-scheme: dark)")
  const darkRoot = extractBlock(darkMedia, ":root {")

  const popoverKbd = extractBlock(notionNoteCss, "\n.notion-popover-kbd {")
  assert.doesNotMatch(popoverKbd, /\bopacity\s*:/, ".notion-popover-kbd must not reduce opacity over --text-3")

  const popoverHead = extractBlock(notionNoteCss, "\n.notion-popover-head {")
  assert.match(popoverHead, /color:\s*var\(--text-3\)/)

  const activeBadge = extractBlock(
    notionNoteCss,
    ".notion-popover-item.active .notion-popover-badge {",
  )
  assert.match(activeBadge, /background:\s*var\(--accent\)/)
  assert.match(activeBadge, /color:\s*var\(--on-accent\)/)
  assert.match(activeBadge, /box-shadow:\s*none/)

  for (const [label, block] of [
    ["Light", lightRoot],
    ["Dark", darkRoot],
  ] as const) {
    const kbdRatio = contrastRatio(getVar(block, "--text-3"), getVar(block, "--raised-strong"))
    assert.ok(
      kbdRatio >= 4.5,
      `${label} .notion-popover-kbd (--text-3 on --raised-strong) should be >= 4.5:1, got ${kbdRatio.toFixed(2)}:1`,
    )

    const badgeRatio = contrastRatio(getVar(block, "--on-accent"), getVar(block, "--accent"))
    assert.ok(
      badgeRatio >= 4.5,
      `${label} active .notion-popover-badge (--on-accent on --accent) should be >= 4.5:1, got ${badgeRatio.toFixed(2)}:1`,
    )
  }
})

test("forced-colors shared tokens, semantic ARIA/Radix state rules, Settings styles, and status dots enforce WCAG 2.2 SC 1.4.11 and 2.4.7", () => {
  const tokensCss = readFileSync(resolve(WEB_SRC, "tokens.css"), "utf8")
  const tokensForced = extractBlock(tokensCss, "@media (forced-colors: active)")
  assert.match(tokensForced, /--hc-active-border:\s*Highlight/)
  assert.match(tokensForced, /--hc-control-border:\s*ButtonBorder/)
  assert.match(tokensForced, /--hc-control-text-border:\s*ButtonText/)
  assert.match(tokensForced, /--hc-status-fill:\s*Highlight/)
  assert.match(tokensForced, /--hc-status-muted-fill:\s*CanvasText/)
  assert.match(tokensForced, /--hc-status-border:\s*CanvasText/)

  const stylesForced = extractBlock(stylesCss, "@media (forced-colors: active)")
  for (const selector of [
    '[aria-current="true"]',
    '[aria-current="page"]',
    '[role="tab"][aria-selected="true"]',
    '[role="option"][aria-selected="true"]',
    ".paper-row.focused",
    ".paper-row.selected",
    ".minimal-card.focused",
    ".minimal-card.selected",
    ".palette-row-wrapper.active",
    ".conflict-item.active",
    ".segmented",
    ".segment.active",
    ".chip",
    ".desk-tag-chip",
    ".paper-row-open-btn",
    ".tool-btn",
    ".tool-btn.active",
    ".tool-btn.primary",
    ".sync-dot",
    ".sync-dot.live",
    ".sync-dot.syncing",
    ".sync-dot.bad",
    ".sync-dot.conflict",
    ".paper-row-dot",
  ]) {
    assert.ok(
      stylesForced.includes(selector),
      `styles.css @media (forced-colors: active) should style ${selector}`,
    )
  }

  const focusVisibleForced = extractBlock(stylesForced, ":focus-visible {")
  assert.match(focusVisibleForced, /outline:\s*2px solid Highlight/)
  assert.match(focusVisibleForced, /outline-offset:\s*2px/)

  const selectedListForced = extractBlock(stylesForced, ".paper-row.selected,\n  .minimal-card.selected {")
  assert.match(selectedListForced, /border-left-width:\s*4px/)

  const radixForced = extractBlock(radixThemeCss, "@media (forced-colors: active)")
  assert.ok(radixForced.includes(".rt-SegmentedControlRoot"), "radix-theme.css should style .rt-SegmentedControlRoot in forced-colors")
  assert.ok(radixForced.includes(".rt-SegmentedControlItem"), "radix-theme.css should style .rt-SegmentedControlItem in forced-colors")
  assert.ok(
    radixForced.includes('.rt-SegmentedControlItem[data-state="on"]'),
    'radix-theme.css should style .rt-SegmentedControlItem[data-state="on"] in forced-colors',
  )
  assert.match(radixForced, /var\(--hc-active-border\)/)
  assert.match(radixForced, /var\(--hc-control-border\)/)

  const settingsForced = extractBlock(settingsCss, "@media (forced-colors: active)")
  for (const selector of [
    ".settings-nav-btn",
    ".settings-nav-btn.active",
    ".s-pill",
    ".s-subtabs",
    ".s-subtab.active",
    ".settings-nav-dot",
    ".s-pill-dot",
    ".s-subtab-dot",
  ]) {
    assert.ok(
      settingsForced.includes(selector),
      `settings.css @media (forced-colors: active) should style ${selector}`,
    )
  }
  assert.match(settingsForced, /var\(--hc-active-border\)/)
  assert.match(settingsForced, /var\(--hc-status-fill\)/)
  assert.match(settingsForced, /var\(--hc-status-border\)/)

  const annotationsForced = extractBlock(annotationsCss, "@media (forced-colors: active)")
  const forcedSwatch = extractBlock(annotationsForced, ".pdf-js-swatch {")
  assert.match(forcedSwatch, /border:\s*1px solid var\(--hc-control-border\)/)
  const forcedSwatchSelected = extractBlock(annotationsForced, ".pdf-js-swatch.is-selected {")
  assert.match(forcedSwatchSelected, /border-color:\s*var\(--hc-active-border\)/)
  const forcedSwatchDot = extractBlock(annotationsForced, ".pdf-js-swatch-dot {")
  assert.match(forcedSwatchDot, /border-color:\s*ButtonText/)
  const forcedSwatchFocus = extractBlock(annotationsForced, ".pdf-js-swatch:focus-visible {")
  assert.match(forcedSwatchFocus, /outline:\s*2px solid Highlight/)
  assert.doesNotMatch(annotationsForced, /forced-color-adjust\s*:\s*none/)

  for (const cssFile of walkSrcFiles(WEB_SRC, ".css")) {
    const css = readFileSync(cssFile, "utf8")
    for (const block of extractAllForcedColorsBlocks(css)) {
      assert.doesNotMatch(
        block,
        /forced-color-adjust\s*:\s*none/,
        `${relative(WEB_SRC, cssFile)} @media (forced-colors: active) must not disable forced colors with forced-color-adjust: none`,
      )
    }
  }
})

test("skip-link styles use design tokens (--focus-ring, --z-toast, --titlebar-inset-start) and forced-colors border", () => {
  const skipLinkDefault = extractBlock(stylesCss, ".sr-only,\n.skip-link {")
  assert.match(skipLinkDefault, /position:\s*absolute/)
  assert.match(skipLinkDefault, /clip-path:\s*inset\(50%\)/)

  const skipLinkFocused = extractBlock(stylesCss, ".skip-link:focus,\n.skip-link:focus-visible {")
  assert.match(skipLinkFocused, /position:\s*fixed/)
  assert.match(skipLinkFocused, /top:\s*var\(--space-2\)/)
  assert.match(skipLinkFocused, /left:\s*max\(var\(--space-3\),\s*var\(--titlebar-inset-start\)\)/)
  assert.match(skipLinkFocused, /z-index:\s*var\(--z-toast\)/)
  assert.match(skipLinkFocused, /background:\s*var\(--raised-strong\)/)
  assert.match(skipLinkFocused, /color:\s*var\(--text\)/)
  assert.match(skipLinkFocused, /border:\s*1px solid var\(--control-border\)/)
  assert.match(skipLinkFocused, /outline:\s*2px solid var\(--focus-ring\)/)

  const mainPointerFocus = extractBlock(stylesCss, 'main[tabindex="-1"]:focus:not(:focus-visible) {')
  assert.match(mainPointerFocus, /outline:\s*none/)

  const stylesForced = extractBlock(stylesCss, "@media (forced-colors: active)")
  assert.match(stylesForced, /\.skip-link:focus-visible\s*\{\s*border:\s*1px solid CanvasText/)
})
