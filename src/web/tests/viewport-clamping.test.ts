import assert from "node:assert/strict"
import test from "node:test"
import {
  BROWSE_DESK_MIN_WIDTH,
  COMPANION_DRAWER_BREAKPOINT,
  COMPANION_MAX_CONTAINER_RATIO,
  COMPANION_WIDTH_MAX,
  COMPANION_WIDTH_MIN,
  DESK_INSPECTOR_DRAWER_BREAKPOINT,
  NARROW_STACKED_BREAKPOINT,
  SIDEBAR_WIDTH_MAX,
  SIDEBAR_WIDTH_MIN,
  clampCompanionWidth,
  clampSidebarWidth,
  isCompanionDrawerViewport,
  isDeskDrawerViewport,
  isNarrowViewportWidth,
} from "../src/lib/viewport.ts"

test("viewport drawer breakpoints: (0, 1060] desk drawer, (0, 640] narrow sidebar drawer, and (0, 900] companion", () => {
  assert.equal(NARROW_STACKED_BREAKPOINT, 640)

  assert.equal(isDeskDrawerViewport(DESK_INSPECTOR_DRAWER_BREAKPOINT), true)
  assert.equal(isDeskDrawerViewport(800), true)
  assert.equal(isDeskDrawerViewport(NARROW_STACKED_BREAKPOINT + 1), true)
  assert.equal(isDeskDrawerViewport(NARROW_STACKED_BREAKPOINT), true)
  assert.equal(isDeskDrawerViewport(500), true)
  assert.equal(isDeskDrawerViewport(320), true)
  assert.equal(isDeskDrawerViewport(1), true)
  assert.equal(isDeskDrawerViewport(0), false)
  assert.equal(isDeskDrawerViewport(-10), false)
  assert.equal(isDeskDrawerViewport(DESK_INSPECTOR_DRAWER_BREAKPOINT + 1), false)
  assert.equal(isDeskDrawerViewport(1400), false)

  assert.equal(isNarrowViewportWidth(320), true)
  assert.equal(isNarrowViewportWidth(640), true)
  assert.equal(isNarrowViewportWidth(641), false)
  assert.equal(isNarrowViewportWidth(0), false)

  assert.equal(isCompanionDrawerViewport(COMPANION_DRAWER_BREAKPOINT), true)
  assert.equal(isCompanionDrawerViewport(720), true)
  assert.equal(isCompanionDrawerViewport(NARROW_STACKED_BREAKPOINT + 1), true)
  assert.equal(isCompanionDrawerViewport(NARROW_STACKED_BREAKPOINT), true)
  assert.equal(isCompanionDrawerViewport(500), true)
  assert.equal(isCompanionDrawerViewport(320), true)
  assert.equal(isCompanionDrawerViewport(1), true)
  assert.equal(isCompanionDrawerViewport(0), false)
  assert.equal(isCompanionDrawerViewport(-10), false)
  assert.equal(isCompanionDrawerViewport(COMPANION_DRAWER_BREAKPOINT + 1), false)
  assert.equal(isCompanionDrawerViewport(1280), false)
})

test("clampSidebarWidth preserves 480px browse desk on narrow viewports and restores wide preference", () => {
  // 380px saved preference at 1400px -> stays 380px
  assert.equal(clampSidebarWidth(SIDEBAR_WIDTH_MAX, 1400), 380)

  // Shrinking to 800px clamps sidebar so desk keeps >= 480px
  const at800 = clampSidebarWidth(SIDEBAR_WIDTH_MAX, 800)
  assert.equal(at800, 320)
  assert.ok(800 - (at800 ?? 0) >= BROWSE_DESK_MIN_WIDTH)

  // Shrinking to 640px clamps down to SIDEBAR_WIDTH_MIN (200px)
  assert.equal(clampSidebarWidth(SIDEBAR_WIDTH_MAX, 640), SIDEBAR_WIDTH_MIN)

  // Expanding back to 1400px restores 380px
  assert.equal(clampSidebarWidth(SIDEBAR_WIDTH_MAX, 1400), 380)

  // No explicit preference returns null when CSS default fits
  assert.equal(clampSidebarWidth(null, 1400), null)
  assert.equal(clampSidebarWidth(null, 800), null)
  // At 640px, 208px CSS default exceeds 200px max -> clamps to 200px
  assert.equal(clampSidebarWidth(null, 640), SIDEBAR_WIDTH_MIN)
})

