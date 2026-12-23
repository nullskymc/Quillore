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
    "--shadow-raised",
    "--shadow-card",
    "--shadow-card-hover",
    "--shadow-control",
    "--shadow-popover",
    "--shadow-modal",
    "--shadow-page",
    "--shadow-inset-card",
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

function extractColorFunctionCalls(source: string): Array<{ fn: string; args: string; raw: string; index: number }> {
  const results: Array<{ fn: string; args: string; raw: string; index: number }> = []
  const marker = /\b(rgba?|hsla?|oklch)\s*\(/gi
  let match: RegExpExecArray | null
  while ((match = marker.exec(source)) !== null) {
    const fn = match[1].toLowerCase()
    const openIdx = match.index + match[0].length - 1
    let depth = 1
    let i = openIdx + 1
    while (i < source.length && depth > 0) {
      if (source[i] === "(") depth += 1
      else if (source[i] === ")") depth -= 1
      i += 1
    }
    if (depth === 0) {
      const args = source.slice(openIdx + 1, i - 1).trim()
      const raw = source.slice(match.index, i)
      results.push({ fn, args, raw, index: match.index })
    }
  }
  return results
}

function isDynamicCssColorFunction(fn: string, args: string): boolean {
  if (fn !== "hsl" && fn !== "hsla") return false
  return /\bvar\(\s*--[a-zA-Z0-9_-]+/.test(args)
}

function splitTopLevelCssList(value: string): string[] {
  const parts: string[] = []
  let current = ""
  let depth = 0
  for (let i = 0; i < value.length; i += 1) {
    const ch = value[i]
    if (ch === "(") {
      depth += 1
      current += ch
    } else if (ch === ")") {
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

function isTokenOnlyColorExpression(expr: string): boolean {
  const trimmed = expr.trim()
  if (/^var\(\s*--[a-zA-Z0-9_-]+\s*\)$/.test(trimmed)) return true
  if (/^color-mix\(/i.test(trimmed) && /\bvar\(\s*--[a-zA-Z0-9_-]+/.test(trimmed)) {
    const colorCalls = extractColorFunctionCalls(trimmed)
    return colorCalls.every(({ fn, args }) => isDynamicCssColorFunction(fn, args))
  }
  if (/^hsla?\(/i.test(trimmed) && /\bvar\(\s*--[a-zA-Z0-9_-]+/.test(trimmed)) return true
  return false
}

function isAllowedBoxShadowLayer(layer: string): boolean {
  const normalized = layer.replace(/\s+/g, " ").trim()
  if (/^var\(\s*--shadow-[a-z0-9-]+\s*\)$/.test(normalized)) return true

  // Zero-blur ring: [inset] 0 0 0 <spread> <token-color>
  const ringMatch = normalized.match(/^(?:inset\s+)?0\s+0\s+0\s+-?\d+(?:\.\d+)?(?:px|rem|em)?\s+(.+)$/)
  if (ringMatch && isTokenOnlyColorExpression(ringMatch[1])) return true

  // Zero-blur underline/edge: [inset] 0 <offset-y> 0 <token-color>
  const edgeMatch = normalized.match(/^(?:inset\s+)?0\s+-?\d+(?:\.\d+)?(?:px|rem|em)?\s+0\s+(.+)$/)
  if (edgeMatch && isTokenOnlyColorExpression(edgeMatch[1])) return true

  return false
}

function extractDarkMediaBlocks(source: string): string {
  const blocks: string[] = []
  const marker = /@media\s*\(\s*prefers-color-scheme\s*:\s*dark\s*\)\s*\{/g
  let match: RegExpExecArray | null
  while ((match = marker.exec(source)) !== null) {
    let depth = 1
    let i = match.index + match[0].length
    const start = i
    while (i < source.length && depth > 0) {
      if (source[i] === "{") depth += 1
      else if (source[i] === "}") depth -= 1
      i += 1
    }
    if (depth === 0) {
      blocks.push(source.slice(start, i - 1))
    }
  }
  return blocks.join("\n")
}

test("no CSS file outside tokens.css contains static rgb(), rgba(), hsl(), hsla(), or oklch() color literals", () => {
  const cssFiles = walkFiles(WEB_SRC_DIR, ".css")
  const violations: string[] = []

  for (const file of cssFiles) {
    if (file === TOKENS_CSS_PATH) continue
    const rel = path.relative(WEB_SRC_DIR, file)
    const clean = stripCssComments(fs.readFileSync(file, "utf8"))
    for (const call of extractColorFunctionCalls(clean)) {
      if (isDynamicCssColorFunction(call.fn, call.args)) continue
      violations.push(
        `${rel}:${lineNumberAt(clean, call.index)} hardcodes ${call.raw} (define a semantic token in tokens.css)`,
      )
    }
  }

  assert.deepEqual(
    violations,
    [],
    `Found hardcoded color function literals outside tokens.css:\n${violations.join("\n")}`,
  )
})

test("all box-shadow declarations outside tokens.css use --shadow-* tokens, keywords, or token-only rings", () => {
  const cssFiles = walkFiles(WEB_SRC_DIR, ".css")
  const violations: string[] = []
  const allowedKeywords = /^(none|inherit|initial|unset)$/

  for (const file of cssFiles) {
    if (file === TOKENS_CSS_PATH) continue
    const rel = path.relative(WEB_SRC_DIR, file)
    const clean = stripCssComments(fs.readFileSync(file, "utf8"))
    for (const match of clean.matchAll(/\bbox-shadow\s*:\s*([^;{}]+)/g)) {
      const value = match[1].replace(/\s+/g, " ").trim()
      if (allowedKeywords.test(value)) continue
      const layers = splitTopLevelCssList(value)
      if (layers.length === 0 || !layers.every((layer) => isAllowedBoxShadowLayer(layer))) {
        violations.push(
          `${rel}:${lineNumberAt(clean, match.index ?? 0)} uses raw box-shadow: ${value} (use a --shadow-* token from tokens.css)`,
        )
      }
    }
  }

  assert.deepEqual(violations, [], `Found raw box-shadow declarations outside tokens.css:\n${violations.join("\n")}`)
})

test("all --scrim-* and --shadow-* tokens in tokens.css define dark-mode overrides", () => {
  const clean = stripCssComments(fs.readFileSync(TOKENS_CSS_PATH, "utf8"))
  const darkBlock = extractDarkMediaBlocks(clean)
  assert.ok(darkBlock.length > 0, "tokens.css must include a @media (prefers-color-scheme: dark) block")

  const lightSource = clean.replace(/@media\s*\(\s*prefers-color-scheme\s*:\s*dark\s*\)[\s\S]*$/g, "")
  const lightTokens = new Set<string>()
  for (const match of lightSource.matchAll(/(--(?:scrim|shadow)-[a-z0-9-]+)\s*:/g)) {
    lightTokens.add(match[1])
  }

  const darkTokens = new Set<string>()
  for (const match of darkBlock.matchAll(/(--(?:scrim|shadow)-[a-z0-9-]+)\s*:/g)) {
    darkTokens.add(match[1])
  }

  assert.ok(lightTokens.size > 0, "tokens.css must define --scrim-* and --shadow-* tokens")

  const missingDark: string[] = []
  for (const token of [...lightTokens].sort()) {
    if (!darkTokens.has(token)) {
      missingDark.push(`${token} is missing a dark-mode override in tokens.css`)
    }
  }

  assert.deepEqual(missingDark, [], `Missing dark-mode token overrides:\n${missingDark.join("\n")}`)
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
