import { batch, computed, signal } from "@preact/signals"
import { bridgeAvailable, callBridge, setSyncStatusListener } from "./bridge"
import { attachmentKind, findItem, includeSubcollections, toggleIncludeSubcollections } from "./library"
import type { SortBy, SortDir } from "./library"
import { libraryPhase } from "./library-data"
import type { DeepLinkPayload, GoogleDriveStatus, IngestJob, LibraryItem, PdfStateEvent, SearchHit, SearchMode, SyncStatus } from "./types"
import {
  COMPANION_WIDTH_DEFAULT,
  COMPANION_WIDTH_MAX,
  COMPANION_WIDTH_MIN,
  SIDEBAR_WIDTH_DEFAULT,
  SIDEBAR_WIDTH_MAX,
  SIDEBAR_WIDTH_MIN,
  isCompanionDrawerViewport,
  isDeskDrawerViewport,
  isNarrowViewportWidth,
} from "./lib/viewport"

export {
  COMPANION_WIDTH_DEFAULT,
  COMPANION_WIDTH_MAX,
  COMPANION_WIDTH_MIN,
  SIDEBAR_WIDTH_DEFAULT,
  SIDEBAR_WIDTH_MAX,
  SIDEBAR_WIDTH_MIN,
  includeSubcollections,
  toggleIncludeSubcollections,
}
export type { SortBy }

// Window model: one main browse window plus one detached reader window per paper.
// `standaloneMode` is set from `?standalone=1` before the app renders, so every
// signal below is scoped to a single window. A reader window shows exactly one
// paper (`studioItemKey`); the main window never opens a reader in place.

function readClampedInt(key: string, min: number, max: number): number | null {
  try {
    const raw = window.localStorage.getItem(key)
    if (!raw) return null
    const parsed = Number.parseInt(raw, 10)
    if (!Number.isFinite(parsed)) return null
    return Math.min(max, Math.max(min, parsed))
  } catch {
    return null
  }
}

function readEnum<T extends string>(key: string, allowed: readonly T[], fallback: T): T {
  try {
    const raw = window.localStorage.getItem(key)
    if (raw && (allowed as readonly string[]).includes(raw)) return raw as T
  } catch {
    // Ignore storage access failures.
  }
  return fallback
}

function writeStorage(key: string, value: string | null): void {
  try {
    if (value === null) window.localStorage.removeItem(key)
    else window.localStorage.setItem(key, value)
  } catch {
    // Ignore storage access failures.
  }
}

function readBool(key: string, fallback: boolean): boolean {
  try {
    const raw = window.localStorage.getItem(key)
    if (raw === "true") return true
    if (raw === "false") return false
  } catch {
    // Ignore storage access failures.
  }
  return fallback
}

function readClampedFloat(key: string, min: number, max: number): number | null {
  try {
    const raw = window.localStorage.getItem(key)
    if (!raw) return null
    const parsed = Number.parseFloat(raw)
    if (!Number.isFinite(parsed)) return null
    return Math.min(max, Math.max(min, parsed))
  } catch {
    return null
  }
}

export type NoteEditorMode = "read" | "split" | "write"

export const sidebarWidth = signal<number | null>(readClampedInt("quillore.sidebarWidth", SIDEBAR_WIDTH_MIN, SIDEBAR_WIDTH_MAX))
export const companionWidth = signal<number>(
  readClampedInt("quillore.companionWidth", COMPANION_WIDTH_MIN, COMPANION_WIDTH_MAX) ?? COMPANION_WIDTH_DEFAULT,
)
export const noteEditorMode = signal<NoteEditorMode>(
  readEnum("quillore.noteEditorMode", ["read", "split", "write"], "read"),
)
export const companionOpen = signal<boolean>(readBool("quillore.companionOpen", true))
export const companionDrawerMode = signal<boolean>(
  typeof window !== "undefined" ? isCompanionDrawerViewport(window.innerWidth) : false,
)
export const companionDrawerOpen = signal<boolean>(false)
export const outlineSidebarOpen = signal<boolean>(readBool("quillore.outlineSidebarOpen", false))
export const studioFindOpen = signal(false)
export const externalDragActive = signal<{
  count: number
  extensions: string[]
  target?: "global" | "attachment"
  itemKey?: string
} | null>(null)
export const ingestJobs = signal<IngestJob[]>([])

