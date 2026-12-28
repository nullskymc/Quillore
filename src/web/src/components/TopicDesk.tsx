import { effect } from "@preact/signals"
import { SegmentedControl } from "@radix-ui/themes"
import type { JSX, RefObject } from "preact"
import { AccessibleIconButton } from "./a11y/AccessibleIconButton"
import { TopicDeskSearchSkeleton } from "./LoadingSkeletons"
import { memo } from "preact/compat"
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "preact/hooks"
import { bridgeAvailable } from "../bridge"
import { openAddItemModal, purgeItems, requestConfirm, restoreItems } from "../edit-state"
import { formatItemCount, intlLocale, t, type MessageKey } from "../i18n"
import { prefetchAddItemModal, prefetchCommandPalette } from "../lib/chunk-prefetch"
import { scrollDeskToKey } from "../lib/desk-navigation"
import { formatShortcut } from "../lib/platform"
import { collectionName, getCollator, includeSubcollections, isVirtualCollection, itemsFor, matchesDeskFilter, primaryPdf, sortLibraryItems } from "../library"
import { useNarrowViewport } from "../lib/viewport"
import { collectionsSignal, itemsSignal, libraryError, libraryPhase } from "../library-data"
import { refreshLibrary } from "../load-library"
import { queryLibrarySearch } from "../search"
import {
  browseScrollTop,
  clearTagFilters,
  DESK_INSPECTOR_RATIO_MAX,
  DESK_INSPECTOR_RATIO_MIN,
  deskActiveKey,
  deskDrawerMode,
  deskDrawerOpen,
  deskFilterText,
  deskInspectorOpen,
  deskInspectorRatio,
  deskOrderedKeys,
  deskView,
  deskYearFilter,
  focusMode,
  groupBy,
  hasDeskSelection,
  pruneDeskSelection,
  resetDeskInspectorRatio,
  searchMode,
  selectedCollectionKey,
  selectedTags,
  setDeskDrawerOpen,
  setDeskInspectorRatio,
  setDeskView,
  setGroupBy,
  setSidebarDrawerOpen,
  setSortBy,
  sidebarDrawerOpen,
  sortBy,
  sortDir,
  toggleDeskInspector,
  toggleSortDir,
  toggleTagFilter,
  type GroupByMode,
  type SortBy,
} from "../state"
import type { LibraryItem, SearchHit, SearchMode } from "../types"
import { FilterChip } from "./AriaPrimitives"
import { BatchActionBar } from "./BatchActionBar"
import { DisclosureIconButton } from "./a11y/DisclosureIconButton"
import { MenuTriggerIconButton } from "./a11y/MenuTriggerButton"
import { PaneResizer } from "./a11y/PaneResizer"
import { MAIN_CONTENT_ID } from "./a11y/SkipLink"
import { usePaneResizeDrag } from "./a11y/usePaneResizeDrag"
import { openContextMenuAt, useContextMenuTriggerState } from "./ContextMenu"
import { DeskInspector } from "./DeskInspector"
import { SlideOverDrawer } from "./SlideOverDrawer"
import { usePresenceSnapshot } from "./useAnimatedPresence"
import { MinimalPaperGrid, PaperRowList, type DeskGroup } from "./DigestCardGrid"
import {
  GridIcon,
  ListCompactIcon,
  PanelRightIcon,
  PlusIcon,
  RestoreIcon,
  SearchIcon,
  SidebarIcon,
  SlidersIcon,
  TrashIcon,
} from "./Icons"

const deskFilterInput = { current: null as HTMLInputElement | null }
const DESK_FILTER_MENU_ID = "desk-filter-menu"
const DOT_METER_COUNT = 12

const DESK_SEARCH_MODES: { id: SearchMode; labelKey: MessageKey }[] = [
  { id: "hybrid", labelKey: "modeHybrid" },
  { id: "semantic", labelKey: "modeSemantic" },
  { id: "lexical", labelKey: "modeLexical" },
]

function filterScopeItems(items: LibraryItem[]): LibraryItem[] {
  const activeTags = selectedTags.value
  const yearFilter = deskYearFilter.value
  return items.filter((item) => {
    if (activeTags.length > 0 && !activeTags.every((tag) => item.tags.includes(tag))) return false
    if (yearFilter !== null && item.year !== yearFilter) return false
    return true
  })
}

function filterDeskItems(items: LibraryItem[]): LibraryItem[] {
  const scoped = filterScopeItems(items)
  const needle = deskFilterText.value.trim().toLowerCase()
  if (!needle) return scoped

  return scoped.filter((item) => matchesDeskFilter(item, needle))
}

