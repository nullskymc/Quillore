import { defaultKeymap, history, historyKeymap } from "@codemirror/commands"
import { markdown, markdownLanguage } from "@codemirror/lang-markdown"
import { Compartment, type Extension } from "@codemirror/state"
import { EditorView, ViewPlugin, keymap, placeholder as cmPlaceholder, type ViewUpdate } from "@codemirror/view"
import type { Ref } from "preact"
import { memo } from "preact/compat"
import { useEffect, useImperativeHandle, useRef } from "preact/hooks"
import "./live-markdown.css"
import {
  LiveEditorController,
  LivePreviewEngine,
  type LiveCursorTrigger,
  type LiveMarkdownEditorHandle,
} from "../markdown/live-preview-engine"
import type { LinkHandler, WikiHoverHandler } from "../markdown/live-preview-widgets"

export type { LiveCursorTrigger, LiveMarkdownEditorHandle }

export interface LiveEditorComboboxProps {
  expanded: boolean
  controlsId?: string
  activeDescendantId?: string
  autocomplete?: "list" | "both" | "inline" | "none"
}

export function buildEditorContentAttributes(
  ariaLabel: string,
  comboboxProps?: LiveEditorComboboxProps | null,
): Record<string, string> {
  const attrs: Record<string, string> = { "aria-label": ariaLabel }
  if (comboboxProps?.expanded) {
    attrs.role = "combobox"
    attrs["aria-expanded"] = "true"
    attrs["aria-autocomplete"] = comboboxProps.autocomplete ?? "list"
    if (comboboxProps.controlsId) {
      attrs["aria-controls"] = comboboxProps.controlsId
    }
    if (comboboxProps.activeDescendantId) {
      attrs["aria-activedescendant"] = comboboxProps.activeDescendantId
    }
  }
  return attrs
}

export function buildEditorContentExtensions(
  ariaLabel: string,
  comboboxProps?: LiveEditorComboboxProps | null,
  placeholderText?: string,
): Extension[] {
  const extensions: Extension[] = [
    EditorView.contentAttributes.of(buildEditorContentAttributes(ariaLabel, comboboxProps)),
  ]
  if (placeholderText && !comboboxProps?.expanded) {
    extensions.push(cmPlaceholder(placeholderText))
  }
  return extensions
}

