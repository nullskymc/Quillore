// Document Markdown renderer adapted from Aureways: marked lexes top-level
// blocks; DOMPurify sanitizes each block; KaTeX mounts after sanitize; Shiki
// highlights finished code blocks lazily.
import DOMPurify from "dompurify"
import { Marked, Renderer, type Token, type Tokens } from "marked"
import { CHECK_ICON_BODY, COPY_ICON_BODY, svgIconHtml } from "../components/Icons"
import { t } from "../i18n"
import { canonicalLang, highlight } from "./highlight"
import { mathExtensions, mountMath, renderMathFence } from "./math"

const escapeHTML = (s: string) =>
  s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;")

const CODE_COPY_HTML =
  `<span class="code-copy-icon">${svgIconHtml(COPY_ICON_BODY, 13)}</span>` +
  `<span class="code-copy-check">${svgIconHtml(CHECK_ICON_BODY, 13)}</span>`

const codeBlockHTML = (label: string, text: string) =>
  `<div class="code-block" data-lang="${escapeHTML(label)}">` +
  `<div class="code-head"><span class="code-lang">${escapeHTML(label || "text")}</span>` +
  `<button class="code-copy" type="button" tabindex="-1" title="${escapeHTML(t("copy"))}" aria-label="${escapeHTML(t("copy"))}"></button></div>` +
  `<pre><code>${escapeHTML(text.replace(/\n$/, ""))}</code></pre></div>`