test("clampCompanionWidth keeps companion within 68% of container and restores wide preference", () => {
  assert.equal(clampCompanionWidth(COMPANION_WIDTH_MAX, 1500), 960)
  assert.equal(clampCompanionWidth(COMPANION_WIDTH_MAX, 1000), 680)

  const at900 = clampCompanionWidth(COMPANION_WIDTH_MAX, 900)
  assert.ok(at900 <= Math.floor(900 * COMPANION_MAX_CONTAINER_RATIO))
  assert.equal(at900, 612)

  const at720 = clampCompanionWidth(COMPANION_WIDTH_MAX, 720)
  assert.ok(at720 <= Math.floor(720 * COMPANION_MAX_CONTAINER_RATIO))
  assert.equal(at720, 489)

  assert.equal(clampCompanionWidth(480, 720), 480)
  assert.equal(clampCompanionWidth(COMPANION_WIDTH_MIN, 1200), COMPANION_WIDTH_MIN)
  assert.equal(clampCompanionWidth(COMPANION_WIDTH_MAX, 1500), 960)
})

test("narrow drawer toggles and transitions do not overwrite persisted localStorage widths or desktop open state", async () => {
  const storage = new Map<string, string>([
    ["quillore.sidebarWidth", "380"],
    ["quillore.companionWidth", "960"],
    ["quillore.deskInspectorOpen", "true"],
    ["quillore.companionOpen", "true"],
  ])

  const localStorageMock = {
    getItem: (key: string) => storage.get(key) ?? null,
    setItem: (key: string, val: string) => {
      storage.set(key, val)
    },
    removeItem: (key: string) => {
      storage.delete(key)
    },
  }

  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
  ;(globalThis as Record<string, unknown>).localStorage = localStorageMock
  ;(globalThis as Record<string, unknown>).window = {
    innerWidth: 1400,
    localStorage: localStorageMock,
    setTimeout,
    clearTimeout,
    confirm: () => true,
  }

  const state = await import("../src/state.ts")

  assert.equal(state.sidebarWidth.value, 380)
  assert.equal(state.companionWidth.value, 960)
  assert.equal(state.deskInspectorOpen.value, true)
  assert.equal(state.companionOpen.value, true)

  // Enter narrow desk drawer mode -> drawer starts closed, persisted state unchanged
  state.setDeskDrawerMode(true)
  assert.equal(state.deskDrawerMode.value, true)
  assert.equal(state.deskDrawerOpen.value, false)
  assert.equal(state.isDeskInspectorVisible(), false)
  assert.equal(storage.get("quillore.deskInspectorOpen"), "true")

  // Toggle drawer open and closed in narrow mode
  state.toggleDeskInspector()
  assert.equal(state.deskDrawerOpen.value, true)
  assert.equal(state.isDeskInspectorVisible(), true)
  state.setDeskDrawerOpen(false)
  assert.equal(state.deskDrawerOpen.value, false)
  assert.equal(storage.get("quillore.deskInspectorOpen"), "true")

  // Return to wide desktop -> persisted open state and sidebar width unchanged
  state.setDeskDrawerMode(false)
  assert.equal(state.isDeskInspectorVisible(), true)
  assert.equal(state.sidebarWidth.value, 380)
  assert.equal(storage.get("quillore.sidebarWidth"), "380")

  // Narrow sidebar drawer starts closed, preserves desktop focusMode, and closes on collection selection
  state.focusMode.value = false
  state.setSidebarDrawerMode(true)
  assert.equal(state.sidebarDrawerMode.value, true)
  assert.equal(state.sidebarDrawerOpen.value, false)
  assert.equal(state.focusMode.value, false)

  state.toggleSidebar()
  assert.equal(state.sidebarDrawerOpen.value, true)
  assert.equal(state.focusMode.value, false)

  state.selectCollection("starred")
  assert.equal(state.sidebarDrawerOpen.value, false)
  assert.equal(state.focusMode.value, false)

  // Returning to wide desktop restores desktop focusMode cleanly
  state.setSidebarDrawerOpen(true)
  state.setSidebarDrawerMode(false)
  assert.equal(state.sidebarDrawerMode.value, false)
  assert.equal(state.sidebarDrawerOpen.value, false)
  assert.equal(state.focusMode.value, false)

  // Enter narrow companion drawer mode -> starts closed, toggle opens/closes without clobbering localStorage
  state.setCompanionDrawerMode(true)
  assert.equal(state.companionDrawerMode.value, true)
  assert.equal(state.companionDrawerOpen.value, false)
  assert.equal(state.isCompanionDrawerOpen(), false)
  assert.equal(state.isCompanionVisible(), false)
  state.toggleCompanionPane()
  assert.equal(state.companionDrawerOpen.value, true)
  assert.equal(state.isCompanionDrawerOpen(), true)
  assert.equal(state.isCompanionVisible(), true)
  state.setCompanionOpen(false)
  assert.equal(state.companionDrawerOpen.value, false)
  assert.equal(state.isCompanionDrawerOpen(), false)
  assert.equal(storage.get("quillore.companionOpen"), "true")
  assert.equal(storage.get("quillore.companionWidth"), "960")

  // Return to wide reader -> persisted companion open and width restored
  state.setCompanionDrawerMode(false)
  assert.equal(state.isCompanionDrawerOpen(), false)
  assert.equal(state.isCompanionVisible(), true)
  assert.equal(state.companionWidth.value, 960)
})

