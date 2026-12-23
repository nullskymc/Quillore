export const SIDEBAR_WIDTH_DEFAULT = 256
export const SIDEBAR_WIDTH_MIN = 200
export const SIDEBAR_WIDTH_MAX = 380

export const COMPANION_WIDTH_DEFAULT = 480
export const COMPANION_WIDTH_MIN = 340
export const COMPANION_WIDTH_MAX = 960

export const DESK_INSPECTOR_DRAWER_MAX_WIDTH = 1060
export const COMPANION_DRAWER_MAX_WIDTH = 900
export const DESK_MAIN_MIN_WIDTH = 480
export const COMPANION_MAX_RATIO = 0.68

export function isDeskInspectorDrawerViewport(viewportWidth: number): boolean {
  return Number.isFinite(viewportWidth) && viewportWidth <= DESK_INSPECTOR_DRAWER_MAX_WIDTH
}

export function isCompanionDrawerContainer(containerWidth: number): boolean {
  return Number.isFinite(containerWidth) && containerWidth <= COMPANION_DRAWER_MAX_WIDTH
}

export function getMaxSidebarWidth(viewportWidth: number): number {
  if (!Number.isFinite(viewportWidth) || viewportWidth <= 0) return SIDEBAR_WIDTH_MAX
  return Math.max(SIDEBAR_WIDTH_MIN, Math.min(SIDEBAR_WIDTH_MAX, Math.floor(viewportWidth - DESK_MAIN_MIN_WIDTH)))
}

export function clampSidebarWidth(preferredWidth: number | null, viewportWidth: number): number | null {
  if (preferredWidth === null) return null
  const maxAllowed = getMaxSidebarWidth(viewportWidth)
  return Math.min(maxAllowed, Math.max(SIDEBAR_WIDTH_MIN, Math.round(preferredWidth)))
}

export function getMaxCompanionWidth(containerWidth: number): number {
  if (!Number.isFinite(containerWidth) || containerWidth <= 0) return COMPANION_WIDTH_MAX
  const ratioCap = Math.round(containerWidth * COMPANION_MAX_RATIO)
  if (isCompanionDrawerContainer(containerWidth)) {
    return Math.max(1, Math.min(COMPANION_WIDTH_MAX, ratioCap))
  }
  return Math.max(COMPANION_WIDTH_MIN, Math.min(COMPANION_WIDTH_MAX, ratioCap))
}

export function clampCompanionWidth(preferredWidth: number, containerWidth: number): number {
  const maxAllowed = getMaxCompanionWidth(containerWidth)
  const minAllowed = Math.min(COMPANION_WIDTH_MIN, maxAllowed)
  return Math.min(maxAllowed, Math.max(minAllowed, Math.round(preferredWidth)))
}
