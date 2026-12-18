import { useEffect, useLayoutEffect, useMemo, useRef, useState } from "preact/hooks"
import { ZOTERO_COLORS } from "../annotation-geometry"
import { annotations, type PdfAnnotation } from "../annotations-state"
import { bridgeAvailable, callBridge, setPdfExcerptToNoteListener } from "../bridge"
import { appendExcerptToNote, deleteNote, showEditToast, updateItemState } from "../edit-state"
import { locale, t } from "../i18n"
import { citeKey, splitPaperTitle } from "../library"
import { itemsSignal } from "../library-data"
import { MarkdownView } from "../markdown/render"
import {
  companionTab,
  enterStudio,
  noteEditorMode,
  setNoteEditorMode,
  type NoteEditorMode,
} from "../state"
import type { LibraryItem, Note } from "../types"
import { copyToClipboard } from "./Annotations"
import { AnnotationsIcon, CheckIcon, CopyIcon, OutlineIcon, PlusIcon, TrashIcon } from "./Icons"
import "./notion-note.css"

type OutlineHeading = {
  level: number
  text: string
  line: number
  index: number
}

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

export function compactNoteLabel(note: Note, paperTitle: string): string {
  const firstLine = note.markdown
    .split("\n")
    .map((line) => line.replace(/^#+\s*/, "").replace(/[*_`]/g, "").trim())
    .find(Boolean)
  let raw = note.title.trim() || firstLine || t("notes")
  const colonIdx = raw.search(/[：:]/)
  if (colonIdx > 0) {
    const prefix = raw.slice(0, colonIdx).trim()
    const suffix = raw.slice(colonIdx + 1).trim()
    const normPaper = paperTitle.trim().toLowerCase()
    const normSuffix = suffix.toLowerCase()
    if (
      prefix &&
      normSuffix &&
      (normPaper.startsWith(normSuffix.slice(0, Math.min(12, normSuffix.length))) ||
        normSuffix.startsWith(normPaper.slice(0, Math.min(12, normPaper.length))))
    ) {
      raw = prefix
    }
  }
  return raw.length > 18 ? `${raw.slice(0, 17)}…` : raw
}

function hasYamlFrontMatter(markdown: string): boolean {
  return /^---\r?\n[\s\S]*?\r?\n---(?:\r?\n|$)/.test(markdown)
}

function splitTitleAndBody(markdown: string): { title: string; body: string; hasFrontMatter: boolean } {
  if (hasYamlFrontMatter(markdown)) {
    return { title: "", body: markdown, hasFrontMatter: true }
  }
  const match = markdown.match(/^# ([^\n]*)(?:\n\n?([\s\S]*))?$/)
  if (!match) {
    return { title: "", body: markdown, hasFrontMatter: false }
  }
  return {
    title: match[1] ?? "",
    body: match[2] ?? "",
    hasFrontMatter: false,
  }
}

function combineTitleAndBody(title: string, body: string, hasFrontMatter: boolean): string {
  if (hasFrontMatter) return body
  const cleanTitle = title.replace(/\r?\n/g, " ").trim()
  if (!cleanTitle) return body
  if (!body) return `# ${cleanTitle}\n`
  if (body.startsWith("\n")) return `# ${cleanTitle}\n${body}`
  return `# ${cleanTitle}\n\n${body}`
}

function extractOutline(markdown: string): OutlineHeading[] {
  const lines = markdown.split("\n")
  const headings: OutlineHeading[] = []
  let inFence = false
  let fenceMarker = ""
  let idx = 0
  let i = 0

  if (lines[0]?.trim() === "---") {
    for (let j = 1; j < lines.length; j += 1) {
      if (lines[j]?.trim() === "---") {
        i = j + 1
        break
      }
    }
  }

  for (; i < lines.length; i += 1) {
    const raw = lines[i] ?? ""
    const fence = raw.match(/^\s*(```+|~~~+)/)
    if (fence) {
      const marker = fence[1][0]
      if (!inFence) {
        inFence = true
        fenceMarker = marker
      } else if (marker === fenceMarker) {
        inFence = false
        fenceMarker = ""
      }
      continue
    }
    if (inFence) continue
    const match = raw.match(/^(#{1,4})\s+(.+?)\s*#*$/)
    if (!match) continue
    const text = match[2]
      .replace(/\[([^\]]+)\]\([^)]+\)/g, "$1")
      .replace(/[*_`~]/g, "")
      .trim()
    if (!text) continue
    headings.push({
      level: match[1].length,
      text,
      line: i,
      index: idx,
    })
    idx += 1
  }
  return headings
}

function toggleTaskAtIndex(markdown: string, targetIndex: number): string {
  const lines = markdown.split("\n")
  let inFence = false
  let fenceMarker = ""
  let taskIdx = 0

  for (let i = 0; i < lines.length; i += 1) {
    const raw = lines[i] ?? ""
    const fence = raw.match(/^\s*(```+|~~~+)/)
    if (fence) {
      const marker = fence[1][0]
      if (!inFence) {
        inFence = true
        fenceMarker = marker
      } else if (marker === fenceMarker) {
        inFence = false
        fenceMarker = ""
      }
      continue
    }
    if (inFence) continue
    const match = raw.match(/^(\s*(?:[-*+]|\d+\.)\s+\[)([ xX])(\])(.*)$/)
    if (!match) continue
    if (taskIdx === targetIndex) {
      const nextMark = match[2] === " " ? "x" : " "
      lines[i] = `${match[1]}${nextMark}${match[3]}${match[4]}`
      return lines.join("\n")
    }
    taskIdx += 1
  }
  return markdown
}

function countStats(markdown: string): { words: number; minutes: number } {
  const stripped = markdown
    .replace(/```[\s\S]*?```/g, " ")
    .replace(/!\[[^\]]*\]\([^)]+\)/g, " ")
    .replace(/\[([^\]]+)\]\([^)]+\)/g, "$1")
    .replace(/[#>*_`~|-]/g, " ")
  const cjk = stripped.match(/[\u4e00-\u9fff\u3400-\u4dbf\uf900-\ufaff]/g)?.length ?? 0
  const latin = stripped.match(/[A-Za-z0-9]+(?:['’-][A-Za-z0-9]+)*/g)?.length ?? 0
  const words = cjk + latin
  const minutes = words === 0 ? 0 : Math.max(1, Math.ceil(words / 260))
  return { words, minutes }
}

function formatAnnotationMarkdown(entry: PdfAnnotation, itemKey: string): string {
  const pageLabel = entry.pageLabel || String(entry.pageIndex + 1)
  const link = `quillore://open?item=${itemKey}&page=${encodeURIComponent(pageLabel)}&annotation=${entry.key}`
  const comment = entry.comment.trim()
  if (entry.type === "image") {
    const head = `![Figure p.${pageLabel}](quillore://figure/${entry.key}) ([p.${pageLabel}](${link}))`
    return comment ? `${head}\n\n${comment}` : head
  }
  const quote = entry.text.trim()
  if (quote) {
    const head = `> “${quote}” ([p.${pageLabel}](${link}))`
    return comment ? `${head}\n>\n> ${comment}` : head
  }
  return comment ? `> ${comment} ([p.${pageLabel}](${link}))` : `> ([p.${pageLabel}](${link}))`
}

function buildAnnotationsStreamMarkdown(entries: PdfAnnotation[], item: LibraryItem): string {
  const title = splitPaperTitle(item.title).shortName || item.title
  const heading = locale.value === "zh" ? `# ${title} · 批注流` : `# ${title} · Annotations`
  const blocks = entries.map((entry) => formatAnnotationMarkdown(entry, item.key))
  return [heading, ...blocks].join("\n\n")
}

function InteractiveMarkdown({
  markdown,
  annList,
  onLinkClick,
  onWikiHover,
  onWikiLeave,
  onToggleTask,
  containerRef,
}: {
  markdown: string
  annList?: PdfAnnotation[]
  onLinkClick?: (event: MouseEvent) => void
  onWikiHover?: (event: MouseEvent) => void
  onWikiLeave?: () => void
  onToggleTask?: (taskIndex: number) => void
  containerRef?: { current: HTMLDivElement | null }
}) {
  const internalRef = useRef<HTMLDivElement>(null)
  const view = useRef<MarkdownView | null>(null)
  const currentLocale = locale.value

  useLayoutEffect(() => {
    const root = internalRef.current
    if (!root) return
    if (containerRef) containerRef.current = root
    view.current = new MarkdownView(root)
    return () => {
      view.current?.dispose()
      if (containerRef) containerRef.current = null
    }
  }, [])

  useLayoutEffect(() => {
    view.current?.set(markdown, currentLocale)
    const root = internalRef.current
    if (!root) return
    const boxes = root.querySelectorAll<HTMLInputElement>('input[type="checkbox"]')
    boxes.forEach((box, idx) => {
      box.disabled = false
      box.dataset.taskIndex = String(idx)
    })
    const colorByKey = new Map<string, string>()
    if (annList) {
      for (const ann of annList) {
        if (ann.key && ann.color) colorByKey.set(ann.key, ann.color)
      }
    }
    const quotes = root.querySelectorAll<HTMLElement>("blockquote")
    quotes.forEach((bq) => {
      const link = bq.querySelector<HTMLAnchorElement>('a[href^="quillore://open"]')
      if (!link) return
      try {
        const parsed = new URL(link.getAttribute("href") ?? "")
        const annKey = parsed.searchParams.get("annotation")
        if (!annKey) return
        bq.classList.add("notion-ann-quote")
        bq.style.setProperty("--ann-color", colorByKey.get(annKey) ?? "var(--accent)")
      } catch {
        // Ignore malformed deep-link
      }
    })
  }, [markdown, currentLocale, annList])

  function handleClick(event: MouseEvent) {
    const target = event.target
    if (target instanceof HTMLInputElement && target.type === "checkbox" && target.dataset.taskIndex !== undefined) {
      event.stopPropagation()
      const idx = Number.parseInt(target.dataset.taskIndex, 10)
      if (Number.isFinite(idx) && onToggleTask) {
        onToggleTask(idx)
      }
      return
    }
    onLinkClick?.(event)
  }

  return (
    <div
      ref={internalRef}
      className="notion-md-root"
      onClick={handleClick}
      onMouseOver={onWikiHover}
      onMouseOut={onWikiLeave}
    />
  )
}

export function NotionNoteEditor({
  item,
  attachmentKey,
  currentPage,
  paneWidth,
  onJumpPage,
  onFocusAnnotation,
  onWikiTooltip,
}: {
  item: LibraryItem
  attachmentKey: string | null
  currentPage: number | null
  paneWidth: number
  onJumpPage: (page: number) => void
  onFocusAnnotation: (ann: PdfAnnotation) => void
  onWikiTooltip: (
    tooltip: { key: string; title: string; excerpt: string; x: number; y: number } | null,
  ) => void
}) {
  const isZh = locale.value === "zh"
  const mode = noteEditorMode.value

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

  const [activeNoteKey, setActiveNoteKey] = useState<string | null>(() => item.notes[0]?.key ?? null)
  const [creatingNew, setCreatingNew] = useState(false)
  const activeNote = useMemo(() => {
    if (creatingNew) return null
    if (activeNoteKey) {
      const found = item.notes.find((n) => n.key === activeNoteKey)
      if (found) return found
    }
    return item.notes[0] ?? null
  }, [item.notes, activeNoteKey, creatingNew])

  const [noteDraft, setNoteDraft] = useState(() => activeNote?.markdown ?? "")
  // Latest editor text for callbacks that outlive a render (PDF excerpt listener).
  const draftRef = useRef(noteDraft)
  draftRef.current = noteDraft
  const [autoSaveState, setAutoSaveState] = useState<"idle" | "saving" | "saved">("idle")
  const [copiedAll, setCopiedAll] = useState(false)
  const [outlineOpen, setOutlineOpen] = useState(false)
  const [trigger, setTrigger] = useState<ActiveTrigger | null>(null)
  const [menuIndex, setMenuIndex] = useState(0)

  const textareaRef = useRef<HTMLTextAreaElement>(null)
  const titleInputRef = useRef<HTMLInputElement>(null)
  const readerColRef = useRef<HTMLDivElement>(null)
  const previewContainerRef = useRef<HTMLDivElement | null>(null)
  const outlineWrapRef = useRef<HTMLDivElement>(null)
  const saveTimerRef = useRef<number>(0)
  const scrollSyncLockRef = useRef<"editor" | "preview" | null>(null)
  const scrollLockRafRef = useRef<number>(0)
  const lastCommittedRef = useRef<string>(activeNote?.markdown ?? "")
  const activeTargetRef = useRef<{ itemKey: string; noteKey: string | null }>({
    itemKey: item.key,
    noteKey: activeNote?.key ?? null,
  })

  const { title: docTitle, body: docBody, hasFrontMatter } = useMemo(
    () => splitTitleAndBody(noteDraft),
    [noteDraft],
  )
  const outline = useMemo(() => extractOutline(noteDraft), [noteDraft])
  const stats = useMemo(() => countStats(noteDraft), [noteDraft])
  const isWideSplit = paneWidth >= 620

  // Reset when switching papers
  useEffect(() => {
    window.clearTimeout(saveTimerRef.current)
    const firstNote = item.notes[0] ?? null
    setViewingAnnotations(false)
    setAnnColorFilter(null)
    setCreatingNew(false)
    setActiveNoteKey(firstNote?.key ?? null)
    activeTargetRef.current = { itemKey: item.key, noteKey: firstNote?.key ?? null }
    lastCommittedRef.current = firstNote?.markdown ?? ""
    setNoteDraft(firstNote?.markdown ?? "")
    setAutoSaveState("idle")
    setTrigger(null)
    setOutlineOpen(false)
  }, [item.key])

  // Sync when switching notes or external sync updates markdown
  useEffect(() => {
    if (creatingNew) return
    const resolvedKey = activeNote?.key ?? null
    const incoming = activeNote?.markdown ?? ""
    if (activeTargetRef.current.itemKey === item.key && activeTargetRef.current.noteKey !== resolvedKey) {
      activeTargetRef.current = { itemKey: item.key, noteKey: resolvedKey }
      lastCommittedRef.current = incoming
      setNoteDraft(incoming)
      setAutoSaveState("idle")
      setTrigger(null)
      return
    }
    if (mode === "read" && incoming !== lastCommittedRef.current) {
      lastCommittedRef.current = incoming
      setNoteDraft(incoming)
    }
  }, [item.key, activeNote?.key, activeNote?.markdown, creatingNew, mode])

  // Close outline popover on outside click
  useEffect(() => {
    if (!outlineOpen) return
    const onDown = (event: MouseEvent) => {
      if (outlineWrapRef.current && !outlineWrapRef.current.contains(event.target as Node)) {
        setOutlineOpen(false)
      }
    }
    window.addEventListener("mousedown", onDown)
    return () => window.removeEventListener("mousedown", onDown)
  }, [outlineOpen])

  useEffect(() => () => {
    window.clearTimeout(saveTimerRef.current)
    window.cancelAnimationFrame(scrollLockRafRef.current)
  }, [])

  function syncScrollRatio(source: "editor" | "preview") {
    if (mode !== "split") return
    const editor = textareaRef.current
    const preview = readerColRef.current
    if (!editor || !preview) return
    if (scrollSyncLockRef.current && scrollSyncLockRef.current !== source) return

    scrollSyncLockRef.current = source
    window.cancelAnimationFrame(scrollLockRafRef.current)
    scrollLockRafRef.current = window.requestAnimationFrame(() => {
      scrollSyncLockRef.current = null
    })

    const from = source === "editor" ? editor : preview
    const to = source === "editor" ? preview : editor
    const fromMax = from.scrollHeight - from.clientHeight
    const toMax = to.scrollHeight - to.clientHeight
    if (fromMax <= 0 || toMax <= 0) {
      to.scrollTop = 0
      return
    }
    const ratio = Math.min(1, Math.max(0, from.scrollTop / fromMax))
    to.scrollTop = Math.round(ratio * toMax)
  }

  useEffect(() => {
    if (mode !== "split") return
    const raf = window.requestAnimationFrame(() => {
      syncScrollRatio("editor")
    })
    return () => window.cancelAnimationFrame(raf)
  }, [mode, activeNote?.key])

  // Preserve PDF excerpt / figure insertion into active note
  useEffect(() => {
    setPdfExcerptToNoteListener((payload) => {
      if (!payload || typeof payload !== "object") return
      const row = payload as {
        annotationKey?: unknown
        attachmentKey?: unknown
        pageLabel?: unknown
        type?: unknown
        text?: unknown
      }
      const annKey = typeof row.annotationKey === "string" ? row.annotationKey : ""
      const attKey = typeof row.attachmentKey === "string" ? row.attachmentKey : ""
      if (!annKey) return
      if (attKey && !item.attachments.some((a) => a.key === attKey)) return
      const pageLabel = typeof row.pageLabel === "string" && row.pageLabel ? row.pageLabel : "1"
      const quote = typeof row.text === "string" ? row.text.trim() : ""
      const isImage = row.type === "image"
      const link = `quillore://open?item=${item.key}&page=${encodeURIComponent(pageLabel)}&annotation=${annKey}`
      const snippet = isImage
        ? `![Figure p.${pageLabel}](quillore://figure/${annKey}) ([p.${pageLabel}](${link}))`
        : `> “${quote}” ([p.${pageLabel}](${link}))`
      companionTab.value = "notes"
      setViewingAnnotations(false)
      void appendExcerptToNote(item.key, activeTargetRef.current.noteKey, snippet, draftRef.current).then((saved) => {
        if (saved) {
          window.clearTimeout(saveTimerRef.current)
          setCreatingNew(false)
          setActiveNoteKey(saved.key)
          activeTargetRef.current = { itemKey: item.key, noteKey: saved.key }
          lastCommittedRef.current = saved.markdown
          setNoteDraft(saved.markdown)
          setAutoSaveState("saved")
        }
      })
    })
    return () => setPdfExcerptToNoteListener(() => {})
  }, [item.key, item.attachments])

  async function commitNote(targetItemKey: string, targetNoteKey: string | null, markdown: string) {
    if (markdown === lastCommittedRef.current) return
    if (!targetNoteKey && !markdown.trim()) return
    setAutoSaveState("saving")
    try {
      if (bridgeAvailable()) {
        const params: Record<string, unknown> = { itemKey: targetItemKey, markdown }
        if (targetNoteKey) params.noteKey = targetNoteKey
        const res = (await callBridge("notes.save", params, 20000)) as { noteKey?: unknown }
        const savedKey = typeof res?.noteKey === "string" && res.noteKey ? res.noteKey : targetNoteKey
        activeTargetRef.current = { itemKey: targetItemKey, noteKey: savedKey }
        if (savedKey) {
          setCreatingNew(false)
          setActiveNoteKey(savedKey)
        }
      }
      lastCommittedRef.current = markdown
      setAutoSaveState("saved")
      window.setTimeout(() => setAutoSaveState((prev) => (prev === "saved" ? "idle" : prev)), 1800)
    } catch (error) {
      setAutoSaveState("idle")
      showEditToast(error instanceof Error ? error.message : t("operationFailed"), undefined, 3200)
    }
  }

  function scheduleSave(nextMarkdown: string) {
    setNoteDraft(nextMarkdown)
    window.clearTimeout(saveTimerRef.current)
    const snapItem = item.key
    const snapNote = activeTargetRef.current.noteKey
    saveTimerRef.current = window.setTimeout(() => {
      void commitNote(snapItem, snapNote, nextMarkdown)
    }, 700)
  }

  function flushNoteNow() {
    window.clearTimeout(saveTimerRef.current)
    if (noteDraft !== lastCommittedRef.current) {
      void commitNote(item.key, activeTargetRef.current.noteKey, noteDraft)
    }
  }

  function handleTitleInput(nextTitle: string) {
    const combined = combineTitleAndBody(nextTitle, docBody, hasFrontMatter)
    scheduleSave(combined)
  }

  function detectTrigger(bodyValue: string, cursorPos: number): ActiveTrigger | null {
    const before = bodyValue.slice(0, cursorPos)
    const lineStart = before.lastIndexOf("\n") + 1
    const lineBefore = before.slice(lineStart)

    const wikiMatch = lineBefore.match(/(?:^|[\s(（\[])\[\[([^\]\n]*)$/)
    if (wikiMatch) {
      const q = wikiMatch[1] ?? ""
      return { kind: "wiki", query: q, start: cursorPos - q.length - 2 }
    }

    const slashMatch = lineBefore.match(/(?:^|\s)\/([^\s/]*)$/)
    if (slashMatch) {
      const q = slashMatch[1] ?? ""
      return { kind: "slash", query: q, start: cursorPos - q.length - 1 }
    }
    return null
  }

  function handleBodyInput(nextBody: string, cursorPos?: number) {
    const combined = combineTitleAndBody(docTitle, nextBody, hasFrontMatter)
    scheduleSave(combined)
    if (typeof cursorPos === "number") {
      const detected = detectTrigger(nextBody, cursorPos)
      setTrigger(detected)
      setMenuIndex(0)
    }
  }

  function applyBodyReplacement(start: number, end: number, insertText: string, cursorOffsetFromInsertStart?: number) {
    const el = textareaRef.current
    const nextBody = `${docBody.slice(0, start)}${insertText}${docBody.slice(end)}`
    const nextCursor = start + (cursorOffsetFromInsertStart ?? insertText.length)
    const combined = combineTitleAndBody(docTitle, nextBody, hasFrontMatter)
    scheduleSave(combined)
    setTrigger(null)
    requestAnimationFrame(() => {
      if (!el) return
      el.focus()
      el.setSelectionRange(nextCursor, nextCursor)
    })
  }

  function wrapSelection(prefix: string, suffix: string, placeholder: string) {
    const el = textareaRef.current
    if (!el) return
    const start = el.selectionStart
    const end = el.selectionEnd
    const selected = docBody.slice(start, end)
    if (selected) {
      applyBodyReplacement(start, end, `${prefix}${selected}${suffix}`, prefix.length + selected.length + suffix.length)
    } else {
      const nextBody = `${docBody.slice(0, start)}${prefix}${placeholder}${suffix}${docBody.slice(end)}`
      const combined = combineTitleAndBody(docTitle, nextBody, hasFrontMatter)
      scheduleSave(combined)
      setTrigger(null)
      requestAnimationFrame(() => {
        el.focus()
        el.setSelectionRange(start + prefix.length, start + prefix.length + placeholder.length)
      })
    }
  }

  function prefixCurrentLine(prefix: string) {
    const el = textareaRef.current
    if (!el) return
    const start = el.selectionStart
    const end = el.selectionEnd
    const lineStart = docBody.lastIndexOf("\n", start - 1) + 1
    const lineEndIdx = docBody.indexOf("\n", end)
    const lineEnd = lineEndIdx === -1 ? docBody.length : lineEndIdx
    const block = docBody.slice(lineStart, lineEnd)
    const lines = block.split("\n")
    const updated = lines
      .map((line) => {
        const cleaned = line.replace(/^(?:#{1,4}\s+|[-*+]\s+\[[ xX]\]\s+|[-*+]\s+|\d+\.\s+|>\s?)/, "")
        return `${prefix}${cleaned}`
      })
      .join("\n")
    applyBodyReplacement(lineStart, lineEnd, updated, updated.length)
  }

  function insertBlockSnippet(snippet: string, cursorOffset: number) {
    const el = textareaRef.current
    if (!el) {
      const nextBody = docBody.trim() ? `${docBody.trimEnd()}\n\n${snippet}` : snippet
      scheduleSave(combineTitleAndBody(docTitle, nextBody, hasFrontMatter))
      return
    }
    const start = el.selectionStart
    const end = el.selectionEnd
    const needLeadNewline = start > 0 && docBody[start - 1] !== "\n"
    const lead = needLeadNewline ? "\n" : ""
    applyBodyReplacement(start, end, `${lead}${snippet}`, lead.length + cursorOffset)
  }

  function insertPageRef() {
    if (!currentPage) return
    const link = `[p.${currentPage}](quillore://open?item=${item.key}&page=${currentPage}) `
    const el = textareaRef.current
    if (!el) {
      const nextBody = docBody ? `${docBody}\n${link}` : link
      scheduleSave(combineTitleAndBody(docTitle, nextBody, hasFrontMatter))
      return
    }
    applyBodyReplacement(el.selectionStart, el.selectionEnd, link, link.length)
  }

  function openWikiTriggerFromToolbar() {
    const el = textareaRef.current
    if (!el) return
    const start = el.selectionStart
    const end = el.selectionEnd
    const nextBody = `${docBody.slice(0, start)}[[${docBody.slice(end)}`
    const combined = combineTitleAndBody(docTitle, nextBody, hasFrontMatter)
    scheduleSave(combined)
    const nextCursor = start + 2
    setTrigger({ kind: "wiki", query: "", start })
    setMenuIndex(0)
    requestAnimationFrame(() => {
      el.focus()
      el.setSelectionRange(nextCursor, nextCursor)
    })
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
    const el = textareaRef.current
    if (!el || trigger?.kind !== "slash") return
    const end = el.selectionStart
    if (cmd.id === "cite") {
      const nextBody = `${docBody.slice(0, trigger.start)}[[${docBody.slice(end)}`
      scheduleSave(combineTitleAndBody(docTitle, nextBody, hasFrontMatter))
      const nextCursor = trigger.start + 2
      setTrigger({ kind: "wiki", query: "", start: trigger.start })
      setMenuIndex(0)
      requestAnimationFrame(() => {
        el.focus()
        el.setSelectionRange(nextCursor, nextCursor)
      })
      return
    }
    applyBodyReplacement(trigger.start, end, cmd.snippet, cmd.cursorOffset)
  }

  function applyWikiSelection(targetItem: LibraryItem) {
    const el = textareaRef.current
    if (!el || trigger?.kind !== "wiki") return
    const end = el.selectionStart
    const key = citeKey(targetItem)
    const after = docBody.slice(end)
    const closingAlready = after.startsWith("]]")
    const inserted = closingAlready ? `[[${key}` : `[[${key}]]`
    const cursorAdvance = closingAlready ? inserted.length + 2 : inserted.length
    applyBodyReplacement(trigger.start, end, inserted, cursorAdvance)
  }

  function handleBodyKeyDown(event: KeyboardEvent) {
    const el = textareaRef.current
    if (!el) return

    // Handle active Slash / Wiki popovers first
    if (trigger) {
      const count = trigger.kind === "slash" ? filteredSlash.length : filteredWikiItems.length
      if (event.key === "Escape") {
        event.preventDefault()
        setTrigger(null)
        return
      }
      if (count > 0) {
        if (event.key === "ArrowDown") {
          event.preventDefault()
          setMenuIndex((idx) => (idx + 1) % count)
          return
        }
        if (event.key === "ArrowUp") {
          event.preventDefault()
          setMenuIndex((idx) => (idx - 1 + count) % count)
          return
        }
        if (event.key === "Enter" || event.key === "Tab") {
          event.preventDefault()
          const safeIdx = Math.min(menuIndex, count - 1)
          if (trigger.kind === "slash") {
            const cmd = filteredSlash[safeIdx]
            if (cmd) applySlashCommand(cmd)
          } else {
            const target = filteredWikiItems[safeIdx]
            if (target) applyWikiSelection(target)
          }
          return
        }
      }
    }

    // Formatting shortcuts (never hijack ⌘K which opens global CommandPalette)
    if (event.metaKey || event.ctrlKey) {
      const key = event.key.toLowerCase()
      if (key === "b" && !event.shiftKey && !event.altKey) {
        event.preventDefault()
        wrapSelection("**", "**", isZh ? "加粗文本" : "bold")
        return
      }
      if (key === "i" && !event.shiftKey && !event.altKey) {
        event.preventDefault()
        wrapSelection("*", "*", isZh ? "斜体文本" : "italic")
        return
      }
      if (key === "e" && !event.shiftKey && !event.altKey) {
        event.preventDefault()
        wrapSelection("`", "`", "code")
        return
      }
      if (key === "x" && event.shiftKey && !event.altKey) {
        event.preventDefault()
        wrapSelection("~~", "~~", isZh ? "删除线" : "strikethrough")
        return
      }
      if (key === "s" && !event.shiftKey && !event.altKey) {
        event.preventDefault()
        flushNoteNow()
        return
      }
      if (key === "p" && event.shiftKey && !event.altKey) {
        event.preventDefault()
        const order: NoteEditorMode[] = ["read", "split", "write"]
        const nextMode = order[(order.indexOf(mode) + 1) % order.length]
        if (nextMode === "read") flushNoteNow()
        setNoteEditorMode(nextMode)
        return
      }
    }

    // Tab / Shift+Tab indentation
    if (event.key === "Tab" && !event.metaKey && !event.ctrlKey && !event.altKey) {
      event.preventDefault()
      const start = el.selectionStart
      const end = el.selectionEnd
      const lineStart = docBody.lastIndexOf("\n", start - 1) + 1
      const lineEndIdx = docBody.indexOf("\n", end)
      const lineEnd = lineEndIdx === -1 ? docBody.length : lineEndIdx
      const block = docBody.slice(lineStart, lineEnd)
      const lines = block.split("\n")

      if (event.shiftKey) {
        let removedFirst = 0
        let totalRemoved = 0
        const outdented = lines.map((line, idx) => {
          const match = line.match(/^( {1,2}|\t)/)
          if (!match) return line
          const len = match[0].length
          if (idx === 0) removedFirst = len
          totalRemoved += len
          return line.slice(len)
        })
        const nextBody = `${docBody.slice(0, lineStart)}${outdented.join("\n")}${docBody.slice(lineEnd)}`
        scheduleSave(combineTitleAndBody(docTitle, nextBody, hasFrontMatter))
        requestAnimationFrame(() => {
          el.focus()
          el.setSelectionRange(Math.max(lineStart, start - removedFirst), Math.max(lineStart, end - totalRemoved))
        })
      } else if (start === end && !block.includes("\n")) {
        applyBodyReplacement(start, end, "  ", 2)
      } else {
        const indented = lines.map((line) => `  ${line}`)
        const nextBody = `${docBody.slice(0, lineStart)}${indented.join("\n")}${docBody.slice(lineEnd)}`
        scheduleSave(combineTitleAndBody(docTitle, nextBody, hasFrontMatter))
        requestAnimationFrame(() => {
          el.focus()
          el.setSelectionRange(start + 2, end + lines.length * 2)
        })
      }
      return
    }

    // Smart Markdown list & quote continuation on Enter
    if (
      event.key === "Enter" &&
      !event.shiftKey &&
      !event.metaKey &&
      !event.ctrlKey &&
      !event.altKey &&
      !event.isComposing
    ) {
      const start = el.selectionStart
      const end = el.selectionEnd
      if (start !== end) return
      const lineStart = docBody.lastIndexOf("\n", start - 1) + 1
      const currentLine = docBody.slice(lineStart, start)

      const taskMatch = currentLine.match(/^(\s*)([-*+])\s+\[[ xX]\]\s*(.*)$/)
      if (taskMatch) {
        event.preventDefault()
        if (!taskMatch[3].trim()) {
          applyBodyReplacement(lineStart, start, "", 0)
        } else {
          const insert = `\n${taskMatch[1]}${taskMatch[2]} [ ] `
          applyBodyReplacement(start, start, insert, insert.length)
        }
        return
      }

      const bulletMatch = currentLine.match(/^(\s*)([-*+])\s+(.*)$/)
      if (bulletMatch) {
        event.preventDefault()
        if (!bulletMatch[3].trim()) {
          applyBodyReplacement(lineStart, start, "", 0)
        } else {
          const insert = `\n${bulletMatch[1]}${bulletMatch[2]} `
          applyBodyReplacement(start, start, insert, insert.length)
        }
        return
      }

      const numMatch = currentLine.match(/^(\s*)(\d+)\.\s+(.*)$/)
      if (numMatch) {
        event.preventDefault()
        if (!numMatch[3].trim()) {
          applyBodyReplacement(lineStart, start, "", 0)
        } else {
          const nextNum = Number.parseInt(numMatch[2], 10) + 1
          const insert = `\n${numMatch[1]}${nextNum}. `
          applyBodyReplacement(start, start, insert, insert.length)
        }
        return
      }

      const quoteMatch = currentLine.match(/^(\s*>\s?)(.*)$/)
      if (quoteMatch) {
        event.preventDefault()
        if (!quoteMatch[2].trim()) {
          applyBodyReplacement(lineStart, start, "", 0)
        } else {
          const insert = `\n${quoteMatch[1]}`
          applyBodyReplacement(start, start, insert, insert.length)
        }
      }
    }
  }

  function handleToggleTask(taskIndex: number) {
    const next = toggleTaskAtIndex(noteDraft, taskIndex)
    if (next === noteDraft) return
    setNoteDraft(next)
    window.clearTimeout(saveTimerRef.current)
    void commitNote(item.key, activeTargetRef.current.noteKey, next)
  }

  function jumpToHeading(heading: OutlineHeading) {
    setOutlineOpen(false)
    if (mode !== "write" && previewContainerRef.current) {
      const nodes = previewContainerRef.current.querySelectorAll("h1, h2, h3, h4")
      const target = nodes[heading.index]
      if (target) {
        target.scrollIntoView({ behavior: "smooth", block: "start" })
      }
    }
    if (mode !== "read" && textareaRef.current) {
      const lines = noteDraft.split("\n")
      let charOffset = 0
      const headerOffset = !hasFrontMatter && docTitle ? 1 : 0
      const bodyLines = docBody.split("\n")
      const bodyLineTarget = Math.max(0, heading.line - (headerOffset ? 2 : 0))
      if (heading.line === 0 && !hasFrontMatter && docTitle) {
        titleInputRef.current?.focus()
        return
      }
      for (let i = 0; i < Math.min(bodyLineTarget, bodyLines.length); i += 1) {
        charOffset += (bodyLines[i]?.length ?? 0) + 1
      }
      const el = textareaRef.current
      el.focus()
      el.setSelectionRange(charOffset, charOffset)
      void lines
    }
  }

  function selectAnnotationsPill() {
    if (viewingAnnotations) return
    flushNoteNow()
    setViewingAnnotations(true)
    setOutlineOpen(false)
    setTrigger(null)
  }

  function quoteAnnotationToNote(entry: PdfAnnotation) {
    const snippet = formatAnnotationMarkdown(entry, item.key)
    void appendExcerptToNote(item.key, activeTargetRef.current.noteKey, snippet, draftRef.current).then((saved) => {
      if (saved) {
        window.clearTimeout(saveTimerRef.current)
        setCreatingNew(false)
        setActiveNoteKey(saved.key)
        activeTargetRef.current = { itemKey: item.key, noteKey: saved.key }
        lastCommittedRef.current = saved.markdown
        setNoteDraft(saved.markdown)
        setAutoSaveState("saved")
      }
      showEditToast(isZh ? "已引用到笔记" : "Quoted into note")
    })
  }

  function selectNotePill(note: Note) {
    if (!viewingAnnotations && activeNote?.key === note.key && !creatingNew) return
    flushNoteNow()
    setViewingAnnotations(false)
    setCreatingNew(false)
    setActiveNoteKey(note.key)
    activeTargetRef.current = { itemKey: item.key, noteKey: note.key }
    lastCommittedRef.current = note.markdown
    setNoteDraft(note.markdown)
    setAutoSaveState("idle")
    setTrigger(null)
  }

  function startNewNote() {
    flushNoteNow()
    setViewingAnnotations(false)
    setCreatingNew(true)
    setActiveNoteKey(null)
    activeTargetRef.current = { itemKey: item.key, noteKey: null }
    lastCommittedRef.current = ""
    setNoteDraft("")
    setAutoSaveState("idle")
    setTrigger(null)
    if (mode === "read") setNoteEditorMode("write")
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
    setNoteEditorMode("split")
    scheduleSave(template)
    requestAnimationFrame(() => textareaRef.current?.focus())
  }

  async function removeActiveNote() {
    if (!activeNote) return
    if (!window.confirm(t("confirmDeleteNotePrompt"))) return
    window.clearTimeout(saveTimerRef.current)
    const deletedKey = activeNote.key
    await deleteNote(item.key, deletedKey)
    const remaining = item.notes.filter((n) => n.key !== deletedKey)
    const next = remaining[0] ?? null
    setCreatingNew(false)
    setActiveNoteKey(next?.key ?? null)
    activeTargetRef.current = { itemKey: item.key, noteKey: next?.key ?? null }
    lastCommittedRef.current = next?.markdown ?? ""
    setNoteDraft(next?.markdown ?? "")
    setAutoSaveState("idle")
    setTrigger(null)
  }

  function handleMarkdownLinkClick(event: MouseEvent) {
    const anchor = event.target instanceof Element ? event.target.closest("a") : null
    if (!anchor) return
    const href = anchor.getAttribute("href") ?? ""
    if (href.startsWith("quillore://open")) {
      event.preventDefault()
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
            if (bridgeAvailable()) {
              void callBridge("pdf.focusAnnotation", { key: annKey }).catch(() => {})
              return
            }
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
    const wikiKey = anchor.getAttribute("data-cite-key")
    if (wikiKey || href.startsWith("quillore://cite/")) {
      event.preventDefault()
      const key = (wikiKey ?? decodeURIComponent(href.slice("quillore://cite/".length))).trim().toLowerCase()
      const target = itemsSignal.value.find(
        (candidate) => citeKey(candidate).toLowerCase() === key && !candidate.trashedAt,
      )
      if (!target) return
      enterStudio(target.key)
    }
  }

  function handleWikiHover(event: MouseEvent) {
    const anchor = event.target instanceof Element ? event.target.closest("a.wiki-link") : null
    if (!anchor) return
    const rawKey = anchor.getAttribute("data-cite-key")?.trim()
    if (!rawKey) return
    const target = itemsSignal.value.find((c) => citeKey(c).toLowerCase() === rawKey.toLowerCase() && !c.trashedAt)
    if (!target) return
    const rect = anchor.getBoundingClientRect()
    onWikiTooltip({
      key: rawKey,
      title: target.title,
      excerpt: target.abstract.slice(0, 140),
      x: Math.max(12, Math.min(window.innerWidth - 300, rect.left)),
      y: Math.max(12, rect.top - 8),
    })
  }

  function switchMode(nextMode: NoteEditorMode) {
    if (nextMode === mode) return
    if (mode !== "read" && nextMode === "read") flushNoteNow()
    setNoteEditorMode(nextMode)
    if (nextMode !== "read") {
      requestAnimationFrame(() => textareaRef.current?.focus())
    }
  }

  function handleCopyMarkdown() {
    const payload = viewingAnnotations
      ? filteredAnnotations.length > 0
        ? buildAnnotationsStreamMarkdown(filteredAnnotations, item)
        : ""
      : noteDraft
    if (!payload.trim()) return
    void copyToClipboard(payload)
    setCopiedAll(true)
    window.setTimeout(() => setCopiedAll(false), 1500)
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
              textareaRef.current?.focus()
              textareaRef.current?.setSelectionRange(0, 0)
            }
          }}
        />
      ) : null}

      <div className="notion-body-wrap">
        <textarea
          ref={textareaRef}
          className="notion-textarea"
          placeholder={
            isZh
              ? "输入正文，键入 / 插入标题、公式、表格或代码块，键入 [[ 引用库内文献…"
              : "Write notes… Type / for blocks (headings, math, tables, code), or [[ to cite a paper…"
          }
          value={docBody}
          onScroll={() => syncScrollRatio("editor")}
          onInput={(e) => handleBodyInput(e.currentTarget.value, e.currentTarget.selectionStart)}
          onKeyDown={handleBodyKeyDown}
          onBlur={() => {
            flushNoteNow()
            window.setTimeout(() => setTrigger(null), 160)
          }}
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

  const readerSurface = (
    <div
      ref={readerColRef}
      className="notion-reader-col scroll"
      onScroll={() => syncScrollRatio("preview")}
      onDblClick={(event) => {
        if (mode !== "read") return
        const target = event.target as HTMLElement | null
        if (target?.closest("a, button, input, summary, .code-copy, .math-copy")) return
        switchMode("write")
      }}
    >
      {!noteDraft.trim() ? (
        <div className="notion-empty-state">
          <div className="notion-empty-title">{isZh ? "为这篇论文建立精读笔记" : "Start reading notes"}</div>
          <p className="notion-empty-desc">
            {isZh
              ? "支持标题目录、KaTeX 公式、代码高亮、交互式待办清单、[[文献引用]] 与 PDF 页码锚点。"
              : "Supports heading outline, KaTeX math, code highlighting, interactive checklists, [[citations]], and PDF page links."}
          </p>
          <div className="notion-empty-actions">
            <button type="button" className="tool-btn primary" onClick={() => switchMode("write")}>
              {isZh ? "开始写作" : "Start writing"}
            </button>
            <button type="button" className="tool-btn" onClick={insertReadingTemplate}>
              {isZh ? "插入精读模板" : "Insert reading template"}
            </button>
          </div>
        </div>
      ) : (
        <div className="notion-reader-page">
          <InteractiveMarkdown
            markdown={noteDraft}
            annList={allAnnotations}
            containerRef={previewContainerRef}
            onLinkClick={handleMarkdownLinkClick}
            onWikiHover={handleWikiHover}
            onWikiLeave={() => onWikiTooltip(null)}
            onToggleTask={handleToggleTask}
          />
        </div>
      )}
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
                {ZOTERO_COLORS.map((swatch) => {
                  const selected = annColorFilter === swatch
                  return (
                    <button
                      key={swatch}
                      type="button"
                      className={selected ? "ann-filter-dot active" : "ann-filter-dot"}
                      style={{ background: swatch }}
                      aria-pressed={selected}
                      aria-label={t("filterSwatchAria", swatch)}
                      onClick={() => setAnnColorFilter((current) => (current === swatch ? null : swatch))}
                    />
                  )
                })}
              </div>
            ) : null
          ) : (
            <>
              <div className="segmented notion-mode-switch" role="tablist" aria-label={isZh ? "笔记视图模式" : "Note mode"}>
                <button
                  type="button"
                  role="tab"
                  aria-selected={mode === "read"}
                  className={mode === "read" ? "segment active" : "segment"}
                  onClick={() => switchMode("read")}
                >
                  {isZh ? "阅读" : "Read"}
                </button>
                <button
                  type="button"
                  role="tab"
                  aria-selected={mode === "split"}
                  className={mode === "split" ? "segment active" : "segment"}
                  onClick={() => switchMode("split")}
                >
                  {isZh ? "分屏" : "Split"}
                </button>
                <button
                  type="button"
                  role="tab"
                  aria-selected={mode === "write"}
                  className={mode === "write" ? "segment active" : "segment"}
                  onClick={() => switchMode("write")}
                >
                  {isZh ? "编辑" : "Write"}
                </button>
              </div>

              <div ref={outlineWrapRef} className="notion-outline-wrap">
                <button
                  type="button"
                  className={outlineOpen ? "icon-btn active" : "icon-btn"}
                  title={isZh ? "笔记目录" : "Note Outline"}
                  aria-label={isZh ? "笔记目录" : "Note Outline"}
                  aria-expanded={outlineOpen}
                  disabled={outline.length === 0}
                  onClick={() => setOutlineOpen((v) => !v)}
                >
                  <OutlineIcon size={13} />
                </button>
                {outlineOpen && outline.length > 0 ? (
                  <div className="notion-outline-popover" role="menu">
                    <div className="notion-popover-head">
                      <span>{isZh ? "笔记目录" : "Table of Contents"}</span>
                      <span className="notion-popover-kbd">{outline.length}</span>
                    </div>
                    <div className="notion-outline-list">
                      {outline.map((h) => (
                        <button
                          key={`${h.line}-${h.index}`}
                          type="button"
                          className={`notion-outline-item level-${h.level}`}
                          onClick={() => jumpToHeading(h)}
                        >
                          {h.text}
                        </button>
                      ))}
                    </div>
                  </div>
                ) : null}
              </div>

              {activeNote ? (
                <button
                  type="button"
                  className="icon-btn"
                  title={t("delete")}
                  aria-label={t("delete")}
                  onClick={() => void removeActiveNote()}
                >
                  <TrashIcon size={12} />
                </button>
              ) : null}
            </>
          )}
        </div>
      </div>

      {!viewingAnnotations && mode !== "read" ? (
        <div className="notion-toolbar" role="toolbar" aria-label={isZh ? "Markdown 格式工具栏" : "Formatting toolbar"}>
          <button type="button" className="nt-btn" title="Heading 1" onClick={() => prefixCurrentLine("# ")}>
            H1
          </button>
          <button type="button" className="nt-btn" title="Heading 2" onClick={() => prefixCurrentLine("## ")}>
            H2
          </button>
          <button type="button" className="nt-btn" title="Heading 3" onClick={() => prefixCurrentLine("### ")}>
            H3
          </button>
          <span className="nt-sep" />
          <button
            type="button"
            className="nt-btn nt-bold"
            title={isZh ? "加粗 (⌘B)" : "Bold (⌘B)"}
            onClick={() => wrapSelection("**", "**", isZh ? "加粗文本" : "bold")}
          >
            B
          </button>
          <button
            type="button"
            className="nt-btn nt-italic"
            title={isZh ? "斜体 (⌘I)" : "Italic (⌘I)"}
            onClick={() => wrapSelection("*", "*", isZh ? "斜体文本" : "italic")}
          >
            I
          </button>
          <button
            type="button"
            className="nt-btn nt-strike"
            title={isZh ? "删除线 (⌘⇧X)" : "Strikethrough (⌘⇧X)"}
            onClick={() => wrapSelection("~~", "~~", isZh ? "删除线" : "text")}
          >
            S
          </button>
          <button
            type="button"
            className="nt-btn mono"
            title={isZh ? "行内代码 (⌘E)" : "Inline Code (⌘E)"}
            onClick={() => wrapSelection("`", "`", "code")}
          >
            {"</>"}
          </button>
          <span className="nt-sep" />
          <button
            type="button"
            className="nt-btn"
            title={isZh ? "无序列表" : "Bullet list"}
            onClick={() => prefixCurrentLine("- ")}
          >
            •
          </button>
          <button
            type="button"
            className="nt-btn"
            title={isZh ? "有序列表" : "Numbered list"}
            onClick={() => prefixCurrentLine("1. ")}
          >
            1.
          </button>
          <button
            type="button"
            className="nt-btn"
            title={isZh ? "待办清单" : "Checklist"}
            onClick={() => prefixCurrentLine("- [ ] ")}
          >
            ☑
          </button>
          <button
            type="button"
            className="nt-btn"
            title={isZh ? "引用块" : "Quote"}
            onClick={() => prefixCurrentLine("> ")}
          >
            ❝
          </button>
          <span className="nt-sep" />
          <button
            type="button"
            className="nt-btn"
            title={isZh ? "LaTeX 公式块" : "Math block"}
            onClick={() => insertBlockSnippet("$$\n\n$$", 3)}
          >
            Σ
          </button>
          <button
            type="button"
            className="nt-btn"
            title={isZh ? "代码块" : "Code block"}
            onClick={() => insertBlockSnippet("```python\n\n```", 10)}
          >
            {isZh ? "代码" : "Code"}
          </button>
          <button
            type="button"
            className="nt-btn"
            title={isZh ? "表格" : "Table"}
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
          </button>
          <button
            type="button"
            className="nt-btn mono"
            title={isZh ? "引用库内文献 [[CiteKey]]" : "Cite paper [[CiteKey]]"}
            onClick={openWikiTriggerFromToolbar}
          >
            {"[[]]"}
          </button>
          {currentPage ? (
            <button
              type="button"
              className="nt-btn nt-page-btn"
              title={isZh ? `插入第 ${currentPage} 页跳转链接` : `Insert link to PDF page ${currentPage}`}
              onClick={insertPageRef}
            >
              ↗ p.{currentPage}
            </button>
          ) : null}
        </div>
      ) : null}

      <div
        className={
          viewingAnnotations
            ? "notion-canvas read"
            : mode === "split"
              ? isWideSplit
                ? "notion-canvas split horizontal"
                : "notion-canvas split vertical"
              : `notion-canvas ${mode}`
        }
      >
        {viewingAnnotations ? (
          annotationsSurface
        ) : (
          <>
            {mode === "read" ? readerSurface : null}
            {mode === "write" ? editorSurface : null}
            {mode === "split" ? (
              <>
                {editorSurface}
                <div className="notion-split-divider" />
                {readerSurface}
              </>
            ) : null}
          </>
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
              {mode !== "read" ? (
                <span className="notion-hint">{isZh ? "键入 / 插入块 · [[ 引用文献" : "/ blocks · [[ cite"}</span>
              ) : noteDraft.trim() ? (
                <span className="notion-hint">{isZh ? "双击正文编辑" : "Double-click to edit"}</span>
              ) : null}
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
