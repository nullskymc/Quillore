import { useEffect, useRef, useState } from "preact/hooks"

export const NARROW_STACKED_BREAKPOINT = 640
export const NARROW_VIEWPORT_MEDIA_QUERY = `(max-width: ${NARROW_STACKED_BREAKPOINT}px)`

export const DESK_INSPECTOR_DRAWER_BREAKPOINT = 1060
export const COMPANION_DRAWER_BREAKPOINT = 900
export const BROWSE_DESK_MIN_WIDTH = 480
export const COMPANION_MAX_CONTAINER_RATIO = 0.68

export const SIDEBAR_WIDTH_DEFAULT = 256
export const SIDEBAR_WIDTH_MIN = 200
export const SIDEBAR_WIDTH_MAX = 380
export const COMPANION_WIDTH_DEFAULT = 480
export const COMPANION_WIDTH_MIN = 340
export const COMPANION_WIDTH_MAX = 960

function matchesNarrowViewport(): boolean {
  if (typeof window === "undefined" || typeof window.matchMedia !== "function") {
    return false
  }
  return window.matchMedia(NARROW_VIEWPORT_MEDIA_QUERY).matches
}

function isInsidePreactRender(): boolean {
  try {
    useRef<null>(null)
    return true
  } catch {
    return false
  }
}

export function useNarrowViewport(): boolean {
  if (!isInsidePreactRender()) {
    return matchesNarrowViewport()
  }
  const [narrow, setNarrow] = useState<boolean>(matchesNarrowViewport)

  useEffect(() => {
    if (typeof window === "undefined" || typeof window.matchMedia !== "function") {
      return
    }
    const media = window.matchMedia(NARROW_VIEWPORT_MEDIA_QUERY)
    const update = () => setNarrow(media.matches)
    update()
    if (typeof media.addEventListener === "function") {
      media.addEventListener("change", update)
      return () => media.removeEventListener("change", update)
    }
    media.addListener(update)
    return () => media.removeListener(update)
  }, [])

  return narrow
}

export function isNarrowViewportWidth(width: number): boolean {
  return Number.isFinite(width) && width > 0 && width <= NARROW_STACKED_BREAKPOINT
}

export function isDeskDrawerViewport(width: number): boolean {
  return (
    Number.isFinite(width) &&
    width > 0 &&
    width <= DESK_INSPECTOR_DRAWER_BREAKPOINT
  )
}

export function isCompanionDrawerViewport(width: number): boolean {
  return (
    Number.isFinite(width) &&
    width > 0 &&
    width <= COMPANION_DRAWER_BREAKPOINT
  )
}

export function getMaxSidebarWidth(viewportWidth: number): number {
  if (!Number.isFinite(viewportWidth) || viewportWidth <= 0) return SIDEBAR_WIDTH_MAX
  return Math.max(SIDEBAR_WIDTH_MIN, Math.min(SIDEBAR_WIDTH_MAX, Math.floor(viewportWidth - BROWSE_DESK_MIN_WIDTH)))
}

/**
 * Computes the rendered sidebar width for the current viewport without mutating
 * the user's persisted `quillore.sidebarWidth` preference.
 *
 * Returns `null` when no explicit width is persisted and the CSS default fits
 * comfortably within the viewport; otherwise returns the clamped pixel width.
 */
export function clampSidebarWidth(preferred: number | null, viewportWidth: number): number | null {
  const maxAllowed = getMaxSidebarWidth(viewportWidth)
  if (preferred === null) {
    const cssDefault = viewportWidth > 0 && viewportWidth <= 1100 ? 208 : SIDEBAR_WIDTH_DEFAULT
    return cssDefault > maxAllowed ? maxAllowed : null
  }
  const boundedPreferred = Math.min(SIDEBAR_WIDTH_MAX, Math.max(SIDEBAR_WIDTH_MIN, Math.round(preferred)))
  return Math.min(maxAllowed, boundedPreferred)
}

/**
 * Computes the rendered companion pane width for the current reader container
 * without mutating the user's persisted `quillore.companionWidth` preference.
 */
export function clampCompanionWidth(preferred: number, containerWidth: number): number {
  const boundedPreferred = Math.min(COMPANION_WIDTH_MAX, Math.max(COMPANION_WIDTH_MIN, Math.round(preferred)))
  if (!Number.isFinite(containerWidth) || containerWidth <= 0) return boundedPreferred
  const ratioMax = Math.floor(containerWidth * COMPANION_MAX_CONTAINER_RATIO)
  const effectiveMax = Math.min(COMPANION_WIDTH_MAX, ratioMax)
  if (effectiveMax < COMPANION_WIDTH_MIN) {
    return Math.max(240, effectiveMax)
  }
  return Math.min(effectiveMax, boundedPreferred)
}
