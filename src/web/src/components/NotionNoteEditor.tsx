import { Button, IconButton } from "@radix-ui/themes"
import type { JSX } from "preact"
import { useEffect, useMemo, useRef, useState } from "preact/hooks"
import { HIGHLIGHT_COLORS } from "../annotation-geometry"
import { annotations, type PdfAnnotation } from "../annotations-state"
import { bridgeAvailable, callBridge, setPdfExcerptToNoteListener } from "../bridge"
import { invokePdfController } from "../lib/pdfController"
import { createDraftId, isSameNoteTarget, sharedNoteSaveQueue, type NoteTarget } from "../lib/noteSaveQueue"
import { appendExcerptToNote, deleteNote, showEditToast, updateItemState } from "../edit-state"
import { locale, t } from "../i18n"
import { citeKey, splitPaperTitle } from "../library"
import { itemsSignal } from "../library-data"
import { loadNoteBody, notePreviewFromMarkdown, patchNoteInItem } from "../load-library"
import { MarkdownNoteDocument, type OutlineHeading } from "../markdown/note-document"
import { unicodeMathToLatex } from "../markdown/unicode-math"
import {
  companionTab,
  enterStudio,
  focusedChildKey,
} from "../state"
import type { LibraryItem, Note } from "../types"
import { computeRovingIndex } from "./AriaPrimitives"
import { copyToClipboard } from "./Annotations"
import { AnnotationsIcon, CheckIcon, CopyIcon, OutlineIcon, PlusIcon, TrashIcon } from "./Icons"
import {
  LiveMarkdownEditor,
  type LiveCursorTrigger,
  type LiveMarkdownEditorHandle,
} from "./LiveMarkdownEditor"
import { ToolbarActionButton } from "./a11y/ToolbarActionButton"
import { compactNoteLabel } from "./note-label"
import "../markdown/markdown.css"
import "./notion-note.css"

type SlashCommand = {
  id: string
  badge: string
  titleZh: string
  titleEn: string
  descZh: string
  descEn: string
  keywords: string
  snippet: string
  cursorOffset: number
}

type ActiveTrigger =
  | { kind: "slash"; query: string; start: number }
  | { kind: "wiki"; query: string; start: number }

