import { computed, signal } from "@preact/signals"
import type { JSX } from "preact"
import { useEffect, useLayoutEffect, useRef, useState } from "preact/hooks"
import { bridgeAvailable, callBridge } from "../bridge"
import { childCollections } from "../library"
import type { Collection } from "../types"
import "./menus-modals.css"

export type ContextMenuItem =
  | {
      type: "item"
      label: string
      shortcut?: string
      danger?: boolean
      disabled?: boolean
      checked?: boolean
      onSelect?: () => void
      children?: ContextMenuItem[]
    }
  | { type: "separator" }

export function buildCollectionMenuItems(
  eligibleKeys: Set<string> | null,
  onSelect: (col: Collection) => void,
  directActionLabel: (col: Collection) => string,
): ContextMenuItem[] {
  function visit(parentKey: string | null): ContextMenuItem[] {
    const items: ContextMenuItem[] = []
    for (const col of childCollections(parentKey)) {
      const eligible = !eligibleKeys || eligibleKeys.has(col.key)
      const children = visit(col.key)
      if (children.length === 0) {
        if (eligible) {
          items.push({ type: "item", label: col.name, onSelect: () => onSelect(col) })
        }
        continue
      }
      const subItems: ContextMenuItem[] = eligible
        ? [
            { type: "item", label: directActionLabel(col), onSelect: () => onSelect(col) },
            { type: "separator" },
            ...children,
          ]
        : children
      items.push({ type: "item", label: col.name, children: subItems })
    }
    return items
  }
  return visit(null)
}

type MenuState = {
  x: number
  y: number
  items: ContextMenuItem[]
}

const menuState = signal<MenuState | null>(null)

export const contextMenuOpen = computed(() => menuState.value !== null)

function normalizeItems(items: ContextMenuItem[]): ContextMenuItem[] {
  const cleaned: ContextMenuItem[] = []
  for (const item of items) {
    if (item.type === "separator") {
      if (cleaned.length === 0) continue
      if (cleaned[cleaned.length - 1]?.type === "separator") continue
      cleaned.push(item)
      continue
    }
    if (item.children) {
      const normalizedChildren = normalizeItems(item.children)
      cleaned.push({ ...item, children: normalizedChildren })
    } else {
      cleaned.push(item)
    }
  }
  while (cleaned.length > 0 && cleaned[cleaned.length - 1]?.type === "separator") {
    cleaned.pop()
  }
  return cleaned
}

type SerializedMenuItem =
  | { type: "separator" }
  | {
      type: "item"
      id?: string
      label: string
      shortcut?: string
      danger?: boolean
      disabled?: boolean
      checked?: boolean
      children?: SerializedMenuItem[]
    }

function serializeMenuItems(
  items: ContextMenuItem[],
  callbacks: Map<string, () => void>,
  prefix = "m",
): SerializedMenuItem[] {
  return items.map((item, index): SerializedMenuItem => {
    if (item.type === "separator") return { type: "separator" }
    const id = `${prefix}-${index}`
    const hasChildren = Boolean(item.children && item.children.length > 0)
    const disabled = item.disabled === true || (!hasChildren && !item.onSelect)
    if (!disabled && !hasChildren && item.onSelect) {
      callbacks.set(id, item.onSelect)
    }
    return {
      type: "item",
      id: !hasChildren && item.onSelect ? id : undefined,
      label: item.label,
      shortcut: item.shortcut,
      danger: item.danger,
      disabled,
      checked: item.checked === true,
      children: hasChildren ? serializeMenuItems(item.children!, callbacks, id) : undefined,
    }
  })
}

export function openContextMenuAt(x: number, y: number, items: ContextMenuItem[]): void {
  const normalized = normalizeItems(items)
  if (normalized.length === 0) {
    menuState.value = null
    return
  }
  if (bridgeAvailable()) {
    menuState.value = null
    const callbacks = new Map<string, () => void>()
    const serialized = serializeMenuItems(normalized, callbacks)
    void callBridge("system.showContextMenu", { x, y, items: serialized }, 0)
      .then((result) => {
        const selectedId =
          result && typeof result === "object"
            ? (result as { selectedId?: unknown }).selectedId
            : null
        if (typeof selectedId === "string") {
          callbacks.get(selectedId)?.()
        }
      })
      .catch(() => {
        menuState.value = { x, y, items: normalized }
      })
    return
  }
  menuState.value = {
    x,
    y,
    items: normalized,
  }
}

export function openContextMenu(event: MouseEvent, items: ContextMenuItem[]): void {
  event.preventDefault()
  event.stopPropagation()
  openContextMenuAt(event.clientX, event.clientY, items)
}

export function closeContextMenu(): void {
  menuState.value = null
}

