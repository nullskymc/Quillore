import { Button } from "@radix-ui/themes"
import type { JSX } from "preact"
import { memo } from "preact/compat"
import { useCallback, useEffect, useMemo, useRef, useState } from "preact/hooks"
import { annotations, deleteAnnotationWithUndo, updateAnnotation, type PdfAnnotation } from "../annotations-state"
import { bridgeAvailable, callBridge } from "../bridge"
import { figureUrl } from "../lib/assetUrl"
import { invokePdfController } from "../lib/pdfController"
import { useNoteSession, usePendingPdfExcerpts } from "../lib/useNoteSession"
import { showEditToast, updateItemState } from "../edit-state"
import { locale, t } from "../i18n"
import { citeKey, splitPaperTitle } from "../library"
import { itemsSignal } from "../library-data"
import { MarkdownNoteDocument, type OutlineHeading } from "../markdown/note-document"
import type { WikiHoverTrigger } from "../markdown/live-preview-widgets"
import {
  enterStudio,
  studioPdfState,
} from "../state"
import type { LibraryItem } from "../types"
import { isRectVisibleInContainer, type AnchorRectLike } from "./anchored-position"
import { AnchoredPopover } from "./AnchoredPopover"
import { usePresenceSnapshot } from "./useAnimatedPresence"
import { computeRovingIndex } from "./AriaPrimitives"
import { copyToClipboard } from "./Annotations"
import { AnnotationsIcon, CheckIcon, CopyIcon, OutlineIcon, PenIcon, PlusIcon, TrashIcon } from "./Icons"
import {
  LiveMarkdownEditor,
  type LiveCursorTrigger,
  type LiveEditorComboboxProps,
  type LiveMarkdownEditorHandle,
} from "./LiveMarkdownEditor"
import { AccessibleIconButton } from "./a11y/AccessibleIconButton"
import { HighlightColorPicker } from "./a11y/HighlightColorPicker"
import { StatusRegion } from "./a11y/StatusRegion"
import { ToolbarActionButton } from "./a11y/ToolbarActionButton"
import { NoteEditorSkeleton } from "./LoadingSkeletons"
import { compactNoteLabel } from "./note-label"
import "../markdown/markdown.css"
import "./annotations.css"
import "./notion-note.css"

type SlashCommand = {
  id: string
  badge: string
  title: string
  desc: string
  keywords: string
  snippet: string
  cursorOffset: number
}

type ActiveTrigger =
  | { kind: "slash"; query: string; start: number }
  | { kind: "wiki"; query: string; start: number }

export interface WikiTooltipData {
  key: string
  title: string
  excerpt: string
  anchorEl?: HTMLElement | null
  scrollContainerEl?: HTMLElement | null
  anchorRect?: AnchorRectLike | null
}

function resolvePdfPage(
  state: { phase: string; currentPage: number },
  attachmentKey: string | null,
  fallbackPage?: number | null,
): number | null {
  if (attachmentKey && state.phase === "ready" && state.currentPage > 0) {
    return state.currentPage
  }
  return fallbackPage ?? null
}

function NoteToolbarPageLinkButton({
  attachmentKey,
  fallbackPage,
  disabled,
  onInsertPageRef,
}: {
  attachmentKey: string | null
  fallbackPage?: number | null
  disabled: boolean
  onInsertPageRef: () => void
}) {
  const page = resolvePdfPage(studioPdfState.value, attachmentKey, fallbackPage)
  if (!page) return null
  return (
    <ToolbarActionButton
      className="nt-btn nt-page-btn"
      label={t("fmtInsertPageLink", page)}
      disabled={disabled}
      onClick={onInsertPageRef}
    >
      ↗ p.{page}
    </ToolbarActionButton>
  )
}