export const LiveMarkdownEditor = memo(function LiveMarkdownEditor({
  value,
  ariaLabel,
  comboboxProps,
  placeholderText,
  onChange,
  onTrigger,
  onKeyDown,
  onBlur,
  onLinkClick,
  onWikiHover,
  editorRef,
}: {
  value: string
  ariaLabel: string
  comboboxProps?: LiveEditorComboboxProps | null
  placeholderText?: string
  onChange: (next: string) => void
  onTrigger: (trigger: LiveCursorTrigger | null) => void
  onKeyDown?: (event: KeyboardEvent) => boolean
  onBlur?: () => void
  onLinkClick: LinkHandler
  onWikiHover: WikiHoverHandler
  editorRef?: Ref<LiveMarkdownEditorHandle>
}) {
  const hostRef = useRef<HTMLDivElement>(null)
  const controllerRef = useRef<LiveEditorController | null>(null)
  const viewRef = useRef<EditorView | null>(null)
  const contentAttrsCompartmentRef = useRef<Compartment | null>(null)
  const onChangeRef = useRef(onChange)
  const onTriggerRef = useRef(onTrigger)
  const onKeyDownRef = useRef(onKeyDown)
  const onBlurRef = useRef(onBlur)
  const onLinkRef = useRef(onLinkClick)
  const onHoverRef = useRef(onWikiHover)

  onChangeRef.current = onChange
  onTriggerRef.current = onTrigger
  onKeyDownRef.current = onKeyDown
  onBlurRef.current = onBlur
  onLinkRef.current = onLinkClick
  onHoverRef.current = onWikiHover

  useImperativeHandle(editorRef ?? null, () => ({
    focus: (pos) => controllerRef.current?.focus(pos),
    scrollToLine: (lineOneBased) => controllerRef.current?.scrollToLine(lineOneBased),
    wrapSelection: (prefix, suffix, placeholder) =>
      controllerRef.current?.wrapSelection(prefix, suffix, placeholder),
    prefixCurrentLine: (prefix) => controllerRef.current?.prefixCurrentLine(prefix),
    insertBlockSnippet: (snippet, cursorOffset) =>
      controllerRef.current?.insertBlockSnippet(snippet, cursorOffset),
    replaceRange: (from, to, text, cursorOffset) =>
      controllerRef.current?.replaceRange(from, to, text, cursorOffset),
    insertAtCursor: (text) => controllerRef.current?.insertAtCursor(text),
    getSelectionRange: () => controllerRef.current?.getSelectionRange() ?? { from: 0, to: 0 },
    getCoordsAtPos: (pos) => controllerRef.current?.getCoordsAtPos(pos) ?? null,
    getDoc: () => controllerRef.current?.getDoc() ?? "",
  }))

  useEffect(() => {
    const host = hostRef.current
    if (!host) return

    const engine = new LivePreviewEngine(
      () => onLinkRef.current,
      () => onHoverRef.current,
    )

    const listener = ViewPlugin.fromClass(
      class {
        update(update: ViewUpdate) {
          const ctrl = controllerRef.current
          if (update.docChanged && !ctrl?.isEmittingSuppressed && !update.view.composing) {
            onChangeRef.current(update.state.doc.toString())
          }
          if ((update.docChanged || update.selectionSet) && !update.view.composing) {
            onTriggerRef.current(LivePreviewEngine.detectTrigger(update.state))
          }
        }
      },
    )

    const domHandlers = EditorView.domEventHandlers({
      keydown(event) {
        if (onKeyDownRef.current?.(event)) {
          event.preventDefault()
          return true
        }
        return false
      },
      blur() {
        onBlurRef.current?.()
        return false
      },
    })

    const contentAttrsCompartment = new Compartment()
    contentAttrsCompartmentRef.current = contentAttrsCompartment

    const view = new EditorView({
      doc: value,
      parent: host,
      extensions: [
        markdown({ base: markdownLanguage }),
        history(),
        keymap.of([...defaultKeymap, ...historyKeymap]),
        EditorView.lineWrapping,
        contentAttrsCompartment.of(
          buildEditorContentExtensions(ariaLabel, comboboxProps, placeholderText),
        ),
        engine.createStateField(),
        listener,
        domHandlers,
      ],
    })

    const controller = new LiveEditorController(view)
    if (comboboxProps?.expanded) {
      view.contentDOM.removeAttribute("aria-multiline")
    } else {
      view.contentDOM.setAttribute("aria-multiline", "true")
    }
    viewRef.current = view
    controllerRef.current = controller
    return () => {
      controller.destroy()
      viewRef.current = null
      controllerRef.current = null
      contentAttrsCompartmentRef.current = null
    }
  }, [])

  // Update accessible name and combobox ARIA state dynamically
  useEffect(() => {
    const view = viewRef.current
    const compartment = contentAttrsCompartmentRef.current
    if (!view || !compartment) return
    view.dispatch({
      effects: compartment.reconfigure(
        buildEditorContentExtensions(ariaLabel, comboboxProps, placeholderText),
      ),
    })
    if (comboboxProps?.expanded) {
      view.contentDOM.removeAttribute("aria-multiline")
    } else {
      view.contentDOM.setAttribute("aria-multiline", "true")
    }
  }, [
    ariaLabel,
    comboboxProps?.expanded,
    comboboxProps?.controlsId,
    comboboxProps?.activeDescendantId,
    comboboxProps?.autocomplete,
    placeholderText,
  ])

  // Sync external document updates without disturbing IME composition
  useEffect(() => {
    controllerRef.current?.syncExternalDoc(value)
  }, [value])

  return <div ref={hostRef} className="lm-editor-host" />
})
