import { signal } from "@preact/signals"
import type { TargetedEvent } from "preact"
import { Fragment } from "preact"
import type { JSX } from "preact"
import { useEffect, useState } from "preact/hooks"
import { bridgeAvailable, callBridge, shellVersion, vaultRevision } from "../bridge"
import { canDropOnCollection, collectionDrop, deleteCollection, dragCarriesItem, dropItemOnCollection, itemDragType, openAddItemModal, openCreateCollectionModal, openRenameCollectionModal } from "../edit-state"
import { childCollections, collectionCount, includeSubcollections, tagHue, tagsInScope, toggleIncludeSubcollections } from "../library"
import { itemsSignal, libraryPhase, vaultName } from "../library-data"
import {
  clearTagFilters,
  conflictsOpen,
  focusMode,
  noteZoteroStatus,
  openSettings,
  selectCollection,
  selectedCollectionKey,
  selectedTags,
  syncStatus,
  toggleTagFilter,
  zoteroAccountName,
} from "../state"
import type { Collection, SyncStatus, ZoteroAccountStatus } from "../types"
import { openContextMenu } from "./ContextMenu"
import { BooksIcon, ChevronIcon, ClockIcon, FolderIcon, GearIcon, PlusIcon, SearchIcon, SidebarIcon, SyncIcon, TrayIcon } from "./Icons"

const openCollections = signal<Record<string, boolean>>({})

function toggleCollection(key: string): void {
  const open = openCollections.value[key] !== false
  openCollections.value = { ...openCollections.value, [key]: !open }
}

const libraryRows: { key: string; name: string; icon: () => JSX.Element }[] = [
  { key: "all", name: "全部文献", icon: () => <BooksIcon /> },
  { key: "recent", name: "最近阅读", icon: () => <ClockIcon /> },
  { key: "unfiled", name: "未归类", icon: () => <TrayIcon /> },
]

function syncedLabel(at: number | null | undefined): string {
  if (!at) return "尚未同步"
  const minutes = Math.max(0, Math.round((Date.now() - at) / 60_000))
  if (minutes < 1) return "刚刚同步"
  return `${minutes} 分钟前`
}

function SyncStatusBlock({
  phase,
  count,
  account,
  version,
}: {
  phase: string
  count: number
  account: string | null
  version: string | null
}) {
  const status = syncStatus.value
  const conflicted = status.conflicts > 0 && status.state !== "syncing"
  const dot =
    status.state === "syncing"
      ? "sync-dot syncing"
      : conflicted
        ? "sync-dot conflict"
        : status.state === "error"
          ? "sync-dot bad"
          : status.state === "idle"
            ? "sync-dot live"
            : "sync-dot"
  const title = phase === "ready" ? vaultName.value || "文献库" : phase === "loading" ? "正在读取" : "样例数据"
  const librarySub = phase === "ready" ? `${count} 篇` : phase === "loading" ? "文献库" : account ? `Zotero · ${account}` : version ? `Quillore ${version}` : "尚未连接文献库"
  const pending = status.pending > 0 ? `${status.pending} 项待推送` : null
  const when = status.state === "syncing" ? "正在同步" : status.state === "offline" ? "离线" : status.state === "error" ? status.message || "同步失败" : syncedLabel(status.lastSyncedAt)
  return (
    <>
      <span className={dot} aria-hidden="true" />
      <span className="sync-copy">
        <span className="sync-title">{title}</span>
        <span className="sync-sub">{librarySub}</span>
        {conflicted ? (
          <button type="button" className="sync-link" onClick={() => (conflictsOpen.value = true)}>
            {status.conflicts} 个冲突
          </button>
        ) : (
          <span className="sync-sub">{pending ? `${when} · ${pending}` : when}</span>
        )}
      </span>
      <button
        type="button"
        className={status.state === "syncing" ? "icon-btn sync-now spinning" : "icon-btn sync-now"}
        title="立即同步"
        aria-label="立即同步"
        disabled={status.state === "syncing" || !bridgeAvailable()}
        onClick={() => {
          if (!bridgeAvailable() || syncStatus.value.state === "syncing") return
          syncStatus.value = { ...syncStatus.value, state: "syncing" }
          void callBridge("sync.runNow", {}, 0).catch(() => undefined)
        }}
      >
        <SyncIcon size={14} />
      </button>
    </>
  )
}

