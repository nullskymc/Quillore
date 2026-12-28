export type VirtualGroup<T> = {
  id: string
  label: string
  items: T[]
}

export type VirtualListEntry<T> =
  | {
      type: "header"
      id: string
      groupId: string
      label: string
      count: number
      isCollapsed: boolean
      isFirstGroup: boolean
    }
  | {
      type: "item"
      id: string
      groupId: string
      item: T
      indexInGroup: number
    }

export type VirtualGridEntry<T> =
  | {
      type: "header"
      id: string
      groupId: string
      label: string
      count: number
      isCollapsed: boolean
      isFirstGroup: boolean
    }
  | {
      type: "card-row"
      id: string
      groupId: string
      items: T[]
      rowIndex: number
      isLastRowInGroup: boolean
    }

export type VirtualWindow = {
  startIndex: number
  endIndex: number
  totalHeight: number
}

/**
 * Matches CSS Grid `grid-template-columns: repeat(auto-fill, minmax(300px, 1fr))`
 * with `gap: 14px`.
 */
export function computeGridColumns(containerWidth: number, minColumnWidth = 300, gap = 14): number {
  if (!Number.isFinite(containerWidth) || containerWidth <= 0) return 1
  return Math.max(1, Math.floor((containerWidth + gap) / (minColumnWidth + gap)))
}

export function flattenListEntries<T extends { key: string }>(
  groups: readonly VirtualGroup<T>[],
  collapsed: Readonly<Record<string, boolean>>,
  showGroupHeaders: boolean,
): {
  entries: VirtualListEntry<T>[]
  keyToEntryIndex: Map<string, number>
  keyToGroupId: Map<string, string>
} {
  const entries: VirtualListEntry<T>[] = []
  const keyToEntryIndex = new Map<string, number>()
  const keyToGroupId = new Map<string, string>()

  for (let g = 0; g < groups.length; g += 1) {
    const group = groups[g]!
    const isCollapsed = collapsed[group.id] === true
    if (showGroupHeaders) {
      entries.push({
        type: "header",
        id: `header:${group.id}`,
        groupId: group.id,
        label: group.label,
        count: group.items.length,
        isCollapsed,
        isFirstGroup: g === 0,
      })
    }
    for (let i = 0; i < group.items.length; i += 1) {
      const item = group.items[i]!
      if (!keyToGroupId.has(item.key)) {
        keyToGroupId.set(item.key, group.id)
      }
      if (!isCollapsed) {
        const entryIndex = entries.length
        entries.push({
          type: "item",
          id: `${group.id}:${item.key}`,
          groupId: group.id,
          item,
          indexInGroup: i,
        })
        if (!keyToEntryIndex.has(item.key)) {
          keyToEntryIndex.set(item.key, entryIndex)
        }
      }
    }
  }

  return { entries, keyToEntryIndex, keyToGroupId }
}

export function flattenGridEntries<T extends { key: string }>(
  groups: readonly VirtualGroup<T>[],
  collapsed: Readonly<Record<string, boolean>>,
  showGroupHeaders: boolean,
  columns: number,
): {
  entries: VirtualGridEntry<T>[]
  keyToEntryIndex: Map<string, number>
  keyToGroupId: Map<string, string>
} {
  const safeCols = Math.max(1, Math.floor(columns))
  const entries: VirtualGridEntry<T>[] = []
  const keyToEntryIndex = new Map<string, number>()
  const keyToGroupId = new Map<string, string>()

  for (let g = 0; g < groups.length; g += 1) {
    const group = groups[g]!
    const isCollapsed = collapsed[group.id] === true
    if (showGroupHeaders) {
      entries.push({
        type: "header",
        id: `header:${group.id}`,
        groupId: group.id,
        label: group.label,
        count: group.items.length,
        isCollapsed,
        isFirstGroup: g === 0,
      })
    }
    for (let i = 0; i < group.items.length; i += 1) {
      const item = group.items[i]!
      if (!keyToGroupId.has(item.key)) {
        keyToGroupId.set(item.key, group.id)
      }
    }
    if (!isCollapsed) {
      const totalRows = Math.ceil(group.items.length / safeCols)
      for (let r = 0; r < totalRows; r += 1) {
        const start = r * safeCols
        const rowItems = group.items.slice(start, start + safeCols)
        const entryIndex = entries.length
        entries.push({
          type: "card-row",
          id: `${group.id}:row:${r}`,
          groupId: group.id,
          items: rowItems,
          rowIndex: r,
          isLastRowInGroup: r === totalRows - 1,
        })
        for (const item of rowItems) {
          if (!keyToEntryIndex.has(item.key)) {
            keyToEntryIndex.set(item.key, entryIndex)
          }
        }
      }
    }
  }

  return { entries, keyToEntryIndex, keyToGroupId }
}

export function buildOffsets(sizes: ArrayLike<number>): Float64Array {
  const count = sizes.length
  const offsets = new Float64Array(count + 1)
  let acc = 0
  for (let i = 0; i < count; i += 1) {
    offsets[i] = acc
    acc += sizes[i] ?? 0
  }
  offsets[count] = acc
  return offsets
}

