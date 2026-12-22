import type { JSX } from "preact"
import { useState } from "preact/hooks"
import { bridgeAvailable, callBridge } from "../bridge"
import { copyToClipboard, safeExternalUrl } from "./Annotations"
import { buildCollectionMenuItems, openContextMenu } from "./ContextMenu"
import {
  addItemCollection,
  openEditItemModal,
  purgeItems,
  removeItemCollection,
  restoreItems,
  showEditToast,
  trashItems,
  updateItemState,
} from "../edit-state"
import { formatItemCount, t } from "../i18n"
import {
  abbreviateVenue,
  authorShort,
  bibtex,
  citeKey,
  escapeRegExp,
  primaryPdf,
  splitPaperTitle,
  tagHue,
  visibleCardTags,
} from "../library"
import { collectionsSignal } from "../library-data"
import {
  clearDeskSelection,
  deskActiveKey,
  deskInspectorOpen,
  enterStudio,
  openSearchHit,
  rangeSelectDesk,
  selectedCollectionKey,
  selectedItemKeys,
  setSingleDeskSelection,
  toggleDeskSelection,
  toggleTagFilter,
} from "../state"
import type { LibraryItem, SearchHit } from "../types"
import { CheckIcon, ChevronIcon, StarIcon } from "./Icons"

export type DeskGroup = {
  id: string
  label: string
  items: LibraryItem[]
}

function renderHitSnippet(snippet: string, queryText: string) {
  const tokens = [
    ...new Set(queryText.trim().split(/\s+/).filter((token) => token.length >= 2 || /[^\x00-\x7f]/.test(token))),
  ]
  if (tokens.length === 0) return snippet
  tokens.sort((left, right) => right.length - left.length)
  const pattern = new RegExp(`(${tokens.map(escapeRegExp).join("|")})`, "gi")
  const parts = snippet.split(pattern)
  if (parts.length === 1) return snippet
  const lookup = new Set(tokens.map((token) => token.toLowerCase()))
  return parts.map((part, index) =>
    lookup.has(part.toLowerCase()) ? (
      <mark key={index} className="snippet-hit">
        {part}
      </mark>
    ) : (
      part
    ),
  )
}

function hitPages(hit: SearchHit | undefined): number[] {
  if (!hit) return []
  const pages: number[] = []
  if (hit.passages && hit.passages.length > 0) {
    for (const p of hit.passages) {
      if (p.page !== null && !pages.includes(p.page)) {
        pages.push(p.page)
        if (pages.length >= 3) break
      }
    }
  }
  if (pages.length === 0 && hit.page !== null) {
    pages.push(hit.page)
  }
  return pages
}

