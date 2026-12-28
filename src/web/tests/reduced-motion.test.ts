import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"
import { getScrollBehavior, prefersReducedMotion } from "../src/lib/motion"

const TESTS_DIR = path.dirname(fileURLToPath(import.meta.url))
const WEB_SRC_DIR = path.resolve(TESTS_DIR, "../src")

function withMockWindow(mockWindow: unknown, fn: () => void): void {
  const hadWindow = Object.prototype.hasOwnProperty.call(globalThis, "window")
  const prevWindow = (globalThis as Record<string, unknown>).window
  try {
    if (mockWindow === undefined) {
      delete (globalThis as Record<string, unknown>).window
    } else {
      ;(globalThis as Record<string, unknown>).window = mockWindow
    }
    fn()
  } finally {
    if (hadWindow) {
      ;(globalThis as Record<string, unknown>).window = prevWindow
    } else {
      delete (globalThis as Record<string, unknown>).window
    }
  }
}

test("prefersReducedMotion and getScrollBehavior handle missing window and missing matchMedia", () => {
  withMockWindow(undefined, () => {
    assert.equal(prefersReducedMotion(), false)
    assert.equal(getScrollBehavior(), "smooth")
    assert.equal(getScrollBehavior("smooth"), "smooth")
    assert.equal(getScrollBehavior("auto"), "auto")
    assert.equal(getScrollBehavior("instant"), "instant")
  })

  withMockWindow({}, () => {
    assert.equal(prefersReducedMotion(), false)
    assert.equal(getScrollBehavior(), "smooth")
    assert.equal(getScrollBehavior("smooth"), "smooth")
  })
})

test("prefersReducedMotion and getScrollBehavior respect prefers-reduced-motion: no-preference", () => {
  const queries: string[] = []
  withMockWindow(
    {
      matchMedia(query: string) {
        queries.push(query)
        return { matches: false, media: query }
      },
    },
    () => {
      assert.equal(prefersReducedMotion(), false)
      assert.equal(getScrollBehavior(), "smooth")
      assert.equal(getScrollBehavior("smooth"), "smooth")
      assert.equal(getScrollBehavior("auto"), "auto")
      assert.equal(getScrollBehavior("instant"), "instant")
    },
  )
  assert.ok(queries.length > 0)
  for (const q of queries) {
    assert.equal(q, "(prefers-reduced-motion: reduce)")
  }
})

test("prefersReducedMotion and getScrollBehavior force auto scrolling under prefers-reduced-motion: reduce", () => {
  const queries: string[] = []
  withMockWindow(
    {
      matchMedia(query: string) {
        queries.push(query)
        return { matches: query === "(prefers-reduced-motion: reduce)", media: query }
      },
    },
    () => {
      assert.equal(prefersReducedMotion(), true)
      assert.equal(getScrollBehavior(), "auto")
      assert.equal(getScrollBehavior("smooth"), "auto")
      assert.equal(getScrollBehavior("auto"), "auto")
      assert.equal(getScrollBehavior("instant"), "auto")
    },
  )
  assert.ok(queries.length > 0)
  for (const q of queries) {
    assert.equal(q, "(prefers-reduced-motion: reduce)")
  }
})

