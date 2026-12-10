import type { TargetedEvent } from "preact"
import { useEffect, useRef } from "preact/hooks"
import { bridgeAvailable, callBridge } from "../bridge"
import {
  addItemCollection,
  approveNoteLeave,
  attachPdfToItem,
  beginNoteEdit,
  collectionDrop,
  deleteAttachment,
  deleteItem,
  itemDragType,
  noteDraftDirty,
  openAddItemModal,
  openEditItemModal,
  removeItemCollection,
  revealAttachment,
  revealItemFolder,
  showEditToast,
} from "../edit-state"
import {
  attachmentKind,
  attachmentSummary,
  authorShort,
  availability,
  availabilityLabel,
  bibtex,
  citeKey,
  collectionName,
  collectionPath,
  primaryPdf,
  tagHue,
} from "../library"
import { collectionsSignal, libraryPhase } from "../library-data"
import { runLibrarySearch } from "../search"
import {
  clearTagFilters,
  expandedItemKeys,
  focusedChildKey,
  listDensity,
  openChild,
  openItemPdf,
  openItemTab,
  openSearchHit,
  openTabs,
  query,
  searchHits,
  searchMode,
  searchWarning,
  selectItem,
  selectedCollectionKey,
  selectedItemKey,
  selectedTags,
  setListDensity,
  setSortBy,
  sortBy,
  sortDir,
  toggleItemExpanded,
  toggleSortDir,
  toggleTagFilter,
  visibleItems,
} from "../state"
import type { ListDensity, SortBy, SortDir } from "../state"
import type { LibraryItem, SearchMode } from "../types"
import { copyToClipboard, safeExternalUrl } from "./Annotations"
import { AttachmentIcon, AvailabilityIcon } from "./Children"
import { openContextMenu } from "./ContextMenu"
import type { ContextMenuItem } from "./ContextMenu"
import { ChevronIcon, NoteIcon, PlusIcon, SearchIcon } from "./Icons"

const modes: { id: SearchMode; label: string }[] = [
  { id: "hybrid", label: "混合" },
  { id: "semantic", label: "语义" },
  { id: "lexical", label: "关键词" },
]

const sortOptions: { id: SortBy; label: string }[] = [
  { id: "added", label: "添加时间" },
  { id: "year", label: "年份" },
  { id: "title", label: "题名" },
  { id: "author", label: "作者" },
]

const densities: { id: ListDensity; label: string }[] = [
  { id: "compact", label: "紧凑" },
  { id: "card", label: "卡片" },
]

function SortArrow({ dir }: { dir: SortDir }) {
  return (
    <svg
      className="icon"
      width={12}
      height={12}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.5"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      {dir === "asc" ? (
        <>
          <path d="M8 12.5 V3.5" />
          <path d="M4.5 6.8 L8 3.3 L11.5 6.8" />
        </>
      ) : (
        <>
          <path d="M8 3.5 V12.5" />
          <path d="M4.5 9.2 L8 12.7 L11.5 9.2" />
        </>
      )}
    </svg>
  )
}

function renderRowTags(tags: string[], maxTags: number) {
  if (tags.length === 0) return null
  const shown = tags.slice(0, maxTags)
  const overflow = tags.length - shown.length
  return (
    <>
      {shown.map((tag) => (
        <span key={tag} className="tag" style={{ "--tag-hue": tagHue(tag) }}>
          {tag}
        </span>
      ))}
      {overflow > 0 ? (
        <span className="tag tag-more" title={tags.join(" · ")}>
          +{overflow}
        </span>
      ) : null}
    </>
  )
}

function escapeRegExp(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
}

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

export const searchInput = { current: null as HTMLInputElement | null }

const VIRTUAL_COLLECTIONS = new Set(["all", "recent", "unfiled"])

function itemExternalUrl(item: LibraryItem): string | null {
  const direct = safeExternalUrl(item.url)
  if (direct) return direct
  const doi = item.doi?.trim()
  if (doi) return `https://doi.org/${doi}`
  const arxiv = item.arxiv?.trim()
  if (arxiv) return `https://arxiv.org/abs/${arxiv}`
  return null
}

function openExternalUrl(url: string): void {
  if (bridgeAvailable()) {
    void callBridge("system.openExternal", { url }).catch(() => {
      window.open(url, "_blank", "noopener,noreferrer")
    })
    return
  }
  window.open(url, "_blank", "noopener,noreferrer")
}