function openPaperContextMenu(event: MouseEvent, item: LibraryItem): void {
  const isTrashed = item.trashedAt != null
  const pdf = primaryPdf(item)
  const externalUrl = safeExternalUrl(item.url)
  const cols = collectionsSignal.value
  const addSet = new Set(cols.filter((col) => !item.collectionKeys.includes(col.key)).map((col) => col.key))
  const removeSet = new Set(cols.filter((col) => item.collectionKeys.includes(col.key)).map((col) => col.key))
  const addMenu = addSet.size > 0
    ? buildCollectionMenuItems(
        addSet,
        (col) => addItemCollection(item.key, col.key),
        (col) => t("addDirectlyToCollection", col.name),
      )
    : []
  const removeMenu = removeSet.size > 0
    ? buildCollectionMenuItems(
        removeSet,
        (col) => removeItemCollection(item.key, col.key),
        (col) => t("removeDirectlyFromCollection", col.name),
      )
    : []

  if (isTrashed) {
    openContextMenu(event, [
      { type: "item", label: t("restoreFromTrash"), onSelect: () => void restoreItems([item.key]) },
      { type: "item", label: t("purgeForever"), danger: true, onSelect: () => void purgeItems([item.key]) },
    ])
    return
  }

  openContextMenu(event, [
    { type: "item", label: t("openForReading"), shortcut: "↩", onSelect: () => enterStudio(item.key) },
    { type: "separator" },
    {
      type: "item",
      label: item.starred ? t("unstarPaper") : t("starPaper"),
      onSelect: () => void updateItemState(item.key, { starred: !item.starred }),
    },
    { type: "separator" },
    { type: "item", label: t("editItemInfoDots"), onSelect: () => openEditItemModal(item) },
    ...(addMenu.length > 0
      ? [
          {
            type: "item" as const,
            label: t("addToCollection"),
            children: addMenu,
          },
        ]
      : []),
    ...(removeMenu.length > 0
      ? [
          {
            type: "item" as const,
            label: t("batchRemoveFromCollection"),
            children: removeMenu,
          },
        ]
      : []),
    { type: "separator" },
    {
      type: "item",
      label: t("copyCiteKey"),
      onSelect: () => {
        copyToClipboard(`\\cite{${citeKey(item)}}`)
        showEditToast(t("copied"))
      },
    },
    {
      type: "item",
      label: t("copyBibtex"),
      onSelect: () => {
        copyToClipboard(bibtex(item))
        showEditToast(t("copied"))
      },
    },
    ...(pdf || externalUrl
      ? [
          {
            type: "item" as const,
            label: t("openLink"),
            disabled: !externalUrl,
            onSelect: () => {
              if (!externalUrl) return
              if (bridgeAvailable()) {
                void callBridge("system.openExternal", { url: externalUrl }).catch(() => {})
              } else {
                window.open(externalUrl, "_blank", "noopener,noreferrer")
              }
            },
          },
        ]
      : []),
    { type: "separator" },
    {
      type: "item",
      label: t("moveToTrash"),
      danger: true,
      onSelect: () => void trashItems([item.key]),
    },
  ])
}

function formatProgressLabel(item: LibraryItem): { text: string; done: boolean; ratio: number; visible: boolean } {
  const pdf = primaryPdf(item)
  const total = pdf?.pageCount ?? 0
  const page = pdf?.lastReadPage ?? 0
  if (total > 0 && page > 0) {
    return {
      text: `p.${page}/${total}`,
      done: false,
      ratio: Math.min(1, Math.max(0.05, page / total)),
      visible: true,
    }
  }
  if (page > 0) {
    return { text: `p.${page}`, done: false, ratio: 0.2, visible: true }
  }
  return { text: "", done: false, ratio: 0, visible: false }
}

function openPaperOrHit(item: LibraryItem, hit?: SearchHit, pageOverride?: number | null): void {
  if (item.trashedAt != null) return
  if (hit) {
    openSearchHit(hit, pageOverride)
    return
  }
  enterStudio(item.key)
}

function handleDeskItemClick(
  event: MouseEvent,
  item: LibraryItem,
  anySelected: boolean,
  orderedKeys: string[],
  hit?: SearchHit,
): void {
  const target = event.target as HTMLElement | null
  if (target?.closest("button, a, input")) return
  if (event.metaKey || event.ctrlKey) {
    event.preventDefault()
    toggleDeskSelection(item.key)
    return
  }
  if (event.shiftKey) {
    event.preventDefault()
    rangeSelectDesk(item.key, orderedKeys)
    return
  }
  if (deskInspectorOpen.value) {
    if (anySelected) clearDeskSelection()
    deskActiveKey.value = item.key
    return
  }
  if (anySelected) {
    setSingleDeskSelection(item.key)
    return
  }
  openPaperOrHit(item, hit)
}

function handleDeskItemKeyDown(
  event: KeyboardEvent,
  item: LibraryItem,
  anySelected: boolean,
  orderedKeys: string[],
  hit?: SearchHit,
): void {
  if (event.altKey) return
  if (event.key !== "Enter" && event.key !== " ") return
  const target = event.target as HTMLElement | null
  if (target?.closest("button, a, input")) return
  event.preventDefault()
  if (event.key === "Enter") {
    openPaperOrHit(item, hit)
    return
  }
  if (event.metaKey || event.ctrlKey) {
    toggleDeskSelection(item.key)
    return
  }
  if (event.shiftKey) {
    rangeSelectDesk(item.key, orderedKeys)
    return
  }
  if (deskInspectorOpen.value) {
    if (anySelected) clearDeskSelection()
    deskActiveKey.value = item.key
    return
  }
  if (anySelected) {
    setSingleDeskSelection(item.key)
    return
  }
  openPaperOrHit(item, hit)
}

