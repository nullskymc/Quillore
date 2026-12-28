import { signal } from "@preact/signals"
import type { TargetedEvent } from "preact"
import { AccessibleIconButton } from "./a11y/AccessibleIconButton"
import { MenuTriggerIconButton } from "./a11y/MenuTriggerButton"
import { Fragment } from "preact"
import type { JSX } from "preact"
import { useEffect, useRef, useState } from "preact/hooks"
import { bridgeAvailable, callBridge, shellVersion, vaultRevision } from "../bridge"
import {
  canDropOnCollection,
  canMoveToCollection,
  collectionDrop,
  deleteCollection,
  deleteTagGlobal,
  dragCarriesItem,
  dropItemsOnCollection,
  endPaperDrag,
  openAddItemModal,
  openCreateCollectionModal,
  openRenameCollectionModal,
  openTagModal,
  readDraggedItemKeys,
  showEditToast,
} from "../edit-state"
import { clearSelectedTagsAriaLabel, formatItemCount, t, type MessageKey } from "../i18n"
import { prefetchSettingsPanel } from "../lib/chunk-prefetch"
import {
  childCollections,
  collectionCount,
  includeSubcollections,
  tagHue,
  tagsInScope,
  toggleIncludeSubcollections,
  trashedCount,
} from "../library"
import { libraryError, libraryPhase, vaultName, type LibraryPhase } from "../library-data"
import { refreshLibrary } from "../load-library"
import { AnchoredPopover } from "./AnchoredPopover"
import { announceAssertive, announcePolite, type AnnouncePoliteness } from "../live-announcer"
import { DisclosureButton, FilterChip } from "./AriaPrimitives"
import {
  accountStatus,
  clearTagFilters,
  conflictsModalOpen,
  focusMode,
  openSettings,
  selectCollection,
  selectedCollectionKey,
  selectedTags,
  syncStatus,
  toggleTagFilter,
} from "../state"
import type { Collection, GoogleDriveStatus, SyncStatus } from "../types"
import { isIdentifierTag } from "../venue-tags"
import {
  handleContextMenuKeyDown,
  openContextMenu,
  openContextMenuForElement,
  toContextMenuId,
  useContextMenuTriggerState,
  type ContextMenuItem,
} from "./ContextMenu"
import {
  BookOpenIcon,
  BooksIcon,
  ChevronIcon,
  CloseIcon,
  FolderIcon,
  GearIcon,
  MoreHorizontalIcon,
  PlusIcon,
  SearchIcon,
  SidebarIcon,
  StarIcon,
  SubcollectionsIcon,
  SyncIcon,
  TrashIcon,
  TrayIcon,
  UserIcon,
} from "./Icons"

export const HOVER_EXPAND_DELAY_MS = 500

export const openCollections = signal<Record<string, boolean>>({})

export type AutoExportBibRule = {
  collectionKey: string
  outputPath: string
  enabled: boolean
}

export const autoExportBibRules = signal<AutoExportBibRule[]>([])
export const pendingAutoExportBibKeys = signal<ReadonlySet<string>>(new Set())

export function isAutoExportBibPending(collectionKey: string): boolean {
  return pendingAutoExportBibKeys.value.has(collectionKey)
}

function restoreAutoExportBibRule(snapshotRules: AutoExportBibRule[], collectionKey: string): void {
  const currentByKey = new Map(autoExportBibRules.value.map((rule) => [rule.collectionKey, rule]))
  const restored: AutoExportBibRule[] = []
  const seen = new Set<string>()
  for (const previous of snapshotRules) {
    const current = currentByKey.get(previous.collectionKey)
    if (current) {
      restored.push(current)
      seen.add(previous.collectionKey)
    } else if (previous.collectionKey === collectionKey) {
      restored.push(previous)
      seen.add(previous.collectionKey)
    }
  }
  for (const current of autoExportBibRules.value) {
    if (!seen.has(current.collectionKey)) restored.push(current)
  }
  autoExportBibRules.value = restored
}

