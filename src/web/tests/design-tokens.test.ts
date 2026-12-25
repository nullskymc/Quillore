import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"

const TESTS_DIR = path.dirname(fileURLToPath(import.meta.url))
const WEB_SRC_DIR = path.resolve(TESTS_DIR, "../src")
const TOKENS_CSS_PATH = path.join(WEB_SRC_DIR, "tokens.css")
const MAIN_TSX_PATH = path.join(WEB_SRC_DIR, "main.tsx")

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

function isExternalOrRuntimeCssVar(name: string): boolean {
  if (name === "--tag-hue" || name === "--ann-color" || name === "--swatch-color") return true
  if (name === "--shiki-light" || name === "--shiki-dark") return true
  if (name === "--color-panel-solid" || name === "--base-button-height") return true
  if (/^--(gray|accent|red|focus)-(a?\d+|9-contrast)$/.test(name)) return true
  return false
}

/**
 * Extracts all `style={{ ... }}` object literal bodies from a TSX source string,
 * tracking balanced braces so multi-line style objects are inspected accurately.
 */
function extractInlineStyleObjects(source: string): Array<{ body: string; line: number }> {
  const results: Array<{ body: string; line: number }> = []
  const marker = /style=\{\{/g
  let match: RegExpExecArray | null
  while ((match = marker.exec(source)) !== null) {
    const startIdx = match.index + match[0].length
    let depth = 2
    let i = startIdx
    let inQuote: string | null = null
    while (i < source.length && depth > 0) {
      const ch = source[i]
      if (inQuote) {
        if (ch === "\\") {
          i += 2
          continue
        }
        if (ch === inQuote) inQuote = null
      } else {
        if (ch === "'" || ch === '"' || ch === "`") {
          inQuote = ch
        } else if (ch === "{") {
          depth += 1
        } else if (ch === "}") {
          depth -= 1
        }
      }
      i += 1
    }
    if (depth === 0) {
      // Exclude the two closing braces `}}`
      const body = source.slice(startIdx, i - 2).trim()
      results.push({ body, line: lineNumberAt(source, match.index) })
    }
  }
  return results
}

/**
 * Splits a JS object literal body on top-level commas (outside quotes/parens/brackets).
 */
function splitTopLevelProperties(body: string): string[] {
  const parts: string[] = []
  let current = ""
  let depth = 0
  let inQuote: string | null = null
  for (let i = 0; i < body.length; i += 1) {
    const ch = body[i]
    if (inQuote) {
      current += ch
      if (ch === "\\" && i + 1 < body.length) {
        current += body[i + 1]
        i += 1
        continue
      }
      if (ch === inQuote) inQuote = null
      continue
    }
    if (ch === "'" || ch === '"' || ch === "`") {
      inQuote = ch
      current += ch
    } else if (ch === "(" || ch === "[" || ch === "{") {
      depth += 1
      current += ch
    } else if (ch === ")" || ch === "]" || ch === "}") {
      depth -= 1
      current += ch
    } else if (ch === "," && depth === 0) {
      if (current.trim()) parts.push(current.trim())
      current = ""
    } else {
      current += ch
    }
  }
  if (current.trim()) parts.push(current.trim())
  return parts
}

function isStaticJsLiteralValue(value: string): boolean {
  const trimmed = value.trim()
  if (/^-?\d+(\.\d+)?$/.test(trimmed)) return true
  if (/^"(?:[^"\\]|\\.)*"$/.test(trimmed)) return true
  if (/^'(?:[^'\\]|\\.)*'$/.test(trimmed)) return true
  if (/^`(?:[^`\\$]|\\.)*`$/.test(trimmed)) return true
  return false
}

function isStaticInlineStyleObject(body: string): boolean {
  if (!body) return true
  const props = splitTopLevelProperties(body)
  if (props.length === 0) return true
  for (const prop of props) {
    if (prop.startsWith("...")) return false
    const colonIdx = prop.indexOf(":")
    if (colonIdx === -1) return false
    const key = prop.slice(0, colonIdx).trim()
    const value = prop.slice(colonIdx + 1).trim()
    if (key.includes("--")) return false
    if (!isStaticJsLiteralValue(value)) return false
  }
  return true
}

test("tokens.css defines required semantic tokens and main.tsx imports it before other local stylesheets", () => {
  assert.ok(fs.existsSync(TOKENS_CSS_PATH), "src/web/src/tokens.css must exist")
  const tokensCss = stripCssComments(fs.readFileSync(TOKENS_CSS_PATH, "utf8"))

  const requiredTokens = [
    "--window",
    "--list",
    "--reader",
    "--raised",
    "--text",
    "--hairline",
    "--hairline-strong",
    "--hover",
    "--accent",
    "--ok",
    "--warn",
    "--danger",
    "--danger-soft",
    "--danger-border",
    "--scrim-subtle",
    "--scrim-modal",
    "--attachment-active-border",
    "--pdf-swatch-border",
    "--pdf-page-placeholder",
    "--pdf-selection",
    "--pdf-find-match",
    "--pdf-find-match-active",
    "--pdf-find-match-active-outline",
    "--radix-gray-a4",
    "--radix-gray-a5",
    "--shadow-raised",
    "--shadow-card",
    "--shadow-card-hover",
    "--shadow-inset-card",
    "--shadow-control",
    "--shadow-popover",
    "--shadow-modal",
    "--shadow-page",
    "--radius-1",
    "--radius-2",
    "--radius-3",
    "--radius-4",
    "--radius-5",
    "--radius-pill",
    "--space-1",
    "--space-2",
    "--space-3",
    "--space-4",
    "--z-base",
    "--z-sticky",
    "--z-overlay",
    "--z-modal",
    "--z-popover",
    "--z-menu",
    "--z-submenu",
    "--ease-enter-snappy",
    "--ease-move",
    "--ease-spring-snappy",
    "--ease-linear",
    "--dur-fast",
    "--dur-basic",
    "--dur-moderate",
    "--dur-spin",
    "--dur-ambient",
  ]
  for (const token of requiredTokens) {
    assert.match(tokensCss, new RegExp(`${token}\\s*:`), `tokens.css must define ${token}`)
  }
  assert.match(tokensCss, /@media\s*\(\s*prefers-color-scheme\s*:\s*dark\s*\)/, "tokens.css must define dark mode tokens")

  const mainTsx = fs.readFileSync(MAIN_TSX_PATH, "utf8")
  const tokensImportIdx = mainTsx.indexOf('import "./tokens.css"')
  const stylesImportIdx = mainTsx.indexOf('import "./styles.css"')
  const radixThemeImportIdx = mainTsx.indexOf('import "./ui/radix-theme.css"')

  assert.notEqual(tokensImportIdx, -1, 'main.tsx must import "./tokens.css"')
  assert.ok(stylesImportIdx !== -1 && tokensImportIdx < stylesImportIdx, "tokens.css must be imported before styles.css")
  assert.ok(
    radixThemeImportIdx !== -1 && tokensImportIdx < radixThemeImportIdx,
    "tokens.css must be imported before radix-theme.css",
  )

  for (const match of mainTsx.matchAll(/import\s+["'](\.[^"']+\.css)["']/g)) {
    const specifier = match[1]
    if (specifier === "./tokens.css") continue
    assert.ok(
      tokensImportIdx < (match.index ?? -1),
      `tokens.css must be imported before local stylesheet ${specifier}`,
    )
  }
})

test("all CSS var(--*) references resolve to defined project or external theme tokens", () => {
  const cssFiles = walkFiles(WEB_SRC_DIR, ".css")
  const definedVars = new Set<string>()

  for (const file of cssFiles) {
    const clean = stripCssComments(fs.readFileSync(file, "utf8"))
    for (const match of clean.matchAll(/(--[a-zA-Z0-9_-]+)\s*:/g)) {
      definedVars.add(match[1])
    }
  }

  const violations: string[] = []
  for (const file of cssFiles) {
    const rel = path.relative(WEB_SRC_DIR, file)
    const clean = stripCssComments(fs.readFileSync(file, "utf8"))
    for (const match of clean.matchAll(/var\(\s*(--[a-zA-Z0-9_-]+)/g)) {
      const varName = match[1]
      if (!definedVars.has(varName) && !isExternalOrRuntimeCssVar(varName)) {
        violations.push(`${rel}:${lineNumberAt(clean, match.index ?? 0)} references undefined ${varName}`)
      }
    }
  }

  assert.deepEqual(violations, [], `Found undefined CSS custom properties:\n${violations.join("\n")}`)
})

test("no CSS file outside tokens.css contains hardcoded hex color literals", () => {
  const cssFiles = walkFiles(WEB_SRC_DIR, ".css")
  const violations: string[] = []

  for (const file of cssFiles) {
    if (file === TOKENS_CSS_PATH) continue
    const rel = path.relative(WEB_SRC_DIR, file)
    const clean = stripCssComments(fs.readFileSync(file, "utf8"))
    for (const match of clean.matchAll(/#[0-9a-fA-F]{3,8}\b/g)) {
      violations.push(`${rel}:${lineNumberAt(clean, match.index ?? 0)} hardcodes hex color ${match[0]}`)
    }
  }

  assert.deepEqual(violations, [], `Found hardcoded hex colors outside tokens.css:\n${violations.join("\n")}`)
})

function extractCssFunctionCalls(
  source: string,
  fnPattern: RegExp,
): Array<{ name: string; args: string; full: string; index: number }> {
  const results: Array<{ name: string; args: string; full: string; index: number }> = []
  let match: RegExpExecArray | null
  while ((match = fnPattern.exec(source)) !== null) {
    const startIdx = match.index
    const openParenIdx = startIdx + match[0].length - 1
    let depth = 1
    let i = openParenIdx + 1
    while (i < source.length && depth > 0) {
      const ch = source[i]
      if (ch === "(") depth += 1
      else if (ch === ")") depth -= 1
      i += 1
    }
    if (depth === 0) {
      const args = source.slice(openParenIdx + 1, i - 1).trim()
      results.push({
        name: match[1].toLowerCase(),
        args,
        full: source.slice(startIdx, i),
        index: startIdx,
      })
    }
  }
  return results
}

function splitCssTopLevelComma(value: string): string[] {
  const parts: string[] = []
  let current = ""
  let depth = 0
  for (let i = 0; i < value.length; i += 1) {
    const ch = value[i]
    if (ch === "(") depth += 1
    else if (ch === ")") depth -= 1
    if (ch === "," && depth === 0) {
      if (current.trim()) parts.push(current.trim())
      current = ""
    } else {
      current += ch
    }
  }
  if (current.trim()) parts.push(current.trim())
  return parts
}

function isApprovedBoxShadowLayer(layer: string): boolean {
  const trimmed = layer.trim().replace(/\s+/g, " ")
  if (/^var\(--shadow-[a-z0-9-]+\)$/.test(trimmed)) return true

  // Token-only ring: optional `inset`, 2-4 lengths with zero blur radius, and a token-backed color
  // e.g. `0 0 0 2px var(--reader)`, `inset 0 0 0 0.5px var(--hairline)`, `inset 0 -2px 0 var(--focus-ring)`,
  // `0 0 0 3px color-mix(in srgb, var(--ok) 22%, transparent)`,
  // `inset 0 0 0 1px hsl(var(--tag-hue) var(--tag-s) var(--tag-l) / 0.35)`
  const ringMatch = trimmed.match(
    /^(?:inset\s+)?(?<offsetX>-?(?:\d+(?:\.\d+)?|\.\d+)(?:px|rem|em)?|0)\s+(?<offsetY>-?(?:\d+(?:\.\d+)?|\.\d+)(?:px|rem|em)?|0)\s+(?<blur>0(?:px|rem|em)?)(?:\s+(?<spread>-?(?:\d+(?:\.\d+)?|\.\d+)(?:px|rem|em)?|0))?\s+(?<color>.+)$/,
  )
  if (!ringMatch?.groups) return false
  const color = ringMatch.groups.color.trim()
  if (/^var\(--[a-zA-Z0-9_-]+\)$/.test(color)) return true
  if (/^color-mix\(.+\)$/.test(color) && /var\(--[a-zA-Z0-9_-]+\)/.test(color)) return true
  if (/^hsla?\(.+\)$/.test(color) && /var\(--[a-zA-Z0-9_-]+\)/.test(color)) return true
  return false
}

function extractDarkMediaBlock(source: string): string {
  const marker = /@media\s*\(\s*prefers-color-scheme\s*:\s*dark\s*\)\s*\{/g
  const match = marker.exec(source)
  if (!match) return ""
  const openBraceIdx = match.index + match[0].length - 1
  let depth = 1
  let i = openBraceIdx + 1
  while (i < source.length && depth > 0) {
    const ch = source[i]
    if (ch === "{") depth += 1
    else if (ch === "}") depth -= 1
    i += 1
  }
  return depth === 0 ? source.slice(openBraceIdx + 1, i - 1) : ""
}

test("no CSS file outside tokens.css contains static rgb(), rgba(), hsl(), hsla(), or oklch() literals", () => {
  const cssFiles = walkFiles(WEB_SRC_DIR, ".css")
  const violations: string[] = []

  for (const file of cssFiles) {
    if (file === TOKENS_CSS_PATH) continue
    const rel = path.relative(WEB_SRC_DIR, file)
    const clean = stripCssComments(fs.readFileSync(file, "utf8"))
    const calls = extractCssFunctionCalls(clean, /\b(rgba?|hsla?|oklch)\(/gi)
    for (const call of calls) {
      // Allow dynamic per-tag hsl()/hsla() rules driven by CSS custom properties (e.g. --tag-hue)
      if ((call.name === "hsl" || call.name === "hsla") && /var\(\s*--[a-zA-Z0-9_-]+/.test(call.args)) {
        continue
      }
      violations.push(
        `${rel}:${lineNumberAt(clean, call.index)} hardcodes ${call.full} — define a semantic token in src/web/src/tokens.css`,
      )
    }
  }

  assert.deepEqual(
    violations,
    [],
    `Found static color function literals outside tokens.css:\n${violations.join("\n")}`,
  )
})

test("all box-shadow declarations outside tokens.css use --shadow-* tokens or approved keywords/token-only rings", () => {
  const cssFiles = walkFiles(WEB_SRC_DIR, ".css")
  const violations: string[] = []

  for (const file of cssFiles) {
    if (file === TOKENS_CSS_PATH) continue
    const rel = path.relative(WEB_SRC_DIR, file)
    const clean = stripCssComments(fs.readFileSync(file, "utf8"))
    for (const match of clean.matchAll(/(?:^|[;{\s])box-shadow\s*:\s*([^;{}]+)/g)) {
      const value = match[1].trim()
      if (value === "none" || value === "inherit") continue
      const layers = splitCssTopLevelComma(value)
      const invalidLayers = layers.filter((layer) => !isApprovedBoxShadowLayer(layer))
      if (invalidLayers.length > 0) {
        violations.push(
          `${rel}:${lineNumberAt(clean, match.index ?? 0)} uses raw box-shadow: ${value.replace(/\s+/g, " ")} — use a --shadow-* token from src/web/src/tokens.css`,
        )
      }
    }
  }

  assert.deepEqual(violations, [], `Found untokenized box-shadow declarations:\n${violations.join("\n")}`)
})

test("all scrim, shadow, and overlay tokens in tokens.css define dark-mode overrides", () => {
  const clean = stripCssComments(fs.readFileSync(TOKENS_CSS_PATH, "utf8"))
  const darkBlock = extractDarkMediaBlock(clean)
  assert.ok(darkBlock.length > 0, "tokens.css must contain a @media (prefers-color-scheme: dark) block")

  const lightSection = clean.slice(0, clean.indexOf("@media"))
  const darkDefined = new Set<string>()
  for (const match of darkBlock.matchAll(/(--[a-zA-Z0-9_-]+)\s*:/g)) {
    darkDefined.add(match[1])
  }

  const requiredDarkPrefixes = ["--scrim-", "--shadow-", "--pdf-", "--attachment-", "--radix-gray-"]
  const missing: string[] = []
  for (const match of lightSection.matchAll(/(--[a-zA-Z0-9_-]+)\s*:/g)) {
    const token = match[1]
    if (requiredDarkPrefixes.some((prefix) => token.startsWith(prefix)) && !darkDefined.has(token)) {
      missing.push(token)
    }
  }

  assert.deepEqual(
    missing,
    [],
    `tokens.css is missing @media (prefers-color-scheme: dark) overrides for:\n${missing.join("\n")}`,
  )
})

test("all border-radius declarations outside tokens.css use --radius-* tokens or intentional pill/circle/inherit values", () => {
  const cssFiles = walkFiles(WEB_SRC_DIR, ".css")
  const violations: string[] = []
  const allowedValue = /^(var\(--radius-[a-z0-9-]+\)|999px|50%|inherit|0)$/

  for (const file of cssFiles) {
    if (file === TOKENS_CSS_PATH) continue
    const rel = path.relative(WEB_SRC_DIR, file)
    const clean = stripCssComments(fs.readFileSync(file, "utf8"))
    for (const match of clean.matchAll(/\bborder-radius\s*:\s*([^;{}]+)/g)) {
      const value = match[1].trim()
      if (!allowedValue.test(value)) {
        violations.push(`${rel}:${lineNumberAt(clean, match.index ?? 0)} uses raw border-radius: ${value}`)
      }
    }
  }

  assert.deepEqual(violations, [], `Found raw border-radius values:\n${violations.join("\n")}`)
})

test("all z-index declarations outside tokens.css reference --z-* layering tokens", () => {
  const cssFiles = walkFiles(WEB_SRC_DIR, ".css")
  const violations: string[] = []
  const allowedValue = /^(var\(--z-[a-z0-9-]+\)|auto|inherit)$/

  for (const file of cssFiles) {
    if (file === TOKENS_CSS_PATH) continue
    const rel = path.relative(WEB_SRC_DIR, file)
    const clean = stripCssComments(fs.readFileSync(file, "utf8"))
    for (const match of clean.matchAll(/\bz-index\s*:\s*([^;{}]+)/g)) {
      const value = match[1].trim()
      if (!allowedValue.test(value)) {
        violations.push(`${rel}:${lineNumberAt(clean, match.index ?? 0)} uses raw z-index: ${value}`)
      }
    }
  }

  assert.deepEqual(violations, [], `Found raw z-index values:\n${violations.join("\n")}`)
})

test("TSX components do not use static inline style={{...}} overrides", () => {
  const tsxFiles = walkFiles(WEB_SRC_DIR, ".tsx")
  const violations: string[] = []

  for (const file of tsxFiles) {
    const rel = path.relative(WEB_SRC_DIR, file)
    const source = fs.readFileSync(file, "utf8")
    for (const { body, line } of extractInlineStyleObjects(source)) {
      if (isStaticInlineStyleObject(body)) {
        violations.push(`${rel}:${line} uses static inline style={{ ${body} }}`)
      }
    }
  }

  assert.deepEqual(violations, [], `Found static inline style objects:\n${violations.join("\n")}`)
})

function extractKeyframesBlocks(source: string): Array<{ name: string; body: string; index: number }> {
  const results: Array<{ name: string; body: string; index: number }> = []
  const marker = /@keyframes\s+([a-zA-Z0-9_-]+)\s*\{/g
  let match: RegExpExecArray | null
  while ((match = marker.exec(source)) !== null) {
    const openBraceIdx = match.index + match[0].length - 1
    let depth = 1
    let i = openBraceIdx + 1
    while (i < source.length && depth > 0) {
      const ch = source[i]
      if (ch === "{") depth += 1
      else if (ch === "}") depth -= 1
      i += 1
    }
    if (depth === 0) {
      results.push({
        name: match[1],
        body: source.slice(openBraceIdx + 1, i - 1),
        index: match.index,
      })
    }
  }
  return results
}

test("all motion tokens defined in tokens.css are referenced across web stylesheets", () => {
  const tokensClean = stripCssComments(fs.readFileSync(TOKENS_CSS_PATH, "utf8"))
  const motionTokens = new Set<string>()
  for (const match of tokensClean.matchAll(/(--(?:dur|ease)-[a-zA-Z0-9_-]+)\s*:/g)) {
    motionTokens.add(match[1])
  }
  assert.ok(motionTokens.size > 0, "tokens.css must define --dur-* and --ease-* motion tokens")

  const cssFiles = walkFiles(WEB_SRC_DIR, ".css")
  const referenced = new Set<string>()
  for (const file of cssFiles) {
    if (file === TOKENS_CSS_PATH) continue
    const clean = stripCssComments(fs.readFileSync(file, "utf8"))
    for (const match of clean.matchAll(/var\(\s*(--(?:dur|ease)-[a-zA-Z0-9_-]+)/g)) {
      referenced.add(match[1])
    }
  }

  const unused = [...motionTokens].filter((token) => !referenced.has(token)).sort()
  assert.deepEqual(
    unused,
    [],
    `Found unused motion tokens in src/web/src/tokens.css:\n${unused.join("\n")}`,
  )
})

test("all transition and animation declarations outside tokens.css use --dur-* and --ease-* tokens without hardcoded durations", () => {
  const cssFiles = walkFiles(WEB_SRC_DIR, ".css")
  const violations: string[] = []
  const rawDurationPattern = /(?:^|[\s,(])(?:\d+(?:\.\d+)?|\.\d+)(?:ms|s)\b/i
  const durTokenPattern = /\bvar\(\s*--dur-[a-zA-Z0-9_-]+\s*\)/
  const easeTokenPattern = /\bvar\(\s*--ease-[a-zA-Z0-9_-]+\s*\)/
  const keywordOnly = /^(?:none|inherit|initial|unset)$/i

  for (const file of cssFiles) {
    if (file === TOKENS_CSS_PATH) continue
    const rel = path.relative(WEB_SRC_DIR, file)
    const clean = stripCssComments(fs.readFileSync(file, "utf8"))
    const declRe =
      /(?:^|[;{\s])(transition|transition-duration|transition-timing-function|animation|animation-duration|animation-timing-function)\s*:\s*([^;{}]+)/g
    for (const match of clean.matchAll(declRe)) {
      const prop = match[1]
      const rawValue = match[2].trim()
      const normalized = rawValue.replace(/\s+/g, " ")
      if (keywordOnly.test(normalized)) continue
      const line = lineNumberAt(clean, match.index ?? 0)

      if (prop === "transition" || prop === "animation") {
        if (rawDurationPattern.test(normalized)) {
          violations.push(
            `${rel}:${line} hardcodes duration in ${prop}: ${normalized} — use var(--dur-*) from src/web/src/tokens.css`,
          )
          continue
        }
        const layers = splitCssTopLevelComma(normalized)
        for (const layer of layers) {
          if (keywordOnly.test(layer.trim())) continue
          if (!durTokenPattern.test(layer) || !easeTokenPattern.test(layer)) {
            violations.push(
              `${rel}:${line} ${prop} layer "${layer}" must reference both var(--dur-*) and var(--ease-*) from src/web/src/tokens.css`,
            )
          }
        }
      } else if (prop === "transition-duration" || prop === "animation-duration") {
        if (normalized === "0") continue
        if (rawDurationPattern.test(normalized) || !durTokenPattern.test(normalized)) {
          violations.push(
            `${rel}:${line} uses untokenized ${prop}: ${normalized} — use var(--dur-*) from src/web/src/tokens.css`,
          )
        }
      } else if (prop === "transition-timing-function" || prop === "animation-timing-function") {
        if (!easeTokenPattern.test(normalized)) {
          violations.push(
            `${rel}:${line} uses untokenized ${prop}: ${normalized} — use var(--ease-*) from src/web/src/tokens.css`,
          )
        }
      }
    }
  }

  assert.deepEqual(
    violations,
    [],
    `Found hardcoded or untokenized CSS motion declarations:\n${violations.join("\n")}`,
  )
})

test("only one shared 360-degree spin @keyframes definition exists across web stylesheets", () => {
  const cssFiles = walkFiles(WEB_SRC_DIR, ".css")
  const spinKeyframes: string[] = []
  const spinRotationPattern = /rotate\(\s*-?(?:360deg|1turn)\s*\)/i

  for (const file of cssFiles) {
    const rel = path.relative(WEB_SRC_DIR, file)
    const clean = stripCssComments(fs.readFileSync(file, "utf8"))
    for (const block of extractKeyframesBlocks(clean)) {
      if (spinRotationPattern.test(block.body)) {
        spinKeyframes.push(`${rel}:${lineNumberAt(clean, block.index)} @keyframes ${block.name}`)
      }
    }
  }

  assert.equal(
    spinKeyframes.length,
    1,
    `Expected exactly 1 shared 360-degree spin @keyframes definition, found ${spinKeyframes.length}:\n${spinKeyframes.join("\n")}`,
  )
})
