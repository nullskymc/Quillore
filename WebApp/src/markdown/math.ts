// TeX is tokenized before marked's escape pass. `\[`, `\(`, `\{`, `\}`, and
// `\\` are CommonMark escapes, so a later scan of the HTML cannot see them.
// Slots survive DOMPurify; KaTeX HTML is mounted afterwards because its layout
// depends on style attributes that the sanitizer strips.
import katex from "katex"
import type { TokenizerAndRendererExtension, Tokens } from "marked"
import { t } from "../i18n"

type MathToken = Tokens.Generic & { text: string; displayMode: boolean; block: boolean }

const BLOCK_DOLLAR = /^ {0,3}\$\$([\s\S]+?)\$\$[ \t]*(?:\r?\n|$)/
const BLOCK_BRACKET = /^ {0,3}\\\[([\s\S]+?)\\\][ \t]*(?:\r?\n|$)/
const INLINE_DOLLAR_DISPLAY = /^\$\$([\s\S]+?)\$\$(?!\$)/
const INLINE_DOLLAR = /^\$((?:\\[\s\S]|[^$\n\\])+)\$/
const INLINE_BRACKET = /^\\\[([\s\S]+?)\\\]/
const INLINE_PAREN = /^\\\(([\s\S]+?)\\\)/
// Display environments written bare in notes, without surrounding dollars.
const ENV = "(?:equation|align|gather|multline|eqnarray|flalign)\\*?"
const BLOCK_ENV = new RegExp(`^ {0,3}(\\\\begin\\{(${ENV})\\}[\\s\\S]+?\\\\end\\{\\2\\})[ \\t]*(?:\\r?\\n|$)`)
const INLINE_ENV = new RegExp(`^(\\\\begin\\{(${ENV})\\}[\\s\\S]+?\\\\end\\{\\2\\})`)
const ENV_AT = new RegExp(`^\\\\begin\\{(?:${ENV})\\}`)
const MATH_FENCE = /^(math|katex|tex)$/i
const svgIcon = (body: string) =>
  `<svg class="icon" width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${body}</svg>`
const COPY_ICON = svgIcon(
  '<rect width="14" height="14" x="8" y="8" rx="2"/><path d="M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2"/>',
)
const CHECK_ICON = svgIcon('<path d="M20 6 9 17l-5-5"/>')

function slot(token: MathToken): string {
  const tag = token.block ? "div" : "span"
  // Display formulas keep the markdown slice so the copy button can put it back.
  const raw = token.displayMode ? ` data-raw="${encodeURIComponent(token.raw.replace(/(?:\r?\n)+$/, ""))}"` : ""
  return (
    `<${tag} class="math-slot" data-display="${token.displayMode ? "1" : "0"}" ` +
    `data-tex="${encodeURIComponent(token.text)}"${raw}></${tag}>`
  )
}

function blockToken(raw: string, text: string): MathToken | undefined {
  const body = text.trim()
  if (!body) return
  return { type: "mathBlock", raw, text: body, displayMode: true, block: true }
}