export async function toggleAutoExportBib(collectionKey: string, currentlyBound: boolean): Promise<void> {
  if (!collectionKey || pendingAutoExportBibKeys.value.has(collectionKey)) return
  if (!bridgeAvailable()) {
    showEditToast(t("runInApp"))
    return
  }
  const nextPending = new Set(pendingAutoExportBibKeys.value)
  nextPending.add(collectionKey)
  pendingAutoExportBibKeys.value = nextPending

  const snapshotRules = autoExportBibRules.value
  if (currentlyBound) {
    autoExportBibRules.value = snapshotRules.filter((rule) => rule.collectionKey !== collectionKey)
    showEditToast(t("autoExportBibUnbound"))
  }

  try {
    const res = (await callBridge("collections.setAutoExportBib", {
      collectionKey,
      chooseFile: !currentlyBound,
      enabled: !currentlyBound,
    })) as { cancelled?: boolean; rules?: AutoExportBibRule[] }
    if (res?.cancelled) return
    if (Array.isArray(res?.rules)) autoExportBibRules.value = res.rules
    if (!currentlyBound) {
      showEditToast(t("autoExportBibBound"))
    }
  } catch (error) {
    if (currentlyBound) {
      restoreAutoExportBibRule(snapshotRules, collectionKey)
    }
    showEditToast(error instanceof Error ? error.message : t("operationFailed"))
  } finally {
    const remaining = new Set(pendingAutoExportBibKeys.value)
    if (remaining.delete(collectionKey)) {
      pendingAutoExportBibKeys.value = remaining
    }
  }
}

function toggleCollection(key: string): void {
  const open = openCollections.value[key] !== false
  openCollections.value = { ...openCollections.value, [key]: !open }
}

const libraryRows: { key: string; labelKey: MessageKey; icon: () => JSX.Element }[] = [
  { key: "all", labelKey: "allPapers", icon: () => <BooksIcon /> },
  { key: "recent", labelKey: "recentReads", icon: () => <BookOpenIcon /> },
  { key: "starred", labelKey: "queueStarred", icon: () => <StarIcon /> },
  { key: "unfiled", labelKey: "unfiled", icon: () => <TrayIcon /> },
  { key: "trash", labelKey: "queueTrash", icon: () => <TrashIcon /> },
]

function syncedLabel(at: number | null | undefined): string {
  if (!at) return t("notSyncedYet")
  const minutes = Math.max(0, Math.round((Date.now() - at) / 60_000))
  if (minutes < 1) return t("syncedJustNow")
  return t("minutesAgo", minutes)
}

export interface SyncAnnouncement {
  message: string
  politeness: AnnouncePoliteness
}

export function collectSyncAnnouncements(
  prev: SyncStatus | null,
  next: SyncStatus,
): SyncAnnouncement[] {
  if (!prev) return []

  const announcements: SyncAnnouncement[] = []
  const prevMessage = prev.message?.trim() ?? ""
  const nextMessage = next.message?.trim() ?? ""

  if (next.state === "error") {
    if (prev.state !== "error" || prevMessage !== nextMessage) {
      announcements.push({
        message: nextMessage || t("syncFailed"),
        politeness: "assertive",
      })
    }
  } else if (next.state === "syncing" && prev.state !== "syncing") {
    announcements.push({
      message: t("syncing"),
      politeness: "polite",
    })
  } else if (next.state === "offline" && prev.state !== "offline") {
    announcements.push({
      message: t("offline"),
      politeness: "polite",
    })
  } else if (next.state === "idle" && prev.state === "syncing") {
    announcements.push({
      message: t("syncedJustNow"),
      politeness: "polite",
    })
  }

  if (next.conflicts > 0 && next.conflicts > prev.conflicts) {
    announcements.push({
      message: t("conflictCount", next.conflicts),
      politeness: "polite",
    })
  }

  return announcements
}

