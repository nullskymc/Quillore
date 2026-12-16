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
import { formatItemCount, t, type MessageKey } from "../i18n"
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
  openItemInNewWindow,
  openItemPdf,
  openItemTab,
  openSearchHit,
  openTabs,
  query,
  searchError,
  searchHits,
  searchLoading,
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
import type { ListDensity, SortBy } from "../state"
import type { LibraryItem, SearchMode } from "../types"
import { copyToClipboard, safeExternalUrl } from "./Annotations"
import { AttachmentIcon, AvailabilityIcon } from "./Children"
import { openContextMenu } from "./ContextMenu"
import type { ContextMenuItem } from "./ContextMenu"
import { ChevronIcon, CloseIcon, ListCardIcon, ListCompactIcon, NoteIcon, PlusIcon, SearchIcon, SortArrowIcon } from "./Icons"

const modes: { id: SearchMode; labelKey: MessageKey }[] = [
  { id: "hybrid", labelKey: "modeHybrid" },
  { id: "semantic", labelKey: "modeSemantic" },
  { id: "lexical", labelKey: "modeLexical" },
]

const sortOptions: { id: SortBy; labelKey: MessageKey }[] = [
  { id: "added", labelKey: "sortAdded" },
  { id: "year", labelKey: "sortYear" },
  { id: "title", labelKey: "sortTitle" },
  { id: "author", labelKey: "sortAuthor" },
]