test("tokens.css resets all duration tokens and defines the global reduced-motion safety net", () => {
  const tokensCss = fs.readFileSync(path.join(WEB_SRC_DIR, "tokens.css"), "utf8")
  const mediaIdx = tokensCss.indexOf("@media (prefers-reduced-motion: reduce)")
  assert.notEqual(mediaIdx, -1, "tokens.css must define a prefers-reduced-motion media query")

  const reducedBlock = tokensCss.slice(mediaIdx)
  for (const token of ["--dur-fast", "--dur-basic", "--dur-moderate"]) {
    assert.match(
      reducedBlock,
      new RegExp(`${token}\\s*:\\s*0\\.01ms\\s*;`),
      `tokens.css must reset ${token} to 0.01ms under prefers-reduced-motion: reduce`,
    )
  }

  assert.match(reducedBlock, /\*,\s*\*::before,\s*\*::after\s*\{/, "tokens.css must include global *, *::before, *::after safety net")
  assert.match(reducedBlock, /animation-duration\s*:\s*0\.01ms\s*!important\s*;/)
  assert.match(reducedBlock, /animation-iteration-count\s*:\s*1\s*!important\s*;/)
  assert.match(reducedBlock, /transition-duration\s*:\s*0\.01ms\s*!important\s*;/)
  assert.match(reducedBlock, /scroll-behavior\s*:\s*auto\s*!important\s*;/)
})

test("styles.css places consolidated reduced-motion overrides after all drawer and animation rules", () => {
  const stylesCss = fs.readFileSync(path.join(WEB_SRC_DIR, "styles.css"), "utf8")
  const reducedMatches = [...stylesCss.matchAll(/@media\s*\(\s*prefers-reduced-motion\s*:\s*reduce\s*\)/g)]
  assert.equal(reducedMatches.length, 1, "styles.css should consolidate reduced-motion overrides into one block at the bottom")

  const reducedIdx = reducedMatches[0].index ?? -1
  const laterRules = [
    ".drawer-backdrop {",
    ".sidebar-drawer-panel {",
    ".desk-inspector.is-drawer {",
    ".companion-pane.is-drawer {",
    ".palette-backdrop {",
    ".palette-sheet {",
    ".sync-dot.syncing {",
    ".sync-now.spinning svg {",
    ".spin {",
  ]
  for (const rule of laterRules) {
    const ruleIdx = stylesCss.indexOf(rule)
    assert.notEqual(ruleIdx, -1, `Expected to find ${rule} in styles.css`)
    assert.ok(
      reducedIdx > ruleIdx,
      `prefers-reduced-motion block (${reducedIdx}) must appear after ${rule} (${ruleIdx}) to win cascade`,
    )
  }

  const reducedBlock = stylesCss.slice(reducedIdx)
  for (const selector of [
    ".sidebar[data-state]",
    ".app.sidebar-closing .sidebar",
    ".drawer-backdrop",
    ".sidebar-drawer-panel",
    ".sidebar-drawer-panel[data-state]",
    ".desk-inspector.is-drawer",
    ".companion-pane",
    ".companion-pane[data-state]",
    ".companion-pane.is-drawer",
    ".pdf-outline-sidebar",
    ".pdf-outline-sidebar[data-state]",
    ".pdf-find-bar",
    ".pdf-find-bar[data-state]",
    ".anchored-popover[data-state]",
    ".palette-backdrop",
    ".palette-sheet",
    ".sync-dot.syncing",
    ".sync-now.spinning svg",
    ".spin",
    ".ob-card",
    ".settings-primary",
  ]) {
    assert.ok(reducedBlock.includes(selector), `reduced-motion block in styles.css must cover ${selector}`)
  }

  const inspectorCss = fs.readFileSync(path.join(WEB_SRC_DIR, "components/reader-inspector.css"), "utf8")
  const inspectorReducedIdx = inspectorCss.indexOf("@media (prefers-reduced-motion: reduce)")
  assert.notEqual(inspectorReducedIdx, -1, "reader-inspector.css must define @media (prefers-reduced-motion: reduce)")
  const inspectorReducedBlock = inspectorCss.slice(inspectorReducedIdx)
  for (const selector of [
    ".pdf-outline-sidebar",
    ".pdf-outline-sidebar[data-state]",
    ".pdf-outline-sidebar.is-drawer",
    ".pdf-outline-sidebar.is-drawer[data-state]",
  ]) {
    assert.ok(
      inspectorReducedBlock.includes(selector),
      `reduced-motion block in reader-inspector.css must cover ${selector}`,
    )
  }
})

test("PdfJsStage.tsx routes all smooth scroll paths through getScrollBehavior", () => {
  const pdfStage = fs.readFileSync(path.join(WEB_SRC_DIR, "components/PdfJsStage.tsx"), "utf8")
  assert.match(pdfStage, /import\s+\{\s*getScrollBehavior\s*\}\s+from\s+"\.\.\/lib\/motion"/)
  assert.doesNotMatch(pdfStage, /behavior\s*:\s*"smooth"/, "PdfJsStage.tsx must not hardcode behavior: 'smooth'")
  assert.doesNotMatch(pdfStage, /scrollToPage\([^)]*,\s*"smooth"/, "PdfJsStage.tsx must not hardcode 'smooth' in scrollToPage calls")
  const helperCalls = pdfStage.match(/getScrollBehavior\(/g) ?? []
  assert.ok(helperCalls.length >= 6, `Expected at least 6 getScrollBehavior calls in PdfJsStage.tsx, found ${helperCalls.length}`)
})
