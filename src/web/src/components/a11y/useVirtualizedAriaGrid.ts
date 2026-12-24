import type { JSX, RefObject } from "preact"
import { useCallback, useLayoutEffect, useRef, useState } from "preact/hooks"
import { computeRovingIndex } from "../AriaPrimitives"

export interface GridPosition {
  row: number
  col: number
}

export interface GridEntryDescriptor {
  id: string
  groupId: string
  isHeader: boolean
}

export interface GridNavigationOptions {
  rowCount: number
  getColCount: (row: number) => number
  getDefaultCol?: (row: number) => number
  isHeaderRow?: (row: number) => boolean
  pageSize: number
}

/**
 * Computes the next `{ row, col }` target for 2D ARIA grid keyboard navigation,
 * delegating 1D stepping to `computeRovingIndex`.
 */
export function computeGridCellTarget(
  current: GridPosition,
  key: string,
  options: GridNavigationOptions,
): GridPosition | null {
  const { rowCount, getColCount, getDefaultCol, isHeaderRow, pageSize } = options
  if (rowCount <= 0) return null

  const safeRow = Math.max(0, Math.min(rowCount - 1, current.row))
  const currentCols = Math.max(1, getColCount(safeRow))
  const safeCol = Math.max(0, Math.min(currentCols - 1, current.col))

  if (key === "ArrowLeft" || key === "ArrowRight") {
    const nextCol = computeRovingIndex(safeCol, currentCols, key, {
      orientation: "horizontal",
      loop: false,
    })
    if (nextCol === null) return null
    return { row: safeRow, col: nextCol }
  }

  if (key === "ArrowUp" || key === "ArrowDown" || key === "PageUp" || key === "PageDown") {
    const nextRow = computeRovingIndex(safeRow, rowCount, key, {
      orientation: "vertical",
      loop: false,
      pageSize: Math.max(1, pageSize),
    })
    if (nextRow === null) return null
    const nextCols = Math.max(1, getColCount(nextRow))
    const leavingHeader = Boolean(isHeaderRow?.(safeRow)) && !isHeaderRow?.(nextRow)
    const desiredCol = leavingHeader && getDefaultCol ? getDefaultCol(nextRow) : safeCol
    return {
      row: nextRow,
      col: Math.max(0, Math.min(nextCols - 1, desiredCol)),
    }
  }

  if (key === "Home") {
    const nextRow = computeRovingIndex(safeRow, rowCount, "Home", {
      orientation: "vertical",
      loop: false,
    })
    if (nextRow === null) return null
    const nextCols = Math.max(1, getColCount(nextRow))
    const defaultCol = getDefaultCol ? getDefaultCol(nextRow) : 0
    return { row: nextRow, col: Math.max(0, Math.min(nextCols - 1, defaultCol)) }
  }

  if (key === "End") {
    const nextRow = computeRovingIndex(safeRow, rowCount, "End", {
      orientation: "vertical",
      loop: false,
    })
    if (nextRow === null) return null
    const nextCols = Math.max(1, getColCount(nextRow))
    const defaultCol = getDefaultCol ? getDefaultCol(nextRow) : nextCols - 1
    return { row: nextRow, col: Math.max(0, Math.min(nextCols - 1, defaultCol)) }
  }

  return null
}

/**
 * Resolves the fallback row index when the previously focused entry disappears
 * (e.g. after group collapse or filtering).
 */
export function resolveFallbackRowIndex(
  entries: ReadonlyArray<GridEntryDescriptor>,
  prevRow: number,
  prevEntryId: string | null,
  prevGroupId: string | null,
): number | null {
  if (entries.length === 0) return null
  if (prevEntryId) {
    const exactIdx = entries.findIndex((entry) => entry.id === prevEntryId)
    if (exactIdx >= 0) return exactIdx
  }
  if (prevGroupId) {
    const headerIdx = entries.findIndex((entry) => entry.isHeader && entry.groupId === prevGroupId)
    if (headerIdx >= 0) return headerIdx
  }
  return Math.max(0, Math.min(entries.length - 1, prevRow))
}