function PaperRow({
  item,
  selected,
  focused,
  anySelected,
  orderedKeys,
  hit,
  searchQuery,
}: {
  item: LibraryItem
  selected: boolean
  focused: boolean
  anySelected: boolean
  orderedKeys: string[]
  hit?: SearchHit
  searchQuery?: string
}): JSX.Element {
  const parts = splitPaperTitle(item.title)
  const badge = abbreviateVenue(item)
  const pdf = primaryPdf(item)
  const page = pdf?.lastReadPage ?? 0
  const total = pdf?.pageCount ?? 0
  const isTrashed = item.trashedAt != null
  const firstAuthor = authorShort(item.authors)
  const showReadingProgress = !isTrashed && page > 0
  const progressRatio = total > 0 ? Math.min(1, Math.max(0.05, page / total)) : 0.2
  const hasSnippet = Boolean(hit?.snippet && hit.snippet.trim() !== item.title.trim())
  const pages = hitPages(hit)

  return (
    <div
      role="listitem"
      tabIndex={0}
      aria-selected={selected}
      aria-current={focused ? "true" : undefined}
      data-paper-key={item.key}
      className={[
        "paper-row",
        selected ? "selected" : "",
        focused ? "focused" : "",
        hasSnippet || pages.length > 0 ? "has-hit" : "",
        isTrashed ? "trashed" : "",
      ]
        .filter(Boolean)
        .join(" ")}
      draggable={!isTrashed}
      onDragStart={(event) => {
        if (isTrashed || !event.dataTransfer) return
        event.dataTransfer.setData("application/x-quillore-item", item.key)
        event.dataTransfer.effectAllowed = "copyMove"
      }}
      onClick={(event) => handleDeskItemClick(event, item, anySelected, orderedKeys, hit)}
      onKeyDown={(event) => handleDeskItemKeyDown(event, item, anySelected, orderedKeys, hit)}
      onDblClick={(event) => {
        const target = event.target as HTMLElement | null
        if (target?.closest("button, a, input")) return
        openPaperOrHit(item, hit)
      }}
      onContextMenu={(event) => openPaperContextMenu(event, item)}
    >
      <div className="paper-row-slot">
        <span className="paper-row-indicator" aria-hidden="true">
          {showReadingProgress ? <span className="paper-row-dot" /> : null}
        </span>
        <button
          type="button"
          className={["digest-select-box", selected ? "checked" : "", anySelected ? "visible" : ""].filter(Boolean).join(" ")}
          aria-label={item.title}
          aria-pressed={selected}
          onClick={(event) => {
            event.stopPropagation()
            if (event.shiftKey) {
              rangeSelectDesk(item.key, orderedKeys)
            } else {
              if (!selected) deskActiveKey.value = item.key
              toggleDeskSelection(item.key)
            }
          }}
        >
          {selected ? <CheckIcon size={11} /> : null}
        </button>
      </div>

      <div className="paper-row-main">
        <div className="paper-row-title-line" title={item.title}>
          {parts.shortName ? (
            <>
              <span className="paper-row-short">{parts.shortName}</span>
              <span className="paper-row-sep">: </span>
              <span className="paper-row-sub">{parts.subtitle}</span>
            </>
          ) : (
            <span className="paper-row-title">{item.title}</span>
          )}
          <span className="paper-row-author">{firstAuthor}</span>
        </div>

        {hasSnippet || pages.length > 0 ? (
          <div className="paper-row-snippet-line">
            {hasSnippet && hit?.snippet ? (
              <span className="paper-row-snippet">{renderHitSnippet(hit.snippet, searchQuery ?? "")}</span>
            ) : null}
            {pages.length > 0 && hit ? (
              <span className="paper-row-hit-pages">
                {pages.map((p) => (
                  <button
                    key={p}
                    type="button"
                    className="palette-page-pill"
                    onClick={(event) => {
                      event.stopPropagation()
                      openPaperOrHit(item, hit, p)
                    }}
                  >
                    p.{p}
                  </button>
                ))}
              </span>
            ) : null}
          </div>
        ) : null}
      </div>

      <div className="paper-row-meta">
        {!isTrashed ? (
          <button
            type="button"
            className="paper-row-open-btn"
            onClick={(event) => {
              event.stopPropagation()
              openPaperOrHit(item, hit)
            }}
          >
            {t("rowReadAction")}
          </button>
        ) : null}

        {isTrashed ? (
          <button
            type="button"
            className="digest-inline-btn"
            onClick={(event) => {
              event.stopPropagation()
              void restoreItems([item.key])
            }}
          >
            {t("restoreFromTrash")}
          </button>
        ) : showReadingProgress ? (
          <span className="digest-progress-label">
            <span className="digest-progress-bar" aria-hidden="true">
              <span style={{ width: `${Math.round(progressRatio * 100)}%` }} />
            </span>
            <span>{total > 0 ? `p.${page}/${total}` : `p.${page}`}</span>
          </span>
        ) : null}

        {badge ? (
          <span className="digest-venue-pill" title={item.venue || badge}>
            {badge}
          </span>
        ) : null}

        {!isTrashed ? (
          <button
            type="button"
            className={item.starred ? "paper-row-star active" : "paper-row-star"}
            title={item.starred ? t("unstarPaper") : t("starPaper")}
            aria-label={item.starred ? t("unstarPaper") : t("starPaper")}
            aria-pressed={item.starred === true}
            onClick={(event) => {
              event.stopPropagation()
              void updateItemState(item.key, { starred: !item.starred })
            }}
          >
            <StarIcon size={14} filled={item.starred === true} />
          </button>
        ) : null}
      </div>
    </div>
  )
}