// Jekyll/Hugo-style YAML at the very top of a file. The body must hold at
// least one `key:` line, so a document that merely opens with a rule and a
// short paragraph keeps rendering as Markdown.
const FRONT_MATTER = /^---[ \t]*\r?\n([\s\S]*?)\r?\n(?:---|\.\.\.)[ \t]*(?:\r?\n|$)/
const YAML_KEY = /^[ \t]*[^\s#:][^:\n]*:(?:[ \t]|$)/m

export function splitFrontMatter(text: string): { raw: string; yaml: string; body: string } | null {
  const m = FRONT_MATTER.exec(text)
  if (!m || !YAML_KEY.test(m[1])) return null
  return { raw: m[0], yaml: m[1], body: text.slice(m[0].length) }
}

const marked = new Marked({ gfm: true, breaks: false, async: false })
marked.use({
  extensions: [...mathExtensions],
  renderer: {
    code(token: Tokens.Code) {
      const { text } = token
      const label = (token.lang ?? "").trim().split(/\s+/)[0]
      const math = renderMathFence(label, text, token.raw)
      if (math) return math
      return codeBlockHTML(label, text)
    },
    table(token: Tokens.Table) {
      const html = Renderer.prototype.table.call(this, token)
      return `<div class="table-wrap">${html}</div>`
    },
  },
})

const purify = (html: string) =>
  DOMPurify.sanitize(html, { ADD_ATTR: ["target", "type"], FORBID_TAGS: ["style", "form", "input"] })

// Documents keep GFM checkboxes. They are forced disabled so a note cannot
// embed a working form control.
const purifyDocument = (html: string) =>
  DOMPurify.sanitize(html, {
    ADD_TAGS: ["input"],
    ADD_ATTR: ["target", "type", "checked", "disabled"],
    FORBID_TAGS: ["style", "form"],
  })

function lockInputs(root: HTMLElement) {
  root.querySelectorAll("input").forEach((el) => {
    if ((el.getAttribute("type") || "").toLowerCase() !== "checkbox") {
      el.remove()
      return
    }
    el.disabled = true
    el.removeAttribute("formaction")
    el.removeAttribute("form")
    el.removeAttribute("name")
  })
}

interface Block {
  raw: string
  el: HTMLElement | null
  highlighted: boolean
}

export class MarkdownView {
  private raw = ""
  private lastLocale = ""
  private blocks: Block[] = []
  private disposed = false

  constructor(readonly root: HTMLElement) {
    root.classList.add("md")
  }

  set(text: string, localeKey = "") {
    if (text === this.raw && localeKey === this.lastLocale && this.blocks.length) return
    if (localeKey !== this.lastLocale) {
      this.blocks = []
      this.root.textContent = ""
    }
    this.raw = text
    this.lastLocale = localeKey
    this.render()
  }

  dispose() {
    this.disposed = true
  }

  render() {
    if (this.disposed) return
    let src = this.raw
    const next: Block[] = []
    const front = splitFrontMatter(src)
    if (front) {
      src = front.body
      // NUL keeps this key from ever equalling a marked token's raw text.
      const raw = "\0front\0" + front.raw
      const prev = this.blocks[0]
      next.push(prev?.raw === raw ? prev : { raw, el: renderFrontMatter(front.yaml), highlighted: false })
    }
    const tokens = marked.lexer(src)
    const links = (tokens as unknown as { links: Tokens.Generic["links"] }).links

    for (const token of tokens) {
      const prev = this.blocks[next.length]
      if (prev && prev.raw === token.raw) next.push(prev)
      else next.push({ raw: token.raw, el: renderToken(token, links), highlighted: false })
    }

    const keep = new Set(next.map((b) => b.el).filter(Boolean))
    for (const b of this.blocks) if (b.el && !keep.has(b.el)) b.el.remove()
    let cursor: ChildNode | null = this.root.firstChild
    for (const b of next) {
      if (!b.el) continue
      if (b.el !== cursor) this.root.insertBefore(b.el, cursor)
      else cursor = cursor.nextSibling
    }
    this.blocks = next

    for (const b of next) {
      if (b.el && !b.highlighted) {
        b.highlighted = true
        b.el.querySelectorAll<HTMLElement>(".code-block").forEach((block) => {
          void highlightBlock(block)
        })
      }
    }
  }
}

function renderToken(token: Token, links: Tokens.Generic["links"]): HTMLElement | null {
  if (token.type === "space") return null
  const list = [token] as Token[] & { links: unknown }
  list.links = links ?? {}
  const div = document.createElement("div")
  div.className = "blk"
  const html = marked.parser(list as never)
  div.innerHTML = purifyDocument(html)
  lockInputs(div)
  mountCodeCopy(div)
  mountMath(div)
  return div
}

function mountCodeCopy(root: HTMLElement): void {
  root.querySelectorAll<HTMLButtonElement>(".code-copy").forEach((button) => {
    button.innerHTML = CODE_COPY_HTML
  })
}

/** Folded by default: metadata matters less than the prose under it. */
function renderFrontMatter(yaml: string): HTMLElement {
  const div = document.createElement("div")
  div.className = "blk front-matter"
  div.innerHTML = purifyDocument(
    `<details><summary>${escapeHTML(t("frontMatter"))}</summary>${codeBlockHTML("yaml", yaml)}</details>`,
  )
  mountCodeCopy(div)
  return div
}

function highlightBlock(block: HTMLElement): Promise<void> {
  const lang = block.dataset.lang ?? ""
  const code = block.querySelector("code")
  if (!canonicalLang(lang) || !code) return Promise.resolve()
  return highlight(code.textContent ?? "", lang)
    .then((inner) => {
      if (inner !== null && block.isConnected) {
        code.innerHTML = purify(inner)
        code.classList.add("shiki")
      }
    })
    .catch((e) => console.warn("highlight failed", e))
}

/** Strip Markdown syntax into a clean single-line excerpt for overview cards. */
export function markdownPreview(markdown: string): string {
  const body = splitFrontMatter(markdown)?.body ?? markdown
  return body
    .replace(/^[ \t]*(?:```|~~~)[^\n]*$/gm, "")
    .replace(/!\[([^\]]*)\]\([^)]*\)/g, "$1")
    .replace(/\[([^\]]+)\]\([^)]*\)/g, "$1")
    .replace(/^[ \t]*#{1,6}[ \t]+/gm, "")
    .replace(/^[ \t]*>[ \t]?/gm, "")
    .replace(/^[ \t]*(?:[-*+]|\d+\.)[ \t]+(?:\[[ xX]\][ \t]+)?/gm, "")
    .replace(/(\*\*|__|~~|`|\$\$|\$)/g, "")
    .replace(/\*([^*\n]+)\*/g, "$1")
    .replace(/\s+/g, " ")
    .trim()
}