function NavRow({
  id,
  name,
  icon,
  depth,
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
  return (
    <div
      className={targeted ? (drop?.move ? "nav-line drop-target drop-move" : "nav-line drop-target") : "nav-line"}
      style={{ paddingLeft: `${6 + depth * 14}px` }}
      onContextMenu={
        collection
          ? (event) => {
              openContextMenu(event, [
                { type: "item", label: "新建子分类…", onSelect: () => openCreateCollectionModal(collection.key) },
                { type: "item", label: "重命名…", onSelect: () => openRenameCollectionModal(collection) },
                { type: "separator" },
                { type: "item", label: "删除分类…", danger: true, onSelect: () => void deleteCollection(collection.key) },
              ])
            }
          : undefined
      }
      onDragOver={(event) => {
        if (!canDropOnCollection(id) || !dragCarriesItem(event.dataTransfer)) return
        event.preventDefault()
        const move = event.altKey
        if (event.dataTransfer) event.dataTransfer.dropEffect = move ? "move" : "copy"
        const current = collectionDrop.value
        if (!current || current.key !== id || current.move !== move) collectionDrop.value = { key: id, move }
      }}
      onDragLeave={(event) => {
        const next = event.relatedTarget
        if (next instanceof Node && event.currentTarget.contains(next)) return
        if (collectionDrop.value?.key === id) collectionDrop.value = null
      }}
      onDrop={(event) => {
        if (!canDropOnCollection(id)) return
        event.preventDefault()
        const transfer = event.dataTransfer
        const itemKey = transfer?.getData(itemDragType) || ""
        collectionDrop.value = null
        dropItemOnCollection(itemKey, id, event.altKey)
      }}
    >
      {parent ? (
        <button type="button" className="disclosure" aria-label={open ? "折叠分类" : "展开分类"} onClick={() => toggleCollection(id)}>
          <ChevronIcon open={open} size={12} />
        </button>
      ) : (
        <span className="disclosure" aria-hidden="true" />
      )}
      <button
        type="button"
        className={selected ? "nav-row selected" : "nav-row"}
        aria-current={selected ? "true" : undefined}
        data-collection={id}
        onClick={() => selectCollection(id)}
      >
        <span className="nav-icon">{icon}</span>
        <span className="nav-name">{name}</span>
        {targeted ? <span className="drop-hint">{drop?.move ? "移动" : "添加"}</span> : null}
        <span className="nav-count">{collectionCount(id)}</span>
      </button>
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
            {isParent && open ? <CollectionTree parentKey={collection.key} depth={depth + 1} /> : null}
          </Fragment>
        )
      })}
    </>
  )
}

function readTagPanelOpen(): boolean {
  try {
    return window.localStorage.getItem("quillore.tagPanelOpen") !== "false"
  } catch {
    return true
  }
}

function SidebarTagPanel() {
  const [open, setOpen] = useState(readTagPanelOpen)
  const [tagQuery, setTagQuery] = useState("")
  const activeTags = selectedTags.value
  const scoped = tagsInScope(selectedCollectionKey.value)
  const scopedSet = new Set(scoped.map((entry) => entry.tag))
  const combined = [
    ...activeTags.filter((tag) => !scopedSet.has(tag)).map((tag) => ({ tag, count: 0 })),
    ...scoped,
  ]
  const needle = tagQuery.trim().toLowerCase()
  const filtered = needle ? combined.filter((entry) => entry.tag.toLowerCase().includes(needle)) : combined

  if (combined.length === 0) return null

  function toggleOpen(): void {
    const next = !open
    setOpen(next)
    try {
      window.localStorage.setItem("quillore.tagPanelOpen", String(next))
    } catch {
      // Ignore storage access failures.
    }
  }

  return (
    <section className="tag-panel" aria-label="标签筛选">
      <div className="tag-panel-head">
        <button
          type="button"
          className="tag-panel-toggle"
          aria-expanded={open}
          onClick={toggleOpen}
        >
          <ChevronIcon open={open} size={11} />
          <span>标签</span>
          <span className="tag-panel-count">{combined.length}</span>
        </button>
        {activeTags.length > 0 ? (
          <button
            type="button"
            className="tag-clear-btn"
            title="清除已选标签筛选"
            onClick={() => clearTagFilters()}
          >
            清除 ({activeTags.length})
          </button>
        ) : null}
      </div>
      {open ? (
        <>
          <label className="tag-search">
            <SearchIcon size={12} />
            <input
              type="search"
              placeholder="筛选标签"
              aria-label="筛选标签"
              value={tagQuery}
              spellcheck={false}
              onInput={(event: TargetedEvent<HTMLInputElement>) => setTagQuery(event.currentTarget.value)}
              onKeyDown={(event) => {
                if (event.key === "Escape" && tagQuery) {
                  event.stopPropagation()
                  setTagQuery("")
                }
              }}
            />
          </label>
          <div className="tag-cloud">
            {filtered.length === 0 ? (
              <p className="tag-empty">{combined.length === 0 ? "当前分类暂无标签" : "没有匹配的标签"}</p>
            ) : (
              filtered.map(({ tag, count }) => {
                const active = activeTags.includes(tag)
                return (
                  <button
                    key={tag}
                    type="button"
                    className={active ? "tag-filter active" : "tag-filter"}
                    style={{ "--tag-hue": tagHue(tag) }}
                    aria-pressed={active}
                    title={`${tag} (${count} 篇)`}
                    onClick={() => toggleTagFilter(tag)}
                  >
                    <span className="tag-filter-name">{tag}</span>
                    <span className="tag-filter-count">{count}</span>
                  </button>
                )
              })
            )}
          </div>
        </>
      ) : null}
    </section>
  )
}

