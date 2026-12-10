import { computed, signal } from "@preact/signals"
import { bridgeAvailable, setSyncStatusListener, vaultRevision } from "./bridge"
import { attachmentKind, findItem, itemsFor } from "./library"
import type { LibraryItem, SearchHit, SearchMode, SyncStatus } from "./types"

export type ReaderTab = "read" | "overview" | "notes" | "cite"

export const selectedCollectionKey = signal("all")
export const selectedItemKey = signal<string | null>(null)
export const query = signal("")
export const searchMode = signal<SearchMode>("hybrid")
export const searchHits = signal<SearchHit[] | null>(null)
export const searchWarning = signal<string | null>(null)
export const readerPage = signal<number | null>(null)
export const conflictsOpen = signal(false)

const demoSync: SyncStatus = {
  state: "idle",
  lastSyncedAt: Date.now() - 2 * 60 * 1000,
  conflicts: 1,
  pending: 2,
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
export const zoteroAccountName = signal<string | null>(null)

export function openSettings(): void {
  settingsOpen.value = true
}

export function closeSettings(): void {
  settingsOpen.value = false
}

export function noteZoteroStatus(status: { connected?: boolean; username?: string | null; userID?: string | null }): void {
  if (!status.connected) {
    zoteroAccountName.value = null
    return
  }
  const name = status.username?.trim() || status.userID?.trim() || ""
  zoteroAccountName.value = name || "已连接"
}

export const visibleItems = computed((): LibraryItem[] => {
  void vaultRevision.value
  const hits = searchHits.value
  if (hits) {
    const ordered: LibraryItem[] = []
    for (const hit of hits) {
      const item = findItem(hit.itemKey)
      if (item) ordered.push(item)
    }
    return ordered
  }
  return itemsFor(selectedCollectionKey.value, query.value)
})

export const selectedItem = computed((): LibraryItem | null => {
  void vaultRevision.value
  const key = selectedItemKey.value
  if (!key) return null
  return findItem(key)
})

export function selectCollection(key: string): void {
  selectedCollectionKey.value = key
  const current = selectedItemKey.value
  if (!current) return
  const stillVisible = itemsFor(key, "").some((item) => item.key === current)
  if (!stillVisible) selectedItemKey.value = null
}

/** Child attachment or note the reader should scroll to and highlight. */
export const focusedChildKey = signal<string | null>(null)

export function selectItem(key: string): void {
  if (selectedItemKey.value !== key) focusedChildKey.value = null
  readerPage.value = null
  selectedItemKey.value = key
}

export function openSearchHit(hit: SearchHit): void {
  selectedItemKey.value = hit.itemKey
  focusedChildKey.value = hit.attachmentKey || null
  readerPage.value = hit.page
  readerTab.value = "read"
}

export function openChild(itemKey: string, childKey: string, kind: "attachment" | "note"): void {
  selectedItemKey.value = itemKey
  focusedChildKey.value = childKey
  if (kind === "note") {
    readerTab.value = "notes"
    return
  }
  const attachment = findItem(itemKey)?.attachments.find((item) => item.key === childKey)
  readerTab.value = attachment && attachmentKind(attachment) === "pdf" ? "read" : "overview"
}

export function moveSelection(delta: number): void {
  const items = visibleItems.value
  if (items.length === 0) return
  const index = items.findIndex((item) => item.key === selectedItemKey.value)
  const next = index < 0 ? (delta > 0 ? 0 : items.length - 1) : Math.min(items.length - 1, Math.max(0, index + delta))
  focusedChildKey.value = null
  selectedItemKey.value = items[next]?.key ?? null
}