function groupDeskItems(items: LibraryItem[], mode: GroupByMode): DeskGroup[] {
  if (mode === "none") {
    return [{ id: "all", label: "", items }]
  }
  if (mode === "year") {
    const byYear = new Map<number, LibraryItem[]>()
    for (const item of items) {
      const yr = item.year > 0 ? item.year : 0
      const list = byYear.get(yr) ?? []
      list.push(item)
      byYear.set(yr, list)
    }
    return [...byYear.entries()]
      .sort((a, b) => {
        if (a[0] === 0) return 1
        if (b[0] === 0) return -1
        return b[0] - a[0]
      })
      .map(([yr, groupItems]) => ({
        id: `year-${yr}`,
        label: yr > 0 ? String(yr) : t("groupYearUnknown"),
        items: groupItems,
      }))
  }
  const byTag = new Map<string, LibraryItem[]>()
  const untagged: LibraryItem[] = []
  for (const item of items) {
    if (item.tags.length === 0) {
      untagged.push(item)
      continue
    }
    for (const tag of item.tags) {
      const list = byTag.get(tag) ?? []
      list.push(item)
      byTag.set(tag, list)
    }
  }
  const locCollator = getCollator(intlLocale())
  const groups: DeskGroup[] = [...byTag.entries()]
    .sort((a, b) => b[1].length - a[1].length || locCollator.compare(a[0], b[0]))
    .map(([tag, groupItems]) => ({ id: `tag-${tag}`, label: `# ${tag}`, items: groupItems }))
  if (untagged.length > 0) {
    groups.push({ id: "tag-none", label: t("groupUntagged"), items: untagged })
  }
  return groups
}

function DeskInspectorPane({
  workspaceRef,
  itemByKey,
  fallbackItem,
  isDrawer = false,
  drawerOpen = true,
  isNarrowViewport = false,
  onStartResize,
}: {
  workspaceRef: RefObject<HTMLDivElement>
  itemByKey: Map<string, LibraryItem>
  fallbackItem: LibraryItem | null
  isDrawer?: boolean
  drawerOpen?: boolean
  isNarrowViewport?: boolean
  onStartResize: (event: PointerEvent) => void
}): JSX.Element {
  const activeKey = deskActiveKey.value
  const activePreviewItem = (activeKey ? itemByKey.get(activeKey) : undefined) ?? fallbackItem
  const drawerPreviewItem = usePresenceSnapshot(activePreviewItem)
  const inspectorRatio = deskInspectorRatio.value

  useLayoutEffect(() => {
    const workspaceEl = workspaceRef.current
    if (!workspaceEl) return
    if (isDrawer || isNarrowViewport) {
      workspaceEl.style.removeProperty("--desk-inspector-w")
      return
    }
    workspaceEl.style.setProperty(
      "--desk-inspector-w",
      `${Math.round(inspectorRatio * 1000) / 10}%`,
    )
  }, [inspectorRatio, workspaceRef, isDrawer, isNarrowViewport])

  if (isDrawer) {
    const isOpen = drawerOpen && Boolean(activePreviewItem)
    const displayItem = activePreviewItem ?? drawerPreviewItem
    return (
      <SlideOverDrawer
        open={isOpen}
        onClose={() => setDeskDrawerOpen(false)}
        backdropClassName="desk-drawer-backdrop"
        panelClassName="desk-inspector is-drawer"
        ariaLabel={displayItem?.title ?? t("toggleInspector")}
      >
        <DeskInspector item={displayItem} isDrawer />
      </SlideOverDrawer>
    )
  }

  return (
    <>
      <PaneResizer
        className="desk-inspector-resizer"
        label={t("resizeInspector")}
        title={t("resizeTitle")}
        value={Math.round(inspectorRatio * 100)}
        min={Math.round(DESK_INSPECTOR_RATIO_MIN * 100)}
        max={Math.round(DESK_INSPECTOR_RATIO_MAX * 100)}
        step={2}
        largeStep={8}
        invertHorizontal
        valueText={`${Math.round(inspectorRatio * 100)}%`}
        onChange={(pct) => setDeskInspectorRatio(pct / 100)}
        onReset={resetDeskInspectorRatio}
        onPointerDown={onStartResize}
      />
      <DeskInspector item={activePreviewItem} />
    </>
  )
}