type StudioPdfState = PdfStateEvent & {
  phase: "loading" | "ready" | "error" | "downloading" | "download-failed" | "unavailable" | "none"
}

export const DEFAULT_STUDIO_PDF_STATE: StudioPdfState = {
  currentPage: 1,
  pageCount: 0,
  scale: 1,
  fitMode: true,
  zoomMode: "fit-width",
  canGoBack: false,
  canGoForward: false,
  autoCrop: false,
  paperTone: "warmMatte",
  displayMode: "single",
  areaSelectMode: false,
  rotation: 0,
  phase: "none",
}

export const studioPdfState = signal<StudioPdfState>(DEFAULT_STUDIO_PDF_STATE)

export function setCompanionDrawerMode(narrow: boolean): void {
  if (companionDrawerMode.value === narrow) return
  companionDrawerMode.value = narrow
  companionDrawerOpen.value = false
}

export function isCompanionDrawerOpen(): boolean {
  return companionDrawerMode.value && companionDrawerOpen.value
}

export function isCompanionVisible(): boolean {
  return companionDrawerMode.value ? companionDrawerOpen.value : companionOpen.value
}

export function setCompanionOpen(next: boolean): void {
  if (companionDrawerMode.value) {
    companionDrawerOpen.value = next
    return
  }
  companionOpen.value = next
  writeStorage("quillore.companionOpen", next ? "true" : "false")
}

export function toggleCompanionPane(): void {
  if (companionDrawerMode.value) {
    companionDrawerOpen.value = !companionDrawerOpen.value
    return
  }
  setCompanionOpen(!companionOpen.value)
}

export function setCompanionWidth(width: number): void {
  const next = Math.min(COMPANION_WIDTH_MAX, Math.max(COMPANION_WIDTH_MIN, Math.round(width)))
  companionWidth.value = next
  writeStorage("quillore.companionWidth", String(next))
}

export function resetCompanionWidth(): void {
  setCompanionWidth(COMPANION_WIDTH_DEFAULT)
}

export function setNoteEditorMode(mode: NoteEditorMode): void {
  noteEditorMode.value = mode
  writeStorage("quillore.noteEditorMode", mode)
}

export function setOutlineSidebarOpen(next: boolean): void {
  outlineSidebarOpen.value = next
  writeStorage("quillore.outlineSidebarOpen", next ? "true" : "false")
}

export function setSidebarWidth(width: number | null): void {
  const next = width === null ? null : Math.min(SIDEBAR_WIDTH_MAX, Math.max(SIDEBAR_WIDTH_MIN, Math.round(width)))
  sidebarWidth.value = next
  writeStorage("quillore.sidebarWidth", next === null ? null : String(next))
}

export const selectedTags = signal<string[]>([])

export function toggleTagFilter(tag: string): void {
  const current = selectedTags.value
  selectedTags.value = current.includes(tag) ? current.filter((entry) => entry !== tag) : [...current, tag]
}

export function clearTagFilters(): void {
  if (selectedTags.value.length > 0) selectedTags.value = []
}

export const sortBy = signal<SortBy>(readEnum("quillore.sortBy", ["added", "year", "title", "author"], "added"))
export const sortDir = signal<SortDir>(readEnum("quillore.sortDir", ["asc", "desc"], "desc"))

export function setSortBy(next: SortBy): void {
  sortBy.value = next
  writeStorage("quillore.sortBy", next)
  const defaultDir: SortDir = next === "title" || next === "author" ? "asc" : "desc"
  sortDir.value = defaultDir
  writeStorage("quillore.sortDir", defaultDir)
}

export function toggleSortDir(): void {
  const next: SortDir = sortDir.value === "asc" ? "desc" : "asc"
  sortDir.value = next
  writeStorage("quillore.sortDir", next)
}

export const DESK_INSPECTOR_RATIO_DEFAULT = 0.5
export const DESK_INSPECTOR_RATIO_MIN = 0.28
export const DESK_INSPECTOR_RATIO_MAX = 0.68