export const NotionNoteEditor = memo(function NotionNoteEditor({
  item,
  attachmentKey,
  currentPage = null,
  paneWidth: _paneWidth,
  focusedNoteKey,
  onJumpPage,
  onFocusAnnotation,
  onWikiTooltip,
}: {
  item: LibraryItem
  attachmentKey: string | null
  currentPage?: number | null
  paneWidth: number
  focusedNoteKey?: string | null
  onJumpPage: (page: number) => void
  onFocusAnnotation: (ann: PdfAnnotation) => void
  onWikiTooltip: (tooltip: WikiTooltipData | null, anchorEl: HTMLElement | null, trigger?: WikiHoverTrigger) => void
}) {
  const isZh = locale.value === "zh"

  const [viewingAnnotations, setViewingAnnotations] = useState(false)
  const [annColorFilter, setAnnColorFilter] = useState<string | null>(null)
  const [editingCommentKey, setEditingCommentKey] = useState<string | null>(null)
  const [commentDraft, setCommentDraft] = useState("")
  const allAnnotations = annotations.value
  const filteredAnnotations = useMemo(
    () =>
      annColorFilter
        ? allAnnotations.filter((entry) => entry.color.toLowerCase() === annColorFilter.toLowerCase())
        : allAnnotations,
    [allAnnotations, annColorFilter],
  )

  const [copiedAll, setCopiedAll] = useState(false)
  const [outlineOpen, setOutlineOpen] = useState(false)
  const [outlineFocusIdx, setOutlineFocusIdx] = useState(0)
  const [trigger, setTrigger] = useState<ActiveTrigger | null>(null)
  const [menuIndex, setMenuIndex] = useState(0)

  const liveEditorRef = useRef<LiveMarkdownEditorHandle>(null)
  const bodyWrapRef = useRef<HTMLDivElement>(null)
  const titleInputRef = useRef<HTMLInputElement>(null)
  const outlineTriggerRef = useRef<HTMLButtonElement>(null)
  const firstOutlineItemRef = useRef<HTMLButtonElement>(null)
  const outlineItemRefs = useRef<Array<HTMLButtonElement | null>>([])
  const noteTabRefs = useRef<Array<HTMLButtonElement | null>>([])

  const {
    sessionKey,
    creatingNew,
    activeNote,
    noteDraft,
    noteLoadState,
    noteLoadError,
    autoSaveState,
    scheduleSave,
    flushNoteNow,
    selectNotePill,
    startNewNote: startNewNoteSession,
    retryLoad,
    applyExcerptToActiveNote,
    removeActiveNote,
  } = useNoteSession({
    item,
    focusedNoteKey,
    viewingAnnotations,
    onResetTransientUi: () => setTrigger(null),
    onSelectNoteUi: () => setViewingAnnotations(false),
    onStartNewNoteUi: () => setViewingAnnotations(false),
    onPaperResetUi: () => {
      setViewingAnnotations(false)
      setAnnColorFilter(null)
      setEditingCommentKey(null)
      setCommentDraft("")
      setOutlineOpen(false)
    },
  })

  const noteDoc = useMemo(() => MarkdownNoteDocument.parse(noteDraft), [noteDraft])
  const { title: docTitle, body: docBody, hasFrontMatter } = noteDoc
  const outline = useMemo(() => noteDoc.outline(), [noteDoc])
  const stats = useMemo(() => noteDoc.stats(), [noteDoc])

  // Reset roving focus index whenever the outline popover opens
  useEffect(() => {
    if (outlineOpen) setOutlineFocusIdx(0)
  }, [outlineOpen])

  // Drain root-buffered PDF excerpts in FIFO order once the session is ready
  usePendingPdfExcerpts({
    item,
    noteLoadState,
    activeTargetKey: creatingNew ? "__new__" : (activeNote?.key ?? null),
    applyExcerptToActiveNote,
    onBeforeApply: () => setViewingAnnotations(false),
  })

  function handleTitleInput(nextTitle: string) {
    const combined = MarkdownNoteDocument.combine(nextTitle, docBody, hasFrontMatter)
    scheduleSave(combined)
  }

  function handleLiveTrigger(next: LiveCursorTrigger | null) {
    if (!next) {
      setTrigger(null)
      return
    }
    setTrigger({ kind: next.kind, query: next.query, start: next.start })
    setMenuIndex(0)
  }

  function handleBodyInput(nextBody: string) {
    const combined = MarkdownNoteDocument.combine(docTitle, nextBody, hasFrontMatter)
    scheduleSave(combined)
  }

  function wrapSelection(prefix: string, suffix: string, placeholder: string) {
    liveEditorRef.current?.wrapSelection(prefix, suffix, placeholder)
  }

  function prefixCurrentLine(prefix: string) {
    liveEditorRef.current?.prefixCurrentLine(prefix)
  }

  function insertBlockSnippet(snippet: string, cursorOffset: number) {
    if (!liveEditorRef.current) {
      const nextBody = docBody.trim() ? `${docBody.trimEnd()}\n\n${snippet}` : snippet
      scheduleSave(MarkdownNoteDocument.combine(docTitle, nextBody, hasFrontMatter))
      return
    }
    liveEditorRef.current.insertBlockSnippet(snippet, cursorOffset)
  }

  function insertPageRef() {
    const page = resolvePdfPage(studioPdfState.peek(), attachmentKey, currentPage)
    if (!page) return
    const link = `[p.${page}](quillore://open?item=${item.key}&page=${page}) `
    if (!liveEditorRef.current) {
      const nextBody = docBody ? `${docBody}\n${link}` : link
      scheduleSave(MarkdownNoteDocument.combine(docTitle, nextBody, hasFrontMatter))
      return
    }
    liveEditorRef.current.insertAtCursor(link)
  }

  function openWikiTriggerFromToolbar() {
    const ed = liveEditorRef.current
    if (!ed) return
    const sel = ed.getSelectionRange()
    ed.replaceRange(sel.from, sel.to, "[[", 2)
    setTrigger({ kind: "wiki", query: "", start: sel.from })
    setMenuIndex(0)
  }

  const slashCommands = useMemo<SlashCommand[]>(() => {
    const base: SlashCommand[] = [
      {
        id: "h1",
        badge: "H1",
        title: t("noteSlashH1Title"),
        desc: t("noteSlashH1Desc"),
        keywords: "h1 heading title 标题 一级",
        snippet: "# ",
        cursorOffset: 2,
      },
      {
        id: "h2",
        badge: "H2",
        title: t("noteSlashH2Title"),
        desc: t("noteSlashH2Desc"),
        keywords: "h2 heading 标题 二级",
        snippet: "## ",
        cursorOffset: 3,
      },
      {
        id: "h3",
        badge: "H3",
        title: t("noteSlashH3Title"),
        desc: t("noteSlashH3Desc"),
        keywords: "h3 heading 标题 三级",
        snippet: "### ",
        cursorOffset: 4,
      },
      {
        id: "todo",
        badge: "☑",
        title: t("noteSlashTodoTitle"),
        desc: t("noteSlashTodoDesc"),
        keywords: "todo task check checkbox 待办 清单",
        snippet: "- [ ] ",
        cursorOffset: 6,
      },
      {
        id: "bullet",
        badge: "•",
        title: t("noteSlashBulletTitle"),
        desc: t("noteSlashBulletDesc"),
        keywords: "bullet ul list 列表 无序",
        snippet: "- ",
        cursorOffset: 2,
      },
      {
        id: "numbered",
        badge: "1.",
        title: t("noteSlashNumberedTitle"),
        desc: t("noteSlashNumberedDesc"),
        keywords: "number ol ordered list 编号 有序",
        snippet: "1. ",
        cursorOffset: 3,
      },
      {
        id: "quote",
        badge: "❝",
        title: t("noteSlashQuoteTitle"),
        desc: t("noteSlashQuoteDesc"),
        keywords: "quote blockquote 引用 摘录",
        snippet: "> ",
        cursorOffset: 2,
      },
      {
        id: "callout",
        badge: "💡",
        title: t("noteSlashCalloutTitle"),
        desc: t("noteSlashCalloutDesc"),
        keywords: "callout tip note insight 提示 洞察",
        snippet: "> **💡 核心洞察**：",
        cursorOffset: 11,
      },
      {
        id: "math",
        badge: "Σ",
        title: t("noteSlashMathTitle"),
        desc: t("noteSlashMathDesc"),
        keywords: "math latex formula equation 公式 数学",
        snippet: "$$\n\n$$",
        cursorOffset: 3,
      },
      {
        id: "code",
        badge: "</>",
        title: t("noteSlashCodeTitle"),
        desc: t("noteSlashCodeDesc"),
        keywords: "code snippet fence 代码",
        snippet: "```python\n\n```",
        cursorOffset: 10,
      },
      {
        id: "table",
        badge: "⊞",
        title: t("noteSlashTableTitle"),
        desc: t("noteSlashTableDesc"),
        keywords: "table grid 表格 对比",
        snippet: t("noteSlashTableSnippet"),
        cursorOffset: isZh ? 2 : 2,
      },
      {
        id: "divider",
        badge: "—",
        title: t("noteSlashDividerTitle"),
        desc: t("noteSlashDividerDesc"),
        keywords: "divider hr line 分割线",
        snippet: "---\n\n",
        cursorOffset: 5,
      },
      {
        id: "cite",
        badge: "[[ ]]",
        title: t("noteSlashCiteTitle"),
        desc: t("noteSlashCiteDesc"),
        keywords: "cite wiki paper ref link 引用 文献",
        snippet: "[[",
        cursorOffset: 2,
      },
    ]
    return base
  }, [isZh])

  const filteredSlash = useMemo(() => {
    if (trigger?.kind !== "slash") return []
    const page = resolvePdfPage(studioPdfState.peek(), attachmentKey, currentPage)
    const commands: SlashCommand[] = page
      ? [
          {
            id: "page",
            badge: `p.${page}`,
            title: t("noteSlashPageTitle", page),
            desc: t("noteSlashPageDesc"),
            keywords: "page pdf link 页码 当前页",
            snippet: `[p.${page}](quillore://open?item=${item.key}&page=${page}) `,
            cursorOffset: `[p.${page}](quillore://open?item=${item.key}&page=${page}) `.length,
          },
          ...slashCommands,
        ]
      : slashCommands
    const q = trigger.query.trim().toLowerCase()
    if (!q) return commands
    return commands.filter(
      (cmd) =>
        cmd.title.toLowerCase().includes(q) ||
        cmd.keywords.toLowerCase().includes(q) ||
        cmd.id.includes(q),
    )
  }, [trigger, slashCommands, attachmentKey, currentPage, item.key, isZh])

  const filteredWikiItems = useMemo(() => {
    if (trigger?.kind !== "wiki") return []
    const q = trigger.query.trim().toLowerCase()
    const pool = itemsSignal.value.filter((candidate) => !candidate.trashedAt)
    if (!q) return pool.slice(0, 8)
    return pool
      .filter((candidate) => {
        const key = citeKey(candidate).toLowerCase()
        if (key.includes(q)) return true
        if (candidate.title.toLowerCase().includes(q)) return true
        return candidate.authors.some((a) => a.toLowerCase().includes(q))
      })
      .slice(0, 8)
  }, [trigger, itemsSignal.value])

  function applySlashCommand(cmd: SlashCommand) {
    const ed = liveEditorRef.current
    if (!ed || trigger?.kind !== "slash") return
    const sel = ed.getSelectionRange()
    if (cmd.id === "cite") {
      ed.replaceRange(trigger.start, sel.to, "[[", 2)
      setTrigger({ kind: "wiki", query: "", start: trigger.start })
      setMenuIndex(0)
      return
    }
    ed.replaceRange(trigger.start, sel.to, cmd.snippet, cmd.cursorOffset)
    setTrigger(null)
  }

  function applyWikiSelection(targetItem: LibraryItem) {
    const ed = liveEditorRef.current
    if (!ed || trigger?.kind !== "wiki") return
    const sel = ed.getSelectionRange()
    const key = citeKey(targetItem)
    const after = ed.getDoc().slice(sel.to)
    const closingAlready = after.startsWith("]]")
    const inserted = closingAlready ? `[[${key}` : `[[${key}]]`
    const cursorAdvance = closingAlready ? inserted.length + 2 : inserted.length
    ed.replaceRange(trigger.start, sel.to, inserted, cursorAdvance)
    setTrigger(null)
  }

  function handleBodyKeyDown(event: KeyboardEvent): boolean {
    // Handle active Slash / Wiki popovers first
    if (trigger) {
      const count = trigger.kind === "slash" ? filteredSlash.length : filteredWikiItems.length
      if (event.key === "Escape") {
        setTrigger(null)
        return true
      }
      if (count > 0) {
        if (event.key === "ArrowDown") {
          setMenuIndex((idx) => (idx + 1) % count)
          return true
        }
        if (event.key === "ArrowUp") {
          setMenuIndex((idx) => (idx - 1 + count) % count)
          return true
        }
        if (event.key === "Enter" || event.key === "Tab") {
          const safeIdx = Math.min(menuIndex, count - 1)
          if (trigger.kind === "slash") {
            const cmd = filteredSlash[safeIdx]
            if (cmd) applySlashCommand(cmd)
          } else {
            const target = filteredWikiItems[safeIdx]
            if (target) applyWikiSelection(target)
          }
          return true
        }
      }
    }

    // Formatting shortcuts (never hijack ⌘K which opens global CommandPalette)
    if (event.metaKey || event.ctrlKey) {
      const key = event.key.toLowerCase()
      if (key === "b" && !event.shiftKey && !event.altKey) {
        wrapSelection("**", "**", t("notePlaceholderBold"))
        return true
      }
      if (key === "i" && !event.shiftKey && !event.altKey) {
        wrapSelection("*", "*", t("notePlaceholderItalic"))
        return true
      }
      if (key === "e" && !event.shiftKey && !event.altKey) {
        wrapSelection("`", "`", "code")
        return true
      }
      if (key === "x" && event.shiftKey && !event.altKey) {
        wrapSelection("~~", "~~", t("notePlaceholderStrikethrough"))
        return true
      }
      if (key === "s" && !event.shiftKey && !event.altKey) {
        flushNoteNow()
        return true
      }
    }

    return false
  }

  function jumpToHeading(heading: OutlineHeading) {
    setOutlineOpen(false)
    requestAnimationFrame(() => {
      if (heading.line === 0 && !hasFrontMatter && docTitle) {
        titleInputRef.current?.focus()
        return
      }
      const headerOffset = !hasFrontMatter && docTitle ? 2 : 0
      const bodyLineOneBased = Math.max(1, heading.line - headerOffset + 1)
      liveEditorRef.current?.scrollToLine(bodyLineOneBased)
    })
  }

  function selectAnnotationsPill() {
    if (viewingAnnotations) return
    flushNoteNow()
    setViewingAnnotations(true)
    setOutlineOpen(false)
    setTrigger(null)
  }

  function quoteAnnotationToNote(entry: PdfAnnotation) {
    const snippet = MarkdownNoteDocument.formatAnnotation(entry, item.key)
    void applyExcerptToActiveNote(snippet).then((saved) => {
      if (saved) {
        showEditToast(t("noteQuotedToast"))
      }
    })
  }

  function startNewNote() {
    startNewNoteSession()
    requestAnimationFrame(() => titleInputRef.current?.focus())
  }

  function insertReadingTemplate() {
    if (noteLoadState !== "ready") return
    const shortName = splitPaperTitle(item.title).shortName || item.title
    const page = resolvePdfPage(studioPdfState.peek(), attachmentKey, currentPage)
    const pageRef = page
      ? ` ([p.${page}](quillore://open?item=${item.key}&page=${page}))`
      : ""
    const template = t("noteReadingTemplate", shortName, pageRef)
    scheduleSave(template)
    requestAnimationFrame(() => liveEditorRef.current?.focus(0))
  }

  function handleCopyMarkdown() {
    const payload = viewingAnnotations
      ? filteredAnnotations.length > 0
        ? MarkdownNoteDocument.buildAnnotationsStream(
            filteredAnnotations,
            item,
            splitPaperTitle(item.title).shortName ?? "",
            isZh,
          )
        : ""
      : noteDraft
    if (!payload.trim()) return
    void copyToClipboard(payload)
    setCopiedAll(true)
    window.setTimeout(() => setCopiedAll(false), 1500)
  }

  function handleLiveLinkClick(href: string, wikiKey: string | null) {
    if (href.startsWith("quillore://open")) {
      try {
        const parsed = new URL(href)
        const targetItemKey = parsed.searchParams.get("item") || item.key
        const pageStr = parsed.searchParams.get("page")
        const page = pageStr ? Number.parseInt(pageStr, 10) : NaN
        const annKey = parsed.searchParams.get("annotation")
        if (targetItemKey === item.key) {
          if (annKey) {
            const match = annotations.value.find((a) => a.key === annKey)
            if (match) {
              onFocusAnnotation(match)
              return
            }
            void invokePdfController("focusAnnotation", (ctrl) => ctrl.focusAnnotation(annKey))
            return
          }
          if (Number.isFinite(page) && page >= 1) {
            onJumpPage(page)
          }
          return
        }
        enterStudio(targetItemKey, {
          tab: "read",
          page: Number.isFinite(page) ? page : null,
          annotationKey: annKey ?? null,
        })
      } catch {
        // Ignore malformed deep-link
      }
      return
    }
    if (wikiKey || href.startsWith("quillore://cite/")) {
      const key = (wikiKey ?? decodeURIComponent(href.slice("quillore://cite/".length))).trim().toLowerCase()
      const target = itemsSignal.value.find(
        (candidate) => citeKey(candidate).toLowerCase() === key && !candidate.trashedAt,
      )
      if (!target) return
      enterStudio(target.key)
      return
    }
    if (/^https?:\/\//i.test(href)) {
      if (bridgeAvailable()) {
        void callBridge("system.openExternal", { url: href }).catch(() => {})
      } else {
        window.open(href, "_blank", "noopener,noreferrer")
      }
    }
  }

  function handleLiveWikiHover(rawKey: string | null, anchorEl: HTMLElement, trigger?: WikiHoverTrigger) {
    if (!rawKey) {
      onWikiTooltip(null, anchorEl, trigger)
      return
    }
    const target = itemsSignal.value.find((c) => citeKey(c).toLowerCase() === rawKey.toLowerCase() && !c.trashedAt)
    if (!target) {
      onWikiTooltip(null, anchorEl, trigger)
      return
    }
    onWikiTooltip(
      {
        key: rawKey,
        title: target.title,
        excerpt: target.abstract.slice(0, 140),
        anchorEl,
        scrollContainerEl: bodyWrapRef.current,
      },
      anchorEl,
      trigger,
    )
  }

  const slashOpen = trigger?.kind === "slash" && filteredSlash.length > 0
  const wikiOpen = trigger?.kind === "wiki"

  const getCaretAnchorRect = useCallback((): AnchorRectLike | null => {
    const ed = liveEditorRef.current
    if (!ed || !trigger) return null
    const sel = ed.getSelectionRange()
    const rect = ed.getCoordsAtPos(sel.to) ?? ed.getCoordsAtPos(trigger.start)
    if (!rect) return null
    const container = bodyWrapRef.current
    if (container) {
      const bounds = container.getBoundingClientRect()
      if (!isRectVisibleInContainer(rect, bounds)) return null
    }
    return rect
  }, [trigger])
  const activeSlashIdx = slashOpen ? Math.min(menuIndex, filteredSlash.length - 1) : 0
  const activeWikiIdx = wikiOpen && filteredWikiItems.length > 0 ? Math.min(menuIndex, filteredWikiItems.length - 1) : 0
  const displayedSlash = usePresenceSnapshot(slashOpen ? filteredSlash : null, true) ?? []
  const displayedSlashIdx = usePresenceSnapshot(slashOpen ? activeSlashIdx : null, true) ?? 0
  const displayedWikiItems = usePresenceSnapshot(wikiOpen ? filteredWikiItems : null, true) ?? []
  const displayedWikiIdx = usePresenceSnapshot(wikiOpen ? activeWikiIdx : null, true) ?? 0

  const editorComboboxProps: LiveEditorComboboxProps | undefined = slashOpen
    ? {
        expanded: true,
        controlsId: "notion-slash-listbox",
        activeDescendantId: filteredSlash[activeSlashIdx]
          ? `notion-slash-option-${filteredSlash[activeSlashIdx].id}`
          : undefined,
        autocomplete: "list",
      }
    : wikiOpen
      ? {
          expanded: true,
          controlsId: "notion-wiki-listbox",
          activeDescendantId: filteredWikiItems[activeWikiIdx]
            ? `notion-wiki-option-${filteredWikiItems[activeWikiIdx].key}`
            : undefined,
          autocomplete: "list",
        }
      : undefined

  const outlineMenuOpen = outlineOpen && outline.length > 0

  const noteTabsCount = 1 + item.notes.length
  const activeTabIndex = viewingAnnotations
    ? 0
    : !creatingNew && activeNote
      ? 1 + item.notes.findIndex((note) => note.key === activeNote.key)
      : -1
  const tabStopIndex = activeTabIndex >= 0 ? activeTabIndex : 0
  const activeTabId = viewingAnnotations
    ? "notion-tab-annotations"
    : !creatingNew && activeNote
      ? `notion-tab-note-${activeNote.key}`
      : undefined

  function handleNoteTabKeyDown(index: number, event: JSX.TargetedKeyboardEvent<HTMLButtonElement>) {
    if (event.isComposing || event.metaKey || event.ctrlKey || event.altKey) return
    const nextIdx = computeRovingIndex(index, noteTabsCount, event.key, {
      orientation: "horizontal",
    })
    if (nextIdx === null) return
    event.preventDefault()
    event.stopPropagation()
    if (nextIdx === 0) {
      selectAnnotationsPill()
    } else {
      const nextNote = item.notes[nextIdx - 1]
      if (nextNote) selectNotePill(nextNote)
    }
    noteTabRefs.current[nextIdx]?.focus()
  }

  const editorSurface = (
    <div className="notion-editor-col">
      {!hasFrontMatter ? (
        <input
          key={sessionKey}
          ref={titleInputRef}
          type="text"
          className="notion-title-input"
          aria-label={t("noteTitleLabel")}
          placeholder={t("noteUntitledPlaceholder")}
          value={docTitle}
          onInput={(e) => handleTitleInput(e.currentTarget.value)}
          onBlur={flushNoteNow}
          onKeyDown={(e) => {
            if (e.key === "Enter" && !e.isComposing) {
              e.preventDefault()
              liveEditorRef.current?.focus(0)
            }
          }}
        />
      ) : null}

      <div ref={bodyWrapRef} className="notion-body-wrap">
        <LiveMarkdownEditor
          key={sessionKey}
          editorRef={liveEditorRef}
          value={docBody}
          ariaLabel={t("markdownNoteEditorLabel")}
          comboboxProps={editorComboboxProps}
          placeholderText={t("noteBodyPlaceholder")}
          onChange={handleBodyInput}
          onTrigger={handleLiveTrigger}
          onKeyDown={handleBodyKeyDown}
          onBlur={() => {
            flushNoteNow()
            window.setTimeout(() => setTrigger(null), 160)
          }}
          onLinkClick={(href, wikiKey) => handleLiveLinkClick(href, wikiKey)}
          onWikiHover={(key, el, trigger) => handleLiveWikiHover(key, el, trigger)}
        />

        <AnchoredPopover
          open={slashOpen}
          onClose={() => setTrigger(null)}
          getAnchorRect={getCaretAnchorRect}
          ignoreOutsideRefs={[bodyWrapRef]}
          side="bottom"
          align="start"
          offset={6}
          padding={8}
          className="notion-popover"
          role="presentation"
          autoFocusOnOpen={false}
          restoreFocusOnClose={false}
        >
          <div className="notion-popover-head">
            <span>{t("noteSlashHeader")}</span>
            <span className="notion-popover-kbd">↑↓ · Enter · Esc</span>
          </div>
          <div
            id="notion-slash-listbox"
            className="notion-popover-list"
            role="listbox"
            aria-label={t("noteSlashListboxAria")}
          >
            {displayedSlash.map((cmd, idx) => (
              <button
                key={cmd.id}
                id={`notion-slash-option-${cmd.id}`}
                type="button"
                role="option"
                aria-selected={idx === displayedSlashIdx}
                className={idx === displayedSlashIdx ? "notion-popover-item active" : "notion-popover-item"}
                onMouseDown={(e) => {
                  e.preventDefault()
                  applySlashCommand(cmd)
                }}
                onMouseEnter={() => setMenuIndex(idx)}
              >
                <span className="notion-popover-badge">{cmd.badge}</span>
                <span className="notion-popover-copy">
                  <span className="notion-popover-title">{cmd.title}</span>
                  <span className="notion-popover-desc">{cmd.desc}</span>
                </span>
              </button>
            ))}
          </div>
        </AnchoredPopover>

        <AnchoredPopover
          open={wikiOpen}
          onClose={() => setTrigger(null)}
          getAnchorRect={getCaretAnchorRect}
          ignoreOutsideRefs={[bodyWrapRef]}
          side="bottom"
          align="start"
          offset={6}
          padding={8}
          className="notion-popover"
          role="presentation"
          autoFocusOnOpen={false}
          restoreFocusOnClose={false}
        >
          <div className="notion-popover-head">
            <span>{t("noteWikiHeader")}</span>
            <span className="notion-popover-kbd">↑↓ · Enter</span>
          </div>
          <div
            id="notion-wiki-listbox"
            className="notion-popover-list"
            role="listbox"
            aria-label={t("noteWikiListboxAria")}
          >
            {displayedWikiItems.length === 0 ? (
              <div className="notion-popover-empty" role="presentation">
                {t("noteWikiEmpty")}
              </div>
            ) : (
              displayedWikiItems.map((candidate, idx) => {
                const key = citeKey(candidate)
                return (
                  <button
                    key={candidate.key}
                    id={`notion-wiki-option-${candidate.key}`}
                    type="button"
                    role="option"
                    aria-selected={idx === displayedWikiIdx}
                    className={idx === displayedWikiIdx ? "notion-popover-item active" : "notion-popover-item"}
                    onMouseDown={(e) => {
                      e.preventDefault()
                      applyWikiSelection(candidate)
                    }}
                    onMouseEnter={() => setMenuIndex(idx)}
                  >
                    <span className="notion-popover-badge mono">[[</span>
                    <span className="notion-popover-copy">
                      <span className="notion-popover-title">{candidate.title}</span>
                      <span className="notion-popover-desc">
                        {key}
                        {candidate.year > 0 ? ` · ${candidate.year}` : ""}
                      </span>
                    </span>
                  </button>
                )
              })
            )}
          </div>
        </AnchoredPopover>
      </div>
    </div>
  )

  const annotationsSurface = (
    <div className="notion-reader-col scroll" data-attachment={attachmentKey ?? ""}>
      <div className="notion-reader-page notion-ann-doc">
        {allAnnotations.length === 0 ? (
          <p className="ann-empty">{t("annotationsEmpty")}</p>
        ) : filteredAnnotations.length === 0 ? (
          <p className="ann-empty">{t("annotationsEmptyColor")}</p>
        ) : (
          <div className="ann-stream-list">
            {filteredAnnotations.map((entry) => {
              const isImage = entry.type === "image"
              const isPinned = isImage && item.coverAnnotationKey === entry.key
              return (
                <div key={entry.key} className="ann-stream-card">
                  <button
                    type="button"
                    className="ann-row"
                    style={{ ["--ann-color" as string]: entry.color }}
                    onClick={() => onFocusAnnotation(entry)}
                  >
                    <span className="ann-row-bar" />
                    <span className="ann-row-body">
                      <span className="ann-row-meta">
                        <span className="ann-row-page">p.{entry.pageLabel}</span>
                        {entry.syncState === "dirty" ? <span className="ann-dirty">{t("unsynced")}</span> : null}
                      </span>
                      {isImage ? (
                        <img
                          className="ann-figure-thumb"
                          src={figureUrl(entry.key)}
                          alt={`p.${entry.pageLabel}`}
                          loading="lazy"
                        />
                      ) : (
                        <span className="ann-row-quote">
                          {entry.text || (entry.type === "note" ? t("stickyNote") : t("highlight"))}
                        </span>
                      )}
                      {entry.comment ? <span className="ann-row-comment">{entry.comment}</span> : null}
                    </span>
                  </button>
                  {editingCommentKey === entry.key ? (
                    <form
                      className="ann-card-comment-form"
                      onSubmit={(event) => {
                        event.preventDefault()
                        const nextComment = commentDraft.trim()
                        setEditingCommentKey(null)
                        if (nextComment !== entry.comment.trim()) {
                          void updateAnnotation(entry.key, { comment: nextComment })
                        }
                      }}
                    >
                      <input
                        type="text"
                        className="ann-card-comment-input"
                        aria-label={t("annotationCommentAria")}
                        placeholder={t("annotationCommentPlaceholder")}
                        value={commentDraft}
                        autoFocus
                        onInput={(event) => setCommentDraft((event.currentTarget as HTMLInputElement).value)}
                        onKeyDown={(event) => {
                          if (event.key === "Escape") {
                            event.preventDefault()
                            event.stopPropagation()
                            setEditingCommentKey(null)
                          }
                        }}
                      />
                      <button type="submit" className="ann-pin-btn active">
                        {t("save")}
                      </button>
                      <button
                        type="button"
                        className="ann-pin-btn"
                        onClick={() => setEditingCommentKey(null)}
                      >
                        {t("cancel")}
                      </button>
                    </form>
                  ) : null}
                  <div className="ann-card-actions">
                    <HighlightColorPicker
                      className="ann-card-swatches"
                      swatchClassName="ann-card-swatch"
                      label={t("highlightColorPickerAria")}
                      selectedColor={entry.color}
                      onSelect={(color) => {
                        void updateAnnotation(entry.key, { color })
                      }}
                    />
                    <div className="ann-card-action-btns">
                      <button
                        type="button"
                        className={editingCommentKey === entry.key ? "ann-pin-btn active" : "ann-pin-btn"}
                        onClick={() => {
                          if (editingCommentKey === entry.key) {
                            setEditingCommentKey(null)
                          } else {
                            setEditingCommentKey(entry.key)
                            setCommentDraft(entry.comment)
                          }
                        }}
                      >
                        <PenIcon size={11} />
                        <span>{entry.comment ? t("editComment") : t("addComment")}</span>
                      </button>
                      <button
                        type="button"
                        className="ann-pin-btn"
                        onClick={() => quoteAnnotationToNote(entry)}
                      >
                        {t("noteQuoteToNote")}
                      </button>
                      {isImage ? (
                        <button
                          type="button"
                          className={isPinned ? "ann-pin-btn active" : "ann-pin-btn"}
                          onClick={() => {
                            void updateItemState(item.key, { coverAnnotationKey: isPinned ? null : entry.key })
                            showEditToast(isPinned ? t("unpinCardCover") : t("cardCoverPinned"))
                          }}
                        >
                          {isPinned ? t("unpinCardCover") : t("setAsCardCover")}
                        </button>
                      ) : null}
                      <button
                        type="button"
                        className="ann-pin-btn ann-delete-btn"
                        aria-label={t("deleteHighlightAria")}
                        title={t("delete")}
                        onClick={() => {
                          if (editingCommentKey === entry.key) setEditingCommentKey(null)
                          void deleteAnnotationWithUndo(entry, {
                            attachmentKey: attachmentKey ?? item.primaryAttachmentKey ?? "",
                            parentItemKey: item.key,
                          })
                        }}
                      >
                        <TrashIcon size={11} />
                      </button>
                    </div>
                  </div>
                </div>
              )
            })}
          </div>
        )}
      </div>
    </div>
  )

  return (
    <div className="notion-workspace">
      <div className="notion-header">
        <div className="notes-pill-scroll scroll">
          <div className="notes-pill-tablist" role="tablist" aria-label={t("noteTabsAria")}>
            <button
              ref={(el) => {
                noteTabRefs.current[0] = el
              }}
              id="notion-tab-annotations"
              type="button"
              role="tab"
              aria-selected={viewingAnnotations}
              aria-controls="notion-note-tabpanel"
              tabIndex={tabStopIndex === 0 ? 0 : -1}
              className={viewingAnnotations ? "notes-pill special active" : "notes-pill special"}
              title={t("annotationStream")}
              onClick={selectAnnotationsPill}
              onKeyDown={(event) => handleNoteTabKeyDown(0, event)}
            >
              <AnnotationsIcon size={11} />
              <span>{t("annotationStream")}</span>
              {allAnnotations.length > 0 ? <span className="notes-pill-count">{allAnnotations.length}</span> : null}
            </button>
            <span className="notes-pill-sep" role="presentation" aria-hidden="true" />
            {item.notes.map((note, idx) => {
              const tabIndexPos = idx + 1
              const isActive = !viewingAnnotations && !creatingNew && activeNote?.key === note.key
              return (
                <button
                  key={note.key}
                  ref={(el) => {
                    noteTabRefs.current[tabIndexPos] = el
                  }}
                  id={`notion-tab-note-${note.key}`}
                  type="button"
                  role="tab"
                  aria-selected={isActive}
                  aria-controls="notion-note-tabpanel"
                  tabIndex={tabStopIndex === tabIndexPos ? 0 : -1}
                  className={isActive ? "notes-pill active" : "notes-pill"}
                  title={note.title || compactNoteLabel(note, item.title)}
                  onClick={() => selectNotePill(note)}
                  onKeyDown={(event) => handleNoteTabKeyDown(tabIndexPos, event)}
                >
                  {compactNoteLabel(note, item.title)}
                </button>
              )
            })}
          </div>
          <button
            type="button"
            className={!viewingAnnotations && creatingNew ? "notes-pill add active" : "notes-pill add"}
            title={t("newNote")}
            aria-label={t("newNote")}
            onClick={startNewNote}
          >
            <PlusIcon size={12} />
            {item.notes.length === 0 ? <span>{t("newNote")}</span> : null}
          </button>
        </div>

        <div className="notion-header-controls">
          {viewingAnnotations ? (
            allAnnotations.length > 0 ? (
              <HighlightColorPicker
                className="pdf-js-swatch-group"
                label={t("filterAnnotationsByColorAria")}
                selectedColor={annColorFilter}
                getSwatchLabel={(colorName) => t("filterSwatchAria", colorName)}
                onSelect={(hex) => setAnnColorFilter((current) => (current === hex ? null : hex))}
              />
            ) : null
          ) : (
            <>
              <div className="notion-outline-wrap">
                <AccessibleIconButton
                  ref={outlineTriggerRef}
                  size="1"
                  variant={outlineMenuOpen ? "soft" : "ghost"}
                  color={outlineMenuOpen ? "indigo" : "gray"}
                  label={t("noteOutline")}
                  aria-haspopup="menu"
                  aria-expanded={outlineMenuOpen}
                  aria-controls={outlineMenuOpen ? "notion-outline-menu" : undefined}
                  disabled={outline.length === 0}
                  onClick={() => setOutlineOpen((v) => !v)}
                >
                  <OutlineIcon size={13} />
                </AccessibleIconButton>
                <AnchoredPopover
                  open={outlineMenuOpen}
                  onClose={() => setOutlineOpen(false)}
                  anchorRef={outlineTriggerRef}
                  triggerRef={outlineTriggerRef}
                  initialFocusRef={firstOutlineItemRef}
                  side="bottom"
                  align="end"
                  offset={6}
                  id="notion-outline-menu"
                  className="notion-outline-popover"
                  role="menu"
                  ariaLabel={t("noteOutline")}
                >
                  <div className="notion-popover-head">
                    <span>{t("noteTableOfContents")}</span>
                    <span className="notion-popover-kbd">{outline.length}</span>
                  </div>
                  <div
                    className="notion-outline-list"
                    onKeyDown={(event: JSX.TargetedKeyboardEvent<HTMLDivElement>) => {
                      if (event.isComposing || event.metaKey || event.ctrlKey || event.altKey) return
                      const safeIdx = Math.min(outlineFocusIdx, Math.max(0, outline.length - 1))
                      const nextIdx = computeRovingIndex(safeIdx, outline.length, event.key, {
                        orientation: "vertical",
                      })
                      if (nextIdx === null) return
                      event.preventDefault()
                      event.stopPropagation()
                      setOutlineFocusIdx(nextIdx)
                      outlineItemRefs.current[nextIdx]?.focus()
                    }}
                  >
                    {outline.map((h, idx) => {
                      const safeFocusIdx = Math.min(outlineFocusIdx, Math.max(0, outline.length - 1))
                      return (
                        <button
                          key={`${h.line}-${h.index}`}
                          ref={(el) => {
                            outlineItemRefs.current[idx] = el
                            if (idx === 0) firstOutlineItemRef.current = el
                          }}
                          type="button"
                          role="menuitem"
                          tabIndex={idx === safeFocusIdx ? 0 : -1}
                          className={`notion-outline-item level-${h.level}`}
                          onFocus={() => setOutlineFocusIdx(idx)}
                          onClick={() => jumpToHeading(h)}
                        >
                          {h.text}
                        </button>
                      )
                    })}
                  </div>
                </AnchoredPopover>
              </div>

              {activeNote ? (
                <AccessibleIconButton
                  size="1"
                  variant="ghost"
                  color="red"
                  label={t("delete")}
                  onClick={() => void removeActiveNote()}
                >
                  <TrashIcon size={12} />
                </AccessibleIconButton>
              ) : null}
            </>
          )}
        </div>
      </div>

      {!viewingAnnotations ? (
        <div
          className="notion-toolbar"
          role="toolbar"
          aria-label={t("formattingToolbarAria")}
          aria-disabled={noteLoadState !== "ready" ? true : undefined}
        >
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtHeading1")}
            disabled={noteLoadState !== "ready"}
            onClick={() => prefixCurrentLine("# ")}
          >
            H1
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtHeading2")}
            disabled={noteLoadState !== "ready"}
            onClick={() => prefixCurrentLine("## ")}
          >
            H2
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtHeading3")}
            disabled={noteLoadState !== "ready"}
            onClick={() => prefixCurrentLine("### ")}
          >
            H3
          </ToolbarActionButton>
          <span className="nt-sep" aria-hidden="true" />
          <ToolbarActionButton
            className="nt-btn nt-bold"
            label={t("fmtBold")}
            title={t("fmtBoldTitle")}
            disabled={noteLoadState !== "ready"}
            onClick={() => wrapSelection("**", "**", t("notePlaceholderBold"))}
          >
            B
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn nt-italic"
            label={t("fmtItalic")}
            title={t("fmtItalicTitle")}
            disabled={noteLoadState !== "ready"}
            onClick={() => wrapSelection("*", "*", t("notePlaceholderItalic"))}
          >
            I
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn nt-strike"
            label={t("fmtStrikethrough")}
            title={t("fmtStrikethroughTitle")}
            disabled={noteLoadState !== "ready"}
            onClick={() => wrapSelection("~~", "~~", t("notePlaceholderStrikeShort"))}
          >
            S
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn mono"
            label={t("fmtInlineCode")}
            title={t("fmtInlineCodeTitle")}
            disabled={noteLoadState !== "ready"}
            onClick={() => wrapSelection("`", "`", "code")}
          >
            {"</>"}
          </ToolbarActionButton>
          <span className="nt-sep" aria-hidden="true" />
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtBulletList")}
            disabled={noteLoadState !== "ready"}
            onClick={() => prefixCurrentLine("- ")}
          >
            •
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtNumberedList")}
            disabled={noteLoadState !== "ready"}
            onClick={() => prefixCurrentLine("1. ")}
          >
            1.
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtChecklist")}
            disabled={noteLoadState !== "ready"}
            onClick={() => prefixCurrentLine("- [ ] ")}
          >
            ☑
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtQuote")}
            disabled={noteLoadState !== "ready"}
            onClick={() => prefixCurrentLine("> ")}
          >
            ❝
          </ToolbarActionButton>
          <span className="nt-sep" aria-hidden="true" />
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtMathBlock")}
            disabled={noteLoadState !== "ready"}
            onClick={() => insertBlockSnippet("$$\n\n$$", 3)}
          >
            Σ
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtCodeBlock")}
            disabled={noteLoadState !== "ready"}
            onClick={() => insertBlockSnippet("```python\n\n```", 10)}
          >
            {t("noteToolbarCode")}
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtTable")}
            disabled={noteLoadState !== "ready"}
            onClick={() => insertBlockSnippet(t("noteToolbarTableSnippet"), 2)}
          >
            {t("noteToolbarTable")}
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn mono"
            label={t("fmtCitePaper")}
            title={t("fmtCitePaperTitle")}
            disabled={noteLoadState !== "ready"}
            onClick={openWikiTriggerFromToolbar}
          >
            {"[[]]"}
          </ToolbarActionButton>
          <NoteToolbarPageLinkButton
            attachmentKey={attachmentKey}
            fallbackPage={currentPage}
            disabled={noteLoadState !== "ready"}
            onInsertPageRef={insertPageRef}
          />
        </div>
      ) : null}

      <div
        id="notion-note-tabpanel"
        role="tabpanel"
        aria-labelledby={activeTabId}
        aria-label={activeTabId ? undefined : t("newNote")}
        className={viewingAnnotations ? "notion-canvas read" : "notion-canvas write"}
      >
        {viewingAnnotations ? (
          annotationsSurface
        ) : noteLoadState === "loading" ? (
          <NoteEditorSkeleton label={t("loadingStatus")} description={t("noteLoadingDesc")} />
        ) : noteLoadState === "error" ? (
          <div className="notion-empty-state notion-error-state" role="alert">
            <div className="notion-empty-title">{t("noteLoadErrorTitle")}</div>
            <p className="notion-empty-desc">{noteLoadError || t("operationFailed")}</p>
            <p className="notion-empty-desc">
              {t("noteLoadErrorLockedDesc")}
            </p>
            <div className="notion-empty-actions">
              <Button type="button" size="1" variant="solid" onClick={retryLoad}>
                {t("retry")}
              </Button>
              <Button type="button" size="1" variant="soft" color="gray" onClick={startNewNote}>
                {t("noteLoadErrorStartNew")}
              </Button>
            </div>
          </div>
        ) : !noteDraft.trim() && !creatingNew ? (
          <div className="notion-empty-state">
            <div className="notion-empty-title">{t("noteEmptyTitle")}</div>
            <p className="notion-empty-desc">
              {t("noteEmptyDesc")}
            </p>
            <div className="notion-empty-actions">
              <Button type="button" size="1" variant="solid" onClick={startNewNote}>
                {t("noteEmptyStartWriting")}
              </Button>
              <Button type="button" size="1" variant="soft" color="gray" onClick={insertReadingTemplate}>
                {t("noteEmptyInsertTemplate")}
              </Button>
            </div>
          </div>
        ) : (
          editorSurface
        )}
      </div>

      <footer className="notion-footer">
        <div className="notion-footer-left">
          <StatusRegion as="span" className={viewingAnnotations ? "notion-stat" : "sr-only"}>
            {viewingAnnotations
              ? annColorFilter
                ? t("noteAnnotationsCountFiltered", filteredAnnotations.length, allAnnotations.length)
                : t("noteAnnotationsCount", allAnnotations.length)
              : ""}
          </StatusRegion>
          {viewingAnnotations ? (
            <span className="notion-hint">
              {t("noteAnnotationsFooterHint")}
            </span>
          ) : (
            <>
              <span className="notion-stat">
                {stats.minutes > 0
                  ? t("noteStatsWordsMinutes", stats.words, stats.minutes)
                  : t("noteStatsWords", stats.words)}
              </span>
              <span className="notion-hint">{t("noteEditorFooterHint")}</span>
            </>
          )}
        </div>
        <div className="notion-footer-right">
          {!viewingAnnotations && autoSaveState === "saving" ? (
            <span className="notion-save-state">{t("saving")}</span>
          ) : null}
          <StatusRegion
            as="span"
            className={!viewingAnnotations && autoSaveState === "saved" ? "notion-save-state saved" : "notion-save-state sr-only"}
          >
            {!viewingAnnotations && autoSaveState === "saved" ? t("autoSaved") : ""}
          </StatusRegion>
          <button
            type="button"
            className={copiedAll ? "notion-copy-btn copied" : "notion-copy-btn"}
            disabled={viewingAnnotations ? filteredAnnotations.length === 0 : noteLoadState !== "ready" || !noteDraft.trim()}
            onClick={handleCopyMarkdown}
          >
            {copiedAll ? <CheckIcon size={11} /> : <CopyIcon size={11} />}
            <span>{copiedAll ? t("copied") : "Markdown"}</span>
          </button>
        </div>
      </footer>
    </div>
  )
})
