import { batch, computed, signal } from "@preact/signals"
import type { JSX } from "preact"
import { useEffect, useLayoutEffect, useMemo, useRef, useState } from "preact/hooks"
import { bridgeAvailable, callBridge } from "../bridge"
import { childCollections } from "../library"
import type { Collection } from "../types"
import { modalStack, type ModalElementLike } from "./modal-focus"
import { useAnimatedPresence, usePresenceSnapshot } from "./useAnimatedPresence"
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

export interface OpenContextMenuOptions {
  triggerId?: string
  menuId?: string
  triggerElement?: HTMLElement | null
}

type MenuState = {
  x: number
  y: number
  items: ContextMenuItem[]
  triggerElement: HTMLElement | null
  triggerId: string | null
  menuId: string | null
}

export type ActiveContextMenuState = {
  triggerId: string | null
  menuId: string | null
  triggerElement: HTMLElement | null
  mode: "web" | "native"
}

const menuState = signal<MenuState | null>(null)
const activeMenuState = signal<ActiveContextMenuState | null>(null)
let bridgeMenuSeq = 0

export const contextMenuOpen = computed(() => menuState.value !== null)
export const activeContextMenuTrigger = computed(() => activeMenuState.value?.triggerId ?? null)
export const activeContextMenuId = computed(() => menuState.value?.menuId ?? null)

export function getContextMenuTriggerState(triggerId: string): {
  expanded: boolean
  controls: string | undefined
} {
  const expanded = activeMenuState.value?.triggerId === triggerId
  const webMenu = menuState.value
  const controls = expanded && webMenu?.menuId ? webMenu.menuId : undefined
  return { expanded, controls }
}

export function useContextMenuTriggerState(triggerId: string | null): {
  expanded: boolean
  controls: string | undefined
} {
  try {
    const expandedSig = useMemo(
      () => computed(() => triggerId !== null && activeMenuState.value?.triggerId === triggerId),
      [triggerId],
    )
    const controlsSig = useMemo(
      () =>
        computed(() => {
          if (triggerId === null || activeMenuState.value?.triggerId !== triggerId) return undefined
          return menuState.value?.menuId || undefined
        }),
      [triggerId],
    )
    return {
      expanded: expandedSig.value,
      controls: controlsSig.value,
    }
  } catch {
    if (triggerId === null) {
      return { expanded: false, controls: undefined }
    }
    return getContextMenuTriggerState(triggerId)
  }
}

export function isContextMenuItemDisabled(item: ContextMenuItem): boolean {
  if (item.type === "separator") return true
  const hasSubmenu = Boolean(item.children && item.children.length > 0)
  return item.disabled === true || (!hasSubmenu && !item.onSelect)
}

export function findFirstEnabledIndex(items: ContextMenuItem[]): number {
  for (let i = 0; i < items.length; i += 1) {
    if (!isContextMenuItemDisabled(items[i]!)) return i
  }
  return -1
}

export function findLastEnabledIndex(items: ContextMenuItem[]): number {
  for (let i = items.length - 1; i >= 0; i -= 1) {
    if (!isContextMenuItemDisabled(items[i]!)) return i
  }
  return -1
}

export function findNextEnabledIndex(
  items: ContextMenuItem[],
  currentIndex: number,
  direction: 1 | -1,
): number {
  const len = items.length
  if (len === 0) return -1
  const start = currentIndex < 0 || currentIndex >= len ? (direction === 1 ? -1 : len) : currentIndex
  for (let step = 1; step <= len; step += 1) {
    const idx = (start + direction * step + len * 2) % len
    if (!isContextMenuItemDisabled(items[idx]!)) return idx
  }
  return -1
}

export function getContextMenuItemRole(
  item: Extract<ContextMenuItem, { type: "item" }>,
): "menuitem" | "menuitemcheckbox" {
  return item.checked !== undefined ? "menuitemcheckbox" : "menuitem"
}

function captureTriggerElement(): HTMLElement | null {
  if (typeof document === "undefined") return null
  const active = document.activeElement as (HTMLElement & { closest?: (selector: string) => Element | null }) | null
  if (!active || typeof active.focus !== "function") {
    return menuState.value?.triggerElement ?? null
  }
  if (typeof active.closest === "function" && active.closest(".ctx-menu")) {
    return menuState.value?.triggerElement ?? null
  }
  return active
}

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

