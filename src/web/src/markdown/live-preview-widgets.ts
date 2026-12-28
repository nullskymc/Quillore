import { WidgetType, type EditorView } from "@codemirror/view"
import katex from "katex"
import { resolveFigureSrc } from "../lib/assetUrl"
import { renderInlineMarkdown } from "./render"

export type LinkHandler = (href: string, wikiKey: string | null, anchorEl: HTMLElement, event: MouseEvent) => void
export type WikiHoverTrigger = "pointer" | "focus"
export type WikiHoverHandler = (wikiKey: string | null, anchorEl: HTMLElement, trigger?: WikiHoverTrigger) => void

function clampDocPos(view: EditorView, pos: number): number {
  return Math.max(0, Math.min(view.state.doc.length, pos))
}

function resolveWidgetPos(view: EditorView, dom: HTMLElement): number | null {
  if (dom.isConnected === false) return null
  try {
    const pos = view.posAtDOM(dom)
    if (typeof pos !== "number" || !Number.isFinite(pos)) return null
    return clampDocPos(view, pos)
  } catch {
    return null
  }
}

export class MathWidget extends WidgetType {
  readonly tex: string
  readonly displayMode: boolean
  readonly cursorOffset: number
  readonly livePreview: boolean

  constructor(tex: string, displayMode: boolean, cursorOffset = 0, livePreview = false) {
    super()
    this.tex = tex
    this.displayMode = displayMode
    this.cursorOffset = cursorOffset
    this.livePreview = livePreview
  }

  eq(other: MathWidget): boolean {
    return (
      other.tex === this.tex &&
      other.displayMode === this.displayMode &&
      other.livePreview === this.livePreview &&
      other.cursorOffset === this.cursorOffset
    )
  }

  toDOM(view: EditorView): HTMLElement {
    const el = document.createElement(this.displayMode ? "div" : "span")
    el.className = this.livePreview
      ? "cm-math-preview-live"
      : this.displayMode
        ? "cm-math-block"
        : "cm-math-inline"
    try {
      katex.render(this.tex.trim() || "\\text{…}", el, {
        displayMode: this.displayMode,
        throwOnError: false,
        strict: "ignore",
      })
    } catch {
      el.textContent = this.tex
    }
    if (!this.livePreview) {
      el.addEventListener("mousedown", (e) => {
        e.preventDefault()
        const basePos = resolveWidgetPos(view, el)
        if (basePos === null) return
        const target = clampDocPos(view, basePos + this.cursorOffset)
        view.focus()
        view.dispatch({ selection: { anchor: target } })
      })
    }
    return el
  }

  ignoreEvent(): boolean {
    return true
  }
}