export function Collections() {
  void vaultRevision.value
  void openCollections.value
  void selectedCollectionKey.value
  const recursive = includeSubcollections.value
  const version = shellVersion.value
  const account = zoteroAccountName.value
  const phase = libraryPhase.value
  const count = itemsSignal.value.length

  useEffect(() => {
    if (!bridgeAvailable()) return
    let cancelled = false
    void callBridge("sync.zoteroStatus")
      .then((result) => {
        if (!cancelled) noteZoteroStatus(result as ZoteroAccountStatus)
      })
      .catch(() => {
        if (!cancelled) noteZoteroStatus({ connected: false })
      })
    void callBridge("sync.status")
      .then((result) => {
        if (cancelled || !result || typeof result !== "object") return
        const row = result as SyncStatus
        if (row.state) syncStatus.value = { ...syncStatus.value, ...row, conflicts: row.conflicts ?? 0, pending: row.pending ?? 0 }
      })
      .catch(() => undefined)
    return () => {
      cancelled = true
    }
  }, [])

  return (
    <nav className="pane sidebar" aria-label="分类">
      <header className="pane-bar sidebar-bar">
        <button type="button" className="icon-btn" title="专注阅读 (⌘\)" aria-label="收起侧栏与列表" onClick={() => (focusMode.value = true)}>
          <SidebarIcon />
        </button>
      </header>
      <div
        className="scroll sidebar-scroll"
        onContextMenu={(event) => {
          if (event.target instanceof Element && event.target.closest("[data-collection], .nav-line, .section-head")) return
          openContextMenu(event, [
            { type: "item", label: "新建分类…", onSelect: () => openCreateCollectionModal(null) },
            { type: "item", label: "新增文献…", onSelect: () => openAddItemModal(null) },
          ])
        }}
      >
        <p className="section-label">文献库</p>
        {libraryRows.map((row) => (
          <NavRow key={row.key} id={row.key} name={row.name} icon={row.icon()} depth={0} parent={false} />
        ))}
        <div className="section-head">
          <p className="section-label">分类</p>
          <div className="section-head-actions">
            <button
              type="button"
              className={recursive ? "section-toggle active" : "section-toggle"}
              aria-pressed={recursive}
              title={recursive ? "已包含子分类文献（点击仅显示当前分类直属文献）" : "仅显示当前分类直属文献（点击包含子分类）"}
              onClick={toggleIncludeSubcollections}
            >
              含子分类
            </button>
            <button
              type="button"
              className="section-add-btn"
              title="新建分类"
              aria-label="新建分类"
              onClick={() => openCreateCollectionModal(null)}
            >
              <PlusIcon size={12} />
            </button>
          </div>
        </div>
        <CollectionTree parentKey={null} depth={0} />
      </div>
      <SidebarTagPanel />
      <footer className="sidebar-foot">
        <SyncStatusBlock phase={phase} count={count} account={account} version={version} />
        <button type="button" className="icon-btn settings-launch" title="设置 (⌘,)" aria-label="设置" onClick={() => openSettings()}>
          <GearIcon />
        </button>
      </footer>
    </nav>
  )
}
