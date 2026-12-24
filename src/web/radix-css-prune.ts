import { readdirSync, readFileSync } from "node:fs"
import path from "node:path"
import postcss from "postcss"
import ts from "typescript"

// Single source of truth for @radix-ui/themes components used by Quillore.
// If you import a new component from "@radix-ui/themes", add it here along with
// its `.rt-*` component class prefix(es) so its styles are retained at build time.
export const RADIX_COMPONENT_CSS_PREFIXES: Readonly<Record<string, readonly string[]>> = {
  Badge: ["rt-Badge"],
  Button: ["rt-Button", "rt-BaseButton"],
  IconButton: ["rt-IconButton", "rt-BaseButton"],
  SegmentedControl: ["rt-SegmentedControl"],
  Separator: ["rt-Separator"],
  TextField: ["rt-TextField"],
  Theme: [],
}

// Shared internal Radix component/helper classes always retained alongside
// root `.radix-themes` rules, `.rt-reset` rules, and `@keyframes` animations.
export const RADIX_SHARED_CSS_PREFIXES: readonly string[] = [
  "rt-BaseButton",
  "rt-Spinner",
  "rt-VisuallyHidden",
]

export const ALLOWED_RADIX_COMPONENTS: ReadonlySet<string> = new Set(
  Object.keys(RADIX_COMPONENT_CSS_PREFIXES),
)

export const ALLOWED_RADIX_CSS_PREFIXES: readonly string[] = [
  ...new Set([
    ...Object.values(RADIX_COMPONENT_CSS_PREFIXES).flat(),
    ...RADIX_SHARED_CSS_PREFIXES,
  ]),
]

const RADIX_COMPONENT_CLASS_RE = /rt-[A-Z][A-Za-z0-9]*/g
const RADIX_RESPONSIVE_MEDIA_RE = /^\(min-width:\s*\d+px\)$/

export interface PruneRadixCssOptions {
  allowedPrefixes?: readonly string[]
  stripBreakpoints?: boolean
}

function isAllowedComponentClass(className: string, allowedPrefixes: readonly string[]): boolean {
  return allowedPrefixes.some((prefix) => className === prefix || className.startsWith(prefix))
}

/**
 * Prunes unused Radix component CSS rules from `@radix-ui/themes/components.css`.
 * Retains:
 * - All rules without `.rt-[A-Z]*` component classes (e.g. `.rt-reset`, `.radix-themes`, dark theme rules)
 * - All `@keyframes` animations
 * - Rules whose `.rt-[A-Z]*` component classes all match `allowedPrefixes`
 * Removes unused component rules, optionally strips unused responsive
 * `@media (min-width: ...)` blocks, and cleans up empty `@media`/`@supports` blocks.
 */
export function pruneRadixComponentsCss(
  css: string,
  options: PruneRadixCssOptions = {},
): string {
  const allowedPrefixes = options.allowedPrefixes ?? ALLOWED_RADIX_CSS_PREFIXES
  const stripBreakpoints = options.stripBreakpoints ?? true

  const root = postcss.parse(css)

  if (stripBreakpoints) {
    root.walkAtRules("media", (atRule) => {
      if (RADIX_RESPONSIVE_MEDIA_RE.test(atRule.params.trim())) {
        atRule.remove()
      }
    })
  }

  root.walkRules((rule) => {
    if (rule.parent?.type === "atrule" && rule.parent.name === "keyframes") {
      return
    }

    const keptSelectors = rule.selectors.filter((selector) => {
      const componentClasses = selector.match(RADIX_COMPONENT_CLASS_RE)
      if (!componentClasses || componentClasses.length === 0) {
        return true
      }
      return componentClasses.every((cls) => isAllowedComponentClass(cls, allowedPrefixes))
    })

    if (keptSelectors.length === 0) {
      rule.remove()
    } else if (keptSelectors.length !== rule.selectors.length) {
      rule.selectors = keptSelectors
    }
  })

  let removedEmptyAtRule = true
  while (removedEmptyAtRule) {
    removedEmptyAtRule = false
    root.walkAtRules((atRule) => {
      if (atRule.name === "keyframes") return
      if (atRule.nodes && atRule.nodes.length === 0) {
        atRule.remove()
        removedEmptyAtRule = true
      }
    })
  }

  return root.toString()
}

/**
 * Extracts runtime value imports from `@radix-ui/themes` in a TypeScript/TSX source string.
 * Ignores `import type` declarations and inline `type` import specifiers.
 */
export function extractRadixValueImports(sourceText: string, fileName = "file.tsx"): string[] {
  const scriptKind = fileName.endsWith(".tsx") ? ts.ScriptKind.TSX : ts.ScriptKind.TS
  const sourceFile = ts.createSourceFile(fileName, sourceText, ts.ScriptTarget.ESNext, false, scriptKind)
  const imported: string[] = []

  for (const statement of sourceFile.statements) {
    if (!ts.isImportDeclaration(statement)) continue
    if (!ts.isStringLiteral(statement.moduleSpecifier)) continue
    if (statement.moduleSpecifier.text !== "@radix-ui/themes") continue

    const clause = statement.importClause
    if (!clause || clause.isTypeOnly) continue

    if (clause.name) {
      imported.push("default")
    }

    const bindings = clause.namedBindings
    if (!bindings) continue

    if (ts.isNamespaceImport(bindings)) {
      imported.push("*")
    } else if (ts.isNamedImports(bindings)) {
      for (const specifier of bindings.elements) {
        if (specifier.isTypeOnly) continue
        const exportedName = specifier.propertyName?.text ?? specifier.name.text
        imported.push(exportedName)
      }
    }
  }

  return imported
}

function collectSourceFiles(dir: string): string[] {
  const results: string[] = []
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const fullPath = path.join(dir, entry.name)
    if (entry.isDirectory()) {
      results.push(...collectSourceFiles(fullPath))
    } else if (entry.isFile() && /\.(?:ts|tsx)$/.test(entry.name)) {
      results.push(fullPath)
    }
  }
  return results
}

export interface UnallowlistedRadixImport {
  file: string
  component: string
}

/**
 * Scans one or more directories for `.ts`/`.tsx` files importing runtime values
 * from `@radix-ui/themes` that are not present in `allowedComponents`.
 */
export function findUnallowlistedRadixImports(
  dirs: readonly string[],
  allowedComponents: ReadonlySet<string> = ALLOWED_RADIX_COMPONENTS,
): UnallowlistedRadixImport[] {
  const violations: UnallowlistedRadixImport[] = []

  for (const dir of dirs) {
    for (const file of collectSourceFiles(dir)) {
      const sourceText = readFileSync(file, "utf8")
      if (!sourceText.includes("@radix-ui/themes")) continue

      for (const component of extractRadixValueImports(sourceText, file)) {
        if (!allowedComponents.has(component)) {
          violations.push({ file, component })
        }
      }
    }
  }

  return violations
}