type DeskView = "list" | "cards"
export type GroupByMode = "none" | "year" | "tag"
type CompanionTab = "notes" | "overview"
type DeskInspectorTab = "abstract" | "notes"
/** Surface a reader window should land on. Mirrors `quillore://open?tab=`. */
type StudioTab = "read" | "overview" | "notes" | "cite"

export const deskView = signal<DeskView>(readEnum("quillore.deskView", ["list", "cards"], "list"))
export const groupBy = signal<GroupByMode>(readEnum("quillore.groupBy", ["none", "year", "tag"], "none"))
export const companionTab = signal<CompanionTab>("notes")
export const deskInspectorOpen = signal<boolean>(readBool("quillore.deskInspectorOpen", true))
export const deskDrawerMode = signal<boolean>(
  typeof window !== "undefined" ? isDeskDrawerViewport(window.innerWidth) : false,
)
export const deskDrawerOpen = signal<boolean>(false)
export const deskInspectorRatio = signal<number>(
  readClampedFloat("quillore.deskInspectorRatio", DESK_INSPECTOR_RATIO_MIN, DESK_INSPECTOR_RATIO_MAX) ??
    DESK_INSPECTOR_RATIO_DEFAULT,
)
export const deskActiveKey = signal<string | null>(null)
export const deskOrderedKeys = signal<string[]>([])
export const deskOrderedKeyIndex = computed<Map<string, number>>(() => {
  const keys = deskOrderedKeys.value
  const map = new Map<string, number>()
  for (let i = 0; i < keys.length; i += 1) {
    const k = keys[i]
    if (k !== undefined && !map.has(k)) {
      map.set(k, i)
    }
  }
  return map
})
export const deskInspectorTab = signal<DeskInspectorTab>(
  readEnum("quillore.deskInspectorTab", ["abstract", "notes"], "abstract"),
)
export const browseScrollTop = signal(0)
export const deskFilterText = signal("")
export const deskYearFilter = signal<number | null>(null)
export const selectedItemKeys = signal<string[]>([])
export const selectedItemKeySet = computed<Set<string>>(() => new Set(visibleSelectedItemKeys.value))
export const hasDeskSelection = computed<boolean>(() => visibleSelectedItemKeys.value.length > 0)
const lastClickedItemKey = signal<string | null>(null)

export const visibleSelectedItemKeys = computed<string[]>(() => {
  const selected = selectedItemKeys.value
  if (selected.length === 0) return []
  const visibleIndex = deskOrderedKeyIndex.value
  if (visibleIndex.size === 0) return []
  const seen = new Set<string>()
  const result: string[] = []
  for (const key of selected) {
    if (!seen.has(key) && visibleIndex.has(key) && findItem(key) !== null) {
      seen.add(key)
      result.push(key)
    }
  }
  return result
})

export function setDeskDrawerMode(narrow: boolean): void {
  if (deskDrawerMode.value === narrow) return
  deskDrawerMode.value = narrow
  deskDrawerOpen.value = false
}

export function setDeskDrawerOpen(next: boolean): void {
  if (next && sidebarDrawerMode.value) {
    sidebarDrawerOpen.value = false
  }
  deskDrawerOpen.value = next
}

export function isDeskInspectorVisible(): boolean {
  return deskDrawerMode.value ? deskDrawerOpen.value : deskInspectorOpen.value
}

function setDeskInspectorOpen(next: boolean): void {
  deskInspectorOpen.value = next
  writeStorage("quillore.deskInspectorOpen", next ? "true" : "false")
}

export function toggleDeskInspector(): void {
  if (deskDrawerMode.value) {
    const next = !deskDrawerOpen.value
    if (next && sidebarDrawerMode.value) {
      sidebarDrawerOpen.value = false
    }
    deskDrawerOpen.value = next
    return
  }
  setDeskInspectorOpen(!deskInspectorOpen.value)
}

export function setDeskInspectorRatio(ratio: number): void {
  const clamped = Math.min(DESK_INSPECTOR_RATIO_MAX, Math.max(DESK_INSPECTOR_RATIO_MIN, ratio))
  const rounded = Math.round(clamped * 1000) / 1000
  deskInspectorRatio.value = rounded
  writeStorage("quillore.deskInspectorRatio", String(rounded))
}

