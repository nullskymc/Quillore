import { computed } from "@preact/signals"
import type { JSX, RefObject } from "preact"
import { memo } from "preact/compat"
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "preact/hooks"
import { bridgeAvailable, callBridge } from "../bridge"
import { copyToClipboard, safeExternalUrl } from "./Annotations"
import {
  buildCollectionMenuItems,
  useContextMenuTriggerState,
  handleContextMenuKeyDown,
  openContextMenu,
  openContextMenuForElement,
  toContextMenuId,
  type ContextMenuItem,
  type OpenContextMenuOptions,
} from "./ContextMenu"
import {
  activeDragItemKeySet,
  addItemCollection,
  endPaperDrag,
  openEditItemModal,
  purgeItems,
  removeItemCollection,
  restoreItems,
  showEditToast,
  startPaperDrag,
  trashItems,
  updateItemState,
} from "../edit-state"
import {
  formatItemCount,
  hitPageAriaLabel,
  locale,
  readPaperAriaLabel,
  restorePaperAriaLabel,
  selectPaperAriaLabel,
  starPaperAriaLabel,
  t,
} from "../i18n"
import { bibtex, citeKey, escapeRegExp, primaryPdf } from "../library"
import { figureUrl } from "../lib/assetUrl"
import { registerDeskScrollHandler } from "../lib/desk-navigation"
import { getItemDerivations, type ItemDerivationLocale } from "../lib/item-derivations"
import {
  buildOffsets,
  computeGridColumns,
  computeRenderedIndices,
  computeScrollTargetForIndex,
  computeVirtualWindow,
  flattenGridEntries,
  flattenListEntries,
  updateOffsetsFrom,
  type VirtualGridEntry,
  type VirtualListEntry,
} from "../lib/virtual-list"
import { collectionsSignal } from "../library-data"
import { announcePolite } from "../live-announcer"
import {
  browseScrollTop,
  clearDeskSelection,
  deskActiveKey,
  enterStudio,
  hasDeskSelection,
  isDeskInspectorVisible,
  openSearchHit,
  rangeSelectDesk,
  selectedItemKeySet,
  setSingleDeskSelection,
  toggleDeskSelection,
  toggleTagFilter,
  visibleSelectedItemKeys,
} from "../state"
import type { LibraryItem, SearchHit } from "../types"
import { MenuTriggerIconButton } from "./a11y/MenuTriggerButton"
import { useVirtualizedAriaGrid, type GridEntryDescriptor } from "./a11y/useVirtualizedAriaGrid"
import { CheckIcon, ChevronIcon, MoreHorizontalIcon, StarIcon } from "./Icons"

export type DeskGroup = {
  id: string
  label: string
  items: LibraryItem[]
}

const LIST_OVERSCAN = 6
const GRID_OVERSCAN = 2
const LIST_ROW_ESTIMATE = 36
const LIST_ROW_HIT_ESTIMATE = 70
const GROUP_HEADER_FIRST_ESTIMATE = 38
const GROUP_HEADER_SPACED_ESTIMATE = 58
const GRID_ROW_ESTIMATE = 168
const GRID_ROW_COVER_ESTIMATE = 278
const GRID_ROW_HIT_EXTRA = 38
const DEFAULT_VIEWPORT_HEIGHT = 800
const PAPER_ROW_COL_COUNT = 6

let nextGridInstanceId = 1

function useGridInstructionsId(prefix: string): string {
  const idRef = useRef<string | null>(null)
  if (!idRef.current) {
    idRef.current = `${prefix}-instructions-${nextGridInstanceId++}`
  }
  return idRef.current
}

function useSelectionCountAnnouncement(): void {
  const count = visibleSelectedItemKeys.value.length
  const prevCountRef = useRef<number | null>(null)
  useEffect(() => {
    if (prevCountRef.current === null) {
      prevCountRef.current = count
      return
    }
    if (prevCountRef.current !== count) {
      prevCountRef.current = count
      announcePolite(count > 0 ? t("selectionCountAnnouncement", count) : t("selectionClearedAnnouncement"))
    }
  }, [count])
}

function cardHeadingId(itemKey: string): string {
  return `paper-card-title-${itemKey}`
}

function getPaperRowFocusableCount(item: LibraryItem, hit?: SearchHit): number {
  const pages = hitPages(hit)
  const isTrashed = item.trashedAt != null
  // Select (1) + Title open button (1) + hit page pills + Read/Restore (1) + Star (!isTrashed ? 1 : 0) + More actions (1)
  return 4 + pages.length + (isTrashed ? 0 : 1)
}

let cachedDerivationLocaleKey = ""
let cachedDerivationLocale: ItemDerivationLocale | null = null

function getCurrentDerivationLocale(): ItemDerivationLocale {
  const loc = locale.value
  if (cachedDerivationLocale && cachedDerivationLocaleKey === loc) {
    return cachedDerivationLocale
  }
  cachedDerivationLocaleKey = loc
  cachedDerivationLocale = {
    localeKey: loc,
    preprintLabel: t("kindPreprint"),
    anonymousLabel: t("anonymous"),
    formatEtAl: (family) => t("authorsEtAl", family),
  }
  return cachedDerivationLocale
}

function escapePaperKey(key: string): string {
  return typeof CSS !== "undefined" && typeof CSS.escape === "function" ? CSS.escape(key) : key
}

function focusPaperKeyInContainer(container: HTMLElement | null, itemKey: string): boolean {
  const root = container ?? (typeof document !== "undefined" ? document : null)
  if (!root || typeof root.querySelector !== "function") return false
  const el = root.querySelector<HTMLElement>(`[data-paper-key="${escapePaperKey(itemKey)}"]`)
  if (!el) return false
  const focusTarget =
    typeof el.querySelector === "function"
      ? (el.querySelector<HTMLElement>('[data-grid-primary="true"], button') ?? el)
      : el
  focusTarget.focus({ preventScroll: true })
  return true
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

function buildPaperContextMenuItems(item: LibraryItem): ContextMenuItem[] {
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
    return [
      { type: "item", label: t("restoreFromTrash"), onSelect: () => void restoreItems([item.key]) },
      { type: "item", label: t("purgeForever"), danger: true, onSelect: () => void purgeItems([item.key]) },
    ]
  }

  return [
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
  ]
}

function openPaperContextMenu(
  event: MouseEvent,
  item: LibraryItem,
  options?: OpenContextMenuOptions,
): void {
  openContextMenu(event, buildPaperContextMenuItems(item), options)
}

function openPaperOrHit(item: LibraryItem, hit?: SearchHit, pageOverride?: number | null): void {
  if (item.trashedAt != null) return
  if (hit) {
    openSearchHit(hit, pageOverride)
    return
  }
  enterStudio(item.key)
}

