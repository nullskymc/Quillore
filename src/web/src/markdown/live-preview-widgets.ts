import { WidgetType, type EditorView } from "@codemirror/view"
import katex from "katex"
import { deriveCheckboxAriaLabel, shouldCheckboxIgnoreEvent } from "../components/a11y/checkbox-a11y"
import { renderInlineMarkdown } from "./render"

export { deriveCheckboxAriaLabel }

export type LinkHandler = (href: string, wikiKey: string | null, anchorEl: HTMLElement, event: MouseEvent) => void
export type WikiHoverHandler = (wikiKey: string | null, anchorEl: HTMLElement) => void

export class MathWidget extends WidgetType {
  constructor(
    readonly tex: string,
    readonly displayMode: boolean,
    readonly pos: number,
    readonly livePreview = false,
  ) {
    super()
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

export class CheckboxWidget extends WidgetType {
  constructor(
    readonly checked: boolean,
    readonly bracketFrom: number,
    readonly label: string = "Task item",
  ) {
    super()
  }

  eq(other: CheckboxWidget): boolean {
    return (
      other.checked === this.checked &&
      other.bracketFrom === this.bracketFrom &&
      other.label === this.label
    )
  }

  private syncDOM(input: HTMLInputElement): void {
    input.checked = this.checked
    input.setAttribute("aria-label", this.label)
    input.dataset.bracketFrom = String(this.bracketFrom)
    input.dataset.checked = this.checked ? "1" : "0"
  }

  updateDOM(dom: HTMLElement): boolean {
    if (!(dom instanceof HTMLInputElement) || dom.type !== "checkbox") return false
    this.syncDOM(dom)
    return true
  }

  toDOM(view: EditorView): HTMLElement {
    const input = document.createElement("input")
    input.type = "checkbox"
    input.className = "cm-md-checkbox"
    input.tabIndex = 0
    this.syncDOM(input)

    let suppressNextClick = false
    const toggle = () => {
      const from = Number(input.dataset.bracketFrom)
      const isChecked = input.dataset.checked === "1"
      if (!Number.isFinite(from) || from < 0 || from + 3 > view.state.doc.length) return
      const nextChecked = !isChecked
      const next = nextChecked ? "[x]" : "[ ]"
      input.dataset.checked = nextChecked ? "1" : "0"
      input.checked = nextChecked
      view.dispatch({
        changes: { from, to: from + 3, insert: next },
      })
    }

    input.addEventListener("mousedown", (e) => {
      e.preventDefault()
      e.stopPropagation()
      suppressNextClick = true
      toggle()
    })
    input.addEventListener("click", (e) => {
      if (suppressNextClick) {
        suppressNextClick = false
        e.preventDefault()
        e.stopPropagation()
      }
    })
    input.addEventListener("keydown", (e) => {
      if (e.key === " " || e.key === "Spacebar" || e.key === "Enter") {
        e.preventDefault()
        e.stopPropagation()
        toggle()
      }
    })
    input.addEventListener("change", (e) => {
      e.stopPropagation()
      const isChecked = input.dataset.checked === "1"
      if (input.checked !== isChecked) {
        toggle()
      }
    })
    return input
  }

  ignoreEvent(event: Event): boolean {
    return shouldCheckboxIgnoreEvent(event as Event & { key?: string })
  }
}

export class HrWidget extends WidgetType {
  constructor(readonly pos: number) {
    super()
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
  constructor(
    readonly src: string,
    readonly alt: string,
    readonly pos: number,
  ) {
    super()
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
  constructor(
    readonly label: string,
    readonly href: string,
    readonly wikiKey: string | null,
    readonly pos: number,
    readonly onOpen: () => LinkHandler,
    readonly onHover: () => WikiHoverHandler,
  ) {
    super()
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
  constructor(
    readonly rows: string[][],
    readonly pos: number,
    readonly onOpen: () => LinkHandler = () => () => {},
    readonly onHover: () => WikiHoverHandler = () => () => {},
  ) {
    super()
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
