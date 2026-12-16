import { batch, computed, effect, signal } from "@preact/signals"
import { bridgeAvailable, callBridge, setSyncStatusListener, vaultRevision } from "./bridge"
import { attachmentKind, findItem, includeSubcollections, itemsFor, sortLibraryItems, toggleIncludeSubcollections } from "./library"
import type { ListDensity, SortBy, SortDir } from "./library"
import { itemsSignal, libraryPhase } from "./library-data"
import type { DeepLinkPayload, LibraryItem, SearchHit, SearchMode, SyncStatus } from "./types"

export { includeSubcollections, toggleIncludeSubcollections }
export type { ListDensity, SortBy, SortDir }

export const SIDEBAR_WIDTH_DEFAULT = 232
export const SIDEBAR_WIDTH_MIN = 180
export const SIDEBAR_WIDTH_MAX = 360
export const LIST_WIDTH_DEFAULT = 340
export const LIST_WIDTH_MIN = 260
export const LIST_WIDTH_MAX = 520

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

export const sidebarWidth = signal<number | null>(readClampedInt("quillore.sidebarWidth", SIDEBAR_WIDTH_MIN, SIDEBAR_WIDTH_MAX))
export const listWidth = signal<number | null>(readClampedInt("quillore.listWidth", LIST_WIDTH_MIN, LIST_WIDTH_MAX))

export function setSidebarWidth(width: number | null): void {
  const next = width === null ? null : Math.min(SIDEBAR_WIDTH_MAX, Math.max(SIDEBAR_WIDTH_MIN, Math.round(width)))
  sidebarWidth.value = next
  writeStorage("quillore.sidebarWidth", next === null ? null : String(next))
}

export function setListWidth(width: number | null): void {
  const next = width === null ? null : Math.min(LIST_WIDTH_MAX, Math.max(LIST_WIDTH_MIN, Math.round(width)))
  listWidth.value = next
  writeStorage("quillore.listWidth", next === null ? null : String(next))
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
export const listDensity = signal<ListDensity>(readEnum("quillore.listDensity", ["compact", "card"], "compact"))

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

export function setListDensity(next: ListDensity): void {
  listDensity.value = next
  writeStorage("quillore.listDensity", next)
}

export const expandedItemKeys = signal<Record<string, boolean>>({})

export function toggleItemExpanded(key: string): void {
  const next = !expandedItemKeys.value[key]
  expandedItemKeys.value = { ...expandedItemKeys.value, [key]: next }
}

export type ReaderTab = "read" | "overview" | "notes" | "cite"

export const selectedCollectionKey = signal("all")
export const selectedItemKey = signal<string | null>(null)
export const query = signal("")
export const searchMode = signal<SearchMode>("hybrid")
export const searchHits = signal<SearchHit[] | null>(null)
export const searchLoading = signal(false)
export const searchError = signal<string | null>(null)
export const searchWarning = signal<string | null>(null)
export const readerPage = signal<number | null>(null)
export const pendingAnnotationKey = signal<string | null>(null)
export const pendingPdfFindQuery = signal<string | null>(null)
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
  }
}
export const readerTab = signal<ReaderTab>("overview")
export const focusMode = signal(false)
export const settingsOpen = signal(false)

export function openSettings(): void {
  settingsOpen.value = true
}

export function closeSettings(): void {
  settingsOpen.value = false
}

export const visibleItems = computed((): LibraryItem[] => {
  void vaultRevision.value
  const hits = searchHits.value
  const activeTags = selectedTags.value
  const collectionKey = selectedCollectionKey.value
  let items: LibraryItem[]
  if (hits) {
    const ordered: LibraryItem[] = []
    for (const hit of hits) {
      const item = findItem(hit.itemKey)
      if (item) ordered.push(item)
    }
    items = ordered
  } else {
    items = itemsFor(collectionKey, query.value)
  }
  if (activeTags.length > 0) {
    items = items.filter((item) => activeTags.every((tag) => item.tags.includes(tag)))
  }
  if (!hits) {
    items = sortLibraryItems(items, sortBy.value, sortDir.value, collectionKey)
  }
  return items
})