export function resetDeskInspectorRatio(): void {
  setDeskInspectorRatio(DESK_INSPECTOR_RATIO_DEFAULT)
}

export function setDeskInspectorTab(tab: DeskInspectorTab): void {
  deskInspectorTab.value = tab
  writeStorage("quillore.deskInspectorTab", tab)
}

export function openCompanionTab(tab: CompanionTab): void {
  companionTab.value = tab
  setCompanionOpen(true)
}

export function setDeskView(next: DeskView): void {
  deskView.value = next
  writeStorage("quillore.deskView", next)
}

export function setGroupBy(next: GroupByMode): void {
  groupBy.value = next
  writeStorage("quillore.groupBy", next)
}

export function clearDeskSelection(): void {
  if (selectedItemKeys.value.length > 0) selectedItemKeys.value = []
  if (lastClickedItemKey.value !== null) lastClickedItemKey.value = null
}

export function pruneDeskSelection(allowedKeys: Iterable<string>): void {
  const allowed = allowedKeys instanceof Set ? allowedKeys : new Set(allowedKeys)
  const current = selectedItemKeys.value
  if (current.length > 0) {
    const next = current.filter((key) => allowed.has(key))
    if (next.length !== current.length) {
      selectedItemKeys.value = next
    }
  }
  if (lastClickedItemKey.value !== null && !allowed.has(lastClickedItemKey.value)) {
    lastClickedItemKey.value = null
  }
}

export function setSingleDeskSelection(itemKey: string): void {
  selectedItemKeys.value = [itemKey]
  lastClickedItemKey.value = itemKey
}

export function toggleDeskSelection(itemKey: string): void {
  const current = selectedItemKeys.value
  selectedItemKeys.value = current.includes(itemKey) ? current.filter((k) => k !== itemKey) : [...current, itemKey]
  lastClickedItemKey.value = itemKey
}

export function rangeSelectDesk(itemKey: string, orderedKeys: string[]): void {
  const anchor = lastClickedItemKey.value
  if (!anchor) {
    setSingleDeskSelection(itemKey)
    return
  }
  const indexMap = orderedKeys === deskOrderedKeys.value ? deskOrderedKeyIndex.value : null
  const a = indexMap ? (indexMap.get(anchor) ?? -1) : orderedKeys.indexOf(anchor)
  const b = indexMap ? (indexMap.get(itemKey) ?? -1) : orderedKeys.indexOf(itemKey)
  if (a < 0 || b < 0) {
    setSingleDeskSelection(itemKey)
    return
  }
  const [start, end] = a <= b ? [a, b] : [b, a]
  const slice = orderedKeys.slice(start, end + 1)
  const merged = new Set([...selectedItemKeys.value, ...slice])
  selectedItemKeys.value = orderedKeys.filter((k) => merged.has(k))
}

export function extendDeskSelectionRange(
  fromKey: string | null,
  toKey: string,
  orderedKeys: string[],
): void {
  const indexMap = orderedKeys === deskOrderedKeys.value ? deskOrderedKeyIndex.value : null
  const indexOfKey = (key: string) => (indexMap ? (indexMap.get(key) ?? -1) : orderedKeys.indexOf(key))

  let anchor = lastClickedItemKey.value
  if (!anchor || indexOfKey(anchor) < 0) {
    if (fromKey && indexOfKey(fromKey) >= 0) {
      anchor = fromKey
      lastClickedItemKey.value = fromKey
    } else {
      setSingleDeskSelection(toKey)
      return
    }
  }

  const a = indexOfKey(anchor)
  const b = indexOfKey(toKey)
  if (a < 0 || b < 0) {
    setSingleDeskSelection(toKey)
    return
  }
  const [start, end] = a <= b ? [a, b] : [b, a]
  selectedItemKeys.value = orderedKeys.slice(start, end + 1)
}

export const selectedCollectionKey = signal("all")
export const searchMode = signal<SearchMode>("hybrid")
/** One-shot page jump for the reader window. Cleared when the shown attachment changes. */
export const readerPage = signal<number | null>(null)
export const pendingAnnotationKey = signal<string | null>(null)
export const commandPaletteOpen = signal(false)
export const standaloneMode = signal(false)