const densities: { id: ListDensity; labelKey: MessageKey }[] = [
  { id: "compact", labelKey: "densityCompact" },
  { id: "card", labelKey: "densityCard" },
]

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
      searchError.value = null
      searchLoading.value = false
      return
    }
    const timer = window.setTimeout(() => {
      void runLibrarySearch()
    }, 300)
    return () => window.clearTimeout(timer)
  }, [query.value, searchMode.value, selectedCollectionKey.value, selectedTags.value.join("\u0000")])

  return (
    <section className="pane list" aria-label={t("itemListLabel")}>
      <header className="pane-bar list-bar">
        <h2 className="list-title">{searching ? t("searchResults") : collectionName(selectedCollectionKey.value)}</h2>
        <span className="list-count">{formatItemCount(items.length)}</span>
        <button
          type="button"
          className="icon-btn list-add-btn"
          title={t("addItemShortcut")}
          aria-label={t("addItem")}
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
            placeholder={t("searchPlaceholder")}
            aria-label={t("searchPapersAria")}
            value={query.value}
            spellcheck={false}
            onInput={(event: TargetedEvent<HTMLInputElement>) => {
              searchHits.value = null
              query.value = event.currentTarget.value
            }}
          />
          {query.value ? null : <kbd>⌘K</kbd>}
        </label>
        <div className="search-modes" role="radiogroup" aria-label={t("searchModeAria")} hidden={!query.value.trim()}>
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
                {t(mode.labelKey)}
              </button>
            ))}
          </div>
        </div>
        <div className="list-toolbar">
          {searching ? (
            <span className="sort-search-label">{t("sortByRelevance")}</span>
          ) : (
            <div className="sort-control">
              <select
                className="sort-select"
                aria-label={t("sortByAria")}
                value={sortBy.value}
                onChange={(event: TargetedEvent<HTMLSelectElement>) => {
                  setSortBy(event.currentTarget.value as SortBy)
                }}
              >
                {sortOptions.map((option) => (
                  <option key={option.id} value={option.id}>
                    {t(option.labelKey)}
                  </option>
                ))}
              </select>
              <button
                type="button"
                className="sort-dir-btn"
                title={sortDir.value === "asc" ? t("sortAscTitle") : t("sortDescTitle")}
                aria-label={sortDir.value === "asc" ? t("sortSwitchDescAria") : t("sortSwitchAscAria")}
                onClick={toggleSortDir}
              >
                <SortArrowIcon dir={sortDir.value} size={13} />
              </button>
            </div>
          )}
          <div className="segmented density-switch" role="radiogroup" aria-label={t("listDensityAria")}>
            {densities.map((entry) => (
              <button
                key={entry.id}
                type="button"
                role="radio"
                aria-checked={density === entry.id}
                className={density === entry.id ? "segment active" : "segment"}
                title={t(entry.labelKey)}
                aria-label={t(entry.labelKey)}
                onClick={() => setListDensity(entry.id)}
              >
                {entry.id === "compact" ? <ListCompactIcon size={13} /> : <ListCardIcon size={13} />}
              </button>
            ))}
          </div>
        </div>
        {activeTags.length > 0 ? (
          <div className="active-tags-bar" aria-label={t("activeTagsAria")}>
            {activeTags.map((tag) => (
              <button
                key={tag}
                type="button"
                className="active-tag-chip"
                style={{ "--tag-hue": tagHue(tag) }}
                title={t("removeTagFilterTitle", tag)}
                onClick={() => toggleTagFilter(tag)}
              >
                <span>{tag}</span>
                <CloseIcon size={10} />
              </button>
            ))}
            <button type="button" className="tag-clear-btn" onClick={clearTagFilters} title={t("clearSelectedTagsTitle")}>
              <CloseIcon size={10} />
              <span>{t("clear")}</span>
            </button>
          </div>
        ) : null}
        {searchLoading.value ? <p className="search-note search-loading">{t("searching")}</p> : null}
        {!searchLoading.value && searchError.value ? (
          <p className="search-note search-error">{t("searchFailed", searchError.value)}</p>
        ) : null}
        {!searchLoading.value && !searchError.value && searchWarning.value ? <p className="search-note">{searchWarning.value}</p> : null}
      </div>
      <div
        className="scroll list-scroll"
        ref={listRef}
        onContextMenu={(event) => {
          if (event.target instanceof Element && event.target.closest(".row, .child-row")) return
          openContextMenu(event, [
            {
              type: "item",
              label: t("addItemDots"),
              shortcut: "⌘N",
              onSelect: () => openAddItemModal(activeRealCollectionKey),
            },
          ])
        }}
      >
        {libraryPhase.value === "loading" ? (
          <div className="list-empty">
            <p>{t("loadingLibrary")}</p>
          </div>
        ) : items.length === 0 ? (
          <div className="list-empty">
            <p>{searching ? t("noSearchHits") : t("noMatchingItems")}</p>
            {query.value || activeTags.length > 0 ? (
              <p className="list-empty-sub">
                {activeTags.length > 0 ? t("emptyHintTags") : t("emptyHintQuery")}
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
            if (item.attachments.length > 1) extraParts.push(t("attachmentsCount", item.attachments.length))
            else if (item.attachments.length === 1 && !pdf) extraParts.push(...attachmentSummary(item))
            if (item.notes.length > 0) extraParts.push(t("notesCount", item.notes.length))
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
                            label: t("openPdfReading"),
                            onSelect: () => {
                              if (item.key !== selectedItemKey.value && !approveNoteLeave()) return
                              openItemPdf(item.key)
                            },
                          }
                        : {
                            type: "item",
                            label: t("openPdfReading"),
                            disabled: true,
                          },
                      {
                        type: "item",
                        label: t("openInNewTab"),
                        onSelect: () => {
                          if (item.key !== selectedItemKey.value && !approveNoteLeave()) return
                          openItemTab(item.key, { pinned: true, view: pdf ? "read" : "overview" })
                        },
                      },
                      {
                        type: "item",
                        label: t("openInNewWindow"),
                        shortcut: "⌘⇧O",
                        onSelect: () => {
                          openItemInNewWindow(item.key, { tab: pdf ? "read" : "overview" })
                        },
                      },
                      {
                        type: "item",
                        label: t("editItemInfoDots"),
                        onSelect: () => openEditItemModal(item),
                      },
                      {
                        type: "item",
                        label: t("attachLocalPdfDots"),
                        onSelect: () => void attachPdfToItem(item.key),
                      },
                      {
                        type: "item",
                        label: t("newNote"),
                        onSelect: () => {
                          if (item.key !== selectedItemKey.value && !approveNoteLeave()) return
                          openItemTab(item.key, { pinned: true, view: "notes" })
                          beginNoteEdit(item.key, null)
                        },
                      },
                      { type: "separator" },
                      {
                        type: "item",
                        label: t("addToCollection"),
                        disabled: targetCollections.length === 0,
                        children: targetCollections.length > 0 ? targetCollections : undefined,
                      },
                      ...(inActiveRealCollection
                        ? [
                            {
                              type: "item" as const,
                              label: t("removeFromCurrentCollection"),
                              onSelect: () => removeItemCollection(item.key, activeRealCollectionKey),
                            },
                          ]
                        : []),
                      { type: "separator" },
                      pdf && status === "local"
                        ? {
                            type: "item",
                            label: t("revealPdfInFinder"),
                            onSelect: () => void revealAttachment(pdf.key),
                          }
                        : {
                            type: "item",
                            label: t("revealFolderInFinder"),
                            onSelect: () => void revealItemFolder(item.key),
                          },
                      {
                        type: "item",
                        label: t("copyBibtex"),
                        onSelect: () => {
                          void copyToClipboard(bibtex(item)).then(() => showEditToast(t("copiedBibtex")))
                        },
                      },
                      {
                        type: "item",
                        label: t("copyCiteKey"),
                        onSelect: () => {
                          void copyToClipboard(citeKey(item)).then(() => showEditToast(t("copiedCiteKey")))
                        },
                      },
                      ...(externalUrl
                        ? [
                            {
                              type: "item" as const,
                              label: t("openLink"),
                              onSelect: () => openExternalUrl(externalUrl),
                            },
                          ]
                        : []),
                      { type: "separator" },
                      {
                        type: "item",
                        label: t("deleteItemDots"),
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
                          {openTab ? (
                            <span
                              className={openTab.pinned ? "row-tab-dot" : "row-tab-dot preview"}
                              title={openTab.pinned ? t("openInTabTitle") : t("previewTabTitle")}
                              aria-hidden="true"
                            />
                          ) : null}
                          <span className="row-title" title={item.title}>{item.title}</span>
                          <span className="row-compact-right">
                            <span className="row-compact-meta" title={byline}>{item.year > 0 ? String(item.year) : compactMeta}</span>
                            {hasExtraChildren ? (
                              <span
                                role="button"
                                tabIndex={-1}
                                className={expanded ? "row-children-pill open" : "row-children-pill"}
                                title={expanded ? t("collapseLabelTitle", extraLabel) : t("expandLabelTitle", extraLabel)}
                                onClick={(event) => {
                                  event.stopPropagation()
                                  toggleItemExpanded(item.key)
                                }}
                              >
                                <ChevronIcon open={expanded} size={10} />
                              </span>
                            ) : null}
                            {status ? (
                              <span className={`row-avail avail-${status}`} title={t("primaryPdfTitle", availabilityLabel(status))}>
                                <AvailabilityIcon state={status} size={12} />
                              </span>
                            ) : (
                              <span className="row-avail-empty" title={t("noPdfAttachment")} aria-hidden="true">·</span>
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
                              title={openTab.pinned ? t("openInTabTitle") : t("previewTabTitle")}
                              aria-hidden="true"
                            />
                          ) : null}
                          {hasExtraChildren ? (
                            <span
                              role="button"
                              tabIndex={-1}
                              className={expanded ? "row-children-pill open" : "row-children-pill"}
                              title={expanded ? t("collapseChildrenTitle") : t("expandChildrenTitle")}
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
                            <span className={`row-avail avail-${status}`} title={t("primaryPdfTitle", availabilityLabel(status))}>
                              <AvailabilityIcon state={status} />
                            </span>
                          ) : (
                            <span className="row-no-pdf" title={t("noPdfAttachment")}>{t("noPdfShort")}</span>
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
    <ul className="child-rows" aria-label={t("childrenAria")}>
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
                          label: t("openForReading"),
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
                          label: t("revealInFinder"),
                          onSelect: () => void revealAttachment(attachment.key),
                        },
                      ]
                    : []),
                  { type: "separator" },
                  {
                    type: "item",
                    label: t("deleteAttachmentDots"),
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