export const selectedItem = computed((): LibraryItem | null => {
  void vaultRevision.value
  const key = selectedItemKey.value
  if (!key) return null
  return findItem(key)
})

export function selectCollection(key: string): void {
  selectedCollectionKey.value = key
}

/** Child attachment or note the reader should scroll to and highlight. */
export const focusedChildKey = signal<string | null>(null)

export type DocumentTab = {
  id: string
  itemKey: string
  pinned: boolean
  view: ReaderTab
  childKey: string | null
  page: number | null
}

export type OpenItemTabOptions = {
  view?: ReaderTab
  pinned?: boolean
  childKey?: string | null
  page?: number | null
  background?: boolean
}

export const openTabs = signal<DocumentTab[]>([])
export const activeTabId = signal<string | null>(null)

let beforeLeaveGuard: (() => boolean) | null = null

export function setBeforeLeaveGuard(guard: (() => boolean) | null): void {
  beforeLeaveGuard = guard
}

function canLeaveActiveNote(): boolean {
  return beforeLeaveGuard ? beforeLeaveGuard() : true
}

function itemHasPdf(key: string): boolean {
  const item = findItem(key)
  return item ? item.attachments.some((attachment) => attachmentKind(attachment) === "pdf") : false
}

function previewViewFor(key: string): ReaderTab {
  if (activeTabId.value === null) return "overview"
  const current = readerTab.value
  if (current === "read") return itemHasPdf(key) ? "read" : "overview"
  if (current === "cite") return "cite"
  return "overview"
}

function syncSignalsFromTab(tab: DocumentTab | null): void {
  if (!tab) {
    activeTabId.value = null
    selectedItemKey.value = null
    focusedChildKey.value = null
    readerPage.value = null
    return
  }
  activeTabId.value = tab.id
  selectedItemKey.value = tab.itemKey
  readerTab.value = tab.view
  focusedChildKey.value = tab.childKey
  readerPage.value = tab.page
}

/** Clear one-shot search page jump on the outgoing tab so returning restores saved PDF scroll state. */
function withClearedPage(tabs: DocumentTab[], id: string | null): DocumentTab[] {
  if (!id) return tabs
  let changed = false
  const next = tabs.map((tab) => {
    if (tab.id !== id || tab.page === null) return tab
    changed = true
    return { ...tab, page: null }
  })
  return changed ? next : tabs
}

export function setReaderTab(next: ReaderTab): void {
  if (readerTab.value === next) return
  if (!canLeaveActiveNote()) return
  const currentId = activeTabId.value
  batch(() => {
    readerTab.value = next
    if (!currentId) return
    const shouldPin = next === "read" || next === "notes"
    openTabs.value = openTabs.value.map((tab) =>
      tab.id === currentId
        ? {
            ...tab,
            view: next,
            pinned: tab.pinned || shouldPin,
            page: next === "read" ? tab.page : null,
          }
        : tab,
    )
    if (next !== "read") readerPage.value = null
  })
}

export function pinTab(id: string): void {
  const tabs = openTabs.value
  const target = tabs.find((tab) => tab.id === id)
  if (!target || target.pinned) return
  openTabs.value = tabs.map((tab) => (tab.id === id ? { ...tab, pinned: true } : tab))
}

export function activateTab(id: string): void {
  const tabs = openTabs.value
  const target = tabs.find((tab) => tab.id === id)
  if (!target || activeTabId.value === id) return
  if (!canLeaveActiveNote()) return
  const nextTabs = withClearedPage(tabs, activeTabId.value)
  const resolved = nextTabs.find((tab) => tab.id === id) ?? target
  batch(() => {
    if (nextTabs !== tabs) openTabs.value = nextTabs
    syncSignalsFromTab(resolved)
  })
}