export function ItemList() {
  const items = visibleItems.value
  const hits = searchHits.value
  const current = selectedItemKey.value
  const activeCollection = selectedCollectionKey.value
  const activeRealCollectionKey = VIRTUAL_COLLECTIONS.has(activeCollection) ? null : activeCollection
  const activeTags = selectedTags.value
  const density = listDensity.value
  const expandedMap = expandedItemKeys.value
  const openTabByKey = new Map(openTabs.value.map((tab) => [tab.itemKey, tab]))
  const listRef = useRef<HTMLDivElement>(null)
  const searching = hits !== null

  useEffect(() => {
    if (!current) return
    listRef.current?.querySelector(`[data-item="${current}"]`)?.scrollIntoView({ block: "nearest" })
  }, [current])

  useEffect(() => {
    const text = query.value.trim()
    if (!text) {
      searchHits.value = null
      searchWarning.value = null
      return
    }
    const timer = window.setTimeout(() => {
      void runLibrarySearch()
    }, 300)
    return () => window.clearTimeout(timer)
  }, [query.value, searchMode.value, selectedCollectionKey.value])

  return (
    <section className="pane list" aria-label="文献列表">
      <header className="pane-bar list-bar">
        <h2 className="list-title">{searching ? "检索结果" : collectionName(selectedCollectionKey.value)}</h2>
        <span className="list-count">{items.length} 篇</span>
        <button
          type="button"
          className="icon-btn list-add-btn"
          title="新增文献 (⌘N)"
          aria-label="新增文献"
          onClick={() => openAddItemModal(activeRealCollectionKey)}
        >
          <PlusIcon size={15} />
        </button>
      </header>
      <div className="search-wrap">
        <label className="search">
          <SearchIcon size={14} />
          <input
            ref={(node) => {
              searchInput.current = node
            }}
            type="search"
            placeholder="搜索题名、作者或标签"
            aria-label="搜索文献"
            value={query.value}
            spellcheck={false}
            onInput={(event: TargetedEvent<HTMLInputElement>) => {
              searchHits.value = null
              query.value = event.currentTarget.value
            }}
          />
          {query.value ? null : <kbd>⌘K</kbd>}
        </label>
        <div className="search-modes" role="radiogroup" aria-label="检索模式" hidden={!query.value.trim()}>
          <div className="segmented">
            {modes.map((mode) => (
              <button
                key={mode.id}
                type="button"
                role="radio"
                aria-checked={searchMode.value === mode.id}
                className={searchMode.value === mode.id ? "segment active" : "segment"}
                onClick={() => {
                  searchHits.value = null
                  searchMode.value = mode.id
                }}
              >
                {mode.label}
              </button>
            ))}
          </div>
        </div>
        <div className="list-toolbar">
          {searching ? (
            <span className="sort-search-label">按相关度排序</span>
          ) : (
            <div className="sort-control">
              <select
                className="sort-select"
                aria-label="排序方式"
                value={sortBy.value}
                onChange={(event: TargetedEvent<HTMLSelectElement>) => {
                  setSortBy(event.currentTarget.value as SortBy)
                }}
              >
                {sortOptions.map((option) => (
                  <option key={option.id} value={option.id}>
                    {option.label}
                  </option>
                ))}
              </select>
              <button
                type="button"
                className="sort-dir-btn"
                title={sortDir.value === "asc" ? "当前升序，点击切换降序" : "当前降序，点击切换升序"}
                aria-label={sortDir.value === "asc" ? "切换为降序" : "切换为升序"}
                onClick={toggleSortDir}
              >
                <SortArrow dir={sortDir.value} />
              </button>
            </div>
          )}
          <div className="segmented density-switch" role="radiogroup" aria-label="列表密度">
            {densities.map((entry) => (
              <button
                key={entry.id}
                type="button"
                role="radio"
                aria-checked={density === entry.id}
                className={density === entry.id ? "segment active" : "segment"}
                onClick={() => setListDensity(entry.id)}
              >
                {entry.label}
              </button>
            ))}
          </div>
        </div>
        {activeTags.length > 0 ? (
          <div className="active-tags-bar" aria-label="已选标签">
            {activeTags.map((tag) => (
              <button
                key={tag}
                type="button"
                className="active-tag-chip"
                style={{ "--tag-hue": tagHue(tag) }}
                title={`移除标签筛选：${tag}`}
                onClick={() => toggleTagFilter(tag)}
              >
                <span>{tag}</span>
                <span aria-hidden="true">×</span>
              </button>
            ))}
            <button type="button" className="tag-clear-btn" onClick={clearTagFilters}>
              清除
            </button>
          </div>
        ) : null}
        {searchWarning.value ? <p className="search-note">{searchWarning.value}</p> : null}
      </div>
      <div
        className="scroll list-scroll"
        ref={listRef}
        onContextMenu={(event) => {
          if (event.target instanceof Element && event.target.closest(".row, .child-row")) return
          openContextMenu(event, [
            {
              type: "item",
              label: "新增文献…",
              shortcut: "⌘N",
              onSelect: () => openAddItemModal(activeRealCollectionKey),
            },
          ])
        }}
      >
        {libraryPhase.value === "loading" ? (
          <div className="list-empty">
            <p>正在读取文献库</p>
          </div>
        ) : items.length === 0 ? (
          <div className="list-empty">
            <p>{searching ? "没有检索到文献" : "没有匹配的文献"}</p>
            {query.value || activeTags.length > 0 ? (
              <p className="list-empty-sub">
                {activeTags.length > 0 ? "试试清除部分标签筛选，或切换到「全部文献」。" : "试试更短的关键词，或切换到「全部文献」。"}
              </p>
            ) : null}
          </div>
        ) : (
          items.map((item) => {
            const hit = hits?.find((entry) => entry.itemKey === item.key)
            const selected = item.key === current
            const openTab = openTabByKey.get(item.key)
            const pdf = primaryPdf(item)
            const status = pdf ? availability(pdf) : null
            const hasSnippet = Boolean(hit?.snippet && hit.snippet.trim() !== item.title.trim())
            const hasExtraChildren = item.attachments.length > 1 || item.notes.length > 0 || (item.attachments.length > 0 && !pdf)
            const expanded = hasExtraChildren && Boolean(expandedMap[item.key])
            const extraParts: string[] = []
            if (item.attachments.length > 1) extraParts.push(`${item.attachments.length} 附件`)
            else if (item.attachments.length === 1 && !pdf) extraParts.push(...attachmentSummary(item))
            if (item.notes.length > 0) extraParts.push(`${item.notes.length} 笔记`)
            const extraLabel = extraParts.join(" · ")
            const byline = [authorShort(item.authors), item.year > 0 ? String(item.year) : "", item.venue].filter(Boolean).join(" · ")
            const compactMeta = [authorShort(item.authors), item.year > 0 ? String(item.year) : ""].filter(Boolean).join(" · ")
            const rowClass = [
              "row",
              selected ? "selected" : "",
              density === "compact" ? "compact" : "",
            ]
              .filter(Boolean)
              .join(" ")
            const groupClass = [
              "row-group",
              density === "compact" ? "compact" : "",
              selected ? "open" : "",
              expanded ? "expanded" : "",
            ]
              .filter(Boolean)
              .join(" ")

            return (
              <div key={item.key} className={groupClass}>
                <div
                  className={rowClass}
                  data-item={item.key}
                  draggable
                  onMouseDown={(event) => {
                    if (event.button === 1) event.preventDefault()
                  }}
                  onAuxClick={(event) => {
                    if (event.button !== 1) return
                    event.preventDefault()
                    event.stopPropagation()
                    openItemTab(item.key, { pinned: true, view: pdf ? "read" : "overview" })
                  }}
                  onDragStart={(event) => {
                    event.dataTransfer?.setData(itemDragType, item.key)
                    event.dataTransfer?.setData("text/plain", item.key)
                    if (event.dataTransfer) event.dataTransfer.effectAllowed = "copyMove"
                  }}
                  onDragEnd={() => {
                    collectionDrop.value = null
                  }}
                  onContextMenu={(event) => {
                    if (item.key !== current && !noteDraftDirty()) {
                      selectItem(item.key)
                    }
                    const targetCollections = collectionsSignal.value
                      .filter((collection) => !item.collectionKeys.includes(collection.key))
                      .map(
                        (collection): ContextMenuItem => ({
                          type: "item",
                          label: collectionPath(collection.key) || collection.name,
                          onSelect: () => addItemCollection(item.key, collection.key),
                        }),
                      )
                    const inActiveRealCollection =
                      activeRealCollectionKey !== null && item.collectionKeys.includes(activeRealCollectionKey)
                    const externalUrl = itemExternalUrl(item)
                    const menuItems: ContextMenuItem[] = [
                      pdf
                        ? {
                            type: "item",
                            label: "打开 PDF 阅读",
                            onSelect: () => {
                              if (item.key !== selectedItemKey.value && !approveNoteLeave()) return
                              openItemPdf(item.key)
                            },
                          }
                        : {
                            type: "item",
                            label: "打开 PDF 阅读",
                            disabled: true,
                          },
                      {
                        type: "item",
                        label: "在新标签页打开",
                        onSelect: () => {
                          if (item.key !== selectedItemKey.value && !approveNoteLeave()) return
                          openItemTab(item.key, { pinned: true, view: pdf ? "read" : "overview" })
                        },
                      },
                      {
                        type: "item",
                        label: "编辑文献信息…",
                        onSelect: () => openEditItemModal(item),
                      },
                      {
                        type: "item",
                        label: "附加本地 PDF…",
                        onSelect: () => void attachPdfToItem(item.key),
                      },
                      {
                        type: "item",
                        label: "新建笔记",
                        onSelect: () => {
                          if (item.key !== selectedItemKey.value && !approveNoteLeave()) return
                          openItemTab(item.key, { pinned: true, view: "notes" })
                          beginNoteEdit(item.key, null)
                        },
                      },
                      { type: "separator" },
                      {
                        type: "item",
                        label: "添加到分类",
                        disabled: targetCollections.length === 0,
                        children: targetCollections.length > 0 ? targetCollections : undefined,
                      },
                      ...(inActiveRealCollection
                        ? [
                            {
                              type: "item" as const,
                              label: "从当前分类移除",
                              onSelect: () => removeItemCollection(item.key, activeRealCollectionKey),
                            },
                          ]
                        : []),
                      { type: "separator" },
                      pdf && status === "local"
                        ? {
                            type: "item",
                            label: "在 Finder 中显示 PDF",
                            onSelect: () => void revealAttachment(pdf.key),
                          }
                        : {
                            type: "item",
                            label: "在 Finder 中显示文件夹",
                            onSelect: () => void revealItemFolder(item.key),
                          },
                      {
                        type: "item",
                        label: "复制 BibTeX",
                        onSelect: () => {
                          void copyToClipboard(bibtex(item)).then(() => showEditToast("已复制 BibTeX"))
                        },
                      },
                      {
                        type: "item",
                        label: "复制引用键",
                        onSelect: () => {
                          void copyToClipboard(citeKey(item)).then(() => showEditToast("已复制引用键"))
                        },
                      },
                      ...(externalUrl
                        ? [
                            {
                              type: "item" as const,
                              label: "打开链接",
                              onSelect: () => openExternalUrl(externalUrl),
                            },
                          ]
                        : []),
                      { type: "separator" },
                      {
                        type: "item",
                        label: "删除文献…",
                        danger: true,
                        onSelect: () => void deleteItem(item.key),
                      },
                    ]
                    openContextMenu(event, menuItems)
                  }}
                >
                  <button
                    type="button"
                    className="row-trigger"
                    aria-current={selected ? "true" : undefined}
                    onClick={() => {
                      const leaving = item.key !== current || hit != null
                      if (leaving && !approveNoteLeave()) return
                      if (hit) openSearchHit(hit)
                      else selectItem(item.key)
                    }}
                    onDblClick={() => {
                      if (item.key !== current && !approveNoteLeave()) return
                      openItemPdf(item.key)
                    }}
                  >
                    {density === "compact" ? (
                      <>
                        <span className="row-compact-line">
                          <span className="row-title" title={item.title}>{item.title}</span>
                          <span className="row-compact-right">
                            {openTab ? (
                              <span
                                className={openTab.pinned ? "row-tab-dot" : "row-tab-dot preview"}
                                title={openTab.pinned ? "已在标签页打开" : "当前预览标签"}
                                aria-hidden="true"
                              />
                            ) : null}
                            <span className="row-compact-meta" title={byline}>{compactMeta}</span>
                            {hasExtraChildren ? (
                              <span
                                role="button"
                                tabIndex={-1}
                                className={expanded ? "row-children-pill open" : "row-children-pill"}
                                title={expanded ? `收起 (${extraLabel})` : `展开 (${extraLabel})`}
                                onClick={(event) => {
                                  event.stopPropagation()
                                  toggleItemExpanded(item.key)
                                }}
                              >
                                <ChevronIcon open={expanded} size={10} />
                              </span>
                            ) : null}
                            {status ? (
                              <span className={`row-avail avail-${status}`} title={`主 PDF ${availabilityLabel(status)}`}>
                                <AvailabilityIcon state={status} size={12} />
                              </span>
                            ) : (
                              <span className="row-avail-empty" title="无 PDF 附件" aria-hidden="true">·</span>
                            )}
                            {!hasSnippet && hit?.page ? <span className="row-page">p.{hit.page}</span> : null}
                          </span>
                        </span>
                        {hasSnippet && hit?.snippet ? (
                          <span className="row-snippet-box">
                            <span className="row-snippet">{renderSnippet(hit.snippet, query.value)}</span>
                            {hit.page ? <span className="row-page">p.{hit.page}</span> : null}
                          </span>
                        ) : null}
                      </>
                    ) : (
                      <>
                        <span className="row-title">{item.title}</span>
                        <span className="row-meta">
                          <span className="row-byline">{byline}</span>
                          {openTab ? (
                            <span
                              className={openTab.pinned ? "row-tab-dot" : "row-tab-dot preview"}
                              title={openTab.pinned ? "已在标签页打开" : "当前预览标签"}
                              aria-hidden="true"
                            />
                          ) : null}
                          {hasExtraChildren ? (
                            <span
                              role="button"
                              tabIndex={-1}
                              className={expanded ? "row-children-pill open" : "row-children-pill"}
                              title={expanded ? "收起附件和笔记" : "展开附件和笔记"}
                              onClick={(event) => {
                                event.stopPropagation()
                                toggleItemExpanded(item.key)
                              }}
                            >
                              <ChevronIcon open={expanded} size={10} />
                              <span>{extraLabel}</span>
                            </span>
                          ) : null}
                          {status ? (
                            <span className={`row-avail avail-${status}`} title={`主 PDF ${availabilityLabel(status)}`}>
                              <AvailabilityIcon state={status} />
                            </span>
                          ) : (
                            <span className="row-no-pdf" title="无 PDF 附件">无 PDF</span>
                          )}
                          {!hasSnippet && hit?.page ? <span className="row-page">p.{hit.page}</span> : null}
                        </span>
                        {hasSnippet && hit?.snippet ? (
                          <span className="row-snippet-box">
                            <span className="row-snippet">{renderSnippet(hit.snippet, query.value)}</span>
                            {hit.page ? <span className="row-page">p.{hit.page}</span> : null}
                          </span>
                        ) : null}
                        {item.tags.length > 0 ? (
                          <span className="row-tags">{renderRowTags(item.tags, 3)}</span>
                        ) : null}
                      </>
                    )}
                  </button>
                </div>
                {expanded ? <ChildRows item={item} /> : null}
              </div>
            )
          })
        )}
      </div>
    </section>
  )
}