const demoSync: SyncStatus = {
  state: "idle",
  lastSyncedAt: Date.now() - 2 * 60 * 1000,
  conflicts: 0,
  pending: 0,
}

export const syncStatus = signal<SyncStatus>(
  bridgeAvailable() ? { state: "unconfigured", conflicts: 0, pending: 0 } : demoSync,
)

setSyncStatusListener((payload) => {
  const next = parseSyncStatus(payload)
  if (next) syncStatus.value = next
})

function parseSyncStatus(payload: unknown): SyncStatus | null {
  if (!payload || typeof payload !== "object") return null
  const row = payload as Record<string, unknown>
  const state = row.state
  if (state !== "idle" && state !== "syncing" && state !== "error" && state !== "offline" && state !== "unconfigured") return null
  const last = row.lastSyncedAt
  return {
    state,
    lastSyncedAt: typeof last === "number" && Number.isFinite(last) ? last : null,
    message: typeof row.message === "string" ? row.message : null,
    conflicts: typeof row.conflicts === "number" ? row.conflicts : 0,
    pending: typeof row.pending === "number" ? row.pending : 0,
    phase: typeof row.phase === "string" ? row.phase : null,
    completed: typeof row.completed === "number" ? row.completed : null,
    total: typeof row.total === "number" ? row.total : null,
  }
}

export const focusMode = signal(false)
export const sidebarDrawerMode = signal<boolean>(
  typeof window !== "undefined" ? isNarrowViewportWidth(window.innerWidth) : false,
)
export const sidebarDrawerOpen = signal<boolean>(false)
export const settingsOpen = signal(false)
export const settingsInitialSection = signal<string | null>(null)
export const accountStatus = signal<GoogleDriveStatus | null>(null)
export const conflictsModalOpen = signal(false)

export function setSidebarDrawerMode(narrow: boolean): void {
  if (sidebarDrawerMode.value === narrow) return
  sidebarDrawerMode.value = narrow
  sidebarDrawerOpen.value = false
}

export function setSidebarDrawerOpen(next: boolean): void {
  if (next && deskDrawerMode.value) {
    deskDrawerOpen.value = false
  }
  sidebarDrawerOpen.value = next
}

export function toggleSidebar(): void {
  if (sidebarDrawerMode.value) {
    setSidebarDrawerOpen(!sidebarDrawerOpen.value)
    return
  }
  focusMode.value = !focusMode.value
}

export function openSettings(section?: string): void {
  sidebarDrawerOpen.value = false
  settingsInitialSection.value = section ?? null
  settingsOpen.value = true
}

export function closeSettings(): void {
  settingsOpen.value = false
  settingsInitialSection.value = null
}

/** The paper this reader window shows. Always null in the main browse window. */
export const studioItemKey = signal<string | null>(null)
/** Attachment (or note) the reader window should focus instead of the primary PDF. */
export const focusedChildKey = signal<string | null>(null)

export const studioItem = computed<LibraryItem | null>(() => {
  const key = studioItemKey.value
  return key ? findItem(key) : null
})

export function selectCollection(key: string): void {
  batch(() => {
    selectedCollectionKey.value = key
    clearDeskSelection()
    deskYearFilter.value = null
    if (sidebarDrawerOpen.value) {
      sidebarDrawerOpen.value = false
    }
  })
}

function itemHasPdf(key: string): boolean {
  const item = findItem(key)
  return item ? item.attachments.some((attachment) => attachmentKind(attachment) === "pdf") : false
}

type OpenItemOptions = {
  tab?: StudioTab
  page?: number | null
  noteKey?: string | null
  annotationKey?: string | null
}

/** Open a paper in its own reader window. The shell reuses a window already showing it. */
export function openItemInNewWindow(itemKey: string, options?: OpenItemOptions): void {
  const params: Record<string, unknown> = { itemKey }
  if (options?.tab) params.tab = options.tab
  if (options?.page && options.page >= 1) params.page = options.page
  if (options?.noteKey) params.noteKey = options.noteKey
  if (options?.annotationKey) params.annotationKey = options.annotationKey
  if (bridgeAvailable()) {
    void callBridge("window.openReader", params).catch(() => {})
    return
  }
  const search = new URLSearchParams({ standalone: "1", item: itemKey })
  if (options?.tab) search.set("tab", options.tab)
  if (options?.page && options.page >= 1) search.set("page", String(options.page))
  if (options?.noteKey) search.set("note", options.noteKey)
  if (options?.annotationKey) search.set("annotation", options.annotationKey)
  window.open(`${window.location.pathname}?${search.toString()}`, "_blank", "noopener,noreferrer")
}

