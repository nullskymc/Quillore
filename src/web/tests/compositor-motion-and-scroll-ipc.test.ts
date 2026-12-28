import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"

const TESTS_DIR = path.dirname(fileURLToPath(import.meta.url))
const WEB_SRC_DIR = path.resolve(TESTS_DIR, "../src")

function walkFiles(dir: string, ext: string, out: string[] = []): string[] {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const fullPath = path.join(dir, entry.name)
    if (entry.isDirectory()) {
      walkFiles(fullPath, ext, out)
    } else if (fullPath.endsWith(ext)) {
      out.push(fullPath)
    }
  }
  return out.sort()
}

function stripCssComments(source: string): string {
  return source.replace(/\/\*[\s\S]*?\*\//g, (match) => match.replace(/[^\n]/g, " "))
}

function lineNumberAt(source: string, index: number): number {
  let line = 1
  for (let i = 0; i < index; i += 1) {
    if (source.charCodeAt(i) === 10) line += 1
  }
  return line
}

const DISALLOWED_TRANSITION_PROPS = new Set([
  "grid-template-columns",
  "grid-template-rows",
  "width",
  "height",
  "min-width",
  "max-width",
  "min-height",
  "max-height",
  "top",
  "left",
  "right",
  "bottom",
  "margin",
  "margin-top",
  "margin-right",
  "margin-bottom",
  "margin-left",
  "padding",
  "padding-top",
  "padding-right",
  "padding-bottom",
  "padding-left",
  "box-shadow",
  "filter",
  "backdrop-filter",
  "clip-path",
  "border-radius",
  "border-width",
  "font-size",
  "line-height",
  "all",
])

test("motion audit reports 0 layout or paint CSS transitions across all src/web/src stylesheets", () => {
  const cssFiles = walkFiles(WEB_SRC_DIR, ".css")
  const violations: string[] = []

  for (const file of cssFiles) {
    const rel = path.relative(WEB_SRC_DIR, file)
    const clean = stripCssComments(fs.readFileSync(file, "utf8"))
    for (const match of clean.matchAll(/(?:^|[;{\s])transition(?:-property)?\s*:\s*([^;{}]+)/g)) {
      const value = match[1].trim()
      if (value === "none") continue
      const ruleStart = clean.lastIndexOf("}", match.index ?? 0)
      const selector = clean.slice(ruleStart + 1, clean.indexOf("{", ruleStart + 1)).trim()
      const segments = value.split(",")
      for (const segment of segments) {
        const prop = segment.trim().split(/\s+/)[0]?.toLowerCase() ?? ""
        if (
          rel === "styles.css" &&
          prop === "grid-template-columns" &&
          (selector === ".app.browse" || selector === ".app.browse.focus")
        ) {
          continue
        }
        if (DISALLOWED_TRANSITION_PROPS.has(prop)) {
          violations.push(`${rel}:${lineNumberAt(clean, match.index ?? 0)} transitions "${prop}" (${value})`)
        }
      }
    }
  }

  assert.deepEqual(
    violations,
    [],
    `Found layout/paint CSS transitions:\n${violations.join("\n")}`,
  )
})

test("styles.css synchronizes desktop sidebar collapse/expand via grid-template-columns on .app.browse", () => {
  const css = stripCssComments(fs.readFileSync(path.join(WEB_SRC_DIR, "styles.css"), "utf8"))
  const browseBlock = css.match(/\.app\.browse\s*\{[^}]*\}/)?.[0] ?? ""
  assert.match(browseBlock, /grid-template-columns\s*:\s*var\(--sidebar-w\)\s+minmax\(0,\s*1fr\)/)
  assert.match(browseBlock, /transition\s*:\s*grid-template-columns\b/)

  const browseFocusBlock = css.match(/\.app\.browse\.focus\s*\{[^}]*\}/)?.[0] ?? ""
  assert.match(browseFocusBlock, /grid-template-columns\s*:\s*0px\s+minmax\(0,\s*1fr\)/)
  assert.match(browseFocusBlock, /transition\s*:\s*grid-template-columns\b/)

  assert.match(css, /\.app\.resizing,\s*\.app\.resizing\s+\.sidebar\s*\{\s*transition:\s*none;\s*\}/)

  const sidebarInnerBlock = css.match(/\.app\.browse\s*>\s*\.sidebar\s*>\s*\.sidebar-inner\s*\{[^}]*\}/)?.[0] ?? ""
  assert.match(sidebarInnerBlock, /width\s*:\s*var\(--sidebar-w\)/)

  const focusSidebarBlock = css.match(/\.app\.focus\s+\.sidebar\s*\{[^}]*\}/)?.[0] ?? ""
  assert.match(focusSidebarBlock, /opacity\s*:\s*0/)
  assert.match(focusSidebarBlock, /visibility\s*:\s*hidden/)
  assert.match(focusSidebarBlock, /transition\s*:[^;]*opacity[^;]*visibility\s+var\(--dur-basic\)/)
})