export function SyncStatusBlock({
  phase,
  count,
  version,
}: {
  phase: LibraryPhase | string
  count: number
  version: string | null
}) {
  const status = syncStatus.value
  const prevStatusRef = useRef<SyncStatus | null>(null)
  const [retrying, setRetrying] = useState(false)
  const mountedRef = useRef(true)

  useEffect(() => {
    mountedRef.current = true
    return () => {
      mountedRef.current = false
    }
  }, [])

  const handleRetry = async () => {
    if (retrying) return
    setRetrying(true)
    try {
      await refreshLibrary()
    } finally {
      if (mountedRef.current) setRetrying(false)
    }
  }

  useEffect(() => {
    const prev = prevStatusRef.current
    prevStatusRef.current = status
    const announcements = collectSyncAnnouncements(prev, status)
    const polite = announcements.filter((a) => a.politeness === "polite").map((a) => a.message)
    const assertive = announcements.filter((a) => a.politeness === "assertive").map((a) => a.message)
    if (polite.length > 0) announcePolite(polite.join(" · "))
    if (assertive.length > 0) announceAssertive(assertive.join(" · "))
  }, [status.state, status.message, status.conflicts])
  const title =
    phase === "ready"
      ? vaultName.value || t("libraryDefaultName")
      : phase === "loading"
        ? t("loadingStatus")
        : phase === "error"
          ? vaultName.value || t("operationFailed")
          : t("sampleData")
  const librarySub =
    phase === "ready"
      ? formatItemCount(count)
      : phase === "loading"
        ? t("libraryDefaultName")
        : phase === "error"
          ? libraryError.value || t("operationFailed")
          : version
            ? `Quillore ${version}`
            : t("libraryNotConnected")
  const pending = status.pending > 0 ? t("pendingPush", status.pending) : null
  const when =
    status.state === "syncing"
      ? t("syncing")
      : status.state === "offline"
        ? t("offline")
        : status.state === "error"
          ? status.message || t("syncFailed")
          : status.state === "unconfigured"
            ? t("vaultLocalOnlySummary")
            : syncedLabel(status.lastSyncedAt)
  return (
    <>
      <span
        className={
          status.state === "syncing"
            ? "sync-dot syncing"
            : status.conflicts > 0
              ? "sync-dot conflict"
              : status.state === "error" || phase === "error"
                ? "sync-dot bad"
                : status.state === "idle"
                  ? "sync-dot live"
                  : "sync-dot"
        }
        aria-hidden="true"
      />
      <span className="sync-copy">
        <span className="sync-title">{title}</span>
        {phase !== "ready" ? (
          <span className="sync-sub" title={librarySub}>{librarySub}</span>
        ) : null}
        {phase === "error" || libraryError.value ? (
          <button
            type="button"
            className="sync-link"
            disabled={retrying}
            onClick={() => void handleRetry()}
          >
            {retrying ? t("retrying") : t("retry")}
          </button>
        ) : null}
        <span className="sync-sub">{pending ? `${when} · ${pending}` : when}</span>
        {status.conflicts > 0 ? (
          <button
            type="button"
            className="sync-link"
            onClick={() => {
              conflictsModalOpen.value = true
            }}
          >
            {t("conflictCount", status.conflicts)}
          </button>
        ) : null}
      </span>
      <button
        type="button"
        className={status.state === "syncing" ? "icon-btn sync-now spinning" : "icon-btn sync-now"}
        title={t("syncNow")}
        aria-label={t("syncNow")}
        disabled={status.state === "syncing" || !bridgeAvailable()}
        onClick={() => {
          if (!bridgeAvailable() || syncStatus.value.state === "syncing") return
          syncStatus.value = { ...syncStatus.value, state: "syncing" }
          void callBridge("sync.runNow", {}, 0).catch((err) => {
            syncStatus.value = {
              ...syncStatus.value,
              state: "error",
              message: err instanceof Error ? err.message : String(err),
            }
          })
        }}
      >
        <SyncIcon size={15} />
      </button>
    </>
  )
}