export function PaperRowList({
  groups,
  orderedKeys,
  activeKey = null,
  hitByKey,
  searchQuery,
}: {
  groups: DeskGroup[]
  orderedKeys: string[]
  activeKey?: string | null
  hitByKey?: Map<string, SearchHit>
  searchQuery?: string
}): JSX.Element {
  const [collapsed, setCollapsed] = useState<Record<string, boolean>>({})
  const selectedSet = new Set(selectedItemKeys.value)
  const anySelected = selectedSet.size > 0
  const inspectorActive = deskInspectorOpen.value
  const showGroupHeaders = groups.length > 1 || (groups.length === 1 && groups[0]!.id !== "all")
  void selectedCollectionKey.value

  return (
    <div className="digest-grid-root">
      {groups.map((group) => {
        const isCollapsed = collapsed[group.id] === true
        return (
          <section key={group.id} className="digest-group">
            {showGroupHeaders ? (
              <button
                type="button"
                className="digest-group-header"
                aria-expanded={!isCollapsed}
                onClick={() => setCollapsed((prev) => ({ ...prev, [group.id]: !isCollapsed }))}
              >
                <ChevronIcon open={!isCollapsed} size={12} />
                <span className="digest-group-label">{group.label}</span>
                <span className="digest-group-count">{formatItemCount(group.items.length)}</span>
              </button>
            ) : null}
            {!isCollapsed ? (
              <div className="paper-row-list" role="list">
                {group.items.map((item) => (
                  <PaperRow
                    key={item.key}
                    item={item}
                    selected={selectedSet.has(item.key)}
                    focused={inspectorActive && activeKey === item.key}
                    anySelected={anySelected}
                    orderedKeys={orderedKeys}
                    hit={hitByKey?.get(item.key)}
                    searchQuery={searchQuery}
                  />
                ))}
              </div>
            ) : null}
          </section>
        )
      })}
    </div>
  )
}