export const TopicDesk = memo(function TopicDesk(): JSX.Element {
  const isNarrowViewport = useNarrowViewport()
  const collectionKey = selectedCollectionKey.value
  const activeTags = selectedTags.value
  const activeTagsKey = activeTags.join("\u0000")
  const yearFilter = deskYearFilter.value
  const rawSearchText = deskFilterText.value
  const trimmedSearch = rawSearchText.trim()
  const currentSearchMode = searchMode.value
  const view = deskView.value
  const currentGroupBy = groupBy.value
  const currentSortBy = sortBy.value
  const currentSortDir = sortDir.value
  const inspectorOpen = deskInspectorOpen.value
  const isDrawerMode = deskDrawerMode.value
  const drawerOpen = deskDrawerOpen.value
  const inspectorVisible = isDrawerMode ? drawerOpen : inspectorOpen
  const isTrash = collectionKey === "trash"
  const scrollRef = useRef<HTMLDivElement>(null)
  const scrollTopRafRef = useRef<number | null>(null)
  const pendingScrollTopRef = useRef(0)
  const workspaceRef = useRef<HTMLDivElement>(null)
  const searchSeqRef = useRef(0)

  const [backendHits, setBackendHits] = useState<SearchHit[] | null>(null)
  const [searchBusy, setSearchBusy] = useState(false)
  const [searchWarn, setSearchWarn] = useState<string | null>(null)
  const [searchErr, setSearchErr] = useState<string | null>(null)
  const [searchAllScope, setSearchAllScope] = useState(false)

  useEffect(() => {
    setSearchAllScope(false)
  }, [collectionKey])

  useEffect(() => {
    if (!trimmedSearch && searchAllScope) {
      setSearchAllScope(false)
    }
  }, [trimmedSearch, searchAllScope])

  const allItems = itemsSignal.value
  const allCollections = collectionsSignal.value
  const recursiveCollections = includeSubcollections.value
  const effectiveCollectionKey = searchAllScope && trimmedSearch && !isTrash ? "all" : collectionKey
  const baseItems = useMemo(
    () => itemsFor(collectionKey, ""),
    [collectionKey, allItems, allCollections, recursiveCollections],
  )
  const collectionItems = useMemo(
    () => (effectiveCollectionKey === collectionKey ? baseItems : itemsFor(effectiveCollectionKey, "")),
    [effectiveCollectionKey, collectionKey, baseItems, allItems, allCollections, recursiveCollections],
  )
  const availableYears = useMemo(
    () =>
      [...new Set(baseItems.map((item) => item.year).filter((y) => y > 0))].sort((a, b) => b - a),
    [baseItems],
  )

  useEffect(() => {
    if (!trimmedSearch || isTrash) {
      searchSeqRef.current += 1
      setBackendHits(null)
      setSearchBusy(false)
      setSearchWarn(null)
      setSearchErr(null)
      return
    }
    const seq = ++searchSeqRef.current
    setSearchBusy(true)
    setSearchErr(null)
    const timer = window.setTimeout(() => {
      void queryLibrarySearch({
        text: trimmedSearch,
        mode: currentSearchMode,
        collectionKey: isVirtualCollection(effectiveCollectionKey) ? undefined : effectiveCollectionKey,
        tag: activeTags.length > 0 ? activeTags[0] : undefined,
        yearSpec: yearFilter !== null ? String(yearFilter) : undefined,
        top: 50,
      })
        .then((res) => {
          if (searchSeqRef.current !== seq) return
          if (!bridgeAvailable() && res.results.length === 0 && !res.warning) {
            setBackendHits(null)
            setSearchWarn(null)
            setSearchErr(null)
            return
          }
          setBackendHits(res.results)
          setSearchWarn(res.warning?.trim() || null)
          setSearchErr(null)
        })
        .catch((err) => {
          if (searchSeqRef.current !== seq) return
          setBackendHits(null)
          setSearchWarn(null)
          setSearchErr(err instanceof Error ? err.message : String(err))
        })
        .finally(() => {
          if (searchSeqRef.current === seq) setSearchBusy(false)
        })
    }, 220)
    return () => window.clearTimeout(timer)
  }, [trimmedSearch, currentSearchMode, effectiveCollectionKey, activeTagsKey, yearFilter, isTrash])

  const hitByKey = useMemo(() => {
    if (!backendHits || backendHits.length === 0) return undefined
    const map = new Map<string, SearchHit>()
    for (const hit of backendHits) {
      if (!map.has(hit.itemKey)) map.set(hit.itemKey, hit)
    }
    return map
  }, [backendHits])

  const usingBackendHits = Boolean(trimmedSearch && !isTrash && backendHits !== null)

  const filteredItems = useMemo(() => {
    if (usingBackendHits && backendHits) {
      const scoped = filterScopeItems(collectionItems)
      const byKey = new Map(scoped.map((item) => [item.key, item]))
      const seen = new Set<string>()
      const ordered: LibraryItem[] = []
      for (const hit of backendHits) {
        if (seen.has(hit.itemKey)) continue
        const matched = byKey.get(hit.itemKey)
        if (!matched) continue
        seen.add(hit.itemKey)
        ordered.push(matched)
      }
      return ordered
    }
    const filtered = filterDeskItems(collectionItems)
    if (effectiveCollectionKey === "recent" || effectiveCollectionKey === "trash") {
      return filtered
    }
    return sortLibraryItems(filtered, currentSortBy, currentSortDir, effectiveCollectionKey)
  }, [
    usingBackendHits,
    backendHits,
    effectiveCollectionKey,
    activeTagsKey,
    yearFilter,
    rawSearchText,
    currentSortBy,
    currentSortDir,
    collectionItems,
  ])

  const groups = useMemo(() => groupDeskItems(filteredItems, currentGroupBy), [filteredItems, currentGroupBy])
  const orderedKeys = useMemo(() => groups.flatMap((g) => g.items.map((i) => i.key)), [groups])
  const inProgressCount = useMemo(
    () => filteredItems.reduce((acc, item) => acc + ((primaryPdf(item)?.lastReadPage ?? 0) > 0 ? 1 : 0), 0),
    [filteredItems],
  )
  const filledDots =
    filteredItems.length > 0
      ? Math.min(DOT_METER_COUNT, Math.round((inProgressCount / filteredItems.length) * DOT_METER_COUNT))
      : 0
  const itemByKey = useMemo(() => {
    const map = new Map<string, LibraryItem>()
    for (const item of filteredItems) {
      map.set(item.key, item)
    }
    return map
  }, [filteredItems])
  const firstItem = filteredItems[0] ?? null
  const firstItemKey = firstItem?.key ?? null
  const phase = libraryPhase.value
  const loadError = libraryError.value
  const totalItemsCount = itemsSignal.value.length
  const [retrying, setRetrying] = useState(false)
  const mountedRef = useRef(true)
  useEffect(() => {
    mountedRef.current = true
    return () => {
      mountedRef.current = false
    }
  }, [])
  const handleRetry = useCallback(async () => {
    if (retrying) return
    setRetrying(true)
    try {
      await refreshLibrary()
    } finally {
      if (mountedRef.current) setRetrying(false)
    }
  }, [retrying])
  const hasMountedOrderedKeysRef = useRef(false)

  useLayoutEffect(() => {
    deskOrderedKeys.value = orderedKeys
    if (phase === "loading") return
    if (!hasMountedOrderedKeysRef.current) {
      hasMountedOrderedKeysRef.current = true
      return
    }
    pruneDeskSelection(orderedKeys)
  }, [orderedKeys, phase])

  useEffect(() => {
    let wasActive = hasDeskSelection.peek()
    let rafId: number | null = null
    const cancelPendingRaf = () => {
      if (rafId === null) return
      if (typeof window !== "undefined" && typeof window.cancelAnimationFrame === "function") {
        window.cancelAnimationFrame(rafId)
      } else if (typeof cancelAnimationFrame === "function") {
        cancelAnimationFrame(rafId)
      }
      rafId = null
    }
    const dispose = effect(() => {
      const active = hasDeskSelection.value
      const scrollEl = scrollRef.current
      scrollEl?.classList.toggle("has-batch-bar", active)
      if (active && !wasActive && scrollEl) {
        const activeEl = typeof document !== "undefined" ? (document.activeElement as HTMLElement | null) : null
        const focusedKey = activeEl?.closest?.<HTMLElement>("[data-paper-key]")?.dataset.paperKey ?? null
        const targetKey = focusedKey ?? (activeEl && scrollEl.contains(activeEl) ? deskActiveKey.peek() : null)
        if (targetKey) {
          scrollDeskToKey(targetKey, { focus: false })
          cancelPendingRaf()
          const scheduleRaf =
            typeof window !== "undefined" && typeof window.requestAnimationFrame === "function"
              ? window.requestAnimationFrame
              : typeof requestAnimationFrame === "function"
                ? requestAnimationFrame
                : null
          if (scheduleRaf) {
            rafId = scheduleRaf(() => {
              rafId = null
              if (hasDeskSelection.peek()) {
                scrollDeskToKey(targetKey, { focus: false })
              }
            })
          }
        }
      }
      wasActive = active
    })
    return () => {
      cancelPendingRaf()
      dispose()
    }
  }, [])

  useEffect(
    () => () => {
      if (scrollTopRafRef.current !== null) {
        if (typeof window.cancelAnimationFrame === "function") {
          window.cancelAnimationFrame(scrollTopRafRef.current)
        } else if (typeof cancelAnimationFrame === "function") {
          cancelAnimationFrame(scrollTopRafRef.current)
        } else {
          window.clearTimeout(scrollTopRafRef.current)
        }
        scrollTopRafRef.current = null
      }
    },
    [],
  )

  useLayoutEffect(() => {
    const el = scrollRef.current
    const savedScrollTop = browseScrollTop.peek()
    if (el && savedScrollTop > 0) {
      el.scrollTop = savedScrollTop
    }
  }, [])

  const { onPointerDown: startInspectorResize } = usePaneResizeDrag({
    containerRef: workspaceRef,
    cssVar: "--desk-inspector-w",
    disabled: !inspectorVisible || isDrawerMode,
    initDrag: (_event, workspaceEl) => {
      const containerWidth = workspaceEl.getBoundingClientRect().width
      if (containerWidth <= 0) return null
      const initialRatio = deskInspectorRatio.value
      return {
        initialValue: initialRatio,
        state: { containerWidth, startWidth: initialRatio * containerWidth },
      }
    },
    computeValue: (moveEvent, { startX, state }) => {
      const delta = startX - moveEvent.clientX
      const raw = (state.startWidth + delta) / state.containerWidth
      const clamped = Math.min(DESK_INSPECTOR_RATIO_MAX, Math.max(DESK_INSPECTOR_RATIO_MIN, raw))
      return Math.round(clamped * 1000) / 1000
    },
    formatValue: (ratio) => `${Math.round(ratio * 1000) / 10}%`,
    onCommit: (ratio) => setDeskInspectorRatio(ratio),
  })

  const sortLabel =
    currentSortBy === "year"
      ? t("sortYear")
      : currentSortBy === "title"
        ? t("sortTitle")
        : currentSortBy === "author"
          ? t("sortAuthor")
          : t("sortAdded")

  const groupLabel =
    currentGroupBy === "year"
      ? t("groupByYear")
      : currentGroupBy === "tag"
        ? t("groupByTag")
        : t("groupByNone")

  const yearLabel = yearFilter !== null ? String(yearFilter) : t("deskAllYears")
  const hasActiveDeskFilter = yearFilter !== null || currentGroupBy !== "none"
  const filterTooltip = `${t("sortButtonPrefix", sortLabel)} · ${yearLabel} · ${groupLabel}`

  const filterMenu = useContextMenuTriggerState(DESK_FILTER_MENU_ID)

  function openFilterMenu(event: MouseEvent): void {
    const triggerElement = event.currentTarget as HTMLElement
    const rect = triggerElement.getBoundingClientRect()
    const fields: { id: SortBy; label: string }[] = [
      { id: "added", label: t("sortAdded") },
      { id: "year", label: t("sortYear") },
      { id: "title", label: t("sortTitle") },
      { id: "author", label: t("sortAuthor") },
    ]
    const groupOptions: { id: GroupByMode; label: string }[] = [
      { id: "none", label: t("groupByNone") },
      { id: "year", label: t("groupByYear") },
      { id: "tag", label: t("groupByTag") },
    ]
    openContextMenuAt(
      rect.left,
      rect.bottom + 4,
      [
      {
        type: "item",
        label: `${t("sortButtonPrefix", sortLabel)} (${currentSortDir === "asc" ? "↑" : "↓"})`,
        children: [
          ...fields.map((f) => ({
            type: "item" as const,
            label: f.label,
            checked: currentSortBy === f.id,
            onSelect: () => setSortBy(f.id),
          })),
          { type: "separator" },
          {
            type: "item",
            label: t("sortDirAsc"),
            checked: currentSortDir === "asc",
            onSelect: () => {
              if (currentSortDir !== "asc") toggleSortDir()
            },
          },
          {
            type: "item",
            label: t("sortDirDesc"),
            checked: currentSortDir === "desc",
            onSelect: () => {
              if (currentSortDir !== "desc") toggleSortDir()
            },
          },
        ],
      },
      {
        type: "item",
        label: `${t("sortYear")}: ${yearLabel}`,
        children: [
          {
            type: "item",
            label: t("deskAllYears"),
            checked: deskYearFilter.value === null,
            onSelect: () => {
              deskYearFilter.value = null
            },
          },
          ...(availableYears.length > 0 ? [{ type: "separator" as const }] : []),
          ...availableYears.map((yr) => ({
            type: "item" as const,
            label: String(yr),
            checked: deskYearFilter.value === yr,
            onSelect: () => {
              deskYearFilter.value = yr
            },
          })),
        ],
      },
      {
        type: "item",
        label: groupLabel,
        children: groupOptions.map((opt) => ({
          type: "item" as const,
          label: opt.label,
          checked: currentGroupBy === opt.id,
          onSelect: () => setGroupBy(opt.id),
        })),
      },
      ...(hasActiveDeskFilter
        ? [
            { type: "separator" as const },
            {
              type: "item" as const,
              label: t("clear"),
              onSelect: () => {
                deskYearFilter.value = null
                setGroupBy("none")
              },
            },
          ]
        : []),
      ],
      {
        triggerId: DESK_FILTER_MENU_ID,
        menuId: DESK_FILTER_MENU_ID,
        triggerElement,
      },
    )
  }

  const sidebarCollapsed = focusMode.value || isNarrowViewport
  const sidebarDrawerVisible = isNarrowViewport && sidebarDrawerOpen.value
  const hasBatchBar = hasDeskSelection.peek()
  const searchPlaceholder =
    collectionKey === "all"
      ? t("deskFilterAllPlaceholder")
      : t("deskFilterInScopePlaceholder", collectionName(collectionKey))

  return (
    <main id={MAIN_CONTENT_ID} tabIndex={-1} className="pane desk" aria-label={collectionName(collectionKey)}>
      <div ref={workspaceRef} className="desk-workspace">
        <div className="desk-main-col">
          <header className={sidebarCollapsed ? "desk-header traffic-pad" : "desk-header"}>
            <div className="desk-header-left">
              {sidebarCollapsed ? (
                <AccessibleIconButton
                  size="1"
                  variant={sidebarDrawerVisible ? "soft" : "ghost"}
                  color={sidebarDrawerVisible ? "indigo" : "gray"}
                  aria-expanded={isNarrowViewport ? sidebarDrawerVisible : undefined}
                  title={t("showSidebarShortcut")}
                  label={t("showSidebar")}
                  onClick={() => {
                    if (isNarrowViewport) {
                      setSidebarDrawerOpen(true)
                    } else {
                      focusMode.value = false
                    }
                  }}
                >
                  <SidebarIcon size={15} />
                </AccessibleIconButton>
              ) : null}
              <label className="desk-search" onPointerEnter={prefetchCommandPalette}>
                <span className="sr-only">{t("deskSearchLabel")}</span>
                <SearchIcon size={13} />
                <input
                  ref={(el) => {
                    deskFilterInput.current = el
                  }}
                  type="search"
                  placeholder={searchPlaceholder}
                  value={rawSearchText}
                  spellcheck={false}
                  onFocus={prefetchCommandPalette}
                  onInput={(event) => {
                    deskFilterText.value = event.currentTarget.value
                  }}
                  onKeyDown={(event) => {
                    if (event.key === "Escape" && deskFilterText.value) {
                      event.stopPropagation()
                      deskFilterText.value = ""
                    }
                  }}
                />
              </label>
            </div>

            <div className="desk-controls">
              <MenuTriggerIconButton
                size="1"
                variant={hasActiveDeskFilter ? "soft" : "ghost"}
                color={hasActiveDeskFilter ? "indigo" : "gray"}
                label={filterTooltip}
                title={filterTooltip}
                expanded={filterMenu.expanded}
                controls={filterMenu.controls}
                onClick={openFilterMenu}
              >
                <SlidersIcon size={14} />
              </MenuTriggerIconButton>

              <SegmentedControl.Root
                size="1"
                value={view}
                onValueChange={(value) => setDeskView(value as "list" | "cards")}
              >
                <SegmentedControl.Item value="list" aria-label={t("deskViewList")}>
                  <ListCompactIcon size={13} />
                </SegmentedControl.Item>
                <SegmentedControl.Item value="cards" aria-label={t("deskViewCards")}>
                  <GridIcon size={13} />
                </SegmentedControl.Item>
              </SegmentedControl.Root>

              <AccessibleIconButton
                size="1"
                variant="soft"
                color="gray"
                label={t("addItemShortcut")}
                onPointerEnter={prefetchAddItemModal}
                onMouseEnter={prefetchAddItemModal}
                onFocus={prefetchAddItemModal}
                onClick={() => openAddItemModal(isVirtualCollection(collectionKey) ? null : collectionKey)}
              >
                <PlusIcon size={14} />
              </AccessibleIconButton>

              {isDrawerMode || !inspectorOpen || filteredItems.length === 0 ? (
                <DisclosureIconButton
                  size="1"
                  variant={isDrawerMode && drawerOpen ? "soft" : "ghost"}
                  color={isDrawerMode && drawerOpen ? "indigo" : "gray"}
                  expanded={inspectorVisible}
                  label={t("toggleInspector")}
                  title={`${t("toggleInspector")} (${formatShortcut(["mod", "I"])})`}
                  onClick={toggleDeskInspector}
                >
                  <PanelRightIcon size={15} />
                </DisclosureIconButton>
              ) : null}
            </div>
          </header>

          {trimmedSearch && !isTrash ? (
            <div className="desk-search-bar">
              <SegmentedControl.Root
                size="1"
                value={currentSearchMode}
                onValueChange={(value) => {
                  searchMode.value = value as SearchMode
                }}
              >
                {DESK_SEARCH_MODES.map((entry) => (
                  <SegmentedControl.Item key={entry.id} value={entry.id}>
                    {t(entry.labelKey)}
                  </SegmentedControl.Item>
                ))}
              </SegmentedControl.Root>
              <span
                role={searchErr ? "alert" : "status"}
                className={
                  searchErr
                    ? "desk-search-status error"
                    : searchWarn
                      ? "desk-search-status warn"
                      : "desk-search-status"
                }
              >
                {searchBusy
                  ? t("searching")
                  : searchErr
                    ? t("searchFailed", searchErr)
                    : searchWarn
                      ? searchWarn
                      : usingBackendHits
                        ? t("sortByRelevance")
                        : null}
              </span>
              {collectionKey !== "all" ? (
                <div className="desk-search-scope">
                  <span className="desk-scope-badge">
                    {t("searchScopeBadge", searchAllScope ? t("allPapers") : collectionName(collectionKey))}
                  </span>
                  <button
                    type="button"
                    className="desk-scope-btn"
                    onClick={() => setSearchAllScope((prev) => !prev)}
                  >
                    {searchAllScope ? t("searchScopeBackAction", collectionName(collectionKey)) : t("searchScopeAllAction")}
                  </button>
                </div>
              ) : null}
            </div>
          ) : null}

          {activeTags.length > 0 || yearFilter !== null ? (
            <div className="desk-active-tags">
              {yearFilter !== null ? (
                <FilterChip
                  className="desk-tag-chip"
                  removeLabel={t("removeYearFilterAria", yearFilter)}
                  title={t("removeYearFilterAria", yearFilter)}
                  iconSize={10}
                  onClick={() => {
                    deskYearFilter.value = null
                  }}
                >
                  <span>{yearFilter}</span>
                </FilterChip>
              ) : null}
              {activeTags.map((tag) => (
                <FilterChip
                  key={tag}
                  className="desk-tag-chip"
                  removeLabel={t("removeTagFilterAria", tag)}
                  title={t("removeTagFilterAria", tag)}
                  iconSize={10}
                  onClick={() => toggleTagFilter(tag)}
                >
                  <span>#{tag}</span>
                </FilterChip>
              ))}
              <button
                type="button"
                className="desk-clear-tags"
                onClick={() => {
                  deskYearFilter.value = null
                  clearTagFilters()
                }}
              >
                {t("clear")}
              </button>
            </div>
          ) : null}

          {phase === "error" && totalItemsCount > 0 ? (
            <div className="desk-error-banner" role="alert">
              <div className="desk-error-banner-copy">
                <span className="desk-error-banner-title">{t("libraryLoadFailed")}</span>
                <span className="desk-error-banner-sub">{loadError || t("operationFailed")}</span>
              </div>
              <div className="desk-error-banner-actions">
                <button
                  type="button"
                  className="desk-pill-btn"
                  disabled={retrying}
                  onClick={() => void handleRetry()}
                >
                  {retrying ? t("retrying") : t("retry")}
                </button>
              </div>
            </div>
          ) : null}

          {isTrash && filteredItems.length > 0 ? (
            <div className="desk-trash-banner">
              <span>{formatItemCount(filteredItems.length)}</span>
              <div className="desk-trash-banner-actions">
                <button
                  type="button"
                  className="desk-pill-btn"
                  onClick={() => void restoreItems(filteredItems.map((i) => i.key))}
                >
                  <RestoreIcon size={13} />
                  <span>{t("restoreAllTrash")}</span>
                </button>
                <button
                  type="button"
                  className="desk-pill-btn danger"
                  onClick={() => {
                    const keysToPurge = filteredItems.map((i) => i.key)
                    void requestConfirm({
                      title: t("emptyTrash"),
                      message: t("confirmEmptyTrash", keysToPurge.length),
                      confirmLabel: t("emptyTrash"),
                      danger: true,
                    }).then((confirmed) => {
                      if (confirmed) {
                        void purgeItems(keysToPurge, true)
                      }
                    })
                  }}
                >
                  <TrashIcon size={13} />
                  <span>{t("emptyTrash")}</span>
                </button>
              </div>
            </div>
          ) : null}

          <div
            ref={scrollRef}
            className={hasBatchBar ? "desk-body scroll has-batch-bar" : "desk-body scroll"}
            onScroll={(event) => {
              pendingScrollTopRef.current = event.currentTarget.scrollTop
              if (scrollTopRafRef.current === null) {
                const flushScrollTop = () => {
                  scrollTopRafRef.current = null
                  browseScrollTop.value = pendingScrollTopRef.current
                }
                scrollTopRafRef.current =
                  typeof window.requestAnimationFrame === "function"
                    ? window.requestAnimationFrame(flushScrollTop)
                    : typeof requestAnimationFrame === "function"
                      ? requestAnimationFrame(flushScrollTop)
                      : window.setTimeout(flushScrollTop, 0)
              }
            }}
          >
            <div className="desk-body-inner">
              <div className="desk-masthead">
                <h1 className="desk-title">{collectionName(collectionKey)}</h1>
                <div className="desk-masthead-meta">
                  <span className="desk-count">{formatItemCount(filteredItems.length)}</span>
                  {!isTrash && filteredItems.length > 0 ? (
                    <span className="desk-dot-meter" aria-hidden="true">
                      {Array.from({ length: DOT_METER_COUNT }, (_, idx) => (
                        <span
                          key={idx}
                          className={idx < filledDots ? "desk-dot filled" : "desk-dot"}
                        />
                      ))}
                    </span>
                  ) : null}
                </div>
              </div>
              {phase === "error" && totalItemsCount === 0 ? (
                <div className="desk-empty desk-empty-error" role="alert">
                  <p className="desk-empty-title">{t("libraryLoadFailed")}</p>
                  <p className="desk-empty-sub">{loadError || t("operationFailed")}</p>
                  <div className="desk-empty-actions">
                    <button
                      type="button"
                      className="desk-pill-btn"
                      disabled={retrying}
                      onClick={() => void handleRetry()}
                    >
                      {retrying ? t("retrying") : t("retry")}
                    </button>
                  </div>
                </div>
              ) : filteredItems.length === 0 ? (
                searchBusy ? (
                  <TopicDeskSearchSkeleton view={view} label={t("searching")} />
                ) : (
                  <div className="desk-empty">
                    <p className="desk-empty-title">
                      {usingBackendHits ? t("noSearchHits") : t("noMatchingItems")}
                    </p>
                    <p className="desk-empty-sub">
                      {usingBackendHits ? t("emptyHintQuery") : t("emptyHintTags")}
                    </p>
                  </div>
                )
              ) : view === "cards" ? (
                <MinimalPaperGrid
                  groups={groups}
                  orderedKeys={orderedKeys}
                  itemByKey={itemByKey}
                  firstItemKey={firstItemKey}
                  scrollRef={scrollRef}
                  hitByKey={hitByKey}
                  searchQuery={trimmedSearch}
                />
              ) : (
                <PaperRowList
                  groups={groups}
                  orderedKeys={orderedKeys}
                  itemByKey={itemByKey}
                  firstItemKey={firstItemKey}
                  scrollRef={scrollRef}
                  hitByKey={hitByKey}
                  searchQuery={trimmedSearch}
                />
              )}
            </div>
          </div>

          <BatchActionBar />
        </div>

        {isDrawerMode || (inspectorVisible && filteredItems.length > 0) ? (
          <DeskInspectorPane
            workspaceRef={workspaceRef}
            itemByKey={itemByKey}
            fallbackItem={firstItem}
            isDrawer={isDrawerMode}
            drawerOpen={inspectorVisible && filteredItems.length > 0}
            isNarrowViewport={isNarrowViewport}
            onStartResize={startInspectorResize}
          />
        ) : null}
      </div>
    </main>
  )
})