export function closeTab(id: string): void {
  const tabs = openTabs.value
  const index = tabs.findIndex((tab) => tab.id === id)
  if (index === -1) return
  const isActive = activeTabId.value === id
  if (isActive && !canLeaveActiveNote()) return
  const nextTabs = tabs.filter((tab) => tab.id !== id)
  batch(() => {
    openTabs.value = nextTabs
    if (!isActive) return
    if (nextTabs.length === 0) {
      syncSignalsFromTab(null)
      return
    }
    const adjacent = nextTabs[index] ?? nextTabs[index - 1] ?? null
    syncSignalsFromTab(adjacent)
  })
}

export function closeOtherTabs(id: string): void {
  const tabs = openTabs.value
  const target = tabs.find((tab) => tab.id === id)
  if (!target || tabs.length <= 1) return
  const switchingActive = activeTabId.value !== id
  if (switchingActive && !canLeaveActiveNote()) return
  const kept = switchingActive && target.page !== null ? { ...target, page: null } : target
  batch(() => {
    openTabs.value = [kept]
    if (switchingActive) syncSignalsFromTab(kept)
  })
}

export function closeTabsToRight(id: string): void {
  const tabs = openTabs.value
  const index = tabs.findIndex((tab) => tab.id === id)
  if (index === -1 || index >= tabs.length - 1) return
  const kept = tabs.slice(0, index + 1)
  const activeClosed = activeTabId.value !== null && !kept.some((tab) => tab.id === activeTabId.value)
  if (activeClosed && !canLeaveActiveNote()) return
  batch(() => {
    openTabs.value = kept
    if (activeClosed) {
      syncSignalsFromTab(kept[kept.length - 1] ?? null)
    }
  })
}

export function switchTabRelative(delta: -1 | 1): void {
  const tabs = openTabs.value
  if (tabs.length <= 1) return
  const index = tabs.findIndex((tab) => tab.id === activeTabId.value)
  if (index === -1) {
    const fallback = delta > 0 ? tabs[0] : tabs[tabs.length - 1]
    if (fallback) activateTab(fallback.id)
    return
  }
  const nextIndex = (index + delta + tabs.length) % tabs.length
  const next = tabs[nextIndex]
  if (next && next.id !== activeTabId.value) activateTab(next.id)
}

export function openItemTab(key: string, options?: OpenItemTabOptions): void {
  const pinned = options?.pinned ?? true
  const background = options?.background ?? false
  const tabs = openTabs.value
  const existing = tabs.find((tab) => tab.itemKey === key)

  const willActivate = !background || activeTabId.value === null
  const willSwitchActive = willActivate && activeTabId.value !== key
  const willChangeCurrentView =
    willActivate &&
    activeTabId.value === key &&
    options?.view !== undefined &&
    options.view !== readerTab.value

  if ((willSwitchActive || willChangeCurrentView) && !canLeaveActiveNote()) return

  const baseTabs = willSwitchActive ? withClearedPage(tabs, activeTabId.value) : tabs

  if (existing) {
    const updated: DocumentTab = {
      id: existing.id,
      itemKey: existing.itemKey,
      pinned: existing.pinned || pinned,
      view: options?.view ?? existing.view,
      childKey: options?.childKey !== undefined ? options.childKey : existing.childKey,
      page: options?.page !== undefined ? options.page : existing.page,
    }
    const nextTabs = baseTabs.map((tab) => (tab.id === existing.id ? updated : tab))
    batch(() => {
      openTabs.value = nextTabs
      if (willActivate) syncSignalsFromTab(updated)
    })
    return
  }

  const nextTab: DocumentTab = {
    id: key,
    itemKey: key,
    pinned,
    view: options?.view ?? previewViewFor(key),
    childKey: options?.childKey ?? null,
    page: options?.page ?? null,
  }

  let nextTabs: DocumentTab[]
  if (!pinned) {
    const previewIndex = baseTabs.findIndex((tab) => !tab.pinned)
    nextTabs =
      previewIndex >= 0
        ? baseTabs.map((tab, idx) => (idx === previewIndex ? nextTab : tab))
        : [...baseTabs, nextTab]
  } else {
    nextTabs = [...baseTabs, nextTab]
  }

  batch(() => {
    openTabs.value = nextTabs
    if (willActivate) syncSignalsFromTab(nextTab)
  })
}