function NavRow({
  id,
  name,
  icon,
  parent,
  collection,
}: {
  id: string
  name: string
  icon: JSX.Element
  depth: number
  parent: boolean
  collection?: Collection
}) {
  const selected = selectedCollectionKey.value === id
  const open = openCollections.value[id] !== false
  const drop = collectionDrop.value
  const targeted = drop?.key === id
  const bibRule = autoExportBibRules.value.find((r) => r.collectionKey === id && r.enabled) ?? null
  const trashCount = id === "trash" ? trashedCount() : 0
  const hoverExpandTimerRef = useRef<ReturnType<typeof globalThis.setTimeout> | null>(null)

  const cancelHoverExpand = () => {
    if (hoverExpandTimerRef.current !== null) {
      globalThis.clearTimeout(hoverExpandTimerRef.current)
      hoverExpandTimerRef.current = null
    }
  }

  useEffect(() => {
    if (open || !parent) cancelHoverExpand()
  }, [open, parent])

  useEffect(() => {
    const onGlobalDragEnd = () => cancelHoverExpand()
    window.addEventListener("dragend", onGlobalDragEnd)
    window.addEventListener("drop", onGlobalDragEnd)
    return () => {
      window.removeEventListener("dragend", onGlobalDragEnd)
      window.removeEventListener("drop", onGlobalDragEnd)
      cancelHoverExpand()
    }
  }, [])
  const hasMenu = Boolean(collection) || id === "all"
  const menuId = toContextMenuId("collection-menu", id)
  const menuTrigger = useContextMenuTriggerState(hasMenu ? menuId : null)

  const buildNavMenuItems = (): ContextMenuItem[] => {
    if (collection) {
      return [
        { type: "item", label: t("newSubcollectionDots"), onSelect: () => openCreateCollectionModal(collection.key) },
        { type: "item", label: t("renameDots"), onSelect: () => openRenameCollectionModal(collection) },
        {
          type: "item",
          label: bibRule ? t("unbindAutoExportBib") : t("bindAutoExportBib"),
          disabled: isAutoExportBibPending(collection.key),
          onSelect: () => void toggleAutoExportBib(collection.key, Boolean(bibRule)),
        },
        { type: "separator" },
        { type: "item", label: t("deleteCollectionDots"), danger: true, onSelect: () => void deleteCollection(collection.key) },
      ]
    }
    if (id === "all") {
      return [
        {
          type: "item",
          label: bibRule ? t("unbindAutoExportBib") : t("bindAutoExportBib"),
          disabled: isAutoExportBibPending("all"),
          onSelect: () => void toggleAutoExportBib("all", Boolean(bibRule)),
        },
      ]
    }
    return []
  }
  return (
    <div
      className={[
        "nav-line",
        collection ? "is-collection" : "is-library",
        targeted ? "drop-target" : "",
        targeted && drop?.move ? "drop-move" : "",
        hasMenu ? "has-menu" : "",
      ]
        .filter(Boolean)
        .join(" ")}
      onContextMenu={
        hasMenu
          ? (event) => {
              openContextMenu(event, buildNavMenuItems(), { triggerId: menuId, menuId })
            }
          : undefined
      }
      onKeyDown={
        hasMenu
          ? (event) => {
              handleContextMenuKeyDown(event, buildNavMenuItems, { triggerId: menuId, menuId })
            }
          : undefined
      }
      onDragOver={(event) => {
        if (!canDropOnCollection(id) || !dragCarriesItem(event.dataTransfer)) return
        event.preventDefault()
        const move = canMoveToCollection(id, event.altKey)
        if (event.dataTransfer) event.dataTransfer.dropEffect = move ? "move" : "copy"
        const current = collectionDrop.value
        if (!current || current.key !== id || current.move !== move) collectionDrop.value = { key: id, move }
        if (parent && !open && hoverExpandTimerRef.current === null) {
          hoverExpandTimerRef.current = globalThis.setTimeout(() => {
            hoverExpandTimerRef.current = null
            if (openCollections.value[id] === false) {
              openCollections.value = { ...openCollections.value, [id]: true }
            }
          }, HOVER_EXPAND_DELAY_MS)
        }
      }}
      onDragLeave={(event) => {
        const next = event.relatedTarget
        if (next instanceof Node && event.currentTarget.contains(next)) return
        cancelHoverExpand()
        if (collectionDrop.value?.key === id) collectionDrop.value = null
      }}
      onDrop={(event) => {
        if (!canDropOnCollection(id)) return
        event.preventDefault()
        cancelHoverExpand()
        const itemKeys = readDraggedItemKeys(event.dataTransfer)
        endPaperDrag()
        dropItemsOnCollection(itemKeys, id, event.altKey)
      }}
    >
      {parent ? (
        <DisclosureButton
          className="disclosure"
          expanded={open}
          controls={`collection-children-${id}`}
          aria-label={open ? t("collapseCollection") : t("expandCollection")}
          onClick={() => toggleCollection(id)}
        >
          <ChevronIcon open={open} size={12} />
        </DisclosureButton>
      ) : collection ? (
        <span className="nav-disclosure-spacer" aria-hidden="true" />
      ) : null}
      <button
        type="button"
        className={selected ? "nav-row selected" : "nav-row"}
        aria-current={selected ? "true" : undefined}
        data-collection={id}
        title={name}
        onClick={() => selectCollection(id)}
      >
        <span className="nav-icon" data-nav-kind={collection ? "collection" : id}>{icon}</span>
        <span className="nav-name">{name}</span>
        {bibRule ? <span className="bib-bound-dot" role="img" title={bibRule.outputPath} aria-label={bibRule.outputPath} /> : null}
        {targeted ? <span className="drop-hint">{drop?.move ? t("dropMove") : t("dropAdd")}</span> : null}
        {id === "trash" ? (
          trashCount > 0 ? <span className="nav-count warn">{trashCount}</span> : null
        ) : (
          <span className="nav-count">{collectionCount(id)}</span>
        )}
      </button>
      {hasMenu ? (
        <MenuTriggerIconButton
          size="1"
          variant="ghost"
          color="gray"
          className="nav-row-more"
          label={t("collectionActionsAria", name)}
          expanded={menuTrigger.expanded}
          controls={menuTrigger.controls}
          onClick={(event) => {
            event.stopPropagation()
            openContextMenuForElement(event.currentTarget as HTMLElement, buildNavMenuItems(), {
              triggerId: menuId,
              menuId,
            })
          }}
        >
          <MoreHorizontalIcon size={13} />
        </MenuTriggerIconButton>
      ) : null}
    </div>
  )
}