function isEditableTarget(target: EventTarget | null): boolean {
  if (!target || typeof target !== "object") return false
  const el = target as HTMLElement
  const tag = el.tagName?.toUpperCase()
  if (tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT") return true
  return Boolean(el.isContentEditable)
}

function findGridCellElement(container: HTMLElement | null, row: number, col: number): HTMLElement | null {
  if (!container || typeof container.querySelector !== "function") return null
  const primary = container.querySelector<HTMLElement>(
    `[data-grid-row="${row}"][data-grid-col="${col}"][data-grid-primary="true"]`,
  )
  if (primary) return primary
  const exact = container.querySelector<HTMLElement>(
    `[data-grid-row="${row}"][data-grid-col="${col}"]`,
  )
  if (exact) return exact
  return container.querySelector<HTMLElement>(`[data-grid-row="${row}"]`)
}

export interface UseVirtualizedAriaGridOptions {
  gridRef: RefObject<HTMLDivElement>
  entries: ReadonlyArray<GridEntryDescriptor>
  getColCount: (row: number) => number
  getDefaultCol?: (row: number) => number
  pageSize: number
  onScrollToRow: (rowIndex: number) => void
  onActivateRow?: (rowIndex: number, colIndex: number) => void
}

export interface UseVirtualizedAriaGridResult {
  activePos: GridPosition
  pinnedRowIndex: number | null
  setActivePos: (pos: GridPosition) => void
  focusCell: (row: number, col: number) => void
  handleGridKeyDown: (event: JSX.TargetedKeyboardEvent<HTMLDivElement>) => void
  handleGridFocusIn: (event: JSX.TargetedFocusEvent<HTMLDivElement>) => void
  handleGridFocusOut: (event: JSX.TargetedFocusEvent<HTMLDivElement>) => void
}

export function useVirtualizedAriaGrid({
  gridRef,
  entries,
  getColCount,
  getDefaultCol,
  pageSize,
  onScrollToRow,
  onActivateRow,
}: UseVirtualizedAriaGridOptions): UseVirtualizedAriaGridResult {
  const initialCol = entries.length > 0 && getDefaultCol ? getDefaultCol(0) : 0
  const [activePos, setActivePosState] = useState<GridPosition>({ row: 0, col: initialCol })
  const [pinnedRowIndex, setPinnedRowIndex] = useState<number | null>(null)

  const activePosRef = useRef<GridPosition>(activePos)
  activePosRef.current = activePos

  const entriesRef = useRef(entries)
  entriesRef.current = entries

  const focusedMetaRef = useRef<{ row: number; col: number; id: string; groupId: string } | null>(null)
  const pendingFocusRef = useRef<GridPosition | null>(null)
  const hasFocusInsideRef = useRef(false)

  const setActivePos = useCallback((next: GridPosition) => {
    const prev = activePosRef.current
    if (prev.row === next.row && prev.col === next.col) return
    activePosRef.current = next
    setActivePosState(next)
  }, [])

  const focusCell = useCallback(
    (row: number, col: number) => {
      const currentEntries = entriesRef.current
      if (currentEntries.length === 0) return
      const clampedRow = Math.max(0, Math.min(currentEntries.length - 1, row))
      const maxCol = Math.max(1, getColCount(clampedRow)) - 1
      const clampedCol = Math.max(0, Math.min(maxCol, col))
      const entry = currentEntries[clampedRow]

      setActivePos({ row: clampedRow, col: clampedCol })
      setPinnedRowIndex(clampedRow)
      hasFocusInsideRef.current = true
      if (entry) {
        focusedMetaRef.current = {
          row: clampedRow,
          col: clampedCol,
          id: entry.id,
          groupId: entry.groupId,
        }
      }
      onScrollToRow(clampedRow)
      onActivateRow?.(clampedRow, clampedCol)

      const targetEl = findGridCellElement(gridRef.current, clampedRow, clampedCol)
      if (targetEl) {
        pendingFocusRef.current = null
        targetEl.focus({ preventScroll: true })
      } else {
        pendingFocusRef.current = { row: clampedRow, col: clampedCol }
      }
    },
    [getColCount, gridRef, onActivateRow, onScrollToRow, setActivePos],
  )

  // Flush pending focus once the scrolled/pinned row mounts, and recover focus if
  // filtering or group collapse removes the currently focused entry.
  useLayoutEffect(() => {
    const pending = pendingFocusRef.current
    if (pending) {
      const targetEl = findGridCellElement(gridRef.current, pending.row, pending.col)
      if (targetEl) {
        pendingFocusRef.current = null
        targetEl.focus({ preventScroll: true })
      }
    }

    if (entries.length === 0) {
      if (pinnedRowIndex !== null) setPinnedRowIndex(null)
      focusedMetaRef.current = null
      return
    }

    const meta = focusedMetaRef.current
    if (hasFocusInsideRef.current && meta) {
      const stillAt = entries.findIndex((e) => e.id === meta.id)
      if (stillAt >= 0) {
        if (stillAt !== meta.row) {
          const maxCol = Math.max(1, getColCount(stillAt)) - 1
          const nextCol = Math.max(0, Math.min(maxCol, meta.col))
          focusedMetaRef.current = { ...meta, row: stillAt, col: nextCol }
          setPinnedRowIndex(stillAt)
          setActivePos({ row: stillAt, col: nextCol })
        }
      } else {
        const fallbackRow = resolveFallbackRowIndex(entries, meta.row, meta.id, meta.groupId)
        if (fallbackRow !== null) {
          const fallbackEntry = entries[fallbackRow]!
          const maxCol = Math.max(1, getColCount(fallbackRow)) - 1
          const desiredCol = fallbackEntry.isHeader ? 0 : (getDefaultCol ? getDefaultCol(fallbackRow) : meta.col)
          const nextCol = Math.max(0, Math.min(maxCol, desiredCol))
          focusedMetaRef.current = {
            row: fallbackRow,
            col: nextCol,
            id: fallbackEntry.id,
            groupId: fallbackEntry.groupId,
          }
          setPinnedRowIndex(fallbackRow)
          setActivePos({ row: fallbackRow, col: nextCol })
          onScrollToRow(fallbackRow)
          onActivateRow?.(fallbackRow, nextCol)
          const targetEl = findGridCellElement(gridRef.current, fallbackRow, nextCol)
          if (targetEl) {
            pendingFocusRef.current = null
            targetEl.focus({ preventScroll: true })
          } else {
            pendingFocusRef.current = { row: fallbackRow, col: nextCol }
          }
        }
      }
      return
    }

    // Clamp roving activePos when entries shrink while focus is outside the grid.
    const cur = activePosRef.current
    if (cur.row >= entries.length) {
      const clampedRow = entries.length - 1
      const maxCol = Math.max(1, getColCount(clampedRow)) - 1
      const nextCol = Math.max(0, Math.min(maxCol, getDefaultCol ? getDefaultCol(clampedRow) : 0))
      setActivePos({ row: clampedRow, col: nextCol })
    } else {
      const maxCol = Math.max(1, getColCount(cur.row)) - 1
      if (cur.col > maxCol) {
        setActivePos({ row: cur.row, col: maxCol })
      }
    }
  }, [entries, getColCount, getDefaultCol, gridRef, onActivateRow, onScrollToRow, pinnedRowIndex, setActivePos])

  const handleGridFocusIn = useCallback(
    (event: JSX.TargetedFocusEvent<HTMLDivElement>) => {
      const target = event.target as HTMLElement | null
      const cellEl = target?.closest?.<HTMLElement>("[data-grid-row]") ?? null
      if (!cellEl) return
      const rowAttr = cellEl.getAttribute("data-grid-row")
      const colAttr = cellEl.getAttribute("data-grid-col")
      const row = rowAttr !== null ? Number.parseInt(rowAttr, 10) : Number.NaN
      const col = colAttr !== null ? Number.parseInt(colAttr, 10) : 0
      if (!Number.isFinite(row) || row < 0 || row >= entriesRef.current.length) return
      const safeCol = Number.isFinite(col) && col >= 0 ? col : 0
      const entry = entriesRef.current[row]
      hasFocusInsideRef.current = true
      setPinnedRowIndex(row)
      setActivePos({ row, col: safeCol })
      if (entry) {
        focusedMetaRef.current = {
          row,
          col: safeCol,
          id: entry.id,
          groupId: entry.groupId,
        }
      }
      onActivateRow?.(row, safeCol)
    },
    [onActivateRow, setActivePos],
  )

  const handleGridFocusOut = useCallback(
    (event: JSX.TargetedFocusEvent<HTMLDivElement>) => {
      const gridEl = gridRef.current
      const nextTarget = event.relatedTarget as Node | null
      if (gridEl && nextTarget && typeof gridEl.contains === "function" && gridEl.contains(nextTarget)) {
        return
      }
      // If relatedTarget is null because the focused node is being unmounted by filter/collapse,
      // keep focusedMetaRef so useLayoutEffect can recover focus to the nearest row.
      if (nextTarget !== null) {
        hasFocusInsideRef.current = false
        focusedMetaRef.current = null
        setPinnedRowIndex(null)
      }
    },
    [gridRef],
  )

  const handleGridKeyDown = useCallback(
    (event: JSX.TargetedKeyboardEvent<HTMLDivElement>) => {
      if (event.isComposing || event.metaKey || event.altKey) return
      if (event.ctrlKey && event.key !== "Home" && event.key !== "End") return
      if (isEditableTarget(event.target)) return

      const currentEntries = entriesRef.current
      if (currentEntries.length === 0) return

      const target = event.target as HTMLElement | null
      const cellEl = target?.closest?.<HTMLElement>("[data-grid-row]") ?? null
      const rowFromDom = cellEl ? Number.parseInt(cellEl.getAttribute("data-grid-row") ?? "", 10) : Number.NaN
      const colFromDom = cellEl ? Number.parseInt(cellEl.getAttribute("data-grid-col") ?? "", 10) : Number.NaN

      const current: GridPosition = {
        row: Number.isFinite(rowFromDom) ? rowFromDom : activePosRef.current.row,
        col: Number.isFinite(colFromDom) ? colFromDom : activePosRef.current.col,
      }

      const next = computeGridCellTarget(current, event.key, {
        rowCount: currentEntries.length,
        getColCount,
        getDefaultCol,
        isHeaderRow: (r) => Boolean(currentEntries[r]?.isHeader),
        pageSize,
      })

      if (!next) return
      event.preventDefault()
      event.stopPropagation()
      focusCell(next.row, next.col)
    },
    [focusCell, getColCount, getDefaultCol, pageSize],
  )

  return {
    activePos,
    pinnedRowIndex,
    setActivePos,
    focusCell,
    handleGridKeyDown,
    handleGridFocusIn,
    handleGridFocusOut,
  }
}