export function selectItem(key: string): void {
  const tabs = openTabs.value
  const existing = tabs.find((tab) => tab.itemKey === key)
  if (existing) {
    if (activeTabId.value === existing.id) return
    activateTab(existing.id)
    return
  }
  if (!canLeaveActiveNote()) return
  const baseTabs = withClearedPage(tabs, activeTabId.value)
  const nextTab: DocumentTab = {
    id: key,
    itemKey: key,
    pinned: false,
    view: previewViewFor(key),
    childKey: null,
    page: null,
  }
  const previewIndex = baseTabs.findIndex((tab) => !tab.pinned)
  const nextTabs =
    previewIndex >= 0
      ? baseTabs.map((tab, idx) => (idx === previewIndex ? nextTab : tab))
      : [...baseTabs, nextTab]
  batch(() => {
    openTabs.value = nextTabs
    syncSignalsFromTab(nextTab)
  })
}

export function openItemPdf(key: string): void {
  const view: ReaderTab = itemHasPdf(key) ? "read" : "overview"
  openItemTab(key, { pinned: true, view })
}

export function openSearchHit(hit: SearchHit, highlightQuery?: string): void {
  const trimmed = (highlightQuery ?? query.value).trim()
  pendingPdfFindQuery.value = trimmed.length >= 2 ? trimmed : null
  openItemTab(hit.itemKey, {
    pinned: true,
    view: "read",
    childKey: hit.attachmentKey || null,
    page: hit.page,
  })
}

export function openItemInNewWindow(
  itemKey: string,
  options?: {
    tab?: ReaderTab
    page?: number | null
    noteKey?: string | null
    annotationKey?: string | null
  },
): void {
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
  return null
}

export function applyDeepLink(payload: DeepLinkPayload): void {
  if (libraryPhase.value === "loading") {
    queuedDeepLink = payload
    return
  }
  queuedDeepLink = null
  if (payload.action === "search") {
    batch(() => {
      commandPaletteOpen.value = false
      focusMode.value = false
      if (payload.collection) selectedCollectionKey.value = payload.collection
      if (payload.tag) selectedTags.value = [payload.tag]
      if (payload.mode) searchMode.value = payload.mode
      searchHits.value = null
      query.value = payload.query
    })
    return
  }
  const item = findItem(payload.itemKey)
  if (!item) return
  let view: ReaderTab
  if (payload.tab) {
    view = payload.tab
  } else if (payload.noteKey) {
    view = "notes"
  } else if (payload.page || payload.annotationKey || itemHasPdf(item.key)) {
    view = "read"
  } else {
    view = "overview"
  }
  batch(() => {
    commandPaletteOpen.value = false
    if (payload.annotationKey) pendingAnnotationKey.value = payload.annotationKey
    openItemTab(item.key, {
      pinned: true,
      view,
      childKey: payload.noteKey ?? null,
      page: payload.page ?? null,
    })
  })
}

export function flushPendingDeepLink(): void {
  if (!queuedDeepLink || libraryPhase.value === "loading") return
  const next = queuedDeepLink
  queuedDeepLink = null
  applyDeepLink(next)
}