function ChildRows({ item }: { item: LibraryItem }) {
  if (item.attachments.length === 0 && item.notes.length === 0) return null
  const focused = focusedChildKey.value
  return (
    <ul className="child-rows" aria-label="附件和笔记">
      {item.attachments.map((attachment) => {
        const state = availability(attachment)
        return (
          <li key={attachment.key}>
            <button
              type="button"
              className={focused === attachment.key ? "child-row focused" : "child-row"}
              onClick={() => {
                if (!approveNoteLeave()) return
                openChild(item.key, attachment.key, "attachment")
              }}
              onContextMenu={(event) => {
                const isPdf = attachmentKind(attachment) === "pdf"
                const isLocal = state === "local"
                openContextMenu(event, [
                  ...(isPdf
                    ? [
                        {
                          type: "item" as const,
                          label: "打开阅读",
                          onSelect: () => {
                            if (!approveNoteLeave()) return
                            openChild(item.key, attachment.key, "attachment")
                          },
                        },
                      ]
                    : []),
                  ...(isLocal
                    ? [
                        {
                          type: "item" as const,
                          label: "在 Finder 中显示",
                          onSelect: () => void revealAttachment(attachment.key),
                        },
                      ]
                    : []),
                  { type: "separator" },
                  {
                    type: "item",
                    label: "删除附件…",
                    danger: true,
                    onSelect: () => void deleteAttachment(item.key, attachment.key),
                  },
                ])
              }}
            >
              <span className="child-icon">
                <AttachmentIcon attachment={attachment} size={14} />
              </span>
              <span className="child-title">{attachment.title}</span>
              <span className={`child-state avail-${state}`} title={availabilityLabel(state)}>
                <AvailabilityIcon state={state} size={12} />
              </span>
            </button>
          </li>
        )
      })}
      {item.notes.map((note) => (
        <li key={note.key}>
          <button
            type="button"
            className={focused === note.key ? "child-row focused" : "child-row"}
              onClick={() => {
                if (!approveNoteLeave()) return
                openChild(item.key, note.key, "note")
              }}
          >
            <span className="child-icon">
              <NoteIcon size={14} />
            </span>
            <span className="child-title">{note.title}</span>
          </button>
        </li>
      ))}
    </ul>
  )
}