function CollectionTree({ parentKey, depth }: { parentKey: string | null; depth: number }) {
  const openMap = openCollections.value
  return (
    <>
      {childCollections(parentKey).map((collection) => {
        const isParent = childCollections(collection.key).length > 0
        const open = openMap[collection.key] !== false
        return (
          <Fragment key={collection.key}>
            <NavRow id={collection.key} name={collection.name} icon={<FolderIcon />} depth={depth} parent={isParent} collection={collection} />
            {isParent && open ? (
              <div id={`collection-children-${collection.key}`} className="nav-tree-children">
                <CollectionTree parentKey={collection.key} depth={depth + 1} />
              </div>
            ) : null}
          </Fragment>
        )
      })}
    </>
  )
}

const TAG_POPOVER_IGNORE_SELECTORS = [".ctx-menu"] as const

function SidebarTagFilterItem({ tag, count, active }: { tag: string; count: number; active: boolean }) {
  const tagMenuId = toContextMenuId("tag-menu", tag)
  const tagMenuTrigger = useContextMenuTriggerState(tagMenuId)
  const buildTagMenuItems = (): ContextMenuItem[] => [
    { type: "item", label: t("renameTagAction"), onSelect: () => openTagModal("rename", tag) },
    { type: "item", label: t("mergeTagAction"), onSelect: () => openTagModal("merge", tag) },
    { type: "separator" },
    { type: "item", label: t("deleteTagAction"), danger: true, onSelect: () => void deleteTagGlobal(tag) },
  ]
  return (
    <span
      className="tag-filter-item"
      onContextMenu={(event) => {
        openContextMenu(event, buildTagMenuItems(), { triggerId: tagMenuId, menuId: tagMenuId })
      }}
      onKeyDown={(event) => {
        handleContextMenuKeyDown(event, buildTagMenuItems, { triggerId: tagMenuId, menuId: tagMenuId })
      }}
    >
      <button
        type="button"
        className={active ? "tag-filter active" : "tag-filter"}
        style={{ "--tag-hue": tagHue(tag) }}
        aria-pressed={active}
        title={`${tag} (${formatItemCount(count)})`}
        onClick={() => toggleTagFilter(tag)}
      >
        <span className="tag-filter-name">{tag}</span>
        <span className="tag-filter-count">{count}</span>
      </button>
      <MenuTriggerIconButton
        size="1"
        variant="ghost"
        color="gray"
        className="tag-filter-more"
        label={t("tagActionsAria", tag)}
        expanded={tagMenuTrigger.expanded}
        controls={tagMenuTrigger.controls}
        onClick={(event) => {
          event.stopPropagation()
          openContextMenuForElement(event.currentTarget as HTMLElement, buildTagMenuItems(), {
            triggerId: tagMenuId,
            menuId: tagMenuId,
          })
        }}
      >
        <MoreHorizontalIcon size={11} />
      </MenuTriggerIconButton>
    </span>
  )
}