export function openChild(itemKey: string, childKey: string, kind: "attachment" | "note"): void {
  let view: ReaderTab
  if (kind === "note") {
    view = "notes"
  } else {
    const attachment = findItem(itemKey)?.attachments.find((item) => item.key === childKey)
    view = attachment && attachmentKind(attachment) === "pdf" ? "read" : "overview"
  }
  openItemTab(itemKey, {
    pinned: true,
    view,
    childKey,
    page: null,
  })
}

export function moveSelection(delta: number): void {
  const items = visibleItems.value
  if (items.length === 0) return
  const index = items.findIndex((item) => item.key === selectedItemKey.value)
  const next = index < 0 ? (delta > 0 ? 0 : items.length - 1) : Math.min(items.length - 1, Math.max(0, index + delta))
  const target = items[next]
  if (target) selectItem(target.key)
}

export function pruneTabsForItems(
  items: { key: string; attachments: { key: string }[]; notes: { key: string }[] }[],
): void {
  const byKey = new Map(items.map((item) => [item.key, item]))
  const currentTabs = openTabs.value
  if (currentTabs.length === 0) {
    if (selectedItemKey.value && !byKey.has(selectedItemKey.value)) {
      batch(() => {
        selectedItemKey.value = null
        focusedChildKey.value = null
        readerPage.value = null
      })
    }
    return
  }

  const oldActiveId = activeTabId.value
  const oldActiveIndex = oldActiveId ? currentTabs.findIndex((tab) => tab.id === oldActiveId) : -1
  const nextTabs: DocumentTab[] = []
  let changed = false

  for (const tab of currentTabs) {
    const item = byKey.get(tab.itemKey)
    if (!item) {
      changed = true
      continue
    }
    let childKey = tab.childKey
    if (childKey) {
      const stillThere =
        item.attachments.some((attachment) => attachment.key === childKey) ||
        item.notes.some((note) => note.key === childKey)
      if (!stillThere) {
        childKey = null
        changed = true
      }
    }
    nextTabs.push(childKey === tab.childKey ? tab : { ...tab, childKey })
  }

  batch(() => {
    if (changed) openTabs.value = nextTabs
    if (nextTabs.length === 0) {
      syncSignalsFromTab(null)
      return
    }
    const survivingActive = oldActiveId ? nextTabs.find((tab) => tab.id === oldActiveId) : undefined
    if (survivingActive) {
      if (selectedItemKey.value !== survivingActive.itemKey) selectedItemKey.value = survivingActive.itemKey
      if (focusedChildKey.value !== survivingActive.childKey) focusedChildKey.value = survivingActive.childKey
      return
    }
    const fallback = nextTabs[oldActiveIndex] ?? nextTabs[oldActiveIndex - 1] ?? nextTabs[0] ?? null
    syncSignalsFromTab(fallback)
  })
}

export function clearAllTabs(): void {
  batch(() => {
    openTabs.value = []
    syncSignalsFromTab(null)
  })
}

// Keep active tab synced when external code (e.g., edit-state) updates focusedChildKey, readerTab, or sample items.
effect(() => {
  const id = activeTabId.value
  const child = focusedChildKey.value
  if (!id) return
  const tabs = openTabs.value
  const active = tabs.find((tab) => tab.id === id)
  if (!active || active.childKey === child) return
  openTabs.value = tabs.map((tab) => (tab.id === id ? { ...tab, childKey: child } : tab))
})

effect(() => {
  const id = activeTabId.value
  const view = readerTab.value
  if (!id) return
  const tabs = openTabs.value
  const active = tabs.find((tab) => tab.id === id)
  if (!active || active.view === view) return
  const shouldPin = view === "read" || view === "notes"
  openTabs.value = tabs.map((tab) =>
    tab.id === id
      ? { ...tab, view, pinned: tab.pinned || shouldPin, page: view === "read" ? tab.page : null }
      : tab,
  )
})

effect(() => {
  const phase = libraryPhase.value
  const items = itemsSignal.value
  if (phase === "sample") pruneTabsForItems(items)
})