function clampRootPosition(x: number, y: number, width: number, height: number): { left: number; top: number } {
  const margin = 8
  const vw = window.innerWidth
  const vh = window.innerHeight
  let left = x
  let top = y
  if (left + width > vw - margin) {
    left = Math.max(margin, x - width)
  }
  if (top + height > vh - margin) {
    top = Math.max(margin, y - height)
  }
  left = Math.min(Math.max(margin, left), Math.max(margin, vw - width - margin))
  top = Math.min(Math.max(margin, top), Math.max(margin, vh - height - margin))
  return { left, top }
}

function clampSubmenuPosition(anchor: DOMRect, width: number, height: number): { left: number; top: number } {
  const margin = 8
  const overlap = 4
  const vw = window.innerWidth
  const vh = window.innerHeight

  let left = anchor.right - overlap
  if (left + width > vw - margin) {
    left = anchor.left - width + overlap
  }
  left = Math.min(Math.max(margin, left), Math.max(margin, vw - width - margin))

  let top = anchor.top - 5
  if (top + height > vh - margin) {
    top = anchor.bottom - height + 5
  }
  top = Math.min(Math.max(margin, top), Math.max(margin, vh - height - margin))
  return { left, top }
}

function Submenu({
  items,
  anchorRect,
  onSelectItem,
  onMouseEnterMenu,
  onMouseLeaveMenu,
}: {
  items: ContextMenuItem[]
  anchorRect: DOMRect
  onSelectItem: () => void
  onMouseEnterMenu: () => void
  onMouseLeaveMenu: () => void
}): JSX.Element {
  const subRef = useRef<HTMLDivElement>(null)
  const closeTimerRef = useRef<number>(0)
  const [openSub, setOpenSub] = useState<{ index: number; rect: DOMRect } | null>(null)
  const [pos, setPos] = useState<{ left: number; top: number }>(() => ({
    left: anchorRect.right - 4,
    top: anchorRect.top - 5,
  }))

  useLayoutEffect(() => {
    setOpenSub(null)
    const el = subRef.current
    if (!el) return
    const rect = el.getBoundingClientRect()
    setPos(clampSubmenuPosition(anchorRect, rect.width, rect.height))
  }, [anchorRect, items])

  useEffect(() => () => window.clearTimeout(closeTimerRef.current), [])

  const clearSubCloseTimer = () => {
    if (closeTimerRef.current) {
      window.clearTimeout(closeTimerRef.current)
      closeTimerRef.current = 0
    }
  }

  const scheduleSubClose = () => {
    clearSubCloseTimer()
    closeTimerRef.current = window.setTimeout(() => {
      setOpenSub(null)
    }, 120)
  }

  const openSubTarget = openSub ? items[openSub.index] : undefined
  const openSubChildren = openSubTarget?.type === "item" ? openSubTarget.children : undefined

  return (
    <div
      ref={subRef}
      className="ctx-menu ctx-submenu"
      role="menu"
      style={{ left: `${pos.left}px`, top: `${pos.top}px` }}
      onMouseEnter={() => {
        clearSubCloseTimer()
        onMouseEnterMenu()
      }}
      onMouseLeave={() => {
        scheduleSubClose()
        onMouseLeaveMenu()
      }}
      onContextMenu={(event) => event.preventDefault()}
    >
      {items.map((item, index) => {
        if (item.type === "separator") {
          return <div key={`sep-${index}`} className="ctx-sep" role="separator" />
        }
        const hasSubmenu = Boolean(item.children && item.children.length > 0)
        const isSubOpen = openSub?.index === index
        const disabled = item.disabled === true || (!hasSubmenu && !item.onSelect)
        const className = ["ctx-item", item.danger ? "danger" : "", isSubOpen ? "active" : ""].filter(Boolean).join(" ")
        return (
          <button
            key={`${item.label}-${index}`}
            type="button"
            role="menuitem"
            aria-haspopup={hasSubmenu ? "menu" : undefined}
            aria-expanded={hasSubmenu ? isSubOpen : undefined}
            className={className}
            disabled={disabled}
            onMouseEnter={(event) => {
              clearSubCloseTimer()
              if (disabled || !hasSubmenu) {
                setOpenSub(null)
                return
              }
              const rect = event.currentTarget.getBoundingClientRect()
              setOpenSub({ index, rect })
            }}
            onMouseLeave={() => {
              if (hasSubmenu) scheduleSubClose()
            }}
            onClick={() => {
              if (disabled || hasSubmenu || !item.onSelect) return
              onSelectItem()
              item.onSelect()
            }}
          >
            <span className="ctx-item-label">{item.label}</span>
            {hasSubmenu ? (
              <span className="ctx-item-right">
                <span className="ctx-chev" aria-hidden="true">
                  ▸
                </span>
              </span>
            ) : item.shortcut ? (
              <span className="ctx-item-right">{item.shortcut}</span>
            ) : null}
          </button>
        )
      })}
      {openSub && openSubChildren && openSubChildren.length > 0 ? (
        <Submenu
          items={openSubChildren}
          anchorRect={openSub.rect}
          onSelectItem={onSelectItem}
          onMouseEnterMenu={() => {
            clearSubCloseTimer()
            onMouseEnterMenu()
          }}
          onMouseLeaveMenu={() => {
            scheduleSubClose()
            onMouseLeaveMenu()
          }}
        />
      ) : null}
    </div>
  )
}