export function resolveCheckboxAriaLabel(taskLabel: string): string {
  const cleaned = taskLabel
    .replace(/\[\[([^\]|]+)(?:\|([^\]]+))?\]\]/g, (_m, key: string, alias?: string) => alias ?? key)
    .replace(/\[([^\]]+)\]\([^)]+\)/g, "$1")
    .replace(/[*_~`]+/g, "")
    .replace(/\s+/g, " ")
    .trim()
  return cleaned || "Toggle task"
}

export class CheckboxWidget extends WidgetType {
  readonly checked: boolean
  readonly bracketOffset: number
  readonly taskLabel: string

  constructor(checked: boolean, bracketOffset: number, taskLabel = "") {
    super()
    this.checked = checked
    this.bracketOffset = bracketOffset
    this.taskLabel = taskLabel
  }

  eq(other: CheckboxWidget): boolean {
    return (
      other.checked === this.checked &&
      other.bracketOffset === this.bracketOffset &&
      other.taskLabel === this.taskLabel
    )
  }

  toDOM(view: EditorView): HTMLElement {
    const input = document.createElement("input")
    input.type = "checkbox"
    input.className = "cm-md-checkbox"
    input.checked = this.checked
    input.tabIndex = 0
    input.setAttribute("aria-label", resolveCheckboxAriaLabel(this.taskLabel))
    input.setAttribute("data-bracket-offset", String(this.bracketOffset))

    let toggled = false
    const toggle = (restoreFocus: boolean) => {
      if (toggled) return
      const basePos = resolveWidgetPos(view, input)
      if (basePos === null) return
      const from = basePos + this.bracketOffset
      const to = from + 3
      if (from < 0 || to > view.state.doc.length) return
      toggled = true
      const next = this.checked ? "[ ]" : "[x]"
      const targetPos = from
      view.dispatch({
        changes: { from, to, insert: next },
      })
      if (restoreFocus && typeof requestAnimationFrame === "function") {
        requestAnimationFrame(() => {
          const candidates = view.dom?.querySelectorAll<HTMLInputElement>("input.cm-md-checkbox")
          if (!candidates) return
          for (const el of candidates) {
            const p = resolveWidgetPos(view, el)
            if (p !== null && p + Number(el.getAttribute("data-bracket-offset") ?? "0") === targetPos) {
              el.focus()
              return
            }
          }
        })
      }
    }

    input.addEventListener("mousedown", (e) => {
      e.preventDefault()
      toggle(false)
    })
    input.addEventListener("change", () => {
      const hasFocus = typeof document !== "undefined" && document.activeElement === input
      toggle(hasFocus)
    })
    input.addEventListener("keydown", (e) => {
      if (e.key === " " || e.key === "Enter") {
        e.preventDefault()
        e.stopPropagation()
        toggle(true)
      }
    })
    return input
  }

  ignoreEvent(event?: Event): boolean {
    if (!event) return true
    if (event.type === "keydown") {
      const key = (event as KeyboardEvent).key
      return key === " " || key === "Enter" || key === "Tab"
    }
    return (
      event.type === "mousedown" ||
      event.type === "pointerdown" ||
      event.type === "click" ||
      event.type === "change" ||
      event.type === "focus" ||
      event.type === "blur"
    )
  }
}

export class HrWidget extends WidgetType {
  constructor() {
    super()
  }

  eq(_other: HrWidget): boolean {
    return true
  }

  toDOM(view: EditorView): HTMLElement {
    const el = document.createElement("div")
    el.className = "cm-md-hr"
    el.addEventListener("mousedown", (e) => {
      e.preventDefault()
      const pos = resolveWidgetPos(view, el)
      if (pos === null) return
      view.focus()
      view.dispatch({ selection: { anchor: pos } })
    })
    return el
  }

  ignoreEvent(): boolean {
    return true
  }
}

export class ImageWidget extends WidgetType {
  readonly src: string
  readonly alt: string

  constructor(src: string, alt: string) {
    super()
    this.src = src
    this.alt = alt
  }

  eq(other: ImageWidget): boolean {
    return other.src === this.src && other.alt === this.alt
  }

  toDOM(view: EditorView): HTMLElement {
    const wrap = document.createElement("div")
    wrap.className = "cm-md-img-wrap"
    const img = document.createElement("img")
    img.className = "cm-md-img"
    img.src = resolveFigureSrc(this.src)
    img.alt = this.alt
    img.loading = "lazy"
    wrap.appendChild(img)
    wrap.addEventListener("mousedown", (e) => {
      e.preventDefault()
      const pos = resolveWidgetPos(view, wrap)
      if (pos === null) return
      view.focus()
      view.dispatch({ selection: { anchor: pos } })
    })
    return wrap
  }

  ignoreEvent(): boolean {
    return true
  }
}

export class LinkWidget extends WidgetType {
  readonly label: string
  readonly href: string
  readonly wikiKey: string | null
  readonly onOpen: () => LinkHandler
  readonly onHover: () => WikiHoverHandler

  constructor(
    label: string,
    href: string,
    wikiKey: string | null,
    onOpen: () => LinkHandler,
    onHover: () => WikiHoverHandler,
  ) {
    super()
    this.label = label
    this.href = href
    this.wikiKey = wikiKey
    this.onOpen = onOpen
    this.onHover = onHover
  }

  eq(other: LinkWidget): boolean {
    return (
      other.label === this.label &&
      other.href === this.href &&
      other.wikiKey === this.wikiKey
    )
  }

  toDOM(): HTMLElement {
    const a = document.createElement("a")
    a.className = this.wikiKey ? "cm-md-wiki wiki-link" : "cm-md-link"
    a.textContent = this.label
    a.href = this.href
    if (this.wikiKey) {
      a.setAttribute("data-cite-key", this.wikiKey)
      a.addEventListener("mouseenter", () => {
        this.onHover()(this.wikiKey, a, "pointer")
      })
      a.addEventListener("mouseleave", () => {
        this.onHover()(null, a, "pointer")
      })
      a.addEventListener("focus", () => {
        this.onHover()(this.wikiKey, a, "focus")
      })
      a.addEventListener("blur", () => {
        this.onHover()(null, a, "focus")
      })
    }
    a.addEventListener("click", (e) => {
      e.preventDefault()
      e.stopPropagation()
      this.onOpen()(this.href, this.wikiKey, a, e)
    })
    return a
  }

  ignoreEvent(): boolean {
    return true
  }
}

export class TableWidget extends WidgetType {
  readonly rows: string[][]
  readonly onOpen: () => LinkHandler
  readonly onHover: () => WikiHoverHandler

  constructor(
    rows: string[][],
    onOpen: () => LinkHandler = () => () => {},
    onHover: () => WikiHoverHandler = () => () => {},
  ) {
    super()
    this.rows = rows
    this.onOpen = onOpen
    this.onHover = onHover
  }

  eq(other: TableWidget): boolean {
    if (other.rows.length !== this.rows.length) return false
    for (let r = 0; r < this.rows.length; r += 1) {
      const a = this.rows[r]
      const b = other.rows[r]
      if (a.length !== b.length) return false
      for (let c = 0; c < a.length; c += 1) {
        if (a[c] !== b[c]) return false
      }
    }
    return true
  }

  toDOM(view: EditorView): HTMLElement {
    const wrap = document.createElement("div")
    wrap.className = "cm-md-table-wrap"
    const table = document.createElement("table")
    table.className = "cm-md-table"
    this.rows.forEach((cells, rIdx) => {
      const tr = document.createElement("tr")
      const tag = rIdx === 0 ? "th" : "td"
      cells.forEach((cell) => {
        const td = document.createElement(tag)
        renderInlineMarkdown(td, cell.trim())
        td.querySelectorAll<HTMLElement>("a[href], area[href], [xlink\\:href]").forEach((linkEl) => {
          const href =
            linkEl.getAttribute("href") ??
            linkEl.getAttributeNS("http://www.w3.org/1999/xlink", "href") ??
            linkEl.getAttribute("xlink:href") ??
            ""
          const wikiKey = linkEl.getAttribute("data-cite-key")
          linkEl.classList.add(wikiKey ? "cm-md-wiki" : "cm-md-link")
          if (wikiKey) {
            linkEl.addEventListener("mouseenter", () => {
              this.onHover()(wikiKey, linkEl, "pointer")
            })
            linkEl.addEventListener("mouseleave", () => {
              this.onHover()(null, linkEl, "pointer")
            })
            linkEl.addEventListener("focus", () => {
              this.onHover()(wikiKey, linkEl, "focus")
            })
            linkEl.addEventListener("blur", () => {
              this.onHover()(null, linkEl, "focus")
            })
          }
          linkEl.addEventListener("mousedown", (e) => {
            e.stopPropagation()
          })
          linkEl.addEventListener("click", (e) => {
            e.preventDefault()
            e.stopPropagation()
            this.onOpen()(href, wikiKey, linkEl, e)
          })
        })
        tr.appendChild(td)
      })
      table.appendChild(tr)
    })
    table.addEventListener("click", (e) => {
      const target = e.target as Element | null
      if (target?.closest("a, area, [xlink\\:href]")) {
        e.preventDefault()
        e.stopPropagation()
      }
    })
    wrap.appendChild(table)
    wrap.addEventListener("mousedown", (e) => {
      if ((e.target as Element | null)?.closest("a, area, [xlink\\:href]")) return
      e.preventDefault()
      const pos = resolveWidgetPos(view, wrap)
      if (pos === null) return
      view.focus()
      view.dispatch({ selection: { anchor: pos } })
    })
    return wrap
  }

  ignoreEvent(): boolean {
    return true
  }
}
