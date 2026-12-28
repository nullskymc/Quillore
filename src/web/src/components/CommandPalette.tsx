import { Fragment, type TargetedEvent } from "preact"
import { useEffect, useMemo, useRef, useState } from "preact/hooks"
import { locale, t, type MessageKey } from "../i18n"
import {
  buildCommandContext,
  getAvailableCommands,
  matchCommands,
  parsePaletteDirectives,
  type CommandIcon,
  type ResolvedCommand,
} from "../lib/commandRegistry"
import { activePdfController } from "../lib/pdfController"
import { authorShort, escapeRegExp, findItem, itemsFor, primaryPdf } from "../library"
import { queryLibrarySearch } from "../search"
import {
  commandPaletteOpen,
  enterStudio,
  openItemInNewWindow,
  openSearchHit,
  searchMode,
  selectedCollectionKey,
  standaloneMode,
  studioItem,
  studioPdfState,
} from "../state"
import type { LibraryItem, SearchHit, SearchMode } from "../types"
import { RadioGroup } from "./AriaPrimitives"
import {
  BookOpenIcon,
  BooksIcon,
  CopyIcon,
  CropIcon,
  DocIcon,
  EyeIcon,
  GearIcon,
  GridIcon,
  InfoIcon,
  ListCompactIcon,
  NoteIcon,
  OutlineIcon,
  PanelRightIcon,
  PenIcon,
  PlusIcon,
  RefreshIcon,
  SearchIcon,
  SidebarIcon,
  SlidersIcon,
  SyncIcon,
  TrayIcon,
} from "./Icons"
import { CommandPaletteSearchSkeleton } from "./LoadingSkeletons"
import { ModalAlert, ModalDialog } from "./ModalDialog"

type PaletteEntry =
  | { kind: "action"; action: ResolvedCommand }
  | { kind: "paper"; item: LibraryItem; hit?: SearchHit }

const UNIFIED_COMMAND_MIN_SCORE_WITH_PAPERS = 60
const UNIFIED_COMMAND_MIN_SCORE_ONLY = 40
const UNIFIED_COMMAND_LIMIT_WITH_PAPERS = 4
const UNIFIED_COMMAND_LIMIT_ONLY = 8

const modes: { id: SearchMode; labelKey: MessageKey }[] = [
  { id: "hybrid", labelKey: "modeHybrid" },
  { id: "semantic", labelKey: "modeSemantic" },
  { id: "lexical", labelKey: "modeLexical" },
]

function renderSnippet(snippet: string, queryText: string) {
  const tokens = [...new Set(queryText.trim().split(/\s+/).filter((token) => token.length >= 2 || /[^\x00-\x7f]/.test(token)))]
  if (tokens.length === 0) return snippet
  tokens.sort((left, right) => right.length - left.length)
  const pattern = new RegExp(`(${tokens.map(escapeRegExp).join("|")})`, "gi")
  const parts = snippet.split(pattern)
  if (parts.length === 1) return snippet
  const lookup = new Set(tokens.map((token) => token.toLowerCase()))
  return parts.map((part, index) => (lookup.has(part.toLowerCase()) ? <mark key={index} className="snippet-hit">{part}</mark> : part))
}

function ActionGlyph({ kind }: { kind: CommandIcon }) {
  switch (kind) {
    case "plus":
      return <PlusIcon size={14} />
    case "sync":
      return <SyncIcon size={14} />
    case "focus":
      return <SidebarIcon size={14} />
    case "settings":
      return <GearIcon size={14} />
    case "search":
      return <SearchIcon size={14} />
    case "outline":
      return <OutlineIcon size={14} />
    case "companion":
    case "inspector":
      return <PanelRightIcon size={14} />
    case "info":
      return <InfoIcon size={14} />
    case "note":
      return <NoteIcon size={14} />
    case "zoom":
      return <SlidersIcon size={14} />
    case "display":
      return <BookOpenIcon size={14} />
    case "crop":
      return <CropIcon size={14} />
    case "tone":
      return <EyeIcon size={14} />
    case "rotate":
      return <RefreshIcon size={14} />
    case "copy":
      return <CopyIcon size={14} />
    case "edit":
      return <PenIcon size={14} />
    case "list":
      return <ListCompactIcon size={14} />
    case "cards":
      return <GridIcon size={14} />
    case "books":
      return <BooksIcon size={14} />
    case "book-open":
      return <BookOpenIcon size={14} />
    case "tray":
      return <TrayIcon size={14} />
  }
}