export function GlobalContextMenu(): JSX.Element | null {
  const current = menuState.value
  const rootRef = useRef<HTMLDivElement>(null)
  const closeTimerRef = useRef<number>(0)
  const [pos, setPos] = useState<{ left: number; top: number } | null>(null)
  const [openSub, setOpenSub] = useState<{ index: number; rect: DOMRect } | null>(null)

  useLayoutEffect(() => {
    setOpenSub(null)
    if (!current || !rootRef.current) {
      setPos(null)
      return
    }
    const rect = rootRef.current.getBoundingClientRect()
    setPos(clampRootPosition(current.x, current.y, rect.width, rect.height))
  }, [current])

  useEffect(() => {
    if (!current) return
    const handlePointerDown = (event: PointerEvent) => {
      const target = event.target as Node | null
      if (target && rootRef.current?.contains(target)) return
      closeContextMenu()
    }
    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        event.preventDefault()
        event.stopPropagation()
        closeContextMenu()
      }
    }
    const handleDismiss = () => {
      closeContextMenu()
    }

    window.addEventListener("pointerdown", handlePointerDown, true)
    window.addEventListener("keydown", handleKeyDown, true)
    window.addEventListener("scroll", handleDismiss, true)
    window.addEventListener("resize", handleDismiss)
    window.addEventListener("blur", handleDismiss)
    return () => {
      window.clearTimeout(closeTimerRef.current)
      window.removeEventListener("pointerdown", handlePointerDown, true)
      window.removeEventListener("keydown", handleKeyDown, true)
      window.removeEventListener("scroll", handleDismiss, true)
      window.removeEventListener("resize", handleDismiss)
      window.removeEventListener("blur", handleDismiss)
    }
  }, [current])

  if (!current) return null

  const clearSubCloseTimer = () => {
    if (closeTimerRef.current) {
      window.clearTimeout(closeTimerRef.current)
      closeTimerRef.current = 0
    }
  }

  const scheduleSubClose = () => {
    clearSubCloseTimer()
    closeTimerRef.current = window.setTimeout(() => {
      setOpenSub(null)
    }, 120)
  }

  const rootStyle = pos
    ? { left: `${pos.left}px`, top: `${pos.top}px` }
    : { left: `${current.x}px`, top: `${current.y}px`, visibility: "hidden" as const }

  const openSubTarget = openSub ? current.items[openSub.index] : undefined
  const openSubChildren = openSubTarget?.type === "item" ? openSubTarget.children : undefined

  return (
    <div
      ref={rootRef}
      className="ctx-menu"
      role="menu"
      style={rootStyle}
      onContextMenu={(event) => event.preventDefault()}
    >
      {current.items.map((item, index) => {
        if (item.type === "separator") {
          return <div key={`sep-${index}`} className="ctx-sep" role="separator" />
        }
        const hasSubmenu = Boolean(item.children && item.children.length > 0)
        const isSubOpen = openSub?.index === index
        const disabled = item.disabled === true || (!hasSubmenu && !item.onSelect)
        const className = ["ctx-item", item.danger ? "danger" : "", isSubOpen ? "active" : ""].filter(Boolean).join(" ")

        return (
          <button
            key={`${item.label}-${index}`}
            type="button"
            role="menuitem"
            aria-haspopup={hasSubmenu ? "menu" : undefined}
            aria-expanded={hasSubmenu ? isSubOpen : undefined}
            className={className}
            disabled={disabled}
            onMouseEnter={(event) => {
              clearSubCloseTimer()
              if (disabled || !hasSubmenu) {
                setOpenSub(null)
                return
              }
              const rect = event.currentTarget.getBoundingClientRect()
              setOpenSub({ index, rect })
            }}
            onMouseLeave={() => {
              if (hasSubmenu) scheduleSubClose()
            }}
            onClick={() => {
              if (disabled) return
              if (hasSubmenu) return
              closeContextMenu()
              item.onSelect?.()
            }}
          >
            <span className="ctx-item-label">{item.label}</span>
            {hasSubmenu ? (
              <span className="ctx-item-right">
                <span className="ctx-chev" aria-hidden="true">
                  ▸
                </span>
              </span>
            ) : item.shortcut ? (
              <span className="ctx-item-right">{item.shortcut}</span>
            ) : null}
          </button>
        )
      })}
      {openSub && openSubChildren && openSubChildren.length > 0 ? (
        <Submenu
          items={openSubChildren}
          anchorRect={openSub.rect}
          onSelectItem={() => closeContextMenu()}
          onMouseEnterMenu={clearSubCloseTimer}
          onMouseLeaveMenu={scheduleSubClose}
        />
      ) : null}
    </div>
  )
}
