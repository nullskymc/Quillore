import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"

// Minimal window stub so bridge.ts / i18n.ts can initialize outside a browser DOM.
if (typeof (globalThis as { window?: unknown }).window === "undefined") {
  ;(globalThis as { window?: unknown }).window = {
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    localStorage: {
      getItem: () => null,
      setItem: () => {},
    },
  }
}

const { languagePref, tForPlatform } = await import("../src/i18n.ts")
const { aboutConfigPaths } = await import("../src/components/settings/AboutSection.tsx")

const here = path.dirname(fileURLToPath(import.meta.url))
const webSrc = path.resolve(here, "..", "src")

const SHORTCUT_KEYS = [
  "showSidebarShortcut",
  "hideSidebarShortcut",
  "focusModeShortcut",
  "addItemShortcut",
  "settingsTitleShortcut",
  "modelIntro",
  "modelIntroOnnx",
  "findInPdf",
  "findPrev",
  "findNext",
  "areaSelectTool",
  "jumpBack",
  "jumpForward",
  "companionToggle",
  "fmtBoldTitle",
  "fmtItalicTitle",
  "fmtStrikethroughTitle",
  "fmtInlineCodeTitle",
] as const

test("all 18 i18n shortcut keys emit platform-appropriate modifiers without macOS glyphs on Windows/Linux", () => {
  const prevLang = languagePref.value
  try {
    for (const lang of ["en", "zh-Hans"] as const) {
      languagePref.value = lang
      for (const key of SHORTCUT_KEYS) {
        const mac = tForPlatform(key, "macos")
        const win = tForPlatform(key, "windows")
        const linux = tForPlatform(key, "linux")

        assert.equal(win, linux, `${lang}:${key} should match on Windows and Linux`)
        assert.equal(/[⌘⇧⌥]/.test(win), false, `${lang}:${key} on Windows must not contain macOS glyphs: ${win}`)
        assert.equal(/[⌘⇧⌥]/.test(linux), false, `${lang}:${key} on Linux must not contain macOS glyphs: ${linux}`)
        assert.notEqual(mac, win, `${lang}:${key} should differ between macOS and Windows`)
      }

      assert.ok(tForPlatform("modelIntroOnnx", "windows").includes("Ctrl+K"))
      assert.ok(tForPlatform("modelIntroOnnx", "macos").includes("⌘K"))
      assert.ok(tForPlatform("findPrev", "windows").includes("Shift+Enter"))
      assert.ok(tForPlatform("findNext", "windows").includes("Enter"))
    }
  } finally {
    languagePref.value = prevLang
  }
})

test("PDF.js UI localization keys resolve in both English and Chinese", () => {
  const prevLang = languagePref.value
  try {
    languagePref.value = "en"
    assert.equal(tForPlatform("pdfPageTextAria", "windows", 3), "PDF page 3 text")
    assert.equal(tForPlatform("pdfRenderError", "windows"), "Unable to render PDF")
    assert.equal(tForPlatform("highlightSelectionAria", "windows"), "Highlight selected text")
    assert.equal(tForPlatform("highlightAction", "windows"), "Highlight")

    languagePref.value = "zh-Hans"
    assert.equal(tForPlatform("pdfPageTextAria", "windows", 3), "第 3 页 PDF 文本")
    assert.equal(tForPlatform("pdfRenderError", "windows"), "无法渲染 PDF")
    assert.equal(tForPlatform("highlightSelectionAria", "windows"), "高亮选中文本")
    assert.equal(tForPlatform("highlightAction", "windows"), "高亮")
  } finally {
    languagePref.value = prevLang
  }
})

test("aboutConfigPaths returns Windows LocalAppData paths on Windows and XDG paths on macOS/Linux", () => {
  assert.deepEqual(aboutConfigPaths("windows"), {
    configPath: "%LOCALAPPDATA%\\Quillore\\config.json",
    credentialsPath: "%LOCALAPPDATA%\\Quillore\\credentials.dpapi.json",
  })
  assert.deepEqual(aboutConfigPaths("macos"), {
    configPath: "~/.config/quillore/config.json",
    credentialsPath: "~/.config/quillore/credentials.json",
  })
  assert.deepEqual(aboutConfigPaths("linux"), {
    configPath: "~/.config/quillore/config.json",
    credentialsPath: "~/.config/quillore/credentials.json",
  })
})

test("UI components do not hardcode macOS shortcut glyphs or duplicate pdf-js-toolbar", () => {
  for (const rel of [
    "components/CommandPalette.tsx",
    "components/DeskInspector.tsx",
    "components/TopicDesk.tsx",
    "components/settings/AboutSection.tsx",
  ]) {
    const source = fs.readFileSync(path.join(webSrc, rel), "utf8")
    assert.equal(/[⌘⇧⌥]/.test(source), false, `${rel} must not hardcode macOS shortcut glyphs`)
  }

  const pdfJsSource = fs.readFileSync(path.join(webSrc, "components/PdfJsStage.tsx"), "utf8")
  assert.equal(pdfJsSource.includes("pdf-js-toolbar"), false, "PdfJsStage.tsx must not render duplicate .pdf-js-toolbar")
})