function paletteOptionId(entry: PaletteEntry): string {
  return entry.kind === "action"
    ? `palette-option-action-${entry.action.id}`
    : `palette-option-paper-${entry.item.key}`
}

const PALETTE_RESULTS_ID = "command-palette-results"

export function CommandPalette() {
  const open = commandPaletteOpen.value
  const isStandalone = standaloneMode.value
  const currentCollection = selectedCollectionKey.value
  const currentStudioItem = studioItem.value
  const pdfPhase = studioPdfState.value.phase
  const controller = activePdfController.value
  const currentLocale = locale.value
  const [input, setInput] = useState("")
  const [mode, setMode] = useState<SearchMode>(searchMode.value)
  const [hitsState, setHitsState] = useState<{ key: string; results: SearchHit[] } | null>(null)
  const [loading, setLoading] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [activeIndex, setActiveIndex] = useState(0)
  const inputRef = useRef<HTMLInputElement>(null)
  const listRef = useRef<HTMLDivElement>(null)
  const requestSeq = useRef(0)
  const lastPointerRef = useRef<{ x: number; y: number } | null>(null)

  useEffect(() => {
    if (!open) return
    setInput("")
    setMode(searchMode.value)
    setHitsState(null)
    setLoading(false)
    setError(null)
    setActiveIndex(0)
    lastPointerRef.current = null
    requestAnimationFrame(() => {
      inputRef.current?.focus()
      inputRef.current?.select()
    })
  }, [open])

  const trimmed = input.trim()
  const isCommandOnly = trimmed.startsWith(">")
  const commandFilter = isCommandOnly ? trimmed.slice(1).trim() : ""
  const parsedQuery = useMemo(() => parsePaletteDirectives(trimmed), [trimmed])
  const queryKey = `${parsedQuery.queryText}\u0000${mode}\u0000${parsedQuery.yearSpec ?? ""}`
  const activeHits = hitsState && hitsState.key === queryKey ? hitsState.results : null

  useEffect(() => {
    if (!open || isCommandOnly || !parsedQuery.queryText) {
      requestSeq.current += 1
      setHitsState(null)
      setLoading(false)
      setError(null)
      return
    }
    const seq = ++requestSeq.current
    const targetKey = queryKey
    setLoading(true)
    setError(null)
    const timer = window.setTimeout(() => {
      void queryLibrarySearch({
        text: parsedQuery.queryText,
        mode,
        yearSpec: parsedQuery.yearSpec,
        top: 12,
      })
        .then((res) => {
          if (requestSeq.current !== seq) return
          setHitsState({ key: targetKey, results: res.results })
          setError(null)
        })
        .catch((err) => {
          if (requestSeq.current !== seq) return
          setHitsState(null)
          setError(err instanceof Error ? err.message : String(err))
        })
        .finally(() => {
          if (requestSeq.current === seq) setLoading(false)
        })
    }, 180)
    return () => window.clearTimeout(timer)
  }, [open, queryKey, parsedQuery.queryText, parsedQuery.yearSpec, mode, isCommandOnly])

  const availableCommands = useMemo<ResolvedCommand[]>(() => {
    const ctx = buildCommandContext({
      isStandalone,
      selectedCollectionKey: currentCollection,
      studioItem: currentStudioItem,
      pdfReady: pdfPhase === "ready",
    })
    return getAvailableCommands(ctx)
  }, [isStandalone, currentCollection, currentStudioItem, pdfPhase, controller, currentLocale])

  const entries = useMemo<PaletteEntry[]>(() => {
    if (isCommandOnly) {
      const matched = matchCommands(availableCommands, commandFilter)
      return matched.map(({ command }) => ({ kind: "action", action: command }))
    }
    if (!trimmed) {
      const recentPapers = itemsFor("recent", "", { limit: 6 })
      const fallbackPapers = recentPapers.length > 0 ? recentPapers : itemsFor("all", "", { limit: 6 })
      const paperEntries = fallbackPapers.map((item): PaletteEntry => ({ kind: "paper", item }))
      const actionEntries = availableCommands.map((action): PaletteEntry => ({ kind: "action", action }))
      return isStandalone ? [...actionEntries, ...paperEntries] : [...paperEntries, ...actionEntries]
    }

    const paperEntries: PaletteEntry[] = []
    const seen = new Set<string>()
    const passesFilters = (item: LibraryItem) => {
      if (item.trashedAt != null) return false
      if (parsedQuery.yearSpec && !parsedQuery.queryText) {
        const [a, b] = parsedQuery.yearSpec.split("-").map((s) => Number.parseInt(s, 10))
        const end = Number.isFinite(b) ? b : a
        if (Number.isFinite(a) && (item.year < a || item.year > end)) return false
      }
      return true
    }
    if (activeHits && activeHits.length > 0) {
      for (const hit of activeHits) {
        const item = findItem(hit.itemKey)
        if (!item || seen.has(item.key) || !passesFilters(item)) continue
        seen.add(item.key)
        paperEntries.push({ kind: "paper", item, hit })
      }
    } else {
      const matched = itemsFor("all", parsedQuery.queryText, {
        limit: 12,
        predicate: passesFilters,
      })
      for (const item of matched) {
        if (seen.has(item.key)) continue
        seen.add(item.key)
        paperEntries.push({ kind: "paper", item })
      }
    }

    // Keep year: directives scoped to paper search; skip commands when only year: is specified.
    if (!parsedQuery.queryText) {
      return paperEntries
    }

    const hasPapers = paperEntries.length > 0
    const matchedCommands = matchCommands(availableCommands, parsedQuery.queryText, {
      minScore: hasPapers ? UNIFIED_COMMAND_MIN_SCORE_WITH_PAPERS : UNIFIED_COMMAND_MIN_SCORE_ONLY,
      limit: hasPapers ? UNIFIED_COMMAND_LIMIT_WITH_PAPERS : UNIFIED_COMMAND_LIMIT_ONLY,
    })
    const actionEntries = matchedCommands.map(({ command }): PaletteEntry => ({ kind: "action", action: command }))
    return [...actionEntries, ...paperEntries]
  }, [isCommandOnly, commandFilter, trimmed, parsedQuery, activeHits, availableCommands, isStandalone])

  const hasActions = entries.some((entry) => entry.kind === "action")
  const hasPapers = entries.some((entry) => entry.kind === "paper")
  const showSectionHeaders = !trimmed || (hasActions && hasPapers)

  const safeActiveIndex = Math.min(activeIndex, Math.max(0, entries.length - 1))
  const activeEntry = entries[safeActiveIndex]
  const activeOptionId = activeEntry ? paletteOptionId(activeEntry) : undefined
  const showGrid = !error && entries.length > 0

  useEffect(() => {
    setActiveIndex(0)
  }, [trimmed, mode])

  useEffect(() => {
    if (!open) return
    const row = listRef.current?.querySelector(`[data-palette-index="${safeActiveIndex}"]`)
    if (row instanceof HTMLElement) {
      row.scrollIntoView({ block: "nearest" })
    }
  }, [open, safeActiveIndex])

  function close(): void {
    commandPaletteOpen.value = false
  }

  function executeEntry(entry: PaletteEntry, newWindow: boolean): void {
    close()
    if (entry.kind === "action") {
      entry.action.run()
      return
    }
    const { item, hit } = entry
    const hasPdf = primaryPdf(item) !== null
    if (newWindow) {
      openItemInNewWindow(item.key, {
        tab: hit?.page || hasPdf ? "read" : "overview",
        page: hit?.page ?? null,
      })
      return
    }
    if (hit) {
      openSearchHit(hit)
    } else {
      enterStudio(item.key)
    }
  }

  function handleRowPointerMove(event: MouseEvent, index: number): void {
    const prev = lastPointerRef.current
    if (prev && prev.x === event.clientX && prev.y === event.clientY) return
    lastPointerRef.current = { x: event.clientX, y: event.clientY }
    setActiveIndex(index)
  }

  function handleKeyDown(event: KeyboardEvent): void {
    if (event.key === "ArrowDown") {
      event.preventDefault()
      event.stopPropagation()
      if (entries.length > 0) setActiveIndex((prev) => (prev + 1) % entries.length)
      return
    }
    if (event.key === "ArrowUp") {
      event.preventDefault()
      event.stopPropagation()
      if (entries.length > 0) setActiveIndex((prev) => (prev - 1 + entries.length) % entries.length)
      return
    }
    if (event.key === "Enter") {
      if (event.target !== inputRef.current) return
      const target = entries[safeActiveIndex]
      if (!target) return
      event.preventDefault()
      event.stopPropagation()
      executeEntry(target, event.metaKey || event.ctrlKey)
    }
  }

  return (
    <ModalDialog
      open={open}
      backdropClassName="palette-backdrop"
      backdropRole="presentation"
      dialogClassName="palette-sheet"
      ariaLabel={t("commandPaletteAria")}
      initialFocusRef={inputRef}
      onClose={close}
      onDialogKeyDown={handleKeyDown}
    >
        <div className="palette-input-row">
          <SearchIcon size={16} />
          <input
            ref={inputRef}
            type="text"
            role="combobox"
            aria-haspopup="grid"
            aria-autocomplete="list"
            aria-controls={showGrid ? PALETTE_RESULTS_ID : undefined}
            aria-expanded={showGrid}
            aria-activedescendant={showGrid ? activeOptionId : undefined}
            className="palette-input"
            aria-label={t("commandPaletteSearchLabel")}
            placeholder={t("commandPalettePlaceholder")}
            value={input}
            spellcheck={false}
            onInput={(event: TargetedEvent<HTMLInputElement>) => setInput(event.currentTarget.value)}
          />
          {!isCommandOnly ? (
            <RadioGroup
              label={t("searchModeAria")}
              value={mode}
              className="segmented palette-modes"
              optionClassName="segment"
              activeOptionClassName="segment active"
              options={modes.map((entry) => ({
                id: entry.id,
                content: t(entry.labelKey),
              }))}
              onChange={(next, source) => {
                setMode(next)
                if (source === "pointer") {
                  inputRef.current?.focus()
                }
              }}
            />
          ) : null}
        </div>

        <div className="palette-results scroll" ref={listRef}>
          {loading && entries.length === 0 ? (
            <CommandPaletteSearchSkeleton label={t("commandPaletteSearching")} />
          ) : error ? (
            <ModalAlert className="palette-empty palette-error">{t("searchFailed", error)}</ModalAlert>
          ) : entries.length === 0 ? (
            <div className="palette-empty" role="status">{t("commandPaletteNoResults")}</div>
          ) : (
            <div
              id={PALETTE_RESULTS_ID}
              role="grid"
              aria-label={t("commandPaletteAria")}
            >
              {entries.map((entry, index) => {
                const isActive = index === safeActiveIndex
                const rowId = paletteOptionId(entry)
                const prevKind = index > 0 ? entries[index - 1]?.kind : null
                const showSection =
                  showSectionHeaders && entry.kind !== prevKind
                    ? entry.kind === "paper"
                      ? t("commandPalettePapers")
                      : t("commandPaletteCommands")
                    : null

                if (entry.kind === "action") {
                  return (
                    <Fragment key={`action-${entry.action.id}`}>
                      {showSection ? (
                        <div role="row">
                          <div className="palette-section" role="rowheader">
                            {showSection}
                          </div>
                        </div>
                      ) : null}
                      <div
                        id={rowId}
                        role="row"
                        aria-selected={isActive}
                        data-palette-index={index}
                        className={isActive ? "palette-row-wrapper active" : "palette-row-wrapper"}
                        onMouseMove={(event) => handleRowPointerMove(event, index)}
                      >
                        <div
                          role="gridcell"
                          className="palette-row"
                          onClick={() => executeEntry(entry, false)}
                        >
                          <span className="palette-row-icon">
                            <ActionGlyph kind={entry.action.icon} />
                          </span>
                          <span className="palette-row-body">
                            <span className="palette-row-title">{entry.action.label}</span>
                          </span>
                          {entry.action.shortcut ? <kbd className="palette-kbd">{entry.action.shortcut}</kbd> : null}
                        </div>
                      </div>
                    </Fragment>
                  )
                }

                const { item, hit } = entry
                const meta = [authorShort(item.authors), item.year > 0 ? String(item.year) : "", item.venue].filter(Boolean).join(" · ")
                const hasSnippet = Boolean(hit?.snippet && hit.snippet.trim() !== item.title.trim())
                const passages = hit?.passages ? hit.passages.filter((p) => p.page !== null).slice(0, 4) : []

                return (
                  <Fragment key={`paper-${item.key}`}>
                    {showSection ? (
                      <div role="row">
                        <div className="palette-section" role="rowheader">
                          {showSection}
                        </div>
                      </div>
                    ) : null}
                    <div
                      id={rowId}
                      role="row"
                      aria-selected={isActive}
                      data-palette-index={index}
                      className={isActive ? "palette-row-wrapper active" : "palette-row-wrapper"}
                      onMouseMove={(event) => handleRowPointerMove(event, index)}
                    >
                      <div
                        role="gridcell"
                        className="palette-row"
                        onClick={(event) => executeEntry(entry, event.metaKey || event.ctrlKey)}
                      >
                        <span className="palette-row-icon">
                          <DocIcon size={14} />
                        </span>
                        <span className="palette-row-body">
                          <span className="palette-row-head">
                            <span className="palette-row-title">{item.title}</span>
                            {passages.length === 0 && hit?.page ? (
                              <span className="row-page">p.{hit.page}</span>
                            ) : null}
                          </span>
                          {meta ? <span className="palette-row-meta">{meta}</span> : null}
                          {hasSnippet && hit?.snippet ? (
                            <span className="palette-row-snippet">{renderSnippet(hit.snippet, parsedQuery.queryText || trimmed)}</span>
                          ) : null}
                        </span>
                      </div>
                      {passages.length > 0 && hit ? (
                        <div role="gridcell" className="palette-passages">
                          {passages.map((passage, pIdx) => (
                            <button
                              key={`${passage.page}-${pIdx}`}
                              type="button"
                              className="palette-page-pill"
                              title={passage.text}
                              onClick={(event) => {
                                event.stopPropagation()
                                close()
                                openSearchHit(hit, passage.page)
                              }}
                            >
                              p.{passage.page}
                            </button>
                          ))}
                        </div>
                      ) : null}
                    </div>
                  </Fragment>
                )
              })}
            </div>
          )}
        </div>

        <footer className="palette-footer">
          <span className="palette-hint">
            <kbd>↩</kbd> {t("commandPaletteHintOpen")}
          </span>
          <span className="palette-hint">
            <kbd>Esc</kbd> {t("commandPaletteHintClose")}
          </span>
          <span className="palette-status" role="status" aria-live="polite">
            {loading && entries.length > 0 ? t("searching") : ""}
          </span>
        </footer>
    </ModalDialog>
  )
}