test("settings progress bar scales via transform: scaleX(...) with reduced-motion support", () => {
  const settingsCss = stripCssComments(
    fs.readFileSync(path.join(WEB_SRC_DIR, "components/settings/settings.css"), "utf8"),
  )
  const fillBlock = settingsCss.match(/\.s-progress-fill\s*\{[^}]*\}/)?.[0] ?? ""
  assert.match(fillBlock, /width\s*:\s*100%/)
  assert.match(fillBlock, /transform-origin\s*:\s*left center/)
  assert.match(fillBlock, /transition\s*:\s*transform var\(--dur-basic\) var\(--ease-move\)/)

  const reducedMotionIdx = settingsCss.indexOf("@media (prefers-reduced-motion: reduce)")
  assert.notEqual(reducedMotionIdx, -1, "settings.css must define @media (prefers-reduced-motion: reduce)")
  assert.match(settingsCss.slice(reducedMotionIdx), /\.s-progress-fill/)

  const searchSection = fs.readFileSync(
    path.join(WEB_SRC_DIR, "components/settings/SearchSection.tsx"),
    "utf8",
  )
  const fillUsages = [
    ...searchSection.matchAll(/className="s-progress-fill"\s+style=\{\{\s*transform:\s*`scaleX\(\$\{ratio\}\)`\s*\}\}/g),
  ]
  assert.equal(fillUsages.length, 2, "Expected 2 .s-progress-fill scaleX bindings in SearchSection.tsx")
  assert.doesNotMatch(
    searchSection,
    /className="s-progress-fill"\s+style=\{\{[^;]*\bwidth\s*:/,
    "SearchSection.tsx must not bind width on .s-progress-fill",
  )
})

test("DigestCardGrid reads browseScrollTop.peek() and TopicDesk throttles writes via requestAnimationFrame", () => {
  const gridSource = fs.readFileSync(
    path.join(WEB_SRC_DIR, "components/DigestCardGrid.tsx"),
    "utf8",
  )
  assert.doesNotMatch(gridSource, /browseScrollTop\.value/, "DigestCardGrid must not subscribe to browseScrollTop.value")
  const peekMatches = gridSource.match(/browseScrollTop\.peek\(\)/g) ?? []
  assert.equal(peekMatches.length, 2, "Expected 2 browseScrollTop.peek() reads in DigestCardGrid.tsx")

  const deskSource = fs.readFileSync(
    path.join(WEB_SRC_DIR, "components/TopicDesk.tsx"),
    "utf8",
  )
  assert.match(deskSource, /onScroll=\{\(event\)\s*=>\s*\{[\s\S]*?browseScrollTop\.value\s*=[\s\S]*?window\.requestAnimationFrame/)
  assert.match(deskSource, /window\.cancelAnimationFrame\(scrollTopRafRef\.current\)/)
})

test("AttachmentList uses passive capture scroll listener, rAF batching, rounded rect dedup, and IntersectionObserver", () => {
  const source = fs.readFileSync(
    path.join(WEB_SRC_DIR, "components/AttachmentList.tsx"),
    "utf8",
  )
  assert.match(
    source,
    /window\.addEventListener\("scroll",\s*scheduleReport,\s*\{\s*capture:\s*true,\s*passive:\s*true\s*\}\)/,
  )
  assert.match(
    source,
    /window\.removeEventListener\("scroll",\s*scheduleReport,\s*\{\s*capture:\s*true\s*\}\)/,
  )
  assert.match(source, /new IntersectionObserver\(/)
  assert.match(source, /window\.requestAnimationFrame\(cb\)/)
  assert.match(source, /window\.cancelAnimationFrame\(id\)/)
  assert.match(source, /Math\.round\(r\.left\)/)
  assert.match(source, /callBridge\("attachments\.setDropTarget",\s*\{\s*itemKey:\s*null,\s*rect:\s*null\s*\}\)/)
})

function extractCssRuleBlocks(
  source: string,
  selectorPredicate: (selector: string) => boolean,
): Array<{ selector: string; body: string; line: number }> {
  const results: Array<{ selector: string; body: string; line: number }> = []
  const stack: Array<{ isAtRule: boolean; startIdx: number; header: string }> = []
  let tokenStart = 0

  for (let i = 0; i < source.length; i += 1) {
    const ch = source[i]
    if (ch === "{") {
      const header = source.slice(tokenStart, i).trim()
      const isAtRule = header.startsWith("@")
      stack.push({ isAtRule, startIdx: i + 1, header })
      tokenStart = i + 1
    } else if (ch === "}") {
      const frame = stack.pop()
      if (frame && !frame.isAtRule) {
        const selectors = frame.header
          .split(",")
          .map((part) => part.trim())
          .filter(Boolean)
        if (selectors.some(selectorPredicate)) {
          results.push({
            selector: frame.header,
            body: source.slice(frame.startIdx, i),
            line: lineNumberAt(source, frame.startIdx),
          })
        }
      }
      tokenStart = i + 1
    } else if (ch === ";") {
      if (stack.length === 0 || stack[stack.length - 1]?.isAtRule) {
        tokenStart = i + 1
      }
    }
  }

  return results
}

test("virtualized row selectors declare no permanent will-change while .skeleton::after retains shimmer promotion", () => {
  const css = stripCssComments(fs.readFileSync(path.join(WEB_SRC_DIR, "styles.css"), "utf8"))
  const virtualRowSelectors = [
    ".virtual-list-row",
    ".virtual-group-header-row",
    ".virtual-grid-row",
  ]

  for (const selector of virtualRowSelectors) {
    const escaped = selector.replace(".", "\\.")
    const selectorRe = new RegExp(`(?:^|[\\s>+~])${escaped}(?:$|[\\s.:\\[#>+~])`)
    const blocks = extractCssRuleBlocks(css, (sel) => selectorRe.test(sel))
    assert.ok(blocks.length > 0, `Expected styles.css to define ${selector}`)
    for (const block of blocks) {
      assert.doesNotMatch(
        block.body,
        /\bwill-change\s*:/i,
        `${selector} (${block.selector} at styles.css:${block.line}) must not declare will-change`,
      )
    }
  }

  const skeletonBlocks = extractCssRuleBlocks(css, (sel) => sel === ".skeleton::after")
  assert.ok(skeletonBlocks.length > 0, "Expected .skeleton::after rule in styles.css")
  assert.match(skeletonBlocks[0].body, /\bwill-change\s*:\s*transform\b/)
})

test(".sidebar, .batch-bar, and .palette-sheet do not use backdrop-filter and render with token-backed backgrounds", () => {
  const css = stripCssComments(fs.readFileSync(path.join(WEB_SRC_DIR, "styles.css"), "utf8"))
  const targetSelectors = [".sidebar", ".batch-bar", ".palette-sheet"]

  for (const selector of targetSelectors) {
    const escaped = selector.replace(".", "\\.")
    const primaryBlocks = extractCssRuleBlocks(css, (sel) => sel === selector)
    assert.ok(primaryBlocks.length > 0, `Expected primary ${selector} rule in styles.css`)
    assert.match(
      primaryBlocks[0].body,
      /\bbackground\s*:\s*var\(--[a-zA-Z0-9_-]+\)/,
      `Primary ${selector} rule must use a semantic token background`,
    )

    const anyMatchingRe = new RegExp(`(?:^|[\\s>+~])${escaped}(?:$|[\\s.:\\[#>+~])`)
    const allBlocks = extractCssRuleBlocks(css, (sel) => anyMatchingRe.test(sel))
    for (const block of allBlocks) {
      for (const match of block.body.matchAll(/(?:^|[;\s])(?:-webkit-)?backdrop-filter\s*:\s*([^;{}]+)/gi)) {
        const value = match[1].trim().toLowerCase()
        assert.equal(
          value,
          "none",
          `${selector} (${block.selector} at styles.css:${block.line}) must not use backdrop-filter: ${value}`,
        )
      }
    }

    assert.doesNotMatch(
      primaryBlocks[0].body,
      /(?:-webkit-)?backdrop-filter\s*:/i,
      `Primary ${selector} rule must not declare backdrop-filter or -webkit-backdrop-filter`,
    )
  }
})