export function updateOffsetsFrom(offsets: Float64Array, sizes: ArrayLike<number>, startIndex: number): void {
  const count = sizes.length
  const begin = Math.max(0, Math.min(startIndex, count))
  let acc = offsets[begin] ?? 0
  for (let i = begin; i < count; i += 1) {
    offsets[i] = acc
    acc += sizes[i] ?? 0
  }
  offsets[count] = acc
}

/**
 * Binary search for the largest index `i` in `[0, totalCount - 1]` whose top offset `offsets[i] <= target`.
 */
export function findIndexAtOffset(offsets: ArrayLike<number>, totalCount: number, target: number): number {
  if (totalCount <= 0) return 0
  if (target <= 0) return 0
  let lo = 0
  let hi = totalCount - 1
  while (lo < hi) {
    const mid = (lo + hi + 1) >>> 1
    if ((offsets[mid] ?? 0) <= target) {
      lo = mid
    } else {
      hi = mid - 1
    }
  }
  return lo
}

export function computeVirtualWindow(
  offsets: ArrayLike<number>,
  totalCount: number,
  scrollTop: number,
  viewportHeight: number,
  overscan: number,
): VirtualWindow {
  const totalHeight = offsets[totalCount] ?? 0
  if (totalCount <= 0) {
    return { startIndex: 0, endIndex: -1, totalHeight: 0 }
  }
  const safeViewport = Math.max(1, viewportHeight)
  const clampedScroll = Math.max(0, scrollTop)
  const visibleStart = findIndexAtOffset(offsets, totalCount, clampedScroll)
  const visibleEnd = findIndexAtOffset(offsets, totalCount, clampedScroll + safeViewport)

  const startIndex = Math.max(0, visibleStart - overscan)
  const endIndex = Math.min(totalCount - 1, visibleEnd + overscan)
  return { startIndex, endIndex, totalHeight }
}

/**
 * Returns the sorted, deduplicated list of entry indices to render: all indices in the
 * visible overscan window plus at most one pinned focused entry index so scrolling away
 * never unmounts the focused DOM node.
 */
export function computeRenderedIndices(
  windowRange: { startIndex: number; endIndex: number },
  totalCount: number,
  pinnedIndex: number | null,
): number[] {
  if (totalCount <= 0) return []
  const start = Math.max(0, Math.min(windowRange.startIndex, totalCount - 1))
  const end = Math.min(windowRange.endIndex, totalCount - 1)
  const indices: number[] = []
  const hasValidPin = pinnedIndex !== null && pinnedIndex >= 0 && pinnedIndex < totalCount

  if (hasValidPin && pinnedIndex < start) {
    indices.push(pinnedIndex)
  }
  if (end >= start) {
    for (let i = start; i <= end; i += 1) {
      indices.push(i)
    }
  }
  if (hasValidPin && (end < start || pinnedIndex > end)) {
    indices.push(pinnedIndex)
  }
  return indices
}

/**
 * Computes the scrollTop needed to bring `index` into view ("nearest" block alignment).
 * Returns `null` if the entry is already fully visible.
 */
export function computeScrollTargetForIndex(
  offsets: ArrayLike<number>,
  index: number,
  currentScrollTop: number,
  viewportHeight: number,
  paddingTop = 0,
  bottomInset = 0,
): number | null {
  if (index < 0 || index + 1 >= offsets.length) return null
  const safeBottomInset = Number.isFinite(bottomInset) ? Math.max(0, bottomInset) : 0
  const usableHeight = Math.max(1, viewportHeight - safeBottomInset)
  const itemTop = (offsets[index] ?? 0) + paddingTop
  const itemBottom = (offsets[index + 1] ?? itemTop) + paddingTop
  const viewTop = currentScrollTop
  const viewBottom = currentScrollTop + usableHeight

  if (itemTop >= viewTop && itemBottom <= viewBottom) {
    return null
  }
  if (itemTop < viewTop) {
    return Math.max(0, itemTop - paddingTop)
  }
  return Math.max(0, itemBottom - usableHeight)
}

/**
 * O(1) next-key resolution for ArrowDown / ArrowUp keyboard navigation using a pre-built index map.
 */
export function resolveNextKeyboardKey(
  keys: readonly string[],
  keyIndex: ReadonlyMap<string, number>,
  activeKey: string | null,
  selectedKeys: readonly string[],
  direction: "down" | "up",
): string | null {
  if (keys.length === 0) return null
  let anchorKey = activeKey
  if ((!anchorKey || !keyIndex.has(anchorKey)) && selectedKeys.length > 0) {
    for (let i = selectedKeys.length - 1; i >= 0; i -= 1) {
      const candidate = selectedKeys[i]
      if (candidate && keyIndex.has(candidate)) {
        anchorKey = candidate
        break
      }
    }
  }
  const currentIdx = anchorKey ? (keyIndex.get(anchorKey) ?? -1) : -1
  let nextIdx: number
  if (currentIdx < 0) {
    nextIdx = direction === "down" ? 0 : keys.length - 1
  } else {
    nextIdx =
      direction === "down"
        ? Math.min(keys.length - 1, currentIdx + 1)
        : Math.max(0, currentIdx - 1)
  }
  return keys[nextIdx] ?? null
}