export function openContextMenuAt(
  x: number,
  y: number,
  items: ContextMenuItem[],
  options?: OpenContextMenuOptions,
): void {
  bridgeMenuSeq += 1
  const normalized = normalizeItems(items)
  if (normalized.length === 0) {
    batch(() => {
      menuState.value = null
      activeMenuState.value = null
    })
    return
  }
  const triggerElement = options?.triggerElement ?? captureTriggerElement()
  const menuId = options?.menuId ?? null
  const triggerId = options?.triggerId ?? menuId
  if (bridgeAvailable()) {
    batch(() => {
      menuState.value = null
      activeMenuState.value = { triggerId, menuId, triggerElement, mode: "native" }
    })
    const seq = bridgeMenuSeq
    const callbacks = new Map<string, () => void>()
    const serialized = serializeMenuItems(normalized, callbacks)
    void callBridge("system.showContextMenu", { x, y, items: serialized }, 0)
      .then((result) => {
        if (bridgeMenuSeq === seq) {
          activeMenuState.value = null
        }
        const selectedId =
          result && typeof result === "object"
            ? (result as { selectedId?: unknown }).selectedId
            : null
        if (typeof selectedId === "string") {
          callbacks.get(selectedId)?.()
        }
      })
      .catch(() => {
        if (bridgeMenuSeq !== seq) return
        batch(() => {
          menuState.value = { x, y, items: normalized, triggerElement, triggerId, menuId }
          activeMenuState.value = { triggerId, menuId, triggerElement, mode: "web" }
        })
      })
    return
  }
  batch(() => {
    menuState.value = {
      x,
      y,
      items: normalized,
      triggerElement,
      triggerId,
      menuId,
    }
    activeMenuState.value = { triggerId, menuId, triggerElement, mode: "web" }
  })
}

export function openContextMenu(
  event: MouseEvent,
  items: ContextMenuItem[],
  options?: OpenContextMenuOptions,
): void {
  event.preventDefault()
  event.stopPropagation()
  openContextMenuAt(event.clientX, event.clientY, items, options)
}

export function toContextMenuId(prefix: string, rawKey: string): string {
  const safe = Array.from(rawKey)
    .map((ch) => (/^[a-zA-Z0-9_-]$/.test(ch) ? ch : `_${ch.codePointAt(0)?.toString(16) ?? "x"}_`))
    .join("")
  return `${prefix}-${safe || "item"}`
}

export function isContextMenuKeyEvent(event: KeyboardEvent): boolean {
  if (event.isComposing) return false
  if (event.key === "ContextMenu") return true
  return (
    (event.key === "F10" || event.key === "f10") &&
    event.shiftKey &&
    !event.ctrlKey &&
    !event.metaKey &&
    !event.altKey
  )
}