export function handlePrimaryPaperClick(
  event: MouseEvent,
  item: LibraryItem,
  anySelected: boolean,
  orderedKeys: string[],
  hit?: SearchHit,
): void {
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
  if (isDeskInspectorVisible()) {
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

export const handleDeskItemClick = handlePrimaryPaperClick

type PaperRowProps = {
  item: LibraryItem
  orderedKeys: string[]
  itemByKey?: Map<string, LibraryItem>
  firstItemKey?: string | null
  activeKeyOverride?: string | null
  hit?: SearchHit
  searchQuery?: string
  hasDivider?: boolean
  top: number
  entryIndex: number
  activeCol: number
  onMeasure?: (entryIndex: number, el: HTMLElement | null, detachingEl?: HTMLElement | null) => void
}

const PaperRow = memo(function PaperRow({
  item,
  orderedKeys,
  itemByKey,
  firstItemKey,
  activeKeyOverride,
  hit,
  searchQuery,
  hasDivider = false,
  top,
  entryIndex,
  activeCol,
  onMeasure,
}: PaperRowProps): JSX.Element {
  const selectedSig = useMemo(() => computed(() => selectedItemKeySet.value.has(item.key)), [item.key])
  const anySelectedSig = useMemo(() => computed(() => hasDeskSelection.value), [])
  const draggingSig = useMemo(() => computed(() => activeDragItemKeySet.value.has(item.key)), [item.key])
  const focusedSig = useMemo(
    () =>
      computed(() => {
        if (!isDeskInspectorVisible()) return false
        if (activeKeyOverride !== undefined) return activeKeyOverride === item.key
        const active = deskActiveKey.value
        const resolved = active && (!itemByKey || itemByKey.has(active)) ? active : (firstItemKey ?? null)
        return resolved === item.key
      }),
    [item.key, activeKeyOverride, itemByKey, firstItemKey],
  )

  const selected = selectedSig.value
  const anySelected = anySelectedSig.value
  const dragging = draggingSig.value
  const focused = focusedSig.value

  const derived = getItemDerivations(item, getCurrentDerivationLocale())
  const parts = derived.titleParts
  const badge = derived.venueBadge
  const { page, total, ratio: progressRatio } = derived.progress
  const isTrashed = item.trashedAt != null
  const firstAuthor = derived.firstAuthor
  const showReadingProgress = !isTrashed && page > 0
  const hasSnippet = Boolean(hit?.snippet && hit.snippet.trim() !== item.title.trim())
  const pages = hitPages(hit)
  const actionCol = 2 + pages.length
  const starCol = actionCol + 1
  const moreCol = isTrashed ? actionCol + 1 : starCol + 1
  const hasMetadata = showReadingProgress || Boolean(badge)
  const menuId = toContextMenuId("paper-menu", item.key)
  const menuTrigger = useContextMenuTriggerState(menuId)

  const rowRef = useRef<HTMLDivElement>(null)
  useLayoutEffect(() => {
    const el = rowRef.current
    if (!el || !onMeasure) return
    onMeasure(entryIndex, el)
    return () => onMeasure(entryIndex, null, el)
  }, [onMeasure, entryIndex])

  return (
    <div
      ref={rowRef}
      role="row"
      aria-rowindex={entryIndex + 1}
      aria-current={focused ? "true" : undefined}
      data-paper-key={item.key}
      data-grid-active-row={activeCol >= 0 ? "true" : undefined}
      style={{ transform: `translateY(${top}px)` }}
      className={[
        "paper-row",
        "virtual-list-row",
        hasDivider ? "has-divider" : "",
        selected ? "selected" : "",
        focused ? "focused" : "",
        dragging ? "dragging" : "",
        hasSnippet || pages.length > 0 ? "has-hit" : "",
        isTrashed ? "trashed" : "",
      ]
        .filter(Boolean)
        .join(" ")}
      draggable={!isTrashed}
      onDragStart={(event) => {
        startPaperDrag(event, item, visibleSelectedItemKeys.value, selectedItemKeySet.value)
      }}
      onDragEnd={() => endPaperDrag()}
      onContextMenu={(event) => openPaperContextMenu(event, item, { triggerId: menuId, menuId })}
      onKeyDown={(event) => {
        handleContextMenuKeyDown(event, () => buildPaperContextMenuItems(item), { triggerId: menuId, menuId })
      }}
    >
      <div className="paper-row-slot" role="gridcell" aria-colindex={1}>
        <span className="paper-row-indicator" aria-hidden="true">
          {showReadingProgress ? <span className="paper-row-dot" /> : null}
        </span>
        <button
          type="button"
          className={["digest-select-box", selected ? "checked" : "", anySelected ? "visible" : ""].filter(Boolean).join(" ")}
          tabIndex={activeCol === 0 ? 0 : -1}
          data-grid-row={entryIndex}
          data-grid-col={0}
          aria-label={selectPaperAriaLabel(item.title, selected)}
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

      <div className="paper-row-main" role="none">
        <div className="paper-row-title-line" role="gridcell" aria-colindex={2} title={item.title}>
          <button
            type="button"
            className="paper-row-title-btn"
            tabIndex={activeCol === 1 ? 0 : -1}
            data-grid-row={entryIndex}
            data-grid-col={1}
            data-grid-primary="true"
            onClick={(event) => handlePrimaryPaperClick(event, item, anySelected, orderedKeys, hit)}
            onDblClick={() => openPaperOrHit(item, hit)}
          >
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
          </button>
        </div>

        {hasSnippet || pages.length > 0 ? (
          <div className="paper-row-snippet-line" role="gridcell" aria-colindex={3}>
            {hasSnippet && hit?.snippet ? (
              <span className="paper-row-snippet">{renderHitSnippet(hit.snippet, searchQuery ?? "")}</span>
            ) : null}
            {pages.length > 0 && hit ? (
              <span className="paper-row-hit-pages">
                {pages.map((p, idx) => (
                  <button
                    key={p}
                    type="button"
                    className="palette-page-pill"
                    tabIndex={activeCol === 2 + idx ? 0 : -1}
                    data-grid-row={entryIndex}
                    data-grid-col={2 + idx}
                    aria-label={hitPageAriaLabel(item.title, p)}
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

      <div className="paper-row-meta" role="none">
        <div className="paper-row-cell" role="gridcell" aria-colindex={4}>
          {!isTrashed ? (
            <button
              type="button"
              className="paper-row-open-btn"
              tabIndex={activeCol === actionCol ? 0 : -1}
              data-grid-row={entryIndex}
              data-grid-col={actionCol}
              aria-label={readPaperAriaLabel(item.title)}
              onClick={(event) => {
                event.stopPropagation()
                openPaperOrHit(item, hit)
              }}
            >
              {t("rowReadAction")}
            </button>
          ) : (
            <button
              type="button"
              className="digest-inline-btn"
              tabIndex={activeCol === actionCol ? 0 : -1}
              data-grid-row={entryIndex}
              data-grid-col={actionCol}
              aria-label={restorePaperAriaLabel(item.title)}
              onClick={(event) => {
                event.stopPropagation()
                void restoreItems([item.key])
              }}
            >
              {t("restoreFromTrash")}
            </button>
          )}
        </div>

        {hasMetadata ? (
          <div className="paper-row-cell" role="gridcell" aria-colindex={5}>
            {showReadingProgress ? (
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
          </div>
        ) : null}

        <div className="paper-row-cell paper-row-actions-cell" role="gridcell" aria-colindex={6}>
          {!isTrashed ? (
            <button
              type="button"
              className={item.starred ? "paper-row-star active" : "paper-row-star"}
              tabIndex={activeCol === starCol ? 0 : -1}
              data-grid-row={entryIndex}
              data-grid-col={starCol}
              title={starPaperAriaLabel(item.title, item.starred === true)}
              aria-label={starPaperAriaLabel(item.title, item.starred === true)}
              aria-pressed={item.starred === true}
              onClick={(event) => {
                event.stopPropagation()
                void updateItemState(item.key, { starred: !item.starred })
              }}
            >
              <StarIcon size={14} filled={item.starred === true} />
            </button>
          ) : null}
          <MenuTriggerIconButton
            size="1"
            variant="ghost"
            color="gray"
            className="paper-row-more"
            tabIndex={activeCol === moreCol ? 0 : -1}
            data-grid-row={entryIndex}
            data-grid-col={moreCol}
            label={t("paperActionsAria", item.title)}
            expanded={menuTrigger.expanded}
            controls={menuTrigger.controls}
            onClick={(event) => {
              event.stopPropagation()
              openContextMenuForElement(event.currentTarget as HTMLElement, buildPaperContextMenuItems(item), {
                triggerId: menuId,
                menuId,
              })
            }}
          >
            <MoreHorizontalIcon size={14} />
          </MenuTriggerIconButton>
        </div>
      </div>
    </div>
  )
})

const VirtualGroupHeader = memo(function VirtualGroupHeader({
  groupId,
  label,
  count,
  isCollapsed,
  isFirstGroup,
  top,
  entryIndex,
  colSpan,
  activeCol,
  onToggle,
  onMeasure,
}: {
  groupId: string
  label: string
  count: number
  isCollapsed: boolean
  isFirstGroup: boolean
  top: number
  entryIndex: number
  colSpan: number
  activeCol: number
  onToggle: (groupId: string) => void
  onMeasure?: (entryIndex: number, el: HTMLElement | null, detachingEl?: HTMLElement | null) => void
}): JSX.Element {
  const headerRef = useRef<HTMLDivElement>(null)
  useLayoutEffect(() => {
    const el = headerRef.current
    if (!el || !onMeasure) return
    onMeasure(entryIndex, el)
    return () => onMeasure(entryIndex, null, el)
  }, [onMeasure, entryIndex])
  return (
    <div
      ref={headerRef}
      role="row"
      aria-rowindex={entryIndex + 1}
      className={isFirstGroup ? "virtual-group-header-row" : "virtual-group-header-row spaced"}
      style={{ transform: `translateY(${top}px)` }}
    >
      <div role="rowheader" aria-colindex={1} aria-colspan={colSpan} className="virtual-group-header-cell">
        <button
          type="button"
          className="digest-group-header"
          tabIndex={activeCol === 0 ? 0 : -1}
          data-grid-row={entryIndex}
          data-grid-col={0}
          data-grid-primary="true"
          aria-expanded={!isCollapsed}
          onClick={() => onToggle(groupId)}
        >
          <ChevronIcon open={!isCollapsed} size={12} />
          <span className="digest-group-label">{label}</span>
          <span className="digest-group-count">{formatItemCount(count)}</span>
        </button>
      </div>
    </div>
  )
})

function estimateListEntryHeight(
  entry: VirtualListEntry<LibraryItem>,
  hitByKey?: Map<string, SearchHit>,
): number {
  if (entry.type === "header") {
    return entry.isFirstGroup ? GROUP_HEADER_FIRST_ESTIMATE : GROUP_HEADER_SPACED_ESTIMATE
  }
  const hit = hitByKey?.get(entry.item.key)
  if (hit && ((hit.snippet && hit.snippet.trim() !== entry.item.title.trim()) || hitPages(hit).length > 0)) {
    return LIST_ROW_HIT_ESTIMATE
  }
  return LIST_ROW_ESTIMATE
}

function listEntryMeasureKey(entry: VirtualListEntry<LibraryItem>, hitByKey?: Map<string, SearchHit>): string {
  if (entry.type === "header") return entry.id
  const hit = hitByKey?.get(entry.item.key)
  const hasHit = Boolean(hit && ((hit.snippet && hit.snippet.trim() !== entry.item.title.trim()) || hitPages(hit).length > 0))
  return `${entry.id}:${hasHit ? 1 : 0}`
}

export function PaperRowList({
  groups,
  orderedKeys,
  activeKey,
  itemByKey,
  firstItemKey,
  scrollRef,
  hitByKey,
  searchQuery,
}: {
  groups: DeskGroup[]
  orderedKeys: string[]
  activeKey?: string | null
  itemByKey?: Map<string, LibraryItem>
  firstItemKey?: string | null
  scrollRef?: RefObject<HTMLDivElement>
  hitByKey?: Map<string, SearchHit>
  searchQuery?: string
}): JSX.Element {
  const [collapsed, setCollapsed] = useState<Record<string, boolean>>({})
  const showGroupHeaders = groups.length > 1 || (groups.length === 1 && groups[0]!.id !== "all")

  const { entries, keyToEntryIndex, keyToGroupId } = useMemo(
    () => flattenListEntries(groups, collapsed, showGroupHeaders),
    [groups, collapsed, showGroupHeaders],
  )

  const measuredHeightsRef = useRef<Map<string, number>>(new Map())
  const [layoutVersion, setLayoutVersion] = useState(0)

  const layout = useMemo(() => {
    const sizes = new Float64Array(entries.length)
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!
      const measured = measuredHeightsRef.current.get(listEntryMeasureKey(entry, hitByKey))
      sizes[i] = measured ?? estimateListEntryHeight(entry, hitByKey)
    }
    const offsets = buildOffsets(sizes)
    return { sizes, offsets }
  }, [entries, hitByKey, layoutVersion])

  const layoutRef = useRef(layout)
  layoutRef.current = layout
  const entriesRef = useRef(entries)
  entriesRef.current = entries
  const hitByKeyRef = useRef(hitByKey)
  hitByKeyRef.current = hitByKey

  const viewportHeightRef = useRef<number>(
    scrollRef?.current?.clientHeight && scrollRef.current.clientHeight > 0
      ? scrollRef.current.clientHeight
      : DEFAULT_VIEWPORT_HEIGHT,
  )
  const scrollTopRef = useRef<number>(scrollRef?.current?.scrollTop ?? browseScrollTop.peek() ?? 0)

  const [windowRange, setWindowRange] = useState<{ startIndex: number; endIndex: number }>(() => {
    const initial = computeVirtualWindow(
      layout.offsets,
      entries.length,
      scrollTopRef.current,
      viewportHeightRef.current,
      LIST_OVERSCAN,
    )
    return { startIndex: initial.startIndex, endIndex: initial.endIndex }
  })
  const windowRangeRef = useRef(windowRange)
  windowRangeRef.current = windowRange

  const syncWindow = useCallback((nextScrollTop: number, nextViewportHeight: number) => {
    scrollTopRef.current = nextScrollTop
    viewportHeightRef.current = nextViewportHeight
    const next = computeVirtualWindow(
      layoutRef.current.offsets,
      entriesRef.current.length,
      nextScrollTop,
      nextViewportHeight,
      LIST_OVERSCAN,
    )
    if (
      next.startIndex !== windowRangeRef.current.startIndex ||
      next.endIndex !== windowRangeRef.current.endIndex
    ) {
      windowRangeRef.current = { startIndex: next.startIndex, endIndex: next.endIndex }
      setWindowRange(windowRangeRef.current)
    }
  }, [])

  // Keep window synchronized when entries or measured layout change.
  useLayoutEffect(() => {
    const el = scrollRef?.current
    const top = el ? el.scrollTop : scrollTopRef.current
    const height = el && el.clientHeight > 0 ? el.clientHeight : viewportHeightRef.current
    syncWindow(top, height)
  }, [entries.length, layout, scrollRef, syncWindow])

  // Observe scroll and viewport height on .desk-body.
  useEffect(() => {
    const el = scrollRef?.current
    if (!el) return

    const onScroll = () => {
      syncWindow(el.scrollTop, el.clientHeight > 0 ? el.clientHeight : DEFAULT_VIEWPORT_HEIGHT)
    }
    el.addEventListener("scroll", onScroll, { passive: true })

    let ro: ResizeObserver | null = null
    if (typeof ResizeObserver !== "undefined") {
      ro = new ResizeObserver(() => {
        syncWindow(el.scrollTop, el.clientHeight > 0 ? el.clientHeight : DEFAULT_VIEWPORT_HEIGHT)
      })
      ro.observe(el)
    }

    onScroll()
    return () => {
      el.removeEventListener("scroll", onScroll)
      ro?.disconnect()
    }
  }, [scrollRef, syncWindow])

  // Dynamic row/header height measurement with a shared ResizeObserver.
  const elToIndexRef = useRef<Map<HTMLElement, number>>(new Map())
  const indexToElRef = useRef<Map<number, HTMLElement>>(new Map())
  const measureRoRef = useRef<ResizeObserver | null>(null)

  const applyMeasuredHeight = useCallback((index: number, height: number) => {
    if (!Number.isFinite(height) || height <= 0) return
    const entry = entriesRef.current[index]
    if (!entry) return
    const key = listEntryMeasureKey(entry, hitByKeyRef.current)
    const prev = layoutRef.current.sizes[index] ?? 0
    if (Math.abs(prev - height) < 0.5) return
    measuredHeightsRef.current.set(key, height)
    layoutRef.current.sizes[index] = height
    updateOffsetsFrom(layoutRef.current.offsets, layoutRef.current.sizes, index)
    setLayoutVersion((v) => v + 1)
  }, [])

  useEffect(() => {
    if (typeof ResizeObserver === "undefined") return
    const ro = new ResizeObserver((roEntries) => {
      let minChanged = -1
      for (const roEntry of roEntries) {
        const el = roEntry.target as HTMLElement
        const idx = elToIndexRef.current.get(el)
        if (idx === undefined) continue
        const entry = entriesRef.current[idx]
        if (!entry) continue
        const measured =
          roEntry.borderBoxSize?.[0]?.blockSize ?? el.getBoundingClientRect().height
        if (!Number.isFinite(measured) || measured <= 0) continue
        const prev = layoutRef.current.sizes[idx] ?? 0
        if (Math.abs(prev - measured) < 0.5) continue
        measuredHeightsRef.current.set(listEntryMeasureKey(entry, hitByKeyRef.current), measured)
        layoutRef.current.sizes[idx] = measured
        if (minChanged < 0 || idx < minChanged) minChanged = idx
      }
      if (minChanged >= 0) {
        updateOffsetsFrom(layoutRef.current.offsets, layoutRef.current.sizes, minChanged)
        setLayoutVersion((v) => v + 1)
      }
    })
    measureRoRef.current = ro
    for (const el of elToIndexRef.current.keys()) {
      ro.observe(el)
    }
    return () => {
      ro.disconnect()
      measureRoRef.current = null
    }
  }, [])

  const onMeasure = useCallback(
    (entryIndex: number, el: HTMLElement | null, detachingEl?: HTMLElement | null) => {
      if (el === null) {
        const targetEl = detachingEl ?? indexToElRef.current.get(entryIndex)
        if (!targetEl) return
        if (indexToElRef.current.get(entryIndex) === targetEl) {
          indexToElRef.current.delete(entryIndex)
        }
        if (elToIndexRef.current.get(targetEl) === entryIndex) {
          elToIndexRef.current.delete(targetEl)
          measureRoRef.current?.unobserve(targetEl)
        }
        return
      }
      const prevIdxForEl = elToIndexRef.current.get(el)
      if (prevIdxForEl !== undefined && prevIdxForEl !== entryIndex && indexToElRef.current.get(prevIdxForEl) === el) {
        indexToElRef.current.delete(prevIdxForEl)
      }
      const prevElForIdx = indexToElRef.current.get(entryIndex)
      if (prevElForIdx && prevElForIdx !== el && elToIndexRef.current.get(prevElForIdx) === entryIndex) {
        measureRoRef.current?.unobserve(prevElForIdx)
        elToIndexRef.current.delete(prevElForIdx)
      }
      indexToElRef.current.set(entryIndex, el)
      elToIndexRef.current.set(el, entryIndex)
      measureRoRef.current?.observe(el)
      const rectHeight = el.getBoundingClientRect().height
      if (rectHeight > 0) {
        applyMeasuredHeight(entryIndex, rectHeight)
      }
    },
    [applyMeasuredHeight],
  )

  const groupsRef = useRef(groups)
  groupsRef.current = groups
  const gridRef = useRef<HTMLDivElement>(null)
  const instructionsId = useGridInstructionsId("paper-row-grid")
  useSelectionCountAnnouncement()

  const toggleGroup = useCallback((groupId: string) => {
    setCollapsed((prev) => {
      const nextCollapsed = prev[groupId] !== true
      const group = groupsRef.current.find((g) => g.id === groupId)
      if (group) {
        announcePolite(
          nextCollapsed
            ? t("groupCollapsedAnnouncement", group.label, group.items.length)
            : t("groupExpandedAnnouncement", group.label, group.items.length),
        )
      }
      return { ...prev, [groupId]: nextCollapsed }
    })
  }, [])

  const scrollToIndexNow = useCallback(
    (entryIndex: number) => {
      const el = scrollRef?.current ?? null
      if (!el) return
      const paddingTop =
        typeof getComputedStyle === "function" ? Number.parseFloat(getComputedStyle(el).paddingTop) || 0 : 0
      const targetTop = computeScrollTargetForIndex(
        layoutRef.current.offsets,
        entryIndex,
        el.scrollTop,
        el.clientHeight > 0 ? el.clientHeight : viewportHeightRef.current,
        paddingTop,
      )
      if (targetTop !== null) {
        el.scrollTop = targetTop
        syncWindow(targetTop, el.clientHeight > 0 ? el.clientHeight : viewportHeightRef.current)
      }
    },
    [scrollRef, syncWindow],
  )

  const gridEntries = useMemo<GridEntryDescriptor[]>(
    () => entries.map((entry) => ({ id: entry.id, groupId: entry.groupId, isHeader: entry.type === "header" })),
    [entries],
  )

  const getListColCount = useCallback((row: number) => {
    const entry = entriesRef.current[row]
    if (!entry || entry.type === "header") return 1
    return getPaperRowFocusableCount(entry.item, hitByKeyRef.current?.get(entry.item.key))
  }, [])

  const getListDefaultCol = useCallback((row: number) => {
    const entry = entriesRef.current[row]
    if (!entry || entry.type === "header") return 0
    return 1
  }, [])

  const handleListActivateRow = useCallback((row: number) => {
    const entry = entriesRef.current[row]
    if (entry && entry.type === "item") {
      deskActiveKey.value = entry.item.key
    }
  }, [])

  const listPageSize = Math.max(1, Math.floor(viewportHeightRef.current / LIST_ROW_ESTIMATE))
  const {
    activePos,
    pinnedRowIndex,
    focusCell,
    handleGridKeyDown,
    handleGridFocusIn,
    handleGridFocusOut,
  } = useVirtualizedAriaGrid({
    gridRef,
    entries: gridEntries,
    getColCount: getListColCount,
    getDefaultCol: getListDefaultCol,
    pageSize: listPageSize,
    onScrollToRow: scrollToIndexNow,
    onActivateRow: handleListActivateRow,
  })

  // Imperative scroll-to-key bridge for ArrowDown / ArrowUp navigation.
  const pendingFocusKeyRef = useRef<string | null>(null)
  const pendingExpandScrollRef = useRef<{ key: string; focus: boolean } | null>(null)
  const keyToEntryIndexRef = useRef(keyToEntryIndex)
  keyToEntryIndexRef.current = keyToEntryIndex
  const keyToGroupIdRef = useRef(keyToGroupId)
  keyToGroupIdRef.current = keyToGroupId

  const scrollToKeyNow = useCallback(
    (itemKey: string, focus: boolean) => {
      const entryIndex = keyToEntryIndexRef.current.get(itemKey)
      if (entryIndex === undefined) {
        const groupId = keyToGroupIdRef.current.get(itemKey)
        if (groupId) {
          pendingExpandScrollRef.current = { key: itemKey, focus }
          setCollapsed((prev) => (prev[groupId] ? { ...prev, [groupId]: false } : prev))
        }
        return
      }
      scrollToIndexNow(entryIndex)
      if (focus) {
        focusCell(entryIndex, 1)
        pendingFocusKeyRef.current = null
      }
    },
    [focusCell, scrollToIndexNow],
  )

  useEffect(() => {
    return registerDeskScrollHandler((itemKey, options) => {
      scrollToKeyNow(itemKey, Boolean(options?.focus))
    })
  }, [scrollToKeyNow])

  useLayoutEffect(() => {
    const pendingExpand = pendingExpandScrollRef.current
    if (pendingExpand && keyToEntryIndex.has(pendingExpand.key)) {
      pendingExpandScrollRef.current = null
      scrollToKeyNow(pendingExpand.key, pendingExpand.focus)
    }
    const pendingFocus = pendingFocusKeyRef.current
    if (pendingFocus) {
      if (focusPaperKeyInContainer(scrollRef?.current ?? null, pendingFocus)) {
        pendingFocusKeyRef.current = null
      }
    }
  }, [windowRange, entries, keyToEntryIndex, scrollRef, scrollToKeyNow])

  const totalHeight = layout.offsets[entries.length] ?? 0
  const renderedIndices = computeRenderedIndices(windowRange, entries.length, pinnedRowIndex)

  const rendered: JSX.Element[] = []
  for (const i of renderedIndices) {
    const entry = entries[i]!
    const top = layout.offsets[i] ?? 0
    const rowActiveCol = activePos.row === i ? activePos.col : -1
    if (entry.type === "header") {
      rendered.push(
        <VirtualGroupHeader
          key={entry.id}
          groupId={entry.groupId}
          label={entry.label}
          count={entry.count}
          isCollapsed={entry.isCollapsed}
          isFirstGroup={entry.isFirstGroup}
          top={top}
          entryIndex={i}
          colSpan={PAPER_ROW_COL_COUNT}
          activeCol={rowActiveCol}
          onToggle={toggleGroup}
          onMeasure={onMeasure}
        />,
      )
    } else {
      rendered.push(
        <PaperRow
          key={entry.id}
          item={entry.item}
          orderedKeys={orderedKeys}
          itemByKey={itemByKey}
          firstItemKey={firstItemKey}
          activeKeyOverride={activeKey}
          hit={hitByKey?.get(entry.item.key)}
          searchQuery={searchQuery}
          hasDivider={entry.indexInGroup > 0}
          top={top}
          entryIndex={i}
          activeCol={rowActiveCol}
          onMeasure={onMeasure}
        />,
      )
    }
  }

  return (
    <div className="digest-grid-root">
      <p id={instructionsId} className="sr-only">
        {t("gridNavInstructions")}
      </p>
      <div
        ref={gridRef}
        className="paper-row-list virtual-list-canvas"
        role="grid"
        aria-label={t("paperListGridAria")}
        aria-describedby={instructionsId}
        aria-rowcount={entries.length}
        aria-colcount={PAPER_ROW_COL_COUNT}
        style={{ height: `${totalHeight}px` }}
        onKeyDown={handleGridKeyDown}
        onFocus={handleGridFocusIn}
        onBlur={handleGridFocusOut}
      >
        {rendered}
      </div>
    </div>
  )
}

type MinimalCardProps = {
  item: LibraryItem
  orderedKeys: string[]
  itemByKey?: Map<string, LibraryItem>
  firstItemKey?: string | null
  activeKeyOverride?: string | null
  hit?: SearchHit
  searchQuery?: string
  rowIndex: number
  colIndex: number
  isActiveCell: boolean
}

const MinimalCard = memo(function MinimalCard({
  item,
  orderedKeys,
  itemByKey,
  firstItemKey,
  activeKeyOverride,
  hit,
  searchQuery,
  rowIndex,
  colIndex,
  isActiveCell,
}: MinimalCardProps): JSX.Element {
  const selectedSig = useMemo(() => computed(() => selectedItemKeySet.value.has(item.key)), [item.key])
  const anySelectedSig = useMemo(() => computed(() => hasDeskSelection.value), [])
  const draggingSig = useMemo(() => computed(() => activeDragItemKeySet.value.has(item.key)), [item.key])
  const focusedSig = useMemo(
    () =>
      computed(() => {
        if (!isDeskInspectorVisible()) return false
        if (activeKeyOverride !== undefined) return activeKeyOverride === item.key
        const active = deskActiveKey.value
        const resolved = active && (!itemByKey || itemByKey.has(active)) ? active : (firstItemKey ?? null)
        return resolved === item.key
      }),
    [item.key, activeKeyOverride, itemByKey, firstItemKey],
  )

  const selected = selectedSig.value
  const anySelected = anySelectedSig.value
  const dragging = draggingSig.value
  const focused = focusedSig.value

  const derived = getItemDerivations(item, getCurrentDerivationLocale())
  const parts = derived.titleParts
  const badge = derived.venueBadge
  const progress = derived.progress
  const isTrashed = item.trashedAt != null
  const firstAuthor = derived.firstAuthor
  const cardTags = derived.cardTags
  const hasFooterContent = isTrashed || cardTags.length > 0 || progress.visible
  const hasSnippet = Boolean(hit?.snippet && hit.snippet.trim() !== item.title.trim())
  const pages = hitPages(hit)
  const headingId = cardHeadingId(item.key)
  const cellTabIndex = isActiveCell ? 0 : -1
  const menuId = toContextMenuId("paper-card-menu", item.key)
  const menuTrigger = useContextMenuTriggerState(menuId)

  return (
    <article
      role="gridcell"
      aria-colindex={colIndex + 1}
      aria-current={focused ? "true" : undefined}
      data-paper-key={item.key}
      className={[
        "minimal-card",
        selected ? "selected" : "",
        focused ? "focused" : "",
        dragging ? "dragging" : "",
        item.coverAnnotationKey ? "has-cover" : "",
        isTrashed ? "trashed" : "",
      ]
        .filter(Boolean)
        .join(" ")}
      draggable={!isTrashed}
      onDragStart={(event) => {
        startPaperDrag(event, item, visibleSelectedItemKeys.value, selectedItemKeySet.value)
      }}
      onDragEnd={() => endPaperDrag()}
      onContextMenu={(event) => openPaperContextMenu(event, item, { triggerId: menuId, menuId })}
      onKeyDown={(event) => {
        handleContextMenuKeyDown(event, () => buildPaperContextMenuItems(item), { triggerId: menuId, menuId })
      }}
    >
      <button
        type="button"
        className={["digest-select-box", selected ? "checked" : "", anySelected ? "visible" : ""].filter(Boolean).join(" ")}
        tabIndex={cellTabIndex}
        data-grid-row={rowIndex}
        data-grid-col={colIndex}
        aria-label={selectPaperAriaLabel(item.title, selected)}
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
            src={figureUrl(item.coverAnnotationKey)}
            alt={parts.shortName ?? item.title}
            loading="lazy"
          />
        </div>
      ) : null}

      <div className="minimal-card-head">
        <div className="minimal-card-title-wrap">
          {parts.shortName ? (
            <h2 id={headingId} className="digest-shortname">
              <button
                type="button"
                className="minimal-card-title-btn"
                tabIndex={cellTabIndex}
                data-grid-row={rowIndex}
                data-grid-col={colIndex}
                data-grid-primary="true"
                onClick={(event) => handlePrimaryPaperClick(event, item, anySelected, orderedKeys, hit)}
                onDblClick={() => openPaperOrHit(item, hit)}
              >
                {parts.shortName}
              </button>
            </h2>
          ) : (
            <h2 id={headingId} className="digest-fulltitle">
              <button
                type="button"
                className="minimal-card-title-btn"
                tabIndex={cellTabIndex}
                data-grid-row={rowIndex}
                data-grid-col={colIndex}
                data-grid-primary="true"
                onClick={(event) => handlePrimaryPaperClick(event, item, anySelected, orderedKeys, hit)}
                onDblClick={() => openPaperOrHit(item, hit)}
              >
                {item.title}
              </button>
            </h2>
          )}
        </div>
        <div className="minimal-card-actions">
          {!isTrashed ? (
            <button
              type="button"
              className={item.starred ? "digest-star-btn active" : "digest-star-btn"}
              tabIndex={cellTabIndex}
              data-grid-row={rowIndex}
              data-grid-col={colIndex}
              title={starPaperAriaLabel(item.title, item.starred === true)}
              aria-label={starPaperAriaLabel(item.title, item.starred === true)}
              aria-pressed={item.starred === true}
              onClick={(event) => {
                event.stopPropagation()
                void updateItemState(item.key, { starred: !item.starred })
              }}
            >
              <StarIcon size={14} filled={item.starred === true} />
            </button>
          ) : null}
          <MenuTriggerIconButton
            size="1"
            variant="ghost"
            color="gray"
            className="minimal-card-more"
            tabIndex={cellTabIndex}
            data-grid-row={rowIndex}
            data-grid-col={colIndex}
            label={t("paperActionsAria", item.title)}
            expanded={menuTrigger.expanded}
            controls={menuTrigger.controls}
            onClick={(event) => {
              event.stopPropagation()
              openContextMenuForElement(event.currentTarget as HTMLElement, buildPaperContextMenuItems(item), {
                triggerId: menuId,
                menuId,
              })
            }}
          >
            <MoreHorizontalIcon size={14} />
          </MenuTriggerIconButton>
        </div>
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
                  tabIndex={cellTabIndex}
                  data-grid-row={rowIndex}
                  data-grid-col={colIndex}
                  aria-label={hitPageAriaLabel(item.title, p)}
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
            tabIndex={cellTabIndex}
            data-grid-row={rowIndex}
            data-grid-col={colIndex}
            aria-label={readPaperAriaLabel(item.title)}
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
            {cardTags.map(({ tag, hue }) => (
              <button
                key={tag}
                type="button"
                className="tag"
                tabIndex={cellTabIndex}
                data-grid-row={rowIndex}
                data-grid-col={colIndex}
                style={{ "--tag-hue": hue }}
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
                tabIndex={cellTabIndex}
                data-grid-row={rowIndex}
                data-grid-col={colIndex}
                aria-label={restorePaperAriaLabel(item.title)}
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
})

const VirtualGridCardRow = memo(function VirtualGridCardRow({
  items,
  columns,
  isLastRowInGroup,
  top,
  entryIndex,
  activeCol,
  orderedKeys,
  itemByKey,
  firstItemKey,
  activeKeyOverride,
  hitByKey,
  searchQuery,
  onMeasure,
}: {
  items: LibraryItem[]
  columns: number
  isLastRowInGroup: boolean
  top: number
  entryIndex: number
  activeCol: number
  orderedKeys: string[]
  itemByKey?: Map<string, LibraryItem>
  firstItemKey?: string | null
  activeKeyOverride?: string | null
  hitByKey?: Map<string, SearchHit>
  searchQuery?: string
  onMeasure?: (entryIndex: number, el: HTMLElement | null, detachingEl?: HTMLElement | null) => void
}): JSX.Element {
  const rowRef = useRef<HTMLDivElement>(null)
  useLayoutEffect(() => {
    const el = rowRef.current
    if (!el || !onMeasure) return
    onMeasure(entryIndex, el)
    return () => onMeasure(entryIndex, null, el)
  }, [onMeasure, entryIndex])
  return (
    <div
      ref={rowRef}
      role="row"
      aria-rowindex={entryIndex + 1}
      className={isLastRowInGroup ? "virtual-grid-row last-in-group" : "virtual-grid-row"}
      style={{ transform: `translateY(${top}px)` }}
    >
      <div
        role="none"
        className="minimal-card-grid minimal-card-grid-row"
        style={{ gridTemplateColumns: `repeat(${columns}, minmax(0, 1fr))` }}
      >
        {items.map((item, idx) => (
          <MinimalCard
            key={item.key}
            item={item}
            orderedKeys={orderedKeys}
            itemByKey={itemByKey}
            firstItemKey={firstItemKey}
            activeKeyOverride={activeKeyOverride}
            hit={hitByKey?.get(item.key)}
            searchQuery={searchQuery}
            rowIndex={entryIndex}
            colIndex={idx}
            isActiveCell={activeCol === idx}
          />
        ))}
      </div>
    </div>
  )
})

function estimateGridEntryHeight(
  entry: VirtualGridEntry<LibraryItem>,
  hitByKey?: Map<string, SearchHit>,
): number {
  if (entry.type === "header") {
    return entry.isFirstGroup ? GROUP_HEADER_FIRST_ESTIMATE : GROUP_HEADER_SPACED_ESTIMATE
  }
  let base = GRID_ROW_ESTIMATE
  let hasHit = false
  for (const item of entry.items) {
    if (item.coverAnnotationKey) base = GRID_ROW_COVER_ESTIMATE
    const hit = hitByKey?.get(item.key)
    if (hit && ((hit.snippet && hit.snippet.trim() !== item.title.trim()) || hitPages(hit).length > 0)) {
      hasHit = true
    }
  }
  const gap = entry.isLastRowInGroup ? 0 : 14
  return base + (hasHit ? GRID_ROW_HIT_EXTRA : 0) + gap
}

function gridEntryMeasureKey(
  entry: VirtualGridEntry<LibraryItem>,
  columns: number,
  hitByKey?: Map<string, SearchHit>,
): string {
  if (entry.type === "header") return entry.id
  const hasHit = entry.items.some((item) => {
    const hit = hitByKey?.get(item.key)
    return Boolean(hit && ((hit.snippet && hit.snippet.trim() !== item.title.trim()) || hitPages(hit).length > 0))
  })
  return `${entry.id}:c${columns}:h${hasHit ? 1 : 0}`
}

export function MinimalPaperGrid({
  groups,
  orderedKeys,
  activeKey,
  itemByKey,
  firstItemKey,
  scrollRef,
  hitByKey,
  searchQuery,
}: {
  groups: DeskGroup[]
  orderedKeys: string[]
  activeKey?: string | null
  itemByKey?: Map<string, LibraryItem>
  firstItemKey?: string | null
  scrollRef?: RefObject<HTMLDivElement>
  hitByKey?: Map<string, SearchHit>
  searchQuery?: string
}): JSX.Element {
  const [collapsed, setCollapsed] = useState<Record<string, boolean>>({})
  const rootRef = useRef<HTMLDivElement>(null)
  const [columns, setColumns] = useState<number>(() => {
    const initialWidth = rootRef.current?.clientWidth || scrollRef?.current?.clientWidth || 640
    return computeGridColumns(initialWidth)
  })
  const showGroupHeaders = groups.length > 1 || (groups.length === 1 && groups[0]!.id !== "all")

  // Observe container width to compute responsive column count matching minmax(300px, 1fr).
  useEffect(() => {
    const target = rootRef.current ?? scrollRef?.current
    if (!target) return
    const updateCols = () => {
      const width = rootRef.current?.clientWidth || target.clientWidth
      if (width <= 0) return
      const nextCols = computeGridColumns(width)
      setColumns((prev) => (prev === nextCols ? prev : nextCols))
    }
    updateCols()
    if (typeof ResizeObserver === "undefined") return
    const ro = new ResizeObserver(updateCols)
    ro.observe(target)
    return () => ro.disconnect()
  }, [scrollRef])

  const { entries, keyToEntryIndex, keyToGroupId } = useMemo(
    () => flattenGridEntries(groups, collapsed, showGroupHeaders, columns),
    [groups, collapsed, showGroupHeaders, columns],
  )

  const measuredHeightsRef = useRef<Map<string, number>>(new Map())
  const [layoutVersion, setLayoutVersion] = useState(0)

  const layout = useMemo(() => {
    const sizes = new Float64Array(entries.length)
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!
      const measured = measuredHeightsRef.current.get(gridEntryMeasureKey(entry, columns, hitByKey))
      sizes[i] = measured ?? estimateGridEntryHeight(entry, hitByKey)
    }
    const offsets = buildOffsets(sizes)
    return { sizes, offsets }
  }, [entries, columns, hitByKey, layoutVersion])

  const layoutRef = useRef(layout)
  layoutRef.current = layout
  const entriesRef = useRef(entries)
  entriesRef.current = entries
  const columnsRef = useRef(columns)
  columnsRef.current = columns
  const hitByKeyRef = useRef(hitByKey)
  hitByKeyRef.current = hitByKey

  const viewportHeightRef = useRef<number>(
    scrollRef?.current?.clientHeight && scrollRef.current.clientHeight > 0
      ? scrollRef.current.clientHeight
      : DEFAULT_VIEWPORT_HEIGHT,
  )
  const scrollTopRef = useRef<number>(scrollRef?.current?.scrollTop ?? browseScrollTop.peek() ?? 0)

  const [windowRange, setWindowRange] = useState<{ startIndex: number; endIndex: number }>(() => {
    const initial = computeVirtualWindow(
      layout.offsets,
      entries.length,
      scrollTopRef.current,
      viewportHeightRef.current,
      GRID_OVERSCAN,
    )
    return { startIndex: initial.startIndex, endIndex: initial.endIndex }
  })
  const windowRangeRef = useRef(windowRange)
  windowRangeRef.current = windowRange

  const syncWindow = useCallback((nextScrollTop: number, nextViewportHeight: number) => {
    scrollTopRef.current = nextScrollTop
    viewportHeightRef.current = nextViewportHeight
    const next = computeVirtualWindow(
      layoutRef.current.offsets,
      entriesRef.current.length,
      nextScrollTop,
      nextViewportHeight,
      GRID_OVERSCAN,
    )
    if (
      next.startIndex !== windowRangeRef.current.startIndex ||
      next.endIndex !== windowRangeRef.current.endIndex
    ) {
      windowRangeRef.current = { startIndex: next.startIndex, endIndex: next.endIndex }
      setWindowRange(windowRangeRef.current)
    }
  }, [])

  useLayoutEffect(() => {
    const el = scrollRef?.current
    const top = el ? el.scrollTop : scrollTopRef.current
    const height = el && el.clientHeight > 0 ? el.clientHeight : viewportHeightRef.current
    syncWindow(top, height)
  }, [entries.length, layout, scrollRef, syncWindow])

  useEffect(() => {
    const el = scrollRef?.current
    if (!el) return

    const onScroll = () => {
      syncWindow(el.scrollTop, el.clientHeight > 0 ? el.clientHeight : DEFAULT_VIEWPORT_HEIGHT)
    }
    el.addEventListener("scroll", onScroll, { passive: true })

    let ro: ResizeObserver | null = null
    if (typeof ResizeObserver !== "undefined") {
      ro = new ResizeObserver(() => {
        syncWindow(el.scrollTop, el.clientHeight > 0 ? el.clientHeight : DEFAULT_VIEWPORT_HEIGHT)
      })
      ro.observe(el)
    }

    onScroll()
    return () => {
      el.removeEventListener("scroll", onScroll)
      ro?.disconnect()
    }
  }, [scrollRef, syncWindow])

  // Dynamic row/header height measurement with a shared ResizeObserver.
  const elToIndexRef = useRef<Map<HTMLElement, number>>(new Map())
  const indexToElRef = useRef<Map<number, HTMLElement>>(new Map())
  const measureRoRef = useRef<ResizeObserver | null>(null)

  const applyMeasuredHeight = useCallback((index: number, height: number) => {
    if (!Number.isFinite(height) || height <= 0) return
    const entry = entriesRef.current[index]
    if (!entry) return
    const key = gridEntryMeasureKey(entry, columnsRef.current, hitByKeyRef.current)
    const prev = layoutRef.current.sizes[index] ?? 0
    if (Math.abs(prev - height) < 0.5) return
    measuredHeightsRef.current.set(key, height)
    layoutRef.current.sizes[index] = height
    updateOffsetsFrom(layoutRef.current.offsets, layoutRef.current.sizes, index)
    setLayoutVersion((v) => v + 1)
  }, [])

  useEffect(() => {
    if (typeof ResizeObserver === "undefined") return
    const ro = new ResizeObserver((roEntries) => {
      let minChanged = -1
      for (const roEntry of roEntries) {
        const el = roEntry.target as HTMLElement
        const idx = elToIndexRef.current.get(el)
        if (idx === undefined) continue
        const entry = entriesRef.current[idx]
        if (!entry) continue
        const measured =
          roEntry.borderBoxSize?.[0]?.blockSize ?? el.getBoundingClientRect().height
        if (!Number.isFinite(measured) || measured <= 0) continue
        const prev = layoutRef.current.sizes[idx] ?? 0
        if (Math.abs(prev - measured) < 0.5) continue
        measuredHeightsRef.current.set(
          gridEntryMeasureKey(entry, columnsRef.current, hitByKeyRef.current),
          measured,
        )
        layoutRef.current.sizes[idx] = measured
        if (minChanged < 0 || idx < minChanged) minChanged = idx
      }
      if (minChanged >= 0) {
        updateOffsetsFrom(layoutRef.current.offsets, layoutRef.current.sizes, minChanged)
        setLayoutVersion((v) => v + 1)
      }
    })
    measureRoRef.current = ro
    for (const el of elToIndexRef.current.keys()) {
      ro.observe(el)
    }
    return () => {
      ro.disconnect()
      measureRoRef.current = null
    }
  }, [])

  const onMeasure = useCallback(
    (entryIndex: number, el: HTMLElement | null, detachingEl?: HTMLElement | null) => {
      if (el === null) {
        const targetEl = detachingEl ?? indexToElRef.current.get(entryIndex)
        if (!targetEl) return
        if (indexToElRef.current.get(entryIndex) === targetEl) {
          indexToElRef.current.delete(entryIndex)
        }
        if (elToIndexRef.current.get(targetEl) === entryIndex) {
          elToIndexRef.current.delete(targetEl)
          measureRoRef.current?.unobserve(targetEl)
        }
        return
      }
      const prevIdxForEl = elToIndexRef.current.get(el)
      if (prevIdxForEl !== undefined && prevIdxForEl !== entryIndex && indexToElRef.current.get(prevIdxForEl) === el) {
        indexToElRef.current.delete(prevIdxForEl)
      }
      const prevElForIdx = indexToElRef.current.get(entryIndex)
      if (prevElForIdx && prevElForIdx !== el && elToIndexRef.current.get(prevElForIdx) === entryIndex) {
        measureRoRef.current?.unobserve(prevElForIdx)
        elToIndexRef.current.delete(prevElForIdx)
      }
      indexToElRef.current.set(entryIndex, el)
      elToIndexRef.current.set(el, entryIndex)
      measureRoRef.current?.observe(el)
      const rectHeight = el.getBoundingClientRect().height
      if (rectHeight > 0) {
        applyMeasuredHeight(entryIndex, rectHeight)
      }
    },
    [applyMeasuredHeight],
  )

  const groupsRef = useRef(groups)
  groupsRef.current = groups
  const gridRef = useRef<HTMLDivElement>(null)
  const instructionsId = useGridInstructionsId("paper-card-grid")
  useSelectionCountAnnouncement()

  const toggleGroup = useCallback((groupId: string) => {
    setCollapsed((prev) => {
      const nextCollapsed = prev[groupId] !== true
      const group = groupsRef.current.find((g) => g.id === groupId)
      if (group) {
        announcePolite(
          nextCollapsed
            ? t("groupCollapsedAnnouncement", group.label, group.items.length)
            : t("groupExpandedAnnouncement", group.label, group.items.length),
        )
      }
      return { ...prev, [groupId]: nextCollapsed }
    })
  }, [])

  const scrollToIndexNow = useCallback(
    (entryIndex: number) => {
      const el = scrollRef?.current ?? null
      if (!el) return
      const paddingTop =
        typeof getComputedStyle === "function" ? Number.parseFloat(getComputedStyle(el).paddingTop) || 0 : 0
      const targetTop = computeScrollTargetForIndex(
        layoutRef.current.offsets,
        entryIndex,
        el.scrollTop,
        el.clientHeight > 0 ? el.clientHeight : viewportHeightRef.current,
        paddingTop,
      )
      if (targetTop !== null) {
        el.scrollTop = targetTop
        syncWindow(targetTop, el.clientHeight > 0 ? el.clientHeight : viewportHeightRef.current)
      }
    },
    [scrollRef, syncWindow],
  )

  const gridEntries = useMemo<GridEntryDescriptor[]>(
    () => entries.map((entry) => ({ id: entry.id, groupId: entry.groupId, isHeader: entry.type === "header" })),
    [entries],
  )

  const getGridColCount = useCallback((row: number) => {
    const entry = entriesRef.current[row]
    if (!entry || entry.type === "header") return 1
    return entry.items.length
  }, [])

  const handleGridActivateRow = useCallback((row: number, col: number) => {
    const entry = entriesRef.current[row]
    if (entry && entry.type === "card-row") {
      const item = entry.items[col] ?? entry.items[0]
      if (item) deskActiveKey.value = item.key
    }
  }, [])

  const gridPageSize = Math.max(1, Math.floor(viewportHeightRef.current / GRID_ROW_ESTIMATE))
  const {
    activePos,
    pinnedRowIndex,
    focusCell,
    handleGridKeyDown,
    handleGridFocusIn,
    handleGridFocusOut,
  } = useVirtualizedAriaGrid({
    gridRef,
    entries: gridEntries,
    getColCount: getGridColCount,
    pageSize: gridPageSize,
    onScrollToRow: scrollToIndexNow,
    onActivateRow: handleGridActivateRow,
  })

  // Imperative scroll-to-key bridge for ArrowDown / ArrowUp navigation.
  const pendingFocusKeyRef = useRef<string | null>(null)
  const pendingExpandScrollRef = useRef<{ key: string; focus: boolean } | null>(null)
  const keyToEntryIndexRef = useRef(keyToEntryIndex)
  keyToEntryIndexRef.current = keyToEntryIndex
  const keyToGroupIdRef = useRef(keyToGroupId)
  keyToGroupIdRef.current = keyToGroupId

  const scrollToKeyNow = useCallback(
    (itemKey: string, focus: boolean) => {
      const entryIndex = keyToEntryIndexRef.current.get(itemKey)
      if (entryIndex === undefined) {
        const groupId = keyToGroupIdRef.current.get(itemKey)
        if (groupId) {
          pendingExpandScrollRef.current = { key: itemKey, focus }
          setCollapsed((prev) => (prev[groupId] ? { ...prev, [groupId]: false } : prev))
        }
        return
      }
      scrollToIndexNow(entryIndex)
      if (focus) {
        const entry = entriesRef.current[entryIndex]
        const colIdx =
          entry && entry.type === "card-row"
            ? Math.max(0, entry.items.findIndex((item) => item.key === itemKey))
            : 0
        focusCell(entryIndex, colIdx)
        pendingFocusKeyRef.current = null
      }
    },
    [focusCell, scrollToIndexNow],
  )

  useEffect(() => {
    return registerDeskScrollHandler((itemKey, options) => {
      scrollToKeyNow(itemKey, Boolean(options?.focus))
    })
  }, [scrollToKeyNow])

  useLayoutEffect(() => {
    const pendingExpand = pendingExpandScrollRef.current
    if (pendingExpand && keyToEntryIndex.has(pendingExpand.key)) {
      pendingExpandScrollRef.current = null
      scrollToKeyNow(pendingExpand.key, pendingExpand.focus)
    }
    const pendingFocus = pendingFocusKeyRef.current
    if (pendingFocus) {
      if (focusPaperKeyInContainer(scrollRef?.current ?? null, pendingFocus)) {
        pendingFocusKeyRef.current = null
      }
    }
  }, [windowRange, entries, keyToEntryIndex, scrollRef, scrollToKeyNow])

  const totalHeight = layout.offsets[entries.length] ?? 0
  const renderedIndices = computeRenderedIndices(windowRange, entries.length, pinnedRowIndex)

  const rendered: JSX.Element[] = []
  for (const i of renderedIndices) {
    const entry = entries[i]!
    const top = layout.offsets[i] ?? 0
    const rowActiveCol = activePos.row === i ? activePos.col : -1
    if (entry.type === "header") {
      rendered.push(
        <VirtualGroupHeader
          key={entry.id}
          groupId={entry.groupId}
          label={entry.label}
          count={entry.count}
          isCollapsed={entry.isCollapsed}
          isFirstGroup={entry.isFirstGroup}
          top={top}
          entryIndex={i}
          colSpan={columns}
          activeCol={rowActiveCol}
          onToggle={toggleGroup}
          onMeasure={onMeasure}
        />,
      )
    } else {
      rendered.push(
        <VirtualGridCardRow
          key={entry.id}
          items={entry.items}
          columns={columns}
          isLastRowInGroup={entry.isLastRowInGroup}
          top={top}
          entryIndex={i}
          activeCol={rowActiveCol}
          orderedKeys={orderedKeys}
          itemByKey={itemByKey}
          firstItemKey={firstItemKey}
          activeKeyOverride={activeKey}
          hitByKey={hitByKey}
          searchQuery={searchQuery}
          onMeasure={onMeasure}
        />,
      )
    }
  }

  return (
    <div ref={rootRef} className="digest-grid-root">
      <p id={instructionsId} className="sr-only">
        {t("gridNavInstructions")}
      </p>
      <div
        ref={gridRef}
        className="virtual-list-canvas"
        role="grid"
        aria-label={t("paperGridAria")}
        aria-describedby={instructionsId}
        aria-rowcount={entries.length}
        aria-colcount={columns}
        style={{ height: `${totalHeight}px` }}
        onKeyDown={handleGridKeyDown}
        onFocus={handleGridFocusIn}
        onBlur={handleGridFocusOut}
      >
        {rendered}
      </div>
    </div>
  )
}
