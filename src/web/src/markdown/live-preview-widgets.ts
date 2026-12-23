import { WidgetType, type EditorView } from "@codemirror/view"
import katex from "katex"
import { renderInlineMarkdown } from "./render"

export type LinkHandler = (href: string, wikiKey: string | null, anchorEl: HTMLElement, event: MouseEvent) => void
export type WikiHoverHandler = (wikiKey: string | null, anchorEl: HTMLElement) => void

export class MathWidget extends WidgetType {
  readonly tex: string
  readonly displayMode: boolean
  readonly pos: number
  readonly livePreview: boolean

  constructor(tex: string, displayMode: boolean, pos: number, livePreview = false) {
    super()
    this.tex = tex
    this.displayMode = displayMode
    this.pos = pos
    this.livePreview = livePreview
  }

  eq(other: MathWidget): boolean {
    return (
      other.tex === this.tex &&
      other.displayMode === this.displayMode &&
      other.livePreview === this.livePreview &&
      other.pos === this.pos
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
        view.focus()
        view.dispatch({ selection: { anchor: this.pos } })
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
  readonly bracketFrom: number
  readonly taskLabel: string

  constructor(checked: boolean, bracketFrom: number, taskLabel = "") {
    super()
    this.checked = checked
    this.bracketFrom = bracketFrom
    this.taskLabel = taskLabel
  }

  eq(other: CheckboxWidget): boolean {
    return (
      other.checked === this.checked &&
      other.bracketFrom === this.bracketFrom &&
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
    input.setAttribute("data-bracket-from", String(this.bracketFrom))

    let toggled = false
    const toggle = (restoreFocus: boolean) => {
      if (toggled) return
      toggled = true
      const next = this.checked ? "[ ]" : "[x]"
      const bracketAttr = String(this.bracketFrom)
      view.dispatch({
        changes: { from: this.bracketFrom, to: this.bracketFrom + 3, insert: next },
      })
      if (restoreFocus && typeof requestAnimationFrame === "function") {
        requestAnimationFrame(() => {
          const replacement = view.dom?.querySelector<HTMLInputElement>(
            `input.cm-md-checkbox[data-bracket-from="${bracketAttr}"]`,
          )
          replacement?.focus()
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
  readonly pos: number

  constructor(pos: number) {
    super()
    this.pos = pos
  }

  eq(other: HrWidget): boolean {
    return other.pos === this.pos
  }

  toDOM(view: EditorView): HTMLElement {
    const el = document.createElement("div")
    el.className = "cm-md-hr"
    el.addEventListener("mousedown", (e) => {
      e.preventDefault()
      view.focus()
      view.dispatch({ selection: { anchor: this.pos } })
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
  readonly pos: number

  constructor(src: string, alt: string, pos: number) {
    super()
    this.src = src
    this.alt = alt
    this.pos = pos
  }

  eq(other: ImageWidget): boolean {
    return other.src === this.src && other.alt === this.alt && other.pos === this.pos
  }

  toDOM(view: EditorView): HTMLElement {
    const wrap = document.createElement("div")
    wrap.className = "cm-md-img-wrap"
    const img = document.createElement("img")
    img.className = "cm-md-img"
    img.src = this.src
    img.alt = this.alt
    img.loading = "lazy"
    wrap.appendChild(img)
    wrap.addEventListener("mousedown", (e) => {
      e.preventDefault()
      view.focus()
      view.dispatch({ selection: { anchor: this.pos } })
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
  readonly pos: number
  readonly onOpen: () => LinkHandler
  readonly onHover: () => WikiHoverHandler

  constructor(
    label: string,
    href: string,
    wikiKey: string | null,
    pos: number,
    onOpen: () => LinkHandler,
    onHover: () => WikiHoverHandler,
  ) {
    super()
    this.label = label
    this.href = href
    this.wikiKey = wikiKey
    this.pos = pos
    this.onOpen = onOpen
    this.onHover = onHover
  }

  eq(other: LinkWidget): boolean {
    return (
      other.label === this.label &&
      other.href === this.href &&
      other.wikiKey === this.wikiKey &&
      other.pos === this.pos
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
        this.onHover()(this.wikiKey, a)
      })
      a.addEventListener("mouseleave", () => {
        this.onHover()(null, a)
      })
      a.addEventListener("focus", () => {
        this.onHover()(this.wikiKey, a)
      })
      a.addEventListener("blur", () => {
        this.onHover()(null, a)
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
  readonly pos: number
  readonly onOpen: () => LinkHandler
  readonly onHover: () => WikiHoverHandler

  constructor(
    rows: string[][],
    pos: number,
    onOpen: () => LinkHandler = () => () => {},
    onHover: () => WikiHoverHandler = () => () => {},
  ) {
    super()
    this.rows = rows
    this.pos = pos
    this.onOpen = onOpen
    this.onHover = onHover
  }

  eq(other: TableWidget): boolean {
    return other.pos === this.pos && JSON.stringify(other.rows) === JSON.stringify(this.rows)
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
              this.onHover()(wikiKey, linkEl)
            })
            linkEl.addEventListener("mouseleave", () => {
              this.onHover()(null, linkEl)
            })
            linkEl.addEventListener("focus", () => {
              this.onHover()(wikiKey, linkEl)
            })
            linkEl.addEventListener("blur", () => {
              this.onHover()(null, linkEl)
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
      view.focus()
      view.dispatch({ selection: { anchor: this.pos } })
    })
    return wrap
  }

  ignoreEvent(): boolean {
    return true
  }
}