function isEditableElement(target: EventTarget | null): boolean {
  if (!target || typeof target !== "object") return false
  const el = target as { tagName?: string; isContentEditable?: boolean }
  const tag = el.tagName?.toUpperCase()
  if (tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT") return true
  return Boolean(el.isContentEditable)
}

export function getElementMenuAnchor(element: HTMLElement | null): { x: number; y: number } {
  if (!element || typeof element.getBoundingClientRect !== "function") {
    return { x: 8, y: 8 }
  }
  const rect = element.getBoundingClientRect()
  return { x: rect.left, y: rect.bottom + 4 }
}

export function openContextMenuForElement(
  element: HTMLElement,
  items: ContextMenuItem[],
  options?: OpenContextMenuOptions,
): void {
  const { x, y } = getElementMenuAnchor(element)
  openContextMenuAt(x, y, items, {
    ...options,
    triggerElement: options?.triggerElement ?? element,
  })
}

function resolveKeyboardTriggerElement(
  event: KeyboardEvent,
  explicitTrigger?: HTMLElement | null,
): HTMLElement | null {
  if (explicitTrigger) return explicitTrigger
  const currentTarget = event.currentTarget as (HTMLElement & { contains?: (node: unknown) => boolean }) | null
  const active =
    typeof document !== "undefined"
      ? (document.activeElement as (HTMLElement & { getBoundingClientRect?: () => DOMRect }) | null)
      : null
  if (
    active &&
    typeof active.focus === "function" &&
    typeof active.getBoundingClientRect === "function" &&
    (!currentTarget || typeof currentTarget.contains !== "function" || currentTarget.contains(active))
  ) {
    return active
  }
  const target = event.target as (HTMLElement & { getBoundingClientRect?: () => DOMRect }) | null
  if (target && typeof target.focus === "function" && typeof target.getBoundingClientRect === "function") {
    return target
  }
  return currentTarget
}

export function handleContextMenuKeyDown(
  event: KeyboardEvent,
  getItems: () => ContextMenuItem[],
  options?: OpenContextMenuOptions,
): boolean {
  if (!isContextMenuKeyEvent(event)) return false
  if (isEditableElement(event.target)) return false
  event.preventDefault()
  event.stopPropagation()
  const triggerElement = resolveKeyboardTriggerElement(event, options?.triggerElement)
  const { x, y } = getElementMenuAnchor(triggerElement)
  openContextMenuAt(x, y, getItems(), {
    ...options,
    triggerElement,
  })
  return true
}

export function closeContextMenu(options?: { restoreFocus?: boolean }): void {
  bridgeMenuSeq += 1
  const prev = menuState.value
  batch(() => {
    menuState.value = null
    activeMenuState.value = null
  })
  if (!options?.restoreFocus) return
  const trigger = prev?.triggerElement
  if (!trigger || !trigger.isConnected) return
  const topBlocking = modalStack.getTopBlockingDialog()
  if (topBlocking && !topBlocking.contains(trigger)) {
    return
  }
  const active =
    typeof document !== "undefined"
      ? (document.activeElement as (Element & { closest?: (selector: string) => Element | null }) | null)
      : null
  if (active && typeof active.closest === "function") {
    const activeDialog = active.closest('[role="dialog"]') as { contains?: (node: unknown) => boolean } | null
    if (activeDialog && (!activeDialog.contains || !activeDialog.contains(trigger))) {
      return
    }
  }
  trigger.focus()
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

export type Point = {
  x: number
  y: number
}

export type RectLike = {
  left: number
  right: number
  top: number
  bottom: number
}

export const CORRIDOR_FALLBACK_MS = 280
const SUBMENU_LEAVE_CLOSE_MS = 120

function crossProduct(p1: Point, p2: Point, p3: Point): number {
  return (p1.x - p3.x) * (p2.y - p3.y) - (p2.x - p3.x) * (p1.y - p3.y)
}

export function isPointInTriangle(point: Point, a: Point, b: Point, c: Point): boolean {
  const area2 = crossProduct(a, b, c)
  if (Math.abs(area2) < 1e-6) return false

  const d1 = crossProduct(point, a, b)
  const d2 = crossProduct(point, b, c)
  const d3 = crossProduct(point, c, a)

  const hasNeg = d1 < 0 || d2 < 0 || d3 < 0
  const hasPos = d1 > 0 || d2 > 0 || d3 > 0
  return !(hasNeg && hasPos)
}

export function getSubmenuPlacement(
  origin: Point,
  submenuRect: RectLike,
  anchorRect?: RectLike,
): "right" | "left" {
  if (anchorRect) {
    const anchorCenterX = (anchorRect.left + anchorRect.right) / 2
    const submenuCenterX = (submenuRect.left + submenuRect.right) / 2
    return submenuCenterX >= anchorCenterX ? "right" : "left"
  }
  if (origin.x <= submenuRect.left) return "right"
  if (origin.x >= submenuRect.right) return "left"
  return Math.abs(origin.x - submenuRect.left) <= Math.abs(origin.x - submenuRect.right) ? "right" : "left"
}

export function getSafeTriangle(
  origin: Point,
  submenuRect: RectLike,
  placement?: "right" | "left",
): [Point, Point, Point] {
  const side = placement ?? getSubmenuPlacement(origin, submenuRect)
  const edgeX = side === "right" ? submenuRect.left : submenuRect.right
  return [
    origin,
    { x: edgeX, y: submenuRect.top },
    { x: edgeX, y: submenuRect.bottom },
  ]
}

export function isPointInSubmenuCorridor(
  point: Point,
  origin: Point,
  submenuRect: RectLike,
  placement?: "right" | "left",
): boolean {
  if (point.x === origin.x && point.y === origin.y) return false
  const [a, b, c] = getSafeTriangle(origin, submenuRect, placement)
  return isPointInTriangle(point, a, b, c)
}

function getMouseEventPoint(event: { clientX?: number; clientY?: number }): Point | null {
  if (typeof event.clientX !== "number" || typeof event.clientY !== "number") return null
  if (!Number.isFinite(event.clientX) || !Number.isFinite(event.clientY)) return null
  return { x: event.clientX, y: event.clientY }
}

type OpenSubState = {
  index: number
  rect: DOMRect
  focusNonce: number
}

type PendingHoverState = {
  index: number
  target: HTMLButtonElement
}

function useSubmenuHoverCorridor({
  items,
  openSub,
  setOpenSub,
  setActiveIndex,
  itemRefs,
}: {
  items: ContextMenuItem[]
  openSub: OpenSubState | null
  setOpenSub: (next: OpenSubState | null | ((prev: OpenSubState | null) => OpenSubState | null)) => void
  setActiveIndex: (index: number) => void
  itemRefs: { current: Array<HTMLButtonElement | null> }
}) {
  const openSubElRef = useRef<HTMLDivElement | null>(null)
  const closeTimerRef = useRef<number>(0)
  const corridorTimerRef = useRef<number>(0)
  const triggerPointerRef = useRef<Point | null>(null)
  const corridorOriginRef = useRef<Point | null>(null)
  const pendingHoverRef = useRef<PendingHoverState | null>(null)
  const itemsRef = useRef(items)
  itemsRef.current = items
  const openSubRef = useRef(openSub)
  openSubRef.current = openSub

  const clearCloseTimer = () => {
    if (closeTimerRef.current) {
      window.clearTimeout(closeTimerRef.current)
      closeTimerRef.current = 0
    }
  }

  const clearCorridorTimer = () => {
    if (corridorTimerRef.current) {
      window.clearTimeout(corridorTimerRef.current)
      corridorTimerRef.current = 0
    }
  }

  const clearSubTimers = () => {
    clearCloseTimer()
    clearCorridorTimer()
    corridorOriginRef.current = null
    pendingHoverRef.current = null
  }

  useEffect(() => clearSubTimers, [])

  const applyItemHover = (index: number, target: HTMLButtonElement) => {
    const item = itemsRef.current[index]
    if (!item || item.type !== "item") {
      setOpenSub(null)
      return
    }
    const disabled = isContextMenuItemDisabled(item)
    if (disabled) {
      setOpenSub(null)
      return
    }
    setActiveIndex(index)
    const hasSubmenu = Boolean(item.children && item.children.length > 0)
    if (!hasSubmenu) {
      setOpenSub(null)
      return
    }
    const rect = target.getBoundingClientRect()
    setOpenSub((prev) => (prev && prev.index === index ? { ...prev, rect } : { index, rect, focusNonce: 0 }))
  }

  const armCorridorFallbackTimer = () => {
    clearCorridorTimer()
    corridorTimerRef.current = window.setTimeout(() => {
      corridorTimerRef.current = 0
      const pending = pendingHoverRef.current
      corridorOriginRef.current = null
      pendingHoverRef.current = null
      if (pending) {
        applyItemHover(pending.index, pending.target)
      } else {
        setOpenSub(null)
      }
    }, CORRIDOR_FALLBACK_MS)
  }

  const scheduleSubClose = () => {
    clearCloseTimer()
    closeTimerRef.current = window.setTimeout(() => {
      closeTimerRef.current = 0
      clearCorridorTimer()
      corridorOriginRef.current = null
      pendingHoverRef.current = null
      setOpenSub(null)
    }, SUBMENU_LEAVE_CLOSE_MS)
  }

  const isInsideOpenSubCorridor = (point: Point, origin: Point, currentOpenSub: OpenSubState): boolean => {
    const subEl = openSubElRef.current
    if (!subEl) return false
    const submenuRect = subEl.getBoundingClientRect()
    const placement = getSubmenuPlacement(origin, submenuRect, currentOpenSub.rect)
    return isPointInSubmenuCorridor(point, origin, submenuRect, placement)
  }

  const handleMenuMouseMove = (event: JSX.TargetedMouseEvent<HTMLDivElement>) => {
    const currentOpenSub = openSubRef.current
    if (!currentOpenSub) return
    const target = event.target as Node | null
    if (target && openSubElRef.current?.contains(target)) return

    const point = getMouseEventPoint(event)
    if (!point) return

    const triggerEl = itemRefs.current[currentOpenSub.index]
    if (target && triggerEl?.contains(target)) {
      triggerPointerRef.current = point
      if (pendingHoverRef.current || corridorTimerRef.current) {
        clearSubTimers()
      }
      return
    }

    const pending = pendingHoverRef.current
    const origin = corridorOriginRef.current
    if (!pending || !origin) return

    if (isInsideOpenSubCorridor(point, origin, currentOpenSub)) {
      armCorridorFallbackTimer()
    } else {
      clearSubTimers()
      applyItemHover(pending.index, pending.target)
    }
  }

  const handleItemMouseEnter = (
    event: JSX.TargetedMouseEvent<HTMLButtonElement>,
    index: number,
  ) => {
    const point = getMouseEventPoint(event)
    const currentOpenSub = openSubRef.current

    if (currentOpenSub && currentOpenSub.index === index) {
      clearSubTimers()
      if (point) {
        triggerPointerRef.current = point
      }
      applyItemHover(index, event.currentTarget)
      return
    }

    if (currentOpenSub && point) {
      const origin = corridorOriginRef.current ?? triggerPointerRef.current
      if (origin && isInsideOpenSubCorridor(point, origin, currentOpenSub)) {
        clearCloseTimer()
        corridorOriginRef.current = origin
        pendingHoverRef.current = { index, target: event.currentTarget }
        armCorridorFallbackTimer()
        return
      }
    }

    clearSubTimers()
    if (point) {
      triggerPointerRef.current = point
    }
    applyItemHover(index, event.currentTarget)
  }

  const handleItemMouseLeave = (index: number, hasSubmenu: boolean) => {
    if (hasSubmenu && openSubRef.current?.index === index) {
      scheduleSubClose()
    }
  }

  const handleSubmenuEnter = () => {
    clearSubTimers()
  }

  return {
    openSubElRef,
    clearSubTimers,
    scheduleSubClose,
    handleMenuMouseMove,
    handleItemMouseEnter,
    handleItemMouseLeave,
    handleSubmenuEnter,
  }
}

function createMenuKeyDownHandler({
  items,
  activeIndex,
  setActiveIndex,
  itemRefs,
  openSub,
  setOpenSub,
  clearSubCloseTimer,
  isSubmenu,
  onSelectItem,
  onRequestClose,
  onDismissMenu,
}: {
  items: ContextMenuItem[]
  activeIndex: number
  setActiveIndex: (index: number) => void
  itemRefs: { current: Array<HTMLButtonElement | null> }
  openSub: OpenSubState | null
  setOpenSub: (next: OpenSubState | null) => void
  clearSubCloseTimer: () => void
  isSubmenu: boolean
  onSelectItem: () => void
  onRequestClose?: () => void
  onDismissMenu: () => void
}) {
  const focusItemAt = (index: number) => {
    clearSubCloseTimer()
    setActiveIndex(index)
    if (openSub && openSub.index !== index) {
      setOpenSub(null)
    }
    itemRefs.current[index]?.focus()
  }

  const openSubmenuAt = (index: number) => {
    const item = items[index]
    if (!item || item.type !== "item") return
    const hasSubmenu = Boolean(item.children && item.children.length > 0)
    if (!hasSubmenu || isContextMenuItemDisabled(item)) return
    const btn = itemRefs.current[index]
    if (!btn) return
    clearSubCloseTimer()
    const nextNonce = openSub && openSub.index === index ? openSub.focusNonce + 1 : 1
    setOpenSub({ index, rect: btn.getBoundingClientRect(), focusNonce: nextNonce })
  }

  return (event: JSX.TargetedKeyboardEvent<HTMLDivElement>) => {
    if (event.isComposing) return
    switch (event.key) {
      case "ArrowDown": {
        event.preventDefault()
        event.stopPropagation()
        clearSubCloseTimer()
        const next = findNextEnabledIndex(items, activeIndex, 1)
        if (next >= 0) focusItemAt(next)
        break
      }
      case "ArrowUp": {
        event.preventDefault()
        event.stopPropagation()
        clearSubCloseTimer()
        const prev = findNextEnabledIndex(items, activeIndex, -1)
        if (prev >= 0) focusItemAt(prev)
        break
      }
      case "Home": {
        event.preventDefault()
        event.stopPropagation()
        clearSubCloseTimer()
        const first = findFirstEnabledIndex(items)
        if (first >= 0) focusItemAt(first)
        break
      }
      case "End": {
        event.preventDefault()
        event.stopPropagation()
        clearSubCloseTimer()
        const last = findLastEnabledIndex(items)
        if (last >= 0) focusItemAt(last)
        break
      }
      case "ArrowRight": {
        event.preventDefault()
        event.stopPropagation()
        clearSubCloseTimer()
        if (activeIndex >= 0) openSubmenuAt(activeIndex)
        break
      }
      case "ArrowLeft": {
        event.preventDefault()
        event.stopPropagation()
        clearSubCloseTimer()
        if (isSubmenu) {
          onRequestClose?.()
        } else if (openSub) {
          setOpenSub(null)
        }
        break
      }
      case "Escape": {
        event.preventDefault()
        event.stopPropagation()
        clearSubCloseTimer()
        if (isSubmenu) {
          onRequestClose?.()
        } else {
          onDismissMenu()
        }
        break
      }
      case "Tab": {
        event.stopPropagation()
        clearSubCloseTimer()
        onDismissMenu()
        break
      }
      case "Enter":
      case " ": {
        event.preventDefault()
        event.stopPropagation()
        clearSubCloseTimer()
        if (activeIndex < 0) return
        const item = items[activeIndex]
        if (!item || item.type !== "item" || isContextMenuItemDisabled(item)) return
        const hasSubmenu = Boolean(item.children && item.children.length > 0)
        if (hasSubmenu) {
          openSubmenuAt(activeIndex)
          return
        }
        if (item.onSelect) {
          onSelectItem()
          item.onSelect()
        }
        break
      }
      default:
        break
    }
  }
}

function Submenu({
  items,
  anchorRect,
  focusNonce,
  panelRef,
  onSelectItem,
  onRequestClose,
  onDismissMenu,
  onMouseEnterMenu,
  onMouseLeaveMenu,
}: {
  items: ContextMenuItem[]
  anchorRect: DOMRect
  focusNonce: number
  panelRef?: { current: HTMLDivElement | null }
  onSelectItem: () => void
  onRequestClose: () => void
  onDismissMenu: () => void
  onMouseEnterMenu: () => void
  onMouseLeaveMenu: () => void
}): JSX.Element {
  const subRef = useRef<HTMLDivElement | null>(null)
  const itemRefs = useRef<Array<HTMLButtonElement | null>>([])
  const [activeIndex, setActiveIndex] = useState<number>(() => findFirstEnabledIndex(items))
  const [openSub, setOpenSub] = useState<OpenSubState | null>(null)
  const [pos, setPos] = useState<{ left: number; top: number } | null>(null)
  const lastFocusedNonceRef = useRef<number>(0)

  const {
    openSubElRef,
    clearSubTimers,
    scheduleSubClose,
    handleMenuMouseMove,
    handleItemMouseEnter,
    handleItemMouseLeave,
    handleSubmenuEnter,
  } = useSubmenuHoverCorridor({
    items,
    openSub,
    setOpenSub,
    setActiveIndex,
    itemRefs,
  })

  useLayoutEffect(() => {
    clearSubTimers()
    setOpenSub(null)
    setActiveIndex(findFirstEnabledIndex(items))
    lastFocusedNonceRef.current = 0
    const el = subRef.current
    if (!el) return
    const rect = el.getBoundingClientRect()
    const clamped = clampSubmenuPosition(anchorRect, rect.width, rect.height)
    const offsetParent = el.offsetParent as HTMLElement | null
    const parentRect = offsetParent ? offsetParent.getBoundingClientRect() : null
    setPos({
      left: clamped.left - (parentRect?.left ?? 0),
      top: clamped.top - (parentRect?.top ?? 0),
    })
  }, [anchorRect, items])

  useEffect(() => {
    if (focusNonce <= 0 || !pos || lastFocusedNonceRef.current === focusNonce) return
    lastFocusedNonceRef.current = focusNonce
    const firstEnabled = findFirstEnabledIndex(items)
    setActiveIndex(firstEnabled)
    if (firstEnabled >= 0) {
      itemRefs.current[firstEnabled]?.focus()
    } else {
      subRef.current?.focus()
    }
  }, [focusNonce, items, pos])

  const openSubTarget = openSub ? items[openSub.index] : undefined
  const openSubChildren = openSubTarget?.type === "item" ? openSubTarget.children : undefined

  const handleKeyDown = createMenuKeyDownHandler({
    items,
    activeIndex,
    setActiveIndex,
    itemRefs,
    openSub,
    setOpenSub,
    clearSubCloseTimer: clearSubTimers,
    isSubmenu: true,
    onSelectItem,
    onRequestClose,
    onDismissMenu,
  })

  return (
    <div
      ref={(el) => {
        subRef.current = el
        if (panelRef) panelRef.current = el
      }}
      className="ctx-menu ctx-submenu"
      role="menu"
      tabIndex={-1}
      style={
        pos
          ? { left: `${pos.left}px`, top: `${pos.top}px` }
          : { left: "0px", top: "0px", visibility: "hidden" as const }
      }
      onKeyDown={handleKeyDown}
      onMouseMove={handleMenuMouseMove}
      onMouseEnter={() => {
        handleSubmenuEnter()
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
          itemRefs.current[index] = null
          return <div key={`sep-${index}`} className="ctx-sep" role="separator" />
        }
        const hasSubmenu = Boolean(item.children && item.children.length > 0)
        const isSubOpen = openSub?.index === index
        const disabled = isContextMenuItemDisabled(item)
        const role = getContextMenuItemRole(item)
        const tabIndex = disabled ? -1 : index === activeIndex ? 0 : -1
        const className = ["ctx-item", item.danger ? "danger" : "", isSubOpen ? "active" : ""].filter(Boolean).join(" ")
        return (
          <button
            key={`${item.label}-${index}`}
            ref={(el) => {
              itemRefs.current[index] = el
            }}
            type="button"
            role={role}
            tabIndex={tabIndex}
            aria-checked={item.checked !== undefined ? Boolean(item.checked) : undefined}
            aria-haspopup={hasSubmenu ? "menu" : undefined}
            aria-expanded={hasSubmenu ? isSubOpen : undefined}
            className={className}
            disabled={disabled}
            onFocus={() => {
              if (!disabled) setActiveIndex(index)
            }}
            onMouseEnter={(event) => handleItemMouseEnter(event, index)}
            onMouseLeave={() => handleItemMouseLeave(index, hasSubmenu)}
            onClick={(event) => {
              clearSubTimers()
              if (disabled) return
              if (hasSubmenu) {
                setActiveIndex(index)
                if (isSubOpen && openSub && openSub.focusNonce > 0) {
                  setOpenSub(null)
                } else {
                  const rect = event.currentTarget.getBoundingClientRect()
                  const nextNonce = openSub && openSub.index === index ? openSub.focusNonce + 1 : 1
                  setOpenSub({ index, rect, focusNonce: nextNonce })
                }
                return
              }
              if (!item.onSelect) return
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
            ) : item.checked === true ? (
              <span className="ctx-item-right" aria-hidden="true">
                ✓
              </span>
            ) : null}
          </button>
        )
      })}
      {openSub && openSubChildren && openSubChildren.length > 0 ? (
        <Submenu
          items={openSubChildren}
          anchorRect={openSub.rect}
          focusNonce={openSub.focusNonce}
          panelRef={openSubElRef}
          onSelectItem={onSelectItem}
          onRequestClose={() => {
            const parentIndex = openSub.index
            clearSubTimers()
            setOpenSub(null)
            setActiveIndex(parentIndex)
            itemRefs.current[parentIndex]?.focus()
          }}
          onDismissMenu={onDismissMenu}
          onMouseEnterMenu={() => {
            handleSubmenuEnter()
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
  const { mounted, state, onAnimationEnd } = useAnimatedPresence(Boolean(current), { trackOcclusion: true })
  const snapshot = usePresenceSnapshot(current, mounted)
  const rootRef = useRef<HTMLDivElement>(null)
  const itemRefs = useRef<Array<HTMLButtonElement | null>>([])
  const focusedMenuRef = useRef<MenuState | null>(null)
  const [pos, setPos] = useState<{ left: number; top: number } | null>(null)
  const [activeIndex, setActiveIndex] = useState<number>(-1)
  const [openSub, setOpenSub] = useState<OpenSubState | null>(null)

  const {
    openSubElRef,
    clearSubTimers,
    scheduleSubClose,
    handleMenuMouseMove,
    handleItemMouseEnter,
    handleItemMouseLeave,
    handleSubmenuEnter,
  } = useSubmenuHoverCorridor({
    items: snapshot?.items ?? [],
    openSub,
    setOpenSub,
    setActiveIndex,
    itemRefs,
  })

  useLayoutEffect(() => {
    clearSubTimers()
    setOpenSub(null)
    if (!current || !rootRef.current) {
      if (!mounted) {
        setPos(null)
      }
      setActiveIndex(-1)
      focusedMenuRef.current = null
      return
    }
    setActiveIndex(findFirstEnabledIndex(current.items))
    const rect = rootRef.current.getBoundingClientRect()
    setPos(clampRootPosition(current.x, current.y, rect.width, rect.height))
  }, [current, mounted])

  useEffect(() => {
    if (!current || !pos || focusedMenuRef.current === current) return
    focusedMenuRef.current = current
    const firstEnabled = findFirstEnabledIndex(current.items)
    if (firstEnabled >= 0) {
      itemRefs.current[firstEnabled]?.focus()
    } else {
      rootRef.current?.focus()
    }
  }, [current, pos])

  useLayoutEffect(() => {
    if (!current || !rootRef.current) return
    const handle = modalStack.register({
      kind: "menu",
      rootEl: rootRef.current as unknown as ModalElementLike,
      dialogEl: rootRef.current as unknown as ModalElementLike,
      onClose: () => closeContextMenu({ restoreFocus: true }),
      trapFocus: false,
      inertSiblings: false,
      autoFocus: false,
      restoreFocusOnUnregister: false,
    })
    return () => {
      handle.unregister()
    }
  }, [current])

  useEffect(() => {
    if (!current) return
    const handlePointerDown = (event: PointerEvent) => {
      const target = event.target as Node | null
      if (target && rootRef.current?.contains(target)) return
      closeContextMenu()
    }
    const handleDismiss = () => {
      closeContextMenu()
    }

    window.addEventListener("pointerdown", handlePointerDown, true)
    window.addEventListener("scroll", handleDismiss, true)
    window.addEventListener("resize", handleDismiss)
    window.addEventListener("blur", handleDismiss)
    return () => {
      clearSubTimers()
      window.removeEventListener("pointerdown", handlePointerDown, true)
      window.removeEventListener("scroll", handleDismiss, true)
      window.removeEventListener("resize", handleDismiss)
      window.removeEventListener("blur", handleDismiss)
    }
  }, [current])

  if (!mounted || !snapshot) return null

  const isClosing = state === "closing"

  const rootStyle = pos
    ? { left: `${pos.left}px`, top: `${pos.top}px` }
    : { left: `${snapshot.x}px`, top: `${snapshot.y}px`, visibility: "hidden" as const }

  const openSubTarget = openSub ? snapshot.items[openSub.index] : undefined
  const openSubChildren = openSubTarget?.type === "item" ? openSubTarget.children : undefined

  const handleDismissMenu = () => closeContextMenu({ restoreFocus: true })

  const handleKeyDown = createMenuKeyDownHandler({
    items: snapshot.items,
    activeIndex,
    setActiveIndex,
    itemRefs,
    openSub,
    setOpenSub,
    clearSubCloseTimer: clearSubTimers,
    isSubmenu: false,
    onSelectItem: () => closeContextMenu(),
    onDismissMenu: handleDismissMenu,
  })

  return (
    <div
      ref={rootRef}
      id={snapshot.menuId ?? undefined}
      className="ctx-menu"
      data-state={state}
      aria-hidden={isClosing ? "true" : undefined}
      role="menu"
      tabIndex={-1}
      style={rootStyle}
      onAnimationEnd={onAnimationEnd}
      onKeyDown={handleKeyDown}
      onMouseMove={handleMenuMouseMove}
      onContextMenu={(event) => event.preventDefault()}
    >
      {snapshot.items.map((item, index) => {
        if (item.type === "separator") {
          itemRefs.current[index] = null
          return <div key={`sep-${index}`} className="ctx-sep" role="separator" />
        }
        const hasSubmenu = Boolean(item.children && item.children.length > 0)
        const isSubOpen = openSub?.index === index
        const disabled = isContextMenuItemDisabled(item)
        const role = getContextMenuItemRole(item)
        const tabIndex = disabled ? -1 : index === activeIndex ? 0 : -1
        const className = ["ctx-item", item.danger ? "danger" : "", isSubOpen ? "active" : ""].filter(Boolean).join(" ")

        return (
          <button
            key={`${item.label}-${index}`}
            ref={(el) => {
              itemRefs.current[index] = el
            }}
            type="button"
            role={role}
            tabIndex={tabIndex}
            aria-checked={item.checked !== undefined ? Boolean(item.checked) : undefined}
            aria-haspopup={hasSubmenu ? "menu" : undefined}
            aria-expanded={hasSubmenu ? isSubOpen : undefined}
            className={className}
            disabled={disabled}
            onFocus={() => {
              if (!disabled) setActiveIndex(index)
            }}
            onMouseEnter={(event) => handleItemMouseEnter(event, index)}
            onMouseLeave={() => handleItemMouseLeave(index, hasSubmenu)}
            onClick={(event) => {
              clearSubTimers()
              if (disabled) return
              if (hasSubmenu) {
                setActiveIndex(index)
                if (isSubOpen && openSub && openSub.focusNonce > 0) {
                  setOpenSub(null)
                } else {
                  const rect = event.currentTarget.getBoundingClientRect()
                  const nextNonce = openSub && openSub.index === index ? openSub.focusNonce + 1 : 1
                  setOpenSub({ index, rect, focusNonce: nextNonce })
                }
                return
              }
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
            ) : item.checked === true ? (
              <span className="ctx-item-right" aria-hidden="true">
                ✓
              </span>
            ) : null}
          </button>
        )
      })}
      {openSub && openSubChildren && openSubChildren.length > 0 ? (
        <Submenu
          items={openSubChildren}
          anchorRect={openSub.rect}
          focusNonce={openSub.focusNonce}
          panelRef={openSubElRef}
          onSelectItem={() => closeContextMenu()}
          onRequestClose={() => {
            const parentIndex = openSub.index
            clearSubTimers()
            setOpenSub(null)
            setActiveIndex(parentIndex)
            itemRefs.current[parentIndex]?.focus()
          }}
          onDismissMenu={handleDismissMenu}
          onMouseEnterMenu={handleSubmenuEnter}
          onMouseLeaveMenu={scheduleSubClose}
        />
      ) : null}
    </div>
  )
}