function SidebarTagPanel() {
  const [open, setOpen] = useState(false)
  const [tagQuery, setTagQuery] = useState("")
  const [showIdTags, setShowIdTags] = useState(false)
  const panelRef = useRef<HTMLElement>(null)
  const triggerRef = useRef<HTMLButtonElement>(null)
  const searchInputRef = useRef<HTMLInputElement>(null)

  const activeTags = selectedTags.value
  const scoped = tagsInScope(selectedCollectionKey.value)
  const scopedSet = new Set(scoped.map((entry) => entry.tag))
  const combined = [
    ...activeTags.filter((tag) => !scopedSet.has(tag)).map((tag) => ({ tag, count: 0 })),
    ...scoped,
  ]
  const idTags = combined.filter((entry) => isIdentifierTag(entry.tag))
  const normalTags = combined.filter((entry) => !isIdentifierTag(entry.tag) || activeTags.includes(entry.tag))
  const needle = tagQuery.trim().toLowerCase()
  const baseList = needle || showIdTags ? combined : normalTags
  const filtered = needle ? baseList.filter((entry) => entry.tag.toLowerCase().includes(needle)) : baseList
  const hiddenIdCount = idTags.filter((entry) => !activeTags.includes(entry.tag)).length

  if (combined.length === 0) return null

  return (
    <section ref={panelRef} className="tag-panel" aria-label={t("tagFilterLabel")}>
      <div className="tag-panel-head">
        <button
          ref={triggerRef}
          type="button"
          className={open ? "tag-panel-toggle active" : "tag-panel-toggle"}
          aria-expanded={open}
          onClick={() => setOpen((prev) => !prev)}
        >
          <ChevronIcon open={open} size={11} />
          <span>{t("tags")}</span>
          <span className="tag-panel-count">{normalTags.length}</span>
        </button>
        {activeTags.length > 0 ? (
          <button
            type="button"
            className="tag-clear-btn"
            title={clearSelectedTagsAriaLabel(activeTags.length)}
            aria-label={clearSelectedTagsAriaLabel(activeTags.length)}
            onClick={() => clearTagFilters()}
          >
            <CloseIcon size={10} />
            <span>{activeTags.length}</span>
          </button>
        ) : null}
      </div>

      {activeTags.length > 0 ? (
        <div className="tag-panel-active-row">
          {activeTags.map((tag) => (
            <FilterChip
              key={tag}
              className="tag-filter active"
              style={{ "--tag-hue": tagHue(tag) }}
              removeLabel={t("removeTagFilterAria", tag)}
              title={t("removeTagFilterAria", tag)}
              iconSize={9}
              onClick={() => toggleTagFilter(tag)}
            >
              <span className="tag-filter-name">{tag}</span>
            </FilterChip>
          ))}
        </div>
      ) : null}

      <AnchoredPopover
        open={open}
        onClose={() => setOpen(false)}
        anchorRef={panelRef}
        triggerRef={triggerRef}
        ignoreOutsideRefs={[panelRef]}
        ignoreOutsideSelectors={TAG_POPOVER_IGNORE_SELECTORS}
        side="right"
        align="end"
        offset={8}
        padding={12}
        initialFocusRef={searchInputRef}
        className="tag-popover"
        role="dialog"
        ariaLabel={t("tagFilterLabel")}
      >
        <label className="tag-search">
          <SearchIcon size={12} />
          <input
            ref={searchInputRef}
            type="search"
            placeholder={t("filterTags")}
            aria-label={t("filterTags")}
            value={tagQuery}
            spellcheck={false}
            onInput={(event: TargetedEvent<HTMLInputElement>) => setTagQuery(event.currentTarget.value)}
            onKeyDown={(event) => {
              if (event.isComposing) return
              if (event.key === "Escape" && tagQuery) {
                event.preventDefault()
                event.stopPropagation()
                setTagQuery("")
              }
            }}
          />
        </label>
        <div className="tag-cloud scroll">
          {filtered.length === 0 ? (
            <p className="tag-empty">{combined.length === 0 ? t("noTagsInCollection") : t("noMatchingTags")}</p>
          ) : (
            filtered.map(({ tag, count }) => (
              <SidebarTagFilterItem key={tag} tag={tag} count={count} active={activeTags.includes(tag)} />
            ))
          )}
        </div>
        {!needle && hiddenIdCount > 0 ? (
          <div className="tag-popover-foot">
            <button
              type="button"
              className="tag-id-toggle"
              onClick={() => setShowIdTags((prev) => !prev)}
            >
              {showIdTags ? t("hideIdTags") : t("showIdTagsCount", hiddenIdCount)}
            </button>
          </div>
        ) : null}
      </AnchoredPopover>
    </section>
  )
}