function MinimalCard({
  item,
  selected,
  focused,
  anySelected,
  orderedKeys,
  hit,
  searchQuery,
}: {
  item: LibraryItem
  selected: boolean
  focused: boolean
  anySelected: boolean
  orderedKeys: string[]
  hit?: SearchHit
  searchQuery?: string
}): JSX.Element {
  const parts = splitPaperTitle(item.title)
  const badge = abbreviateVenue(item)
  const progress = formatProgressLabel(item)
  const isTrashed = item.trashedAt != null
  const firstAuthor = authorShort(item.authors)
  const cardTags = visibleCardTags(item.tags, badge).slice(0, 2)
  const hasFooterContent = isTrashed || cardTags.length > 0 || progress.visible
  const hasSnippet = Boolean(hit?.snippet && hit.snippet.trim() !== item.title.trim())
  const pages = hitPages(hit)

  return (
    <article
      tabIndex={0}
      aria-selected={selected}
      aria-current={focused ? "true" : undefined}
      data-paper-key={item.key}
      className={[
        "minimal-card",
        selected ? "selected" : "",
        focused ? "focused" : "",
        item.coverAnnotationKey ? "has-cover" : "",
        isTrashed ? "trashed" : "",
      ]
        .filter(Boolean)
        .join(" ")}
      draggable={!isTrashed}
      onDragStart={(event) => {
        if (isTrashed || !event.dataTransfer) return
        event.dataTransfer.setData("application/x-quillore-item", item.key)
        event.dataTransfer.effectAllowed = "copyMove"
      }}
      onClick={(event) => handleDeskItemClick(event, item, anySelected, orderedKeys, hit)}
      onKeyDown={(event) => handleDeskItemKeyDown(event, item, anySelected, orderedKeys, hit)}
      onDblClick={(event) => {
        const target = event.target as HTMLElement | null
        if (target?.closest("button, a, input")) return
        openPaperOrHit(item, hit)
      }}
      onContextMenu={(event) => openPaperContextMenu(event, item)}
    >
      <button
        type="button"
        className={["digest-select-box", selected ? "checked" : "", anySelected ? "visible" : ""].filter(Boolean).join(" ")}
        aria-label={item.title}
        aria-pressed={selected}
        onClick={(event) => {
          event.stopPropagation()
          if (event.shiftKey) {
            rangeSelectDesk(item.key, orderedKeys)
          } else {
            if (!selected) deskActiveKey.value = item.key
            toggleDeskSelection(item.key)
          }
        }}
      >
        {selected ? <CheckIcon size={11} /> : null}
      </button>

      {item.coverAnnotationKey ? (
        <div className="minimal-cover-wrap">
          <img
            src={`quillore://figure/${item.coverAnnotationKey}`}
            alt={parts.shortName ?? item.title}
            loading="lazy"
          />
        </div>
      ) : null}

      <div className="minimal-card-head">
        <div className="minimal-card-title-wrap">
          {parts.shortName ? (
            <h3 className="digest-shortname">{parts.shortName}</h3>
          ) : (
            <h3 className="digest-fulltitle">{item.title}</h3>
          )}
        </div>
        {!isTrashed ? (
          <button
            type="button"
            className={item.starred ? "digest-star-btn active" : "digest-star-btn"}
            title={item.starred ? t("unstarPaper") : t("starPaper")}
            aria-label={item.starred ? t("unstarPaper") : t("starPaper")}
            aria-pressed={item.starred === true}
            onClick={(event) => {
              event.stopPropagation()
              void updateItemState(item.key, { starred: !item.starred })
            }}
          >
            <StarIcon size={14} filled={item.starred === true} />
          </button>
        ) : null}
      </div>

      {parts.shortName ? <p className="minimal-card-subtitle">{parts.subtitle}</p> : null}

      {hasSnippet || pages.length > 0 ? (
        <div className="minimal-card-snippet">
          {hasSnippet && hit?.snippet ? (
            <span className="paper-row-snippet">{renderHitSnippet(hit.snippet, searchQuery ?? "")}</span>
          ) : null}
          {pages.length > 0 && hit ? (
            <span className="paper-row-hit-pages">
              {pages.map((p) => (
                <button
                  key={p}
                  type="button"
                  className="palette-page-pill"
                  onClick={(event) => {
                    event.stopPropagation()
                    openPaperOrHit(item, hit, p)
                  }}
                >
                  p.{p}
                </button>
              ))}
            </span>
          ) : null}
        </div>
      ) : null}

      <div className="minimal-card-source-row">
        <p className="minimal-card-source">{[firstAuthor, badge].filter(Boolean).join(" · ")}</p>
        {!isTrashed ? (
          <button
            type="button"
            className="paper-row-open-btn"
            onClick={(event) => {
              event.stopPropagation()
              openPaperOrHit(item, hit)
            }}
          >
            {t("rowReadAction")}
          </button>
        ) : null}
      </div>

      {hasFooterContent ? (
        <footer className="digest-card-foot">
          <div className="digest-tags">
            {cardTags.map((tag) => (
              <button
                key={tag}
                type="button"
                className="tag"
                style={{ "--tag-hue": tagHue(tag) }}
                onClick={(event) => {
                  event.stopPropagation()
                  toggleTagFilter(tag)
                }}
              >
                {tag}
              </button>
            ))}
          </div>

          <div className="digest-progress">
            {isTrashed ? (
              <button
                type="button"
                className="digest-inline-btn"
                onClick={(event) => {
                  event.stopPropagation()
                  void restoreItems([item.key])
                }}
              >
                {t("restoreFromTrash")}
              </button>
            ) : progress.visible ? (
              <span className={progress.done ? "digest-progress-label done" : "digest-progress-label"}>
                {progress.ratio > 0 && !progress.done ? (
                  <span className="digest-progress-bar" aria-hidden="true">
                    <span style={{ width: `${Math.round(progress.ratio * 100)}%` }} />
                  </span>
                ) : null}
                <span>{progress.text}</span>
              </span>
            ) : null}
          </div>
        </footer>
      ) : null}
    </article>
  )
}

