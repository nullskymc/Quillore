import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"

// Minimal window/document stubs so i18n.ts and platform.ts can run in Node.
const fakeDataset: Record<string, string | undefined> = {}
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
if (typeof (globalThis as { document?: unknown }).document === "undefined") {
  ;(globalThis as { document?: unknown }).document = {
    documentElement: {
      dataset: fakeDataset,
      lang: "en",
    },
  }
}

const { formatShortcut, formatShortcutKeys } = await import("../src/lib/platform.ts")
const { languagePref, t } = await import("../src/i18n.ts")
const { getAboutConfigPaths } = await import("../src/components/settings/AboutSection.tsx")

const here = path.dirname(fileURLToPath(import.meta.url))
const webSrc = path.resolve(here, "..", "src")

const SHORTCUT_I18N_KEYS = [
  "undoShortcut",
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

test("formatShortcut and formatShortcutKeys map modifiers across macOS, Windows, and Linux", () => {
  assert.equal(formatShortcut(["mod", "K"], "macos"), "⌘K")
  assert.equal(formatShortcut(["mod", "K"], "windows"), "Ctrl+K")
  assert.equal(formatShortcut(["mod", "K"], "linux"), "Ctrl+K")

  assert.equal(formatShortcut(["mod", "shift", "A"], "macos"), "⌘⇧A")
  assert.equal(formatShortcut(["mod", "shift", "A"], "windows"), "Ctrl+Shift+A")
  assert.equal(formatShortcut(["mod", "shift", "A"], "linux"), "Ctrl+Shift+A")

  assert.equal(formatShortcut(["alt"], "macos"), "⌥")
  assert.equal(formatShortcut(["alt"], "windows"), "Alt")
  assert.equal(formatShortcut(["alt"], "linux"), "Alt")

  assert.equal(formatShortcut(["shift", "enter"], "macos"), "⇧↩")
  assert.equal(formatShortcut(["shift", "enter"], "windows"), "Shift+Enter")
  assert.equal(formatShortcut(["shift", "enter"], "linux"), "Shift+Enter")

  assert.deepEqual(formatShortcutKeys(["mod", "shift", "[ ]"], "macos"), ["⌘", "⇧", "[ ]"])
  assert.deepEqual(formatShortcutKeys(["mod", "shift", "[ ]"], "windows"), ["Ctrl", "Shift", "[ ]"])
  assert.deepEqual(formatShortcutKeys(["mod", "shift", "[ ]"], "linux"), ["Ctrl", "Shift", "[ ]"])
})

test("all 19 i18n shortcut keys omit macOS glyphs on Windows and Linux across en and zh locales", () => {
  const prevPlatform = document.documentElement.dataset.platform
  const prevLang = languagePref.value

  try {
    for (const platform of ["windows", "linux"] as const) {
      document.documentElement.dataset.platform = platform
      for (const lang of ["en", "zh-Hans"] as const) {
        languagePref.value = lang
        for (const key of SHORTCUT_I18N_KEYS) {
          const text = t(key)
          assert.equal(
            /[⌘⇧⌥↩]/.test(text),
            false,
            `${platform}/${lang} key "${key}" must not contain macOS glyphs, got: ${text}`,
          )
        }
        assert.ok(t("modelIntroOnnx").includes("Ctrl+K"), `${platform}/${lang} modelIntroOnnx should mention Ctrl+K`)
        assert.ok(t("findPrev").includes("Shift+Enter"), `${platform}/${lang} findPrev should mention Shift+Enter`)
        assert.ok(t("areaSelectTool").includes("Ctrl+Shift+A"), `${platform}/${lang} areaSelectTool should mention Ctrl+Shift+A`)
        assert.ok(t("areaSelectTool").includes("Alt"), `${platform}/${lang} areaSelectTool should mention Alt`)
      }
    }

    document.documentElement.dataset.platform = "macos"
    languagePref.value = "en"
    assert.ok(t("addItemShortcut").includes("⌘N"))
    assert.ok(t("fmtStrikethroughTitle").includes("⌘⇧X"))
    assert.ok(t("areaSelectTool").includes("⌥"))
  } finally {
    if (prevPlatform === undefined) delete document.documentElement.dataset.platform
    else document.documentElement.dataset.platform = prevPlatform
    languagePref.value = prevLang
  }
})

test("AboutSection config paths use Windows LocalAppData on Windows and ~/.config/quillore on macOS and Linux", () => {
  assert.deepEqual(getAboutConfigPaths("windows"), {
    configPath: "%LOCALAPPDATA%\\Quillore\\config.json",
    credentialsPath: "%LOCALAPPDATA%\\Quillore\\credentials.dpapi.json",
  })

  for (const platform of ["macos", "linux"] as const) {
    assert.deepEqual(getAboutConfigPaths(platform), {
      configPath: "~/.config/quillore/config.json",
      credentialsPath: "~/.config/quillore/credentials.json",
    })
  }
})

test("UI components do not hardcode macOS shortcut glyphs and PdfJsStage removes duplicate toolbar", () => {
  for (const rel of [
    "components/CommandPalette.tsx",
    "components/DeskInspector.tsx",
    "components/EditToast.tsx",
    "components/TopicDesk.tsx",
    "components/settings/AboutSection.tsx",
    "i18n.ts",
  ]) {
    const source = fs.readFileSync(path.join(webSrc, rel), "utf8")
    assert.equal(/[⌘⇧⌥]/.test(source), false, `${rel} must not hardcode macOS modifier glyphs`)
  }

  const pdfJsSource = fs.readFileSync(path.join(webSrc, "components/PdfJsStage.tsx"), "utf8")
  assert.equal(pdfJsSource.includes("pdf-js-toolbar"), false, "PdfJsStage.tsx must not render duplicate .pdf-js-toolbar")
  assert.equal(pdfJsSource.includes("Loading PDF…"), false, "PdfJsStage.tsx must localize loading text")
  assert.equal(pdfJsSource.includes("Unable to render PDF"), false, "PdfJsStage.tsx must localize error text")
  assert.equal(pdfJsSource.includes("No outline available"), false, "PdfJsStage.tsx must localize empty outline text")
})