export function enterStudio(key: string, options?: OpenItemOptions): void {
  if (!standaloneMode.value) {
    deskActiveKey.value = key
  }
  openItemInNewWindow(key, {
    tab: options?.tab ?? (itemHasPdf(key) ? "read" : "notes"),
    page: options?.page ?? null,
    noteKey: options?.noteKey ?? null,
    annotationKey: options?.annotationKey ?? null,
  })
}

export function openSearchHit(hit: SearchHit, pageOverride?: number | null): void {
  enterStudio(hit.itemKey, {
    tab: "read",
    page: pageOverride !== undefined ? pageOverride : hit.page,
  })
}

/** Switch the attachment shown inside the current reader window. */
export function focusChild(childKey: string | null): void {
  batch(() => {
    focusedChildKey.value = childKey
    readerPage.value = null
    pendingAnnotationKey.value = null
  })
}

let queuedDeepLink: DeepLinkPayload | null = null

export function parseDeepLinkPayload(raw: unknown): DeepLinkPayload | null {
  if (!raw || typeof raw !== "object") return null
  const row = raw as Record<string, unknown>
  if (row.action === "open" && typeof row.itemKey === "string" && row.itemKey.trim()) {
    const tab = row.tab
    const validTab = tab === "read" || tab === "overview" || tab === "notes" || tab === "cite" ? tab : undefined
    const page = typeof row.page === "number" && Number.isFinite(row.page) && row.page >= 1 ? Math.trunc(row.page) : undefined
    return {
      action: "open",
      itemKey: row.itemKey.trim(),
      page,
      tab: validTab,
      noteKey: typeof row.noteKey === "string" && row.noteKey.trim() ? row.noteKey.trim() : undefined,
      annotationKey: typeof row.annotationKey === "string" && row.annotationKey.trim() ? row.annotationKey.trim() : undefined,
      newWindow: row.newWindow === true,
    }
  }
  if (row.action === "search" && typeof row.query === "string" && row.query.trim()) {
    const mode = row.mode
    const validMode = mode === "hybrid" || mode === "semantic" || mode === "lexical" ? mode : undefined
    return {
      action: "search",
      query: row.query.trim(),
      mode: validMode,
      collection: typeof row.collection === "string" && row.collection.trim() ? row.collection.trim() : undefined,
      tag: typeof row.tag === "string" && row.tag.trim() ? row.tag.trim() : undefined,
    }
  }
  if (row.action === "ingest" && typeof row.source === "string" && row.source.trim()) {
    return {
      action: "ingest",
      source: row.source.trim(),
      collection: typeof row.collection === "string" && row.collection.trim() ? row.collection.trim() : undefined,
      tags: Array.isArray(row.tags) ? row.tags.filter((x): x is string => typeof x === "string") : undefined,
    }
  }
  return null
}

