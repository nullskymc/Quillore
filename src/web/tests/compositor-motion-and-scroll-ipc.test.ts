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
      const segments = value.split(",")
      for (const segment of segments) {
        const prop = segment.trim().split(/\s+/)[0]?.toLowerCase() ?? ""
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

test("styles.css animates .sidebar with transform/opacity instead of grid-template-columns on .app", () => {
  const css = stripCssComments(fs.readFileSync(path.join(WEB_SRC_DIR, "styles.css"), "utf8"))
  const appBlock = css.match(/\.app\s*\{[^}]*\}/)?.[0] ?? ""
  assert.doesNotMatch(appBlock, /transition\s*:/, ".app must not transition grid-template-columns")

  const sidebarBlock = css.match(/\n\.sidebar\s*\{[^}]*\}/)?.[0] ?? ""
  assert.match(sidebarBlock, /transform\s*:\s*translateX\(0\)/)
  assert.match(sidebarBlock, /opacity\s*:\s*1/)
  assert.match(sidebarBlock, /transition\s*:[^;]*transform[^;]*opacity/)

  const focusSidebarBlock = css.match(/\.app\.focus\s+\.sidebar\s*\{[^}]*\}/)?.[0] ?? ""
  assert.match(focusSidebarBlock, /transform\s*:\s*translateX\(-100%\)/)
  assert.match(focusSidebarBlock, /opacity\s*:\s*0/)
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