test("handleDeskItemClick opens Studio at narrow drawer viewports when drawer is closed and previews when open", async () => {
  const openedUrls: string[] = []
  ;(globalThis as Record<string, unknown>).window = {
    innerWidth: 900,
    localStorage: globalThis.localStorage,
    location: { pathname: "/" },
    open: (url: string) => {
      openedUrls.push(url)
      return null
    },
    setTimeout,
    clearTimeout,
    confirm: () => true,
  }

  const state = await import("../src/state.ts")
  const { handleDeskItemClick } = await import("../src/components/DigestCardGrid.tsx")

  const paper = {
    key: "PAPER001",
    title: "Test Paper",
    kind: "journalArticle",
    authors: [],
    year: 2026,
    venue: "NeurIPS",
    abstract: "",
    tags: [],
    collections: [],
    attachments: [],
    notes: [],
    dateAdded: "2026-01-01T00:00:00Z",
    dateModified: "2026-01-01T00:00:00Z",
  }

  const fakeEvent = {
    target: { closest: () => null },
    metaKey: false,
    ctrlKey: false,
    shiftKey: false,
    preventDefault() {},
  } as unknown as MouseEvent

  // Narrow drawer mode (641-1060px): persisted deskInspectorOpen is true, but drawer is closed.
  state.deskInspectorOpen.value = true
  state.setDeskDrawerMode(true)
  state.setDeskDrawerOpen(false)
  state.deskActiveKey.value = null
  assert.equal(state.isDeskInspectorVisible(), false)

  handleDeskItemClick(fakeEvent, paper as never, false, [paper.key])
  // Should open Studio instead of only setting deskActiveKey.
  assert.equal(openedUrls.length, 1)
  assert.match(openedUrls[0], /item=PAPER001/)

  // When the inspector drawer IS open, clicking selects the paper in the inspector instead of opening Studio.
  openedUrls.length = 0
  state.setDeskDrawerOpen(true)
  assert.equal(state.isDeskInspectorVisible(), true)
  handleDeskItemClick(fakeEvent, paper as never, false, [paper.key])
  assert.equal(state.deskActiveKey.value, "PAPER001")
  assert.equal(openedUrls.length, 0)

  // Clean up drawer state
  state.setDeskDrawerOpen(false)
  state.setDeskDrawerMode(false)
})