function takeBlock(src: string): MathToken | undefined {
  const env = BLOCK_ENV.exec(src)
  if (env) return blockToken(env[0], env[1])
  const ranged = src.startsWith("$$") || /^ {0,3}\$\$/.test(src)
    ? BLOCK_DOLLAR.exec(src)
    : /^ {0,3}\\\[/.test(src)
      ? BLOCK_BRACKET.exec(src)
      : null
  if (!ranged) return
  return blockToken(ranged[0], ranged[1])
}

/** A ```math / ```katex / ```tex fence is a formula, not a code listing. */
export function renderMathFence(lang: string, text: string, raw = text): string | undefined {
  if (!MATH_FENCE.test(lang.trim())) return
  const body = text.replace(/\n$/, "").trim()
  if (!body) return
  return slot({ type: "mathBlock", raw, text: body, displayMode: true, block: true })
}

function previousChar(tokens: Tokens.Generic[]): string {
  for (let i = tokens.length - 1; i >= 0; i--) {
    const raw = tokens[i].raw
    if (raw) return raw[raw.length - 1]
  }
  return ""
}

function dollarIsMath(body: string): boolean {
  const trimmed = body.trim()
  if (!trimmed) return false
  // "$10, or $20$" is a price. "$ \alpha $" and "$ a + b $" are notes.
  if (/^\d/.test(trimmed) && /\s/.test(trimmed) && !/\\[A-Za-z]|[\^_{}]/.test(trimmed)) return false
  if (/^\s|\s$/.test(body) && !/[A-Za-z\\^_{}]/.test(trimmed)) return false
  return true
}

function takeInline(src: string, prev: string): MathToken | undefined {
  const env = src.startsWith("\\begin{") ? INLINE_ENV.exec(src) : null
  if (env) return { type: "mathInline", raw: env[0], text: env[1].trim(), displayMode: true, block: false }
  let match: RegExpExecArray | null = null
  let displayMode = false
  if (src.startsWith("$$")) {
    match = INLINE_DOLLAR_DISPLAY.exec(src)
    displayMode = true
  } else if (src.startsWith("\\[")) {
    match = INLINE_BRACKET.exec(src)
    displayMode = true
  } else if (src.startsWith("\\(")) {
    match = INLINE_PAREN.exec(src)
  } else if (src[0] === "$" && !/[0-9A-Za-z]/.test(prev)) {
    match = INLINE_DOLLAR.exec(src)
    if (match && !dollarIsMath(match[1])) match = null
  }
  if (!match) return
  const text = match[1].trim()
  if (!text) return
  return { type: "mathInline", raw: match[0], text, displayMode, block: false }
}

/** Where the next math delimiter begins, relative to the slice marked passes in. */
function mathStart(src: string): number | undefined {
  for (let i = 0; i < src.length; i++) {
    const c = src[i]
    if (c === "\\") {
      const n = src[i + 1]
      if (n === "[" || n === "(") return i
      if (src.startsWith("\\begin{", i) && ENV_AT.test(src.slice(i))) return i
      if (n) i++
      continue
    }
    if (c === "$") return i
  }
  return undefined
}

export const mathExtensions: TokenizerAndRendererExtension[] = [
  {
    name: "mathBlock",
    level: "block",
    tokenizer(src) {
      return takeBlock(src)
    },
    renderer(token) {
      return slot(token as MathToken)
    },
  },
  {
    name: "mathInline",
    level: "inline",
    start: mathStart,
    tokenizer(src, tokens) {
      return takeInline(src, previousChar(tokens as Tokens.Generic[]))
    },
    renderer(token) {
      return slot(token as MathToken)
    },
  },
]

/** Replace sanitizer-safe slots with KaTeX. Invalid TeX stays as source text. */
export function mountMath(root: ParentNode) {
  const doc = (root as Node).ownerDocument
  if (!doc) return
  root.querySelectorAll<HTMLElement>(".math-slot").forEach((el) => {
    let tex = ""
    try {
      tex = decodeURIComponent(el.getAttribute("data-tex") ?? "")
    } catch {
      tex = el.getAttribute("data-tex") ?? ""
    }
    const display = el.getAttribute("data-display") === "1"
    let source = ""
    try {
      source = decodeURIComponent(el.getAttribute("data-raw") ?? "")
    } catch {
      source = el.getAttribute("data-raw") ?? ""
    }
    const wrap = doc.createElement(el.tagName === "DIV" ? "div" : "span")
    wrap.className = display ? "math-display" : "math-inline"
    wrap.setAttribute("role", "math")
    wrap.setAttribute("aria-label", tex)
    try {
      wrap.innerHTML = katex.renderToString(tex, {
        displayMode: display,
        throwOnError: true,
        output: "html",
        trust: false,
        strict: "ignore",
      })
    } catch {
      const code = doc.createElement("code")
      code.className = "math-fallback"
      code.textContent = tex
      wrap.append(code)
    }
    if (source) {
      const frame = doc.createElement("span")
      frame.className = "math-frame"
      while (wrap.firstChild) frame.append(wrap.firstChild)
      const button = doc.createElement("button")
      button.type = "button"
      button.className = "math-copy"
      button.tabIndex = -1
      button.setAttribute("aria-label", t("copy"))
      button.setAttribute("data-copy", source)
      button.innerHTML = `<span class="math-copy-icon">${COPY_ICON}</span><span class="math-copy-check">${CHECK_ICON}</span>`
      frame.append(button)
      wrap.append(frame)
    }
    el.replaceWith(wrap)
    if (display) watchDisplayMath(wrap)
  })
}

const displayMath = new Set<HTMLElement>()
let displayObserver: ResizeObserver | null = null

function forgetDisplayMath(el: HTMLElement) {
  displayMath.delete(el)
  displayObserver?.unobserve(el)
  const formula = el.querySelector(".katex")
  if (formula) displayObserver?.unobserve(formula)
}

function watchDisplayMath(el: HTMLElement) {
  settleDisplayMath(el)
  if (typeof ResizeObserver === "undefined") return
  for (const node of displayMath) if (!node.isConnected) forgetDisplayMath(node)
  displayMath.add(el)
  displayObserver ??= new ResizeObserver(() => {
    for (const node of displayMath) {
      if (!node.isConnected) forgetDisplayMath(node)
      else settleDisplayMath(node)
    }
  })
  displayObserver.observe(el)
  const formula = el.querySelector(".katex")
  if (formula) displayObserver.observe(formula)
}

/** Scroll a display formula only when it is wider than the column. */
function settleDisplayMath(el: HTMLElement) {
  const needs = el.scrollWidth > el.clientWidth + 4
  if (needs !== el.classList.contains("math-scroll")) el.classList.toggle("math-scroll", needs)
}
