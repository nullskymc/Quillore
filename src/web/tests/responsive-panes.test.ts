import assert from "node:assert/strict"
import test from "node:test"
import {
  clampCompanionWidth,
  clampSidebarWidth,
  COMPANION_DRAWER_MAX_WIDTH,
  COMPANION_WIDTH_MAX,
  COMPANION_WIDTH_MIN,
  DESK_INSPECTOR_DRAWER_MAX_WIDTH,
  DESK_MAIN_MIN_WIDTH,
  getMaxCompanionWidth,
  getMaxSidebarWidth,
  isCompanionDrawerContainer,
  isDeskInspectorDrawerViewport,
  SIDEBAR_WIDTH_MAX,
  SIDEBAR_WIDTH_MIN,
} from "../src/lib/responsive-panes.ts"

test("breakpoint helpers switch to drawer mode at or below thresholds", () => {
  assert.equal(isDeskInspectorDrawerViewport(DESK_INSPECTOR_DRAWER_MAX_WIDTH + 1), false)
  assert.equal(isDeskInspectorDrawerViewport(DESK_INSPECTOR_DRAWER_MAX_WIDTH), true)
  assert.equal(isDeskInspectorDrawerViewport(800), true)

  assert.equal(isCompanionDrawerContainer(COMPANION_DRAWER_MAX_WIDTH + 1), false)
  assert.equal(isCompanionDrawerContainer(COMPANION_DRAWER_MAX_WIDTH), true)
  assert.equal(isCompanionDrawerContainer(720), true)
})

test("clampSidebarWidth preserves at least 480px desk width at 800px and restores 380px at 1400px", () => {
  assert.equal(clampSidebarWidth(null, 800), null)
  assert.equal(clampSidebarWidth(380, 1400), 380)

  const clampedAt800 = clampSidebarWidth(380, 800)
  assert.equal(clampedAt800, 320)
  assert.ok(800 - clampedAt800! >= DESK_MAIN_MIN_WIDTH)

  const clampedAt640 = clampSidebarWidth(380, 640)
  assert.equal(clampedAt640, SIDEBAR_WIDTH_MIN)
  assert.equal(getMaxSidebarWidth(1400), SIDEBAR_WIDTH_MAX)
})

test("clampCompanionWidth caps persisted 960px width within 68% of container on narrow viewports", () => {
  assert.equal(clampCompanionWidth(COMPANION_WIDTH_MAX, 1600), COMPANION_WIDTH_MAX)
  assert.equal(clampCompanionWidth(COMPANION_WIDTH_MAX, 900), Math.round(900 * 0.68))
  assert.equal(clampCompanionWidth(COMPANION_WIDTH_MAX, 720), Math.round(720 * 0.68))
  assert.equal(clampCompanionWidth(COMPANION_WIDTH_MAX, 640), Math.round(640 * 0.68))
  assert.equal(clampCompanionWidth(480, 900), 480)
  assert.equal(clampCompanionWidth(200, 1200), COMPANION_WIDTH_MIN)
  assert.equal(getMaxCompanionWidth(900), 612)
})

test("drawer mode state isolates temporary narrow drawer toggles from persisted desktop localStorage", async () => {
  const storage = new Map<string, string>([
    ["quillore.sidebarWidth", "380"],
    ["quillore.companionWidth", "960"],
    ["quillore.deskInspectorOpen", "true"],
    ["quillore.companionOpen", "true"],
  ])
  const mockLocalStorage = {
    getItem: (key: string) => storage.get(key) ?? null,
    setItem: (key: string, value: string) => {
      storage.set(key, value)
    },
    removeItem: (key: string) => {
      storage.delete(key)
    },
  }
  const prevWindow = (globalThis as Record<string, unknown>).window
  const prevLocalStorage = (globalThis as Record<string, unknown>).localStorage
  const prevDevPdf = (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__

  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
  ;(globalThis as Record<string, unknown>).localStorage = mockLocalStorage
  ;(globalThis as Record<string, unknown>).window = {
    innerWidth: 1400,
    localStorage: mockLocalStorage,
    setTimeout,
    clearTimeout,
  }

  try {
    const state = await import("../src/state.ts")
    assert.equal(state.sidebarWidth.value, 380)
    assert.equal(state.companionWidth.value, 960)
    assert.equal(state.isDeskInspectorVisible.value, true)
    assert.equal(state.isCompanionVisible.value, true)

    // Shrinking into narrow drawer mode closes the drawers without overwriting desktop storage
    state.setDeskInspectorDrawerMode(true)
    assert.equal(state.isDeskInspectorVisible.value, false)
    assert.equal(storage.get("quillore.deskInspectorOpen"), "true")

    // Toggling in drawer mode opens and closes the drawer without mutating persisted storage
    state.toggleDeskInspector()
    assert.equal(state.isDeskInspectorVisible.value, true)
    state.setDeskInspectorOpen(false)
    assert.equal(state.isDeskInspectorVisible.value, false)
    assert.equal(storage.get("quillore.deskInspectorOpen"), "true")

    // Expanding back restores desktop docked state
    state.setDeskInspectorDrawerMode(false)
    assert.equal(state.isDeskInspectorVisible.value, true)

    // Companion drawer follows the same isolation rules
    state.setCompanionDrawerMode(true)
    assert.equal(state.isCompanionVisible.value, false)
    assert.equal(storage.get("quillore.companionOpen"), "true")

    state.toggleCompanionPane()
    assert.equal(state.isCompanionVisible.value, true)
    state.setCompanionOpen(false)
    assert.equal(state.isCompanionVisible.value, false)
    assert.equal(storage.get("quillore.companionOpen"), "true")

    state.setCompanionDrawerMode(false)
    assert.equal(state.isCompanionVisible.value, true)

    // Persisted widths were never mutated
    assert.equal(storage.get("quillore.sidebarWidth"), "380")
    assert.equal(storage.get("quillore.companionWidth"), "960")
  } finally {
    if (prevWindow === undefined) delete (globalThis as Record<string, unknown>).window
    else (globalThis as Record<string, unknown>).window = prevWindow
    if (prevLocalStorage === undefined) delete (globalThis as Record<string, unknown>).localStorage
    else (globalThis as Record<string, unknown>).localStorage = prevLocalStorage
    if (prevDevPdf === undefined) delete (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__
    else (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = prevDevPdf
  }
})