export function NotionNoteEditor({
  item,
  attachmentKey,
  currentPage,
  paneWidth: _paneWidth,
  focusedNoteKey,
  BodyEditorComponent = LiveMarkdownEditor,
  onJumpPage,
  onFocusAnnotation,
  onWikiTooltip,
}: {
  item: LibraryItem
  attachmentKey: string | null
  currentPage: number | null
  paneWidth: number
  focusedNoteKey?: string | null
  BodyEditorComponent?: typeof LiveMarkdownEditor
  onJumpPage: (page: number) => void
  onFocusAnnotation: (ann: PdfAnnotation) => void
  onWikiTooltip: (
    tooltip: { key: string; title: string; excerpt: string; x: number; y: number } | null,
  ) => void
}) {
  const isZh = locale.value === "zh"
  const effectiveFocusedKey = focusedNoteKey !== undefined ? focusedNoteKey : focusedChildKey.value

  const [viewingAnnotations, setViewingAnnotations] = useState(false)
  const [annColorFilter, setAnnColorFilter] = useState<string | null>(null)
  const allAnnotations = annotations.value
  const filteredAnnotations = useMemo(
    () =>
      annColorFilter
        ? allAnnotations.filter((entry) => entry.color.toLowerCase() === annColorFilter.toLowerCase())
        : allAnnotations,
    [allAnnotations, annColorFilter],
  )

  const initialMatchedNote =
    effectiveFocusedKey ? item.notes.find((n) => n.key === effectiveFocusedKey) ?? null : null
  const initialNote = initialMatchedNote ?? item.notes[0] ?? null

  const [activeNoteKey, setActiveNoteKey] = useState<string | null>(() => initialNote?.key ?? null)
  const [creatingNew, setCreatingNew] = useState(false)
  const activeNote = useMemo(() => {
    if (creatingNew) return null
    if (activeNoteKey) {
      const found = item.notes.find((n) => n.key === activeNoteKey)
      if (found) return found
    }
    return item.notes[0] ?? null
  }, [item.notes, activeNoteKey, creatingNew])

  const [noteDraft, setNoteDraft] = useState(() => initialNote?.markdown ?? "")
  const [noteLoading, setNoteLoading] = useState(
    () => Boolean(bridgeAvailable() && initialNote && initialNote.markdown === undefined),
  )
  // Latest editor text for callbacks that outlive a render (PDF excerpt listener, unmount/switch flush).
  const draftRef = useRef(noteDraft)
  draftRef.current = noteDraft
  const noteLoadingRef = useRef(noteLoading)
  noteLoadingRef.current = noteLoading
  const isMountedRef = useRef(true)
  const lastAppliedFocusedKeyRef = useRef<string | null>(initialMatchedNote?.key ?? null)
  const noteLoadSeqRef = useRef(0)
  const [autoSaveState, setAutoSaveState] = useState<"idle" | "saving" | "saved">("idle")
  const [copiedAll, setCopiedAll] = useState(false)
  const [outlineOpen, setOutlineOpen] = useState(false)
  const [outlineFocusIdx, setOutlineFocusIdx] = useState(0)
  const [trigger, setTrigger] = useState<ActiveTrigger | null>(null)
  const [menuIndex, setMenuIndex] = useState(0)

  const liveEditorRef = useRef<LiveMarkdownEditorHandle>(null)
  const titleInputRef = useRef<HTMLInputElement>(null)
  const outlineWrapRef = useRef<HTMLDivElement>(null)
  const outlineTriggerRef = useRef<HTMLButtonElement>(null)
  const outlineItemRefs = useRef<Array<HTMLButtonElement | null>>([])
  const saveTimerRef = useRef<number>(0)
  const lastCommittedRef = useRef<string>(initialNote?.markdown ?? "")
  const activeTargetRef = useRef<NoteTarget>({
    itemKey: item.key,
    noteKey: initialNote?.key ?? null,
    draftId: initialNote ? null : createDraftId(),
  })

  const noteDoc = useMemo(() => MarkdownNoteDocument.parse(noteDraft), [noteDraft])
  const { title: docTitle, body: docBody, hasFrontMatter } = noteDoc
  const outline = useMemo(() => noteDoc.outline(), [noteDoc])
  const stats = useMemo(() => noteDoc.stats(), [noteDoc])

  function clearFocusedNoteIfMatching(excludeKey?: string | null) {
    const currentFocused = focusedChildKey.value
    if (!currentFocused) return
    if (excludeKey && currentFocused === excludeKey) return
    if (item.notes.some((n) => n.key === currentFocused)) {
      focusedChildKey.value = null
      lastAppliedFocusedKeyRef.current = null
    }
  }

  // Reset when switching papers, flushing any dirty draft from the previous paper first
  useEffect(() => {
    if (activeTargetRef.current.itemKey === item.key) return
    flushNoteNow()
    window.clearTimeout(saveTimerRef.current)
    noteLoadSeqRef.current += 1
    const matchedFocused = effectiveFocusedKey ? item.notes.find((n) => n.key === effectiveFocusedKey) ?? null : null
    const nextNote = matchedFocused ?? item.notes[0] ?? null
    lastAppliedFocusedKeyRef.current = matchedFocused?.key ?? null
    setViewingAnnotations(false)
    setAnnColorFilter(null)
    setCreatingNew(false)
    setActiveNoteKey(nextNote?.key ?? null)
    activeTargetRef.current = {
      itemKey: item.key,
      noteKey: nextNote?.key ?? null,
      draftId: nextNote ? null : createDraftId(),
    }
    const initialBody = nextNote?.markdown ?? ""
    lastCommittedRef.current = initialBody
    draftRef.current = initialBody
    setNoteDraft(initialBody)
    const nextLoading = Boolean(bridgeAvailable() && nextNote && nextNote.markdown === undefined)
    noteLoadingRef.current = nextLoading
    setNoteLoading(nextLoading)
    setAutoSaveState("idle")
    setTrigger(null)
    setOutlineOpen(false)
  }, [item.key])

  // Apply deep-link focusedChildKey updates while the reader window is already open
  useEffect(() => {
    if (!effectiveFocusedKey) {
      lastAppliedFocusedKeyRef.current = null
      return
    }
    if (effectiveFocusedKey === lastAppliedFocusedKeyRef.current) return
    const matched = item.notes.find((n) => n.key === effectiveFocusedKey)
    if (!matched) return
    lastAppliedFocusedKeyRef.current = matched.key
    if (!viewingAnnotations && !creatingNew && activeTargetRef.current.itemKey === item.key && activeTargetRef.current.noteKey === matched.key) {
      return
    }
    flushNoteNow()
    setViewingAnnotations(false)
    setCreatingNew(false)
    setActiveNoteKey(matched.key)
    activeTargetRef.current = { itemKey: item.key, noteKey: matched.key, draftId: null }
    if (typeof matched.markdown === "string") {
      lastCommittedRef.current = matched.markdown
      draftRef.current = matched.markdown
      setNoteDraft(matched.markdown)
      noteLoadingRef.current = false
      setNoteLoading(false)
    } else {
      lastCommittedRef.current = ""
      draftRef.current = ""
      setNoteDraft("")
      const nextLoading = bridgeAvailable()
      noteLoadingRef.current = nextLoading
      setNoteLoading(nextLoading)
    }
    setAutoSaveState("idle")
    setTrigger(null)
  }, [effectiveFocusedKey, item.key, item.notes])

  // Sync when switching notes or external sync updates markdown; lazy-load body via notes.get when omitted
  useEffect(() => {
    if (creatingNew) {
      noteLoadingRef.current = false
      setNoteLoading(false)
      return
    }
    const resolvedKey = activeNote?.key ?? null
    if (!resolvedKey) {
      noteLoadingRef.current = false
      setNoteLoading(false)
      return
    }
    const hasLoadedMarkdown = typeof activeNote?.markdown === "string"
    if (!hasLoadedMarkdown && bridgeAvailable()) {
      const seq = (noteLoadSeqRef.current += 1)
      activeTargetRef.current = { itemKey: item.key, noteKey: resolvedKey, draftId: null }
      lastCommittedRef.current = ""
      draftRef.current = ""
      setNoteDraft("")
      noteLoadingRef.current = true
      setNoteLoading(true)
      setAutoSaveState("idle")
      setTrigger(null)
      void loadNoteBody(item.key, resolvedKey)
        .then((loaded) => {
          if (!isMountedRef.current || noteLoadSeqRef.current !== seq) return
          if (activeTargetRef.current.itemKey !== item.key || activeTargetRef.current.noteKey !== resolvedKey) return
          const fullBody = loaded?.markdown ?? ""
          lastCommittedRef.current = fullBody
          draftRef.current = fullBody
          setNoteDraft(fullBody)
          noteLoadingRef.current = false
          setNoteLoading(false)
        })
        .catch((error) => {
          if (!isMountedRef.current || noteLoadSeqRef.current !== seq) return
          noteLoadingRef.current = false
          setNoteLoading(false)
          showEditToast(error instanceof Error ? error.message : t("operationFailed"), undefined, 3200)
        })
      return
    }

    const incoming = activeNote?.markdown ?? ""
    noteLoadingRef.current = false
    setNoteLoading(false)
    if (activeTargetRef.current.itemKey === item.key && activeTargetRef.current.noteKey !== resolvedKey) {
      activeTargetRef.current = { itemKey: item.key, noteKey: resolvedKey, draftId: null }
      lastCommittedRef.current = incoming
      draftRef.current = incoming
      setNoteDraft(incoming)
      setAutoSaveState("idle")
      setTrigger(null)
      return
    }
    if (incoming !== lastCommittedRef.current && draftRef.current === lastCommittedRef.current) {
      lastCommittedRef.current = incoming
      draftRef.current = incoming
      setNoteDraft(incoming)
    }
  }, [item.key, activeNote?.key, activeNote?.markdown, creatingNew])

  // Close outline popover on outside click and focus first item on open
  useEffect(() => {
    if (!outlineOpen) return
    setOutlineFocusIdx(0)
    outlineItemRefs.current[0]?.focus()
    const onDown = (event: MouseEvent) => {
      if (outlineWrapRef.current && !outlineWrapRef.current.contains(event.target as Node)) {
        setOutlineOpen(false)
      }
    }
    window.addEventListener("mousedown", onDown)
    return () => window.removeEventListener("mousedown", onDown)
  }, [outlineOpen])

  useEffect(() => {
    isMountedRef.current = true
    return () => {
      isMountedRef.current = false
      flushNoteNow()
      window.clearTimeout(saveTimerRef.current)
    }
  }, [])

  // Preserve PDF excerpt / figure / formula insertion into active note
  useEffect(() => {
    setPdfExcerptToNoteListener((payload) => {
      if (!payload || typeof payload !== "object") return
      const row = payload as {
        annotationKey?: unknown
        attachmentKey?: unknown
        pageLabel?: unknown
        type?: unknown
        text?: unknown
        asFormula?: unknown
      }
      const annKey = typeof row.annotationKey === "string" ? row.annotationKey : ""
      const attKey = typeof row.attachmentKey === "string" ? row.attachmentKey : ""
      if (!annKey) return
      if (attKey && !item.attachments.some((a) => a.key === attKey)) return
      const pageLabel = typeof row.pageLabel === "string" && row.pageLabel ? row.pageLabel : "1"
      const quote = typeof row.text === "string" ? row.text.trim() : ""
      const isImage = row.type === "image"
      const asFormula = row.asFormula === true
      const link = `quillore://open?item=${item.key}&page=${encodeURIComponent(pageLabel)}&annotation=${annKey}`
      const snippet = isImage
        ? `![Figure p.${pageLabel}](quillore://figure/${annKey}) ([p.${pageLabel}](${link}))`
        : asFormula
          ? `$$\n${unicodeMathToLatex(quote)}\n$$\n\n*— [p.${pageLabel}](${link})*`
          : `> “${quote}” ([p.${pageLabel}](${link}))`
      companionTab.value = "notes"
      setViewingAnnotations(false)
      const snapTarget: NoteTarget = { ...activeTargetRef.current }
      const resolvedNoteKey = sharedNoteSaveQueue.resolveNoteKey(
        snapTarget.itemKey,
        snapTarget.noteKey,
        snapTarget.draftId,
      )
      const baseForAppend = noteLoadingRef.current ? undefined : draftRef.current
      void appendExcerptToNote(item.key, resolvedNoteKey, snippet, baseForAppend).then((saved) => {
        if (!saved) return
        if (!isMountedRef.current || !isSameNoteTarget(activeTargetRef.current, snapTarget)) return
        window.clearTimeout(saveTimerRef.current)
        setCreatingNew(false)
        setActiveNoteKey(saved.key)
        activeTargetRef.current = { itemKey: item.key, noteKey: saved.key, draftId: snapTarget.draftId }
        const savedMarkdown = saved.markdown ?? ""
        lastCommittedRef.current = savedMarkdown
        draftRef.current = savedMarkdown
        setNoteDraft(savedMarkdown)
        noteLoadingRef.current = false
        setNoteLoading(false)
        setAutoSaveState("saved")
      })
    })
    return () => setPdfExcerptToNoteListener(() => {})
  }, [item.key, item.attachments])

  async function commitNote(target: NoteTarget, markdown: string) {
    const isCurrentTarget = () => isMountedRef.current && isSameNoteTarget(activeTargetRef.current, target)
    if (isCurrentTarget() && noteLoadingRef.current) return
    if (isCurrentTarget() && markdown === lastCommittedRef.current) return
    const resolvedBefore = sharedNoteSaveQueue.resolveNoteKey(target.itemKey, target.noteKey, target.draftId)
    if (!resolvedBefore && !markdown.trim()) return
    if (isCurrentTarget()) {
      setAutoSaveState("saving")
    }
    try {
      const saved = await sharedNoteSaveQueue.enqueue(
        {
          itemKey: target.itemKey,
          noteKey: target.noteKey,
          draftId: target.draftId,
          markdown,
        },
        async (req) => {
          if (bridgeAvailable()) {
            const params: Record<string, unknown> = { itemKey: req.itemKey, markdown: req.markdown }
            if (req.noteKey) params.noteKey = req.noteKey
            const res = (await callBridge("notes.save", params, 20000)) as {
              noteKey?: unknown
              key?: unknown
              title?: unknown
              preview?: unknown
              updatedAt?: unknown
            }
            const savedKey =
              typeof res?.noteKey === "string" && res.noteKey
                ? res.noteKey
                : typeof res?.key === "string" && res.key
                  ? res.key
                  : req.noteKey
            return {
              noteKey: savedKey ?? null,
              title: typeof res?.title === "string" && res.title.trim() ? res.title.trim() : null,
              preview: typeof res?.preview === "string" ? res.preview : null,
              updatedAt: typeof res?.updatedAt === "string" && res.updatedAt ? res.updatedAt : null,
            }
          }
          return {
            noteKey: req.noteKey ?? `local-note-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 6)}`,
            title: null,
            preview: null,
            updatedAt: null,
          }
        },
      )

      if (saved.committed && saved.noteKey) {
        const parsedDoc = MarkdownNoteDocument.parse(saved.markdown)
        const existingTitle =
          itemsSignal.value
            .find((entry) => entry.key === target.itemKey)
            ?.notes.find((entry) => entry.key === (saved.previousNoteKey ?? saved.noteKey))
            ?.title?.trim() ?? ""
        const resolvedTitle = saved.title || parsedDoc.title.trim() || existingTitle || t("noteFallback")
        const resolvedPreview = saved.preview ?? notePreviewFromMarkdown(saved.markdown)
        const resolvedUpdatedAt = saved.updatedAt || new Date().toISOString().slice(0, 10)
        patchNoteInItem(
          target.itemKey,
          {
            key: saved.noteKey,
            title: resolvedTitle,
            markdown: saved.markdown,
            preview: resolvedPreview,
            updatedAt: resolvedUpdatedAt,
          },
          saved.previousNoteKey,
        )
      }

      if (isCurrentTarget()) {
        if (saved.noteKey) {
          activeTargetRef.current = {
            itemKey: target.itemKey,
            noteKey: saved.noteKey,
            draftId: target.draftId,
          }
          setCreatingNew(false)
          setActiveNoteKey(saved.noteKey)
        }
        lastCommittedRef.current = saved.markdown
        if (draftRef.current === saved.markdown && !sharedNoteSaveQueue.hasPending(target.itemKey, saved.noteKey, target.draftId)) {
          setAutoSaveState("saved")
          window.setTimeout(() => {
            if (isMountedRef.current) {
              setAutoSaveState((prev) => (prev === "saved" ? "idle" : prev))
            }
          }, 1800)
        }
      }
    } catch (error) {
      if (isCurrentTarget()) {
        setAutoSaveState("idle")
      }
      showEditToast(error instanceof Error ? error.message : t("operationFailed"), undefined, 3200)
    }
  }

  function scheduleSave(nextMarkdown: string) {
    if (noteLoadingRef.current) return
    draftRef.current = nextMarkdown
    setNoteDraft(nextMarkdown)
    window.clearTimeout(saveTimerRef.current)
    const snapTarget: NoteTarget = { ...activeTargetRef.current }
    saveTimerRef.current = window.setTimeout(() => {
      void commitNote(snapTarget, nextMarkdown)
    }, 700)
  }

  function flushNoteNow() {
    window.clearTimeout(saveTimerRef.current)
    if (noteLoadingRef.current) return
    const currentDraft = draftRef.current
    if (currentDraft !== lastCommittedRef.current) {
      const snapTarget: NoteTarget = { ...activeTargetRef.current }
      void commitNote(snapTarget, currentDraft)
    }
  }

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
    if (!currentPage) return
    const link = `[p.${currentPage}](quillore://open?item=${item.key}&page=${currentPage}) `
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
        titleZh: "一级标题",
        titleEn: "Heading 1",
        descZh: "大号章节标题",
        descEn: "Large section heading",
        keywords: "h1 heading title 标题 一级",
        snippet: "# ",
        cursorOffset: 2,
      },
      {
        id: "h2",
        badge: "H2",
        titleZh: "二级标题",
        titleEn: "Heading 2",
        descZh: "中号小节标题",
        descEn: "Medium section heading",
        keywords: "h2 heading 标题 二级",
        snippet: "## ",
        cursorOffset: 3,
      },
      {
        id: "h3",
        badge: "H3",
        titleZh: "三级标题",
        titleEn: "Heading 3",
        descZh: "小节子标题",
        descEn: "Small subsection heading",
        keywords: "h3 heading 标题 三级",
        snippet: "### ",
        cursorOffset: 4,
      },
      {
        id: "todo",
        badge: "☑",
        titleZh: "待办清单",
        titleEn: "To-do list",
        descZh: "可点击勾选的复选框",
        descEn: "Interactive checkbox item",
        keywords: "todo task check checkbox 待办 清单",
        snippet: "- [ ] ",
        cursorOffset: 6,
      },
      {
        id: "bullet",
        badge: "•",
        titleZh: "无序列表",
        titleEn: "Bulleted list",
        descZh: "要点列表项",
        descEn: "Simple bullet point",
        keywords: "bullet ul list 列表 无序",
        snippet: "- ",
        cursorOffset: 2,
      },
      {
        id: "numbered",
        badge: "1.",
        titleZh: "有序列表",
        titleEn: "Numbered list",
        descZh: "自动编号列表",
        descEn: "Auto-numbered list",
        keywords: "number ol ordered list 编号 有序",
        snippet: "1. ",
        cursorOffset: 3,
      },
      {
        id: "quote",
        badge: "❝",
        titleZh: "引用块",
        titleEn: "Quote",
        descZh: "摘录原文或观点",
        descEn: "Capture a quote",
        keywords: "quote blockquote 引用 摘录",
        snippet: "> ",
        cursorOffset: 2,
      },
      {
        id: "callout",
        badge: "💡",
        titleZh: "核心洞察卡片",
        titleEn: "Callout",
        descZh: "突出记录关键结论",
        descEn: "Highlight key takeaway",
        keywords: "callout tip note insight 提示 洞察",
        snippet: "> **💡 核心洞察**：",
        cursorOffset: 11,
      },
      {
        id: "math",
        badge: "Σ",
        titleZh: "LaTeX 公式块",
        titleEn: "Math Equation",
        descZh: "独立行间数学公式",
        descEn: "Display KaTeX block",
        keywords: "math latex formula equation 公式 数学",
        snippet: "$$\n\n$$",
        cursorOffset: 3,
      },
      {
        id: "code",
        badge: "</>",
        titleZh: "代码块",
        titleEn: "Code Block",
        descZh: "支持语法高亮的代码段",
        descEn: "Syntax-highlighted code",
        keywords: "code snippet fence 代码",
        snippet: "```python\n\n```",
        cursorOffset: 10,
      },
      {
        id: "table",
        badge: "⊞",
        titleZh: "对比表格",
        titleEn: "Table",
        descZh: "插入 Markdown 表格",
        descEn: "Insert Markdown table",
        keywords: "table grid 表格 对比",
        snippet: isZh
          ? "| 维度 | 本文方法 | 基线对比 |\n| --- | --- | --- |\n| 核心思路 |  |  |\n| 优缺点 |  |  |"
          : "| Aspect | Proposed | Baseline |\n| --- | --- | --- |\n| Method |  |  |\n| Trade-off |  |  |",
        cursorOffset: isZh ? 2 : 2,
      },
      {
        id: "divider",
        badge: "—",
        titleZh: "分割线",
        titleEn: "Divider",
        descZh: "分隔不同阅读主题",
        descEn: "Visual section break",
        keywords: "divider hr line 分割线",
        snippet: "---\n\n",
        cursorOffset: 5,
      },
      {
        id: "cite",
        badge: "[[ ]]",
        titleZh: "引用库内文献",
        titleEn: "Cite Paper",
        descZh: "插入 [[CiteKey]] 双向链接",
        descEn: "Insert [[CiteKey]] wiki-link",
        keywords: "cite wiki paper ref link 引用 文献",
        snippet: "[[",
        cursorOffset: 2,
      },
    ]
    if (currentPage) {
      const pageSnippet = `[p.${currentPage}](quillore://open?item=${item.key}&page=${currentPage}) `
      base.unshift({
        id: "page",
        badge: `p.${currentPage}`,
        titleZh: `链接到当前页 (p.${currentPage})`,
        titleEn: `Link current PDF page (p.${currentPage})`,
        descZh: "点击可一键跳回当前阅读页",
        descEn: "Jump directly back to this PDF page",
        keywords: "page pdf link 页码 当前页",
        snippet: pageSnippet,
        cursorOffset: pageSnippet.length,
      })
    }
    return base
  }, [currentPage, item.key, isZh])

  const filteredSlash = useMemo(() => {
    if (trigger?.kind !== "slash") return []
    const q = trigger.query.trim().toLowerCase()
    if (!q) return slashCommands
    return slashCommands.filter(
      (cmd) =>
        cmd.titleZh.toLowerCase().includes(q) ||
        cmd.titleEn.toLowerCase().includes(q) ||
        cmd.keywords.toLowerCase().includes(q) ||
        cmd.id.includes(q),
    )
  }, [trigger, slashCommands])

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
        wrapSelection("**", "**", isZh ? "加粗文本" : "bold")
        return true
      }
      if (key === "i" && !event.shiftKey && !event.altKey) {
        wrapSelection("*", "*", isZh ? "斜体文本" : "italic")
        return true
      }
      if (key === "e" && !event.shiftKey && !event.altKey) {
        wrapSelection("`", "`", "code")
        return true
      }
      if (key === "x" && event.shiftKey && !event.altKey) {
        wrapSelection("~~", "~~", isZh ? "删除线" : "strikethrough")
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
    if (heading.line === 0 && !hasFrontMatter && docTitle) {
      titleInputRef.current?.focus()
      return
    }
    const headerOffset = !hasFrontMatter && docTitle ? 2 : 0
    const bodyLineOneBased = Math.max(1, heading.line - headerOffset + 1)
    liveEditorRef.current?.scrollToLine(bodyLineOneBased)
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
    const snapTarget: NoteTarget = { ...activeTargetRef.current }
    const resolvedNoteKey = sharedNoteSaveQueue.resolveNoteKey(
      snapTarget.itemKey,
      snapTarget.noteKey,
      snapTarget.draftId,
    )
    const baseForAppend = noteLoadingRef.current ? undefined : draftRef.current
    void appendExcerptToNote(item.key, resolvedNoteKey, snippet, baseForAppend).then((saved) => {
      if (saved && isMountedRef.current && isSameNoteTarget(activeTargetRef.current, snapTarget)) {
        window.clearTimeout(saveTimerRef.current)
        setCreatingNew(false)
        setActiveNoteKey(saved.key)
        activeTargetRef.current = { itemKey: item.key, noteKey: saved.key, draftId: snapTarget.draftId }
        const savedMarkdown = saved.markdown ?? ""
        lastCommittedRef.current = savedMarkdown
        draftRef.current = savedMarkdown
        setNoteDraft(savedMarkdown)
        noteLoadingRef.current = false
        setNoteLoading(false)
        setAutoSaveState("saved")
      }
      if (saved) {
        showEditToast(isZh ? "已引用到笔记" : "Quoted into note")
      }
    })
  }

  function selectNotePill(note: Note) {
    if (!viewingAnnotations && activeNote?.key === note.key && !creatingNew) return
    flushNoteNow()
    clearFocusedNoteIfMatching(note.key)
    setViewingAnnotations(false)
    setCreatingNew(false)
    setActiveNoteKey(note.key)
    activeTargetRef.current = { itemKey: item.key, noteKey: note.key, draftId: null }
    if (typeof note.markdown === "string") {
      lastCommittedRef.current = note.markdown
      draftRef.current = note.markdown
      setNoteDraft(note.markdown)
      noteLoadingRef.current = false
      setNoteLoading(false)
    } else {
      lastCommittedRef.current = ""
      draftRef.current = ""
      setNoteDraft("")
      const nextLoading = bridgeAvailable()
      noteLoadingRef.current = nextLoading
      setNoteLoading(nextLoading)
    }
    setAutoSaveState("idle")
    setTrigger(null)
  }

  function startNewNote() {
    flushNoteNow()
    clearFocusedNoteIfMatching()
    setViewingAnnotations(false)
    setCreatingNew(true)
    setActiveNoteKey(null)
    activeTargetRef.current = { itemKey: item.key, noteKey: null, draftId: createDraftId() }
    lastCommittedRef.current = ""
    draftRef.current = ""
    setNoteDraft("")
    noteLoadingRef.current = false
    setNoteLoading(false)
    setAutoSaveState("idle")
    setTrigger(null)
    requestAnimationFrame(() => titleInputRef.current?.focus())
  }

  function insertReadingTemplate() {
    const shortName = splitPaperTitle(item.title).shortName || item.title
    const pageRef = currentPage
      ? ` ([p.${currentPage}](quillore://open?item=${item.key}&page=${currentPage}))`
      : ""
    const template = isZh
      ? `# ${shortName} 精读笔记\n\n## 核心问题与动机\n- 本文解决什么痛点？${pageRef}\n\n## 方法与关键公式\n\n$$\n\\mathcal{L} = \n$$\n\n## 实验结论\n| 维度 | 本文方法 | 基线对比 |\n| --- | --- | --- |\n| 效果 |  |  |\n| 开销 |  |  |\n\n## 启发与待办\n- [ ] 复核核心实验设置与消融结论\n- [ ] 关联对比库内相关论文\n`
      : `# ${shortName} Reading Notes\n\n## Problem & Motivation\n- What bottleneck does this paper address?${pageRef}\n\n## Method & Key Equations\n\n$$\n\\mathcal{L} = \n$$\n\n## Key Findings\n| Aspect | Proposed | Baseline |\n| --- | --- | --- |\n| Performance |  |  |\n| Cost |  |  |\n\n## Follow-ups\n- [ ] Check ablations and experimental setup\n- [ ] Link related papers via [[CiteKey]]\n`
    scheduleSave(template)
    requestAnimationFrame(() => liveEditorRef.current?.focus(0))
  }

  async function removeActiveNote() {
    if (!activeNote) return
    if (!window.confirm(t("confirmDeleteNotePrompt"))) return
    window.clearTimeout(saveTimerRef.current)
    const deletedKey = activeNote.key
    await deleteNote(item.key, deletedKey)
    const remaining = item.notes.filter((n) => n.key !== deletedKey)
    const next = remaining[0] ?? null
    clearFocusedNoteIfMatching()
    setCreatingNew(false)
    setActiveNoteKey(next?.key ?? null)
    activeTargetRef.current = {
      itemKey: item.key,
      noteKey: next?.key ?? null,
      draftId: next ? null : createDraftId(),
    }
    if (next && typeof next.markdown === "string") {
      lastCommittedRef.current = next.markdown
      draftRef.current = next.markdown
      setNoteDraft(next.markdown)
      noteLoadingRef.current = false
      setNoteLoading(false)
    } else {
      lastCommittedRef.current = ""
      draftRef.current = ""
      setNoteDraft("")
      const nextLoading = Boolean(next && bridgeAvailable())
      noteLoadingRef.current = nextLoading
      setNoteLoading(nextLoading)
    }
    setAutoSaveState("idle")
    setTrigger(null)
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

  function handleLiveWikiHover(rawKey: string | null, anchorEl: HTMLElement) {
    if (!rawKey) {
      onWikiTooltip(null)
      return
    }
    const target = itemsSignal.value.find((c) => citeKey(c).toLowerCase() === rawKey.toLowerCase() && !c.trashedAt)
    if (!target) {
      onWikiTooltip(null)
      return
    }
    const rect = anchorEl.getBoundingClientRect()
    onWikiTooltip({
      key: rawKey,
      title: target.title,
      excerpt: target.abstract.slice(0, 140),
      x: Math.max(12, Math.min(window.innerWidth - 300, rect.left)),
      y: Math.max(12, rect.top - 8),
    })
  }

  const editorSurface = (
    <div className="notion-editor-col">
      {!hasFrontMatter ? (
        <input
          ref={titleInputRef}
          type="text"
          className="notion-title-input"
          placeholder={isZh ? "无标题笔记" : "Untitled Note"}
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

      <div className="notion-body-wrap">
        <BodyEditorComponent
          editorRef={liveEditorRef}
          value={docBody}
          ariaLabel={t("markdownNoteEditorLabel")}
          placeholderText={
            isZh
              ? "输入正文，键入 / 插入标题、公式、表格或代码块，键入 [[ 引用库内文献…"
              : "Write notes… Type / for blocks (headings, math, tables, code), or [[ to cite a paper…"
          }
          onChange={handleBodyInput}
          onTrigger={handleLiveTrigger}
          onKeyDown={handleBodyKeyDown}
          onBlur={() => {
            flushNoteNow()
            window.setTimeout(() => setTrigger(null), 160)
          }}
          onLinkClick={(href, wikiKey) => handleLiveLinkClick(href, wikiKey)}
          onWikiHover={(key, el) => handleLiveWikiHover(key, el)}
        />

        {trigger?.kind === "slash" && filteredSlash.length > 0 ? (
          <div className="notion-popover" role="listbox" aria-label={isZh ? "插入块" : "Insert block"}>
            <div className="notion-popover-head">
              <span>{isZh ? "插入内容块" : "Insert block"}</span>
              <span className="notion-popover-kbd">↑↓ · Enter · Esc</span>
            </div>
            <div className="notion-popover-list">
              {filteredSlash.map((cmd, idx) => (
                <button
                  key={cmd.id}
                  type="button"
                  role="option"
                  aria-selected={idx === menuIndex}
                  className={idx === menuIndex ? "notion-popover-item active" : "notion-popover-item"}
                  onMouseDown={(e) => {
                    e.preventDefault()
                    applySlashCommand(cmd)
                  }}
                  onMouseEnter={() => setMenuIndex(idx)}
                >
                  <span className="notion-popover-badge">{cmd.badge}</span>
                  <span className="notion-popover-copy">
                    <span className="notion-popover-title">{isZh ? cmd.titleZh : cmd.titleEn}</span>
                    <span className="notion-popover-desc">{isZh ? cmd.descZh : cmd.descEn}</span>
                  </span>
                </button>
              ))}
            </div>
          </div>
        ) : null}

        {trigger?.kind === "wiki" ? (
          <div className="notion-popover" role="listbox" aria-label={isZh ? "引用文献" : "Cite paper"}>
            <div className="notion-popover-head">
              <span>{isZh ? "引用库内文献 [[CiteKey]]" : "Cite library paper"}</span>
              <span className="notion-popover-kbd">↑↓ · Enter</span>
            </div>
            <div className="notion-popover-list">
              {filteredWikiItems.length === 0 ? (
                <div className="notion-popover-empty">{isZh ? "未找到匹配文献" : "No matching papers"}</div>
              ) : (
                filteredWikiItems.map((candidate, idx) => {
                  const key = citeKey(candidate)
                  return (
                    <button
                      key={candidate.key}
                      type="button"
                      role="option"
                      aria-selected={idx === menuIndex}
                      className={idx === menuIndex ? "notion-popover-item active" : "notion-popover-item"}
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
          </div>
        ) : null}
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
                          src={`quillore://figure/${entry.key}`}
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
                  <div className="ann-card-actions">
                    <button
                      type="button"
                      className="ann-pin-btn"
                      onClick={() => quoteAnnotationToNote(entry)}
                    >
                      {isZh ? "引用到笔记" : "Quote to note"}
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
          <button
            type="button"
            className={viewingAnnotations ? "notes-pill special active" : "notes-pill special"}
            title={t("annotationStream")}
            onClick={selectAnnotationsPill}
          >
            <AnnotationsIcon size={11} />
            <span>{t("annotationStream")}</span>
            {allAnnotations.length > 0 ? <span className="notes-pill-count">{allAnnotations.length}</span> : null}
          </button>
          <span className="notes-pill-sep" aria-hidden="true" />
          {item.notes.map((note) => {
            const isActive = !viewingAnnotations && !creatingNew && activeNote?.key === note.key
            return (
              <button
                key={note.key}
                type="button"
                className={isActive ? "notes-pill active" : "notes-pill"}
                title={note.title || compactNoteLabel(note, item.title)}
                onClick={() => selectNotePill(note)}
              >
                {compactNoteLabel(note, item.title)}
              </button>
            )
          })}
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
              <div className="ann-filter-dots" role="group" aria-label={t("filterAnnotationsByColorAria")}>
                {HIGHLIGHT_COLORS.map((swatch) => {
                  const selected = annColorFilter === swatch.hex
                  return (
                    <button
                      key={swatch.hex}
                      type="button"
                      className={selected ? "ann-filter-dot active" : "ann-filter-dot"}
                      style={{ background: swatch.hex }}
                      aria-pressed={selected}
                      aria-label={t("filterSwatchAria", t(swatch.labelKey))}
                      title={t("filterSwatchAria", t(swatch.labelKey))}
                      onClick={() => setAnnColorFilter((current) => (current === swatch.hex ? null : swatch.hex))}
                    />
                  )
                })}
              </div>
            ) : null
          ) : (
            <>
              <div ref={outlineWrapRef} className="notion-outline-wrap">
                <IconButton
                  ref={outlineTriggerRef}
                  type="button"
                  size="1"
                  variant={outlineOpen ? "soft" : "ghost"}
                  color={outlineOpen ? "indigo" : "gray"}
                  title={isZh ? "笔记目录" : "Note Outline"}
                  aria-label={isZh ? "笔记目录" : "Note Outline"}
                  aria-haspopup="menu"
                  aria-expanded={outlineOpen}
                  aria-controls="notion-outline-menu"
                  disabled={outline.length === 0}
                  onClick={() => setOutlineOpen((v) => !v)}
                >
                  <OutlineIcon size={13} />
                </IconButton>
                {outlineOpen && outline.length > 0 ? (
                  <div
                    id="notion-outline-menu"
                    className="notion-outline-popover"
                    role="menu"
                    aria-label={isZh ? "笔记目录" : "Note Outline"}
                    onKeyDown={(event: JSX.TargetedKeyboardEvent<HTMLDivElement>) => {
                      if (event.isComposing || event.metaKey || event.ctrlKey || event.altKey) return
                      if (event.key === "Escape") {
                        event.preventDefault()
                        event.stopPropagation()
                        setOutlineOpen(false)
                        outlineTriggerRef.current?.focus()
                        return
                      }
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
                    <div className="notion-popover-head">
                      <span>{isZh ? "笔记目录" : "Table of Contents"}</span>
                      <span className="notion-popover-kbd">{outline.length}</span>
                    </div>
                    <div className="notion-outline-list">
                      {outline.map((h, idx) => {
                        const safeFocusIdx = Math.min(outlineFocusIdx, Math.max(0, outline.length - 1))
                        return (
                          <button
                            key={`${h.line}-${h.index}`}
                            ref={(el) => {
                              outlineItemRefs.current[idx] = el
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
                  </div>
                ) : null}
              </div>

              {activeNote ? (
                <IconButton
                  type="button"
                  size="1"
                  variant="ghost"
                  color="red"
                  title={t("delete")}
                  aria-label={t("delete")}
                  onClick={() => void removeActiveNote()}
                >
                  <TrashIcon size={12} />
                </IconButton>
              ) : null}
            </>
          )}
        </div>
      </div>

      {!viewingAnnotations ? (
        <div className="notion-toolbar" role="toolbar" aria-label={t("formattingToolbarAria")}>
          <ToolbarActionButton className="nt-btn" label={t("fmtHeading1")} onClick={() => prefixCurrentLine("# ")}>
            H1
          </ToolbarActionButton>
          <ToolbarActionButton className="nt-btn" label={t("fmtHeading2")} onClick={() => prefixCurrentLine("## ")}>
            H2
          </ToolbarActionButton>
          <ToolbarActionButton className="nt-btn" label={t("fmtHeading3")} onClick={() => prefixCurrentLine("### ")}>
            H3
          </ToolbarActionButton>
          <span className="nt-sep" aria-hidden="true" />
          <ToolbarActionButton
            className="nt-btn nt-bold"
            label={t("fmtBold")}
            title={t("fmtBoldTitle")}
            onClick={() => wrapSelection("**", "**", isZh ? "加粗文本" : "bold")}
          >
            B
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn nt-italic"
            label={t("fmtItalic")}
            title={t("fmtItalicTitle")}
            onClick={() => wrapSelection("*", "*", isZh ? "斜体文本" : "italic")}
          >
            I
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn nt-strike"
            label={t("fmtStrikethrough")}
            title={t("fmtStrikethroughTitle")}
            onClick={() => wrapSelection("~~", "~~", isZh ? "删除线" : "text")}
          >
            S
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn mono"
            label={t("fmtInlineCode")}
            title={t("fmtInlineCodeTitle")}
            onClick={() => wrapSelection("`", "`", "code")}
          >
            {"</>"}
          </ToolbarActionButton>
          <span className="nt-sep" aria-hidden="true" />
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtBulletList")}
            onClick={() => prefixCurrentLine("- ")}
          >
            •
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtNumberedList")}
            onClick={() => prefixCurrentLine("1. ")}
          >
            1.
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtChecklist")}
            onClick={() => prefixCurrentLine("- [ ] ")}
          >
            ☑
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtQuote")}
            onClick={() => prefixCurrentLine("> ")}
          >
            ❝
          </ToolbarActionButton>
          <span className="nt-sep" aria-hidden="true" />
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtMathBlock")}
            onClick={() => insertBlockSnippet("$$\n\n$$", 3)}
          >
            Σ
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtCodeBlock")}
            onClick={() => insertBlockSnippet("```python\n\n```", 10)}
          >
            {isZh ? "代码" : "Code"}
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn"
            label={t("fmtTable")}
            onClick={() =>
              insertBlockSnippet(
                isZh
                  ? "| 列 1 | 列 2 |\n| --- | --- |\n|  |  |"
                  : "| Col 1 | Col 2 |\n| --- | --- |\n|  |  |",
                2,
              )
            }
          >
            {isZh ? "表格" : "Table"}
          </ToolbarActionButton>
          <ToolbarActionButton
            className="nt-btn mono"
            label={t("fmtCitePaper")}
            title={t("fmtCitePaperTitle")}
            onClick={openWikiTriggerFromToolbar}
          >
            {"[[]]"}
          </ToolbarActionButton>
          {currentPage ? (
            <ToolbarActionButton
              className="nt-btn nt-page-btn"
              label={t("fmtInsertPageLink", currentPage)}
              onClick={insertPageRef}
            >
              ↗ p.{currentPage}
            </ToolbarActionButton>
          ) : null}
        </div>
      ) : null}

      <div className={viewingAnnotations ? "notion-canvas read" : "notion-canvas write"}>
        {viewingAnnotations ? (
          annotationsSurface
        ) : !noteDraft.trim() && !creatingNew ? (
          <div className="notion-empty-state">
            <div className="notion-empty-title">{isZh ? "为这篇论文建立精读笔记" : "Start reading notes"}</div>
            <p className="notion-empty-desc">
              {isZh
                ? "实时所见即所得：标题、KaTeX 公式、表格、待办清单、[[文献引用]] 与 PDF 公式/页码锚点。"
                : "Live preview editing: headings, KaTeX math, tables, checklists, [[citations]], and PDF formula/page links."}
            </p>
            <div className="notion-empty-actions">
              <Button
                type="button"
                size="1"
                variant="solid"
                onClick={() => {
                  setCreatingNew(true)
                  requestAnimationFrame(() => liveEditorRef.current?.focus(0))
                }}
              >
                {isZh ? "开始写作" : "Start writing"}
              </Button>
              <Button type="button" size="1" variant="soft" color="gray" onClick={insertReadingTemplate}>
                {isZh ? "插入精读模板" : "Insert reading template"}
              </Button>
            </div>
          </div>
        ) : (
          editorSurface
        )}
      </div>

      <footer className="notion-footer">
        <div className="notion-footer-left">
          {viewingAnnotations ? (
            <>
              <span className="notion-stat">
                {isZh
                  ? annColorFilter
                    ? `${filteredAnnotations.length}/${allAnnotations.length} 条批注`
                    : `${allAnnotations.length} 条批注`
                  : annColorFilter
                    ? `${filteredAnnotations.length}/${allAnnotations.length} annotations`
                    : `${allAnnotations.length} annotations`}
              </span>
              <span className="notion-hint">
                {isZh ? "实时同步自 PDF · 点击定位" : "Live sync from PDF · Click to locate"}
              </span>
            </>
          ) : (
            <>
              <span className="notion-stat">
                {isZh
                  ? `${stats.words} 字${stats.minutes > 0 ? ` · 约 ${stats.minutes} 分钟` : ""}`
                  : `${stats.words} words${stats.minutes > 0 ? ` · ~${stats.minutes} min` : ""}`}
              </span>
              <span className="notion-hint">{isZh ? "实时预览 · / 插入块 · [[ 引用文献 · 光标点入编辑源码" : "Live preview · / blocks · [[ cite"}</span>
            </>
          )}
        </div>
        <div className="notion-footer-right">
          {!viewingAnnotations && autoSaveState === "saving" ? (
            <span className="notion-save-state">{t("saving")}</span>
          ) : !viewingAnnotations && autoSaveState === "saved" ? (
            <span className="notion-save-state saved">{t("autoSaved")}</span>
          ) : null}
          <button
            type="button"
            className={copiedAll ? "notion-copy-btn copied" : "notion-copy-btn"}
            disabled={viewingAnnotations ? filteredAnnotations.length === 0 : !noteDraft.trim()}
            onClick={handleCopyMarkdown}
          >
            {copiedAll ? <CheckIcon size={11} /> : <CopyIcon size={11} />}
            <span>{copiedAll ? t("copied") : "Markdown"}</span>
          </button>
        </div>
      </footer>
    </div>
  )
}