export function applyDeepLink(payload: DeepLinkPayload): void {
  if (libraryPhase.value === "loading") {
    queuedDeepLink = payload
    return
  }
  queuedDeepLink = null
  if (payload.action === "ingest") {
    return
  }
  if (standaloneMode.value) {
    // The shell routes open links here only for the paper this window already
    // shows. Search links belong to the main window, and any other paper gets
    // its own window, so a reader window never swaps the paper it displays.
    // A window that has not adopted its paper yet (startup) takes this one.
    if (payload.action === "search") return
    if (studioItemKey.value !== null && payload.itemKey !== studioItemKey.value) {
      openItemInNewWindow(payload.itemKey, {
        tab: payload.tab,
        page: payload.page ?? null,
        noteKey: payload.noteKey ?? null,
        annotationKey: payload.annotationKey ?? null,
      })
      return
    }
    batch(() => {
      commandPaletteOpen.value = false
      studioItemKey.value = payload.itemKey
      readerPage.value = payload.page ?? null
      focusedChildKey.value = payload.noteKey ?? null
      pendingAnnotationKey.value = payload.annotationKey ?? null
      if (payload.tab === "notes" || (!payload.tab && payload.noteKey)) openCompanionTab("notes")
      else if (payload.tab === "overview") openCompanionTab("overview")
    })
    return
  }
  if (payload.action === "search") {
    batch(() => {
      commandPaletteOpen.value = false
      focusMode.value = false
      clearDeskSelection()
      if (payload.collection) selectedCollectionKey.value = payload.collection
      if (payload.tag) selectedTags.value = [payload.tag]
      if (payload.mode) searchMode.value = payload.mode
      deskFilterText.value = payload.query
    })
    return
  }
  const item = findItem(payload.itemKey)
  if (!item) return
  commandPaletteOpen.value = false
  deskActiveKey.value = item.key
  openItemInNewWindow(item.key, {
    tab: payload.tab,
    page: payload.page ?? null,
    noteKey: payload.noteKey ?? null,
    annotationKey: payload.annotationKey ?? null,
  })
}

export function flushPendingDeepLink(): void {
  if (!queuedDeepLink || libraryPhase.value === "loading") return
  const next = queuedDeepLink
  queuedDeepLink = null
  applyDeepLink(next)
}

export type PdfExcerptPayload = {
  annotationKey: string
  attachmentKey: string
  pageLabel: string
  type: string
  text: string
  asFormula: boolean
}

export const pendingPdfExcerpts = signal<PdfExcerptPayload[]>([])

export function parsePdfExcerptPayload(raw: unknown): PdfExcerptPayload | null {
  if (!raw || typeof raw !== "object") return null
  const row = raw as {
    annotationKey?: unknown
    attachmentKey?: unknown
    pageLabel?: unknown
    type?: unknown
    text?: unknown
    asFormula?: unknown
  }
  const annotationKey = typeof row.annotationKey === "string" ? row.annotationKey.trim() : ""
  if (!annotationKey) return null
  const attachmentKey = typeof row.attachmentKey === "string" ? row.attachmentKey.trim() : ""
  const pageLabel = typeof row.pageLabel === "string" && row.pageLabel.trim() ? row.pageLabel.trim() : "1"
  const type = typeof row.type === "string" ? row.type : ""
  const text = typeof row.text === "string" ? row.text.trim() : ""
  const asFormula = row.asFormula === true
  return {
    annotationKey,
    attachmentKey,
    pageLabel,
    type,
    text,
    asFormula,
  }
}

export function enqueuePdfExcerpt(raw: unknown): PdfExcerptPayload | null {
  const parsed = parsePdfExcerptPayload(raw)
  if (!parsed) return null
  pendingPdfExcerpts.value = [...pendingPdfExcerpts.value, parsed]
  openCompanionTab("notes")
  return parsed
}

export function peekPendingPdfExcerpt(
  predicate?: (entry: PdfExcerptPayload) => boolean,
): PdfExcerptPayload | null {
  const current = pendingPdfExcerpts.value
  if (current.length === 0) return null
  const idx = predicate ? current.findIndex(predicate) : 0
  return idx >= 0 ? (current[idx] ?? null) : null
}

export function removePendingPdfExcerpt(entry: PdfExcerptPayload): boolean {
  const current = pendingPdfExcerpts.value
  const idx = current.indexOf(entry)
  if (idx < 0) return false
  pendingPdfExcerpts.value = [...current.slice(0, idx), ...current.slice(idx + 1)]
  return true
}

export function shiftPendingPdfExcerpt(
  predicate?: (entry: PdfExcerptPayload) => boolean,
): PdfExcerptPayload | null {
  const current = pendingPdfExcerpts.value
  if (current.length === 0) return null
  const idx = predicate ? current.findIndex(predicate) : 0
  if (idx < 0) return null
  const entry = current[idx]!
  pendingPdfExcerpts.value = [...current.slice(0, idx), ...current.slice(idx + 1)]
  return entry
}

export function clearPendingPdfExcerpts(): void {
  if (pendingPdfExcerpts.value.length > 0) {
    pendingPdfExcerpts.value = []
  }
}