export function MinimalPaperGrid({
  groups,
  orderedKeys,
  activeKey = null,
  hitByKey,
  searchQuery,
}: {
  groups: DeskGroup[]
  orderedKeys: string[]
  activeKey?: string | null
  hitByKey?: Map<string, SearchHit>
  searchQuery?: string
}): JSX.Element {
  const [collapsed, setCollapsed] = useState<Record<string, boolean>>({})
  const selectedSet = new Set(selectedItemKeys.value)
  const anySelected = selectedSet.size > 0
  const inspectorActive = deskInspectorOpen.value
  const showGroupHeaders = groups.length > 1 || (groups.length === 1 && groups[0]!.id !== "all")
  void selectedCollectionKey.value

  return (
    <div className="digest-grid-root">
      {groups.map((group) => {
        const isCollapsed = collapsed[group.id] === true
        return (
          <section key={group.id} className="digest-group">
            {showGroupHeaders ? (
              <button
                type="button"
                className="digest-group-header"
                aria-expanded={!isCollapsed}
                onClick={() => setCollapsed((prev) => ({ ...prev, [group.id]: !isCollapsed }))}
              >
                <ChevronIcon open={!isCollapsed} size={12} />
                <span className="digest-group-label">{group.label}</span>
                <span className="digest-group-count">{formatItemCount(group.items.length)}</span>
              </button>
            ) : null}
            {!isCollapsed ? (
              <div className="minimal-card-grid">
                {group.items.map((item) => (
                  <MinimalCard
                    key={item.key}
                    item={item}
                    selected={selectedSet.has(item.key)}
                    focused={inspectorActive && activeKey === item.key}
                    anySelected={anySelected}
                    orderedKeys={orderedKeys}
                    hit={hitByKey?.get(item.key)}
                    searchQuery={searchQuery}
                  />
                ))}
              </div>
            ) : null}
          </section>
        )
      })}
    </div>
  )
}