export function Collections({
  inDrawer = false,
  onCloseDrawer,
  collapsed = false,
}: {
  inDrawer?: boolean
  onCloseDrawer?: () => void
  collapsed?: boolean
} = {}) {
  const revision = vaultRevision.value
  void openCollections.value
  void selectedCollectionKey.value
  const recursive = includeSubcollections.value
  const version = shellVersion.value
  const phase = libraryPhase.value
  const count = collectionCount("all")

  useEffect(() => {
    const onDragFinish = () => endPaperDrag()
    window.addEventListener("dragend", onDragFinish)
    window.addEventListener("drop", onDragFinish)
    return () => {
      window.removeEventListener("dragend", onDragFinish)
      window.removeEventListener("drop", onDragFinish)
    }
  }, [])

  useEffect(() => {
    if (!bridgeAvailable()) return
    void callBridge("settings.get")
      .then((res) => {
        if (res && typeof res === "object" && Array.isArray((res as { autoExportBib?: unknown }).autoExportBib)) {
          autoExportBibRules.value = (res as { autoExportBib: AutoExportBibRule[] }).autoExportBib
        }
      })
      .catch(() => undefined)
  }, [revision])

  useEffect(() => {
    if (!bridgeAvailable()) return
    let cancelled = false
    void callBridge("sync.status")
      .then((result) => {
        if (cancelled || !result || typeof result !== "object") return
        const row = result as SyncStatus
        if (row.state) syncStatus.value = { ...syncStatus.value, ...row, conflicts: row.conflicts ?? 0, pending: row.pending ?? 0 }
      })
      .catch(() => undefined)
    void callBridge("settings.googleDriveStatus")
      .then((result) => {
        if (!cancelled && result && typeof result === "object") {
          accountStatus.value = result as GoogleDriveStatus
        }
      })
      .catch(() => undefined)
    return () => {
      cancelled = true
    }
  }, [])

  const account = accountStatus.value
  const accountSignedIn = account?.state === "signedIn"
  const accountLabel = accountSignedIn
    ? (account?.displayName?.trim() || account?.email?.trim() || t("accountConnectedFallback"))
    : t("sidebarSignInBtn")
  const accountInitial = (accountLabel[0] || "G").toUpperCase()

  return (
    <nav
      className="pane sidebar"
      aria-label={t("collections")}
      aria-hidden={!inDrawer && collapsed ? "true" : undefined}
    >
      <div className="sidebar-inner">
        <header className="pane-bar sidebar-bar">
        <span className="sidebar-brand" aria-hidden="true">quillore</span>
        <AccessibleIconButton
          size="1"
          variant="ghost"
          color="gray"
          title={t("hideSidebarShortcut")}
          label={t("hideSidebar")}
          onClick={() => {
            if (inDrawer) {
              onCloseDrawer?.()
            } else {
              focusMode.value = true
            }
          }}
        >
          <SidebarIcon size={15} />
        </AccessibleIconButton>
      </header>
      <div
        className="scroll sidebar-scroll"
        onContextMenu={(event) => {
          if (event.target instanceof Element && event.target.closest("[data-collection], .nav-line, .section-head")) return
          openContextMenu(event, [
            { type: "item", label: t("newCollectionDots"), onSelect: () => openCreateCollectionModal(null) },
            { type: "item", label: t("addItemDots"), onSelect: () => openAddItemModal(null) },
          ])
        }}
      >
        <p className="section-label">{t("library")}</p>
        {libraryRows.map((row) => (
          <NavRow key={row.key} id={row.key} name={t(row.labelKey)} icon={row.icon()} depth={0} parent={false} />
        ))}
        <div className="section-head">
          <p className="section-label">{t("collections")}</p>
          <div className="section-head-actions">
            <button
              type="button"
              className={recursive ? "section-toggle active" : "section-toggle"}
              aria-pressed={recursive}
              aria-label={t("includeSubcollections")}
              title={recursive ? t("includeSubcollectionsActiveTitle") : t("includeSubcollectionsInactiveTitle")}
              onClick={toggleIncludeSubcollections}
            >
              <SubcollectionsIcon size={13} />
            </button>
            <button
              type="button"
              className="section-add-btn"
              title={t("newCollection")}
              aria-label={t("newCollection")}
              onClick={() => openCreateCollectionModal(null)}
            >
              <PlusIcon size={13} />
            </button>
          </div>
        </div>
        <CollectionTree parentKey={null} depth={0} />
      </div>
      <SidebarTagPanel />
      <button
        type="button"
        className={accountSignedIn ? "sidebar-account signed-in" : "sidebar-account"}
        onPointerEnter={prefetchSettingsPanel}
        onFocus={prefetchSettingsPanel}
        onClick={() => openSettings("account")}
        title={accountSignedIn ? (account?.email || accountLabel) : t("sidebarSignInTitle")}
      >
        <span className="sidebar-account-avatar" aria-hidden="true">
          {accountSignedIn ? accountInitial : <UserIcon size={13} />}
        </span>
        <span className="sidebar-account-copy">
          <span className="sidebar-account-name">{accountLabel}</span>
          {accountSignedIn && account?.displayName?.trim() && account?.email?.trim() ? (
            <span className="sidebar-account-sub">{account.email.trim()}</span>
          ) : null}
        </span>
      </button>
      <footer className="sidebar-foot">
        <SyncStatusBlock phase={phase} count={count} version={version} />
        <button
          type="button"
          className="icon-btn settings-launch"
          title={t("settingsTitleShortcut")}
          aria-label={t("settings")}
          onPointerEnter={prefetchSettingsPanel}
          onFocus={prefetchSettingsPanel}
          onClick={() => openSettings()}
        >
          <GearIcon size={15} />
        </button>
      </footer>
      </div>
    </nav>
  )
}
