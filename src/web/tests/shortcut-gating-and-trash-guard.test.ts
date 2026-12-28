import assert from "node:assert/strict"
import test from "node:test"
import type { LibraryItem } from "../src/types.ts"

const dispatchedEvents: Array<{ type: string }> = []
const fakeDataset: Record<string, string | undefined> = {}

class FakeHTMLElement {
  tagName: string
  isContentEditable: boolean
  constructor(tagName = "DIV", isContentEditable = false) {
    this.tagName = tagName
    this.isContentEditable = isContentEditable
  }
  closest() {
    return null
  }
}

if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
}
if (typeof (globalThis as Record<string, unknown>).HTMLElement === "undefined") {
  ;(globalThis as Record<string, unknown>).HTMLElement = FakeHTMLElement
}
if (typeof (globalThis as Record<string, unknown>).document === "undefined") {
  ;(globalThis as Record<string, unknown>).document = {
    documentElement: { lang: "en", dataset: fakeDataset, style: {} },
    activeElement: null,
    addEventListener: () => {},
    removeEventListener: () => {},
    querySelector: () => null,
  }
}
if (typeof (globalThis as Record<string, unknown>).window === "undefined") {
  ;(globalThis as Record<string, unknown>).window = {
    location: { search: "" },
    innerWidth: 1280,
    addEventListener: () => {},
    removeEventListener: () => {},
    dispatchEvent: (ev: { type: string }) => {
      dispatchedEvents.push(ev)
      return true
    },
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      cb(0)
      return 1
    },
    cancelAnimationFrame: () => {},
    confirm: () => true,
    getSelection: () => null,
    open: () => null,
    close: () => {},
  }
}
if (typeof (globalThis as Record<string, unknown>).localStorage === "undefined") {
  const store = new Map<string, string>()
  ;(globalThis as Record<string, unknown>).localStorage = {
    getItem: (k: string) => store.get(k) ?? null,
    setItem: (k: string, v: string) => store.set(k, String(v)),
    removeItem: (k: string) => store.delete(k),
    clear: () => store.clear(),
  }
}

const { MockTransport, setBridgeTransport } = await import("../src/lib/transport.ts")
const { itemsSignal } = await import("../src/library-data.ts")
const { languagePref } = await import("../src/i18n.ts")
const state = await import("../src/state.ts")
const editState = await import("../src/edit-state.ts")
const { modalStack, type ModalElementLike } = await import("../src/components/modal-focus.ts")
const { canToggleCommandPalette, hasBlockingOverlay } = await import("../src/lib/blocking-overlay.ts")
const { onKeyDown, triggerShortcutKey } = await import("../src/app.tsx")
const { handlePdfJsFindKeyDown } = await import("../src/components/PdfJsStage.tsx")
const { isPdfFindBlocked } = await import("../src/components/PdfView.tsx")
const { closeContextMenu } = await import("../src/components/ContextMenu.tsx")

languagePref.value = "en"

function makeFakeElement(): ModalElementLike {
  const attrs = new Map<string, string>()
  return {
    parentElement: null,
    children: [],
    isConnected: true,
    focus: () => {},
    contains: () => false,
    querySelectorAll: () => [],
    getAttribute: (name: string) => attrs.get(name) ?? null,
    hasAttribute: (name: string) => attrs.has(name),
    setAttribute: (name: string, value: string) => {
      attrs.set(name, value)
    },
    removeAttribute: (name: string) => {
      attrs.delete(name)
    },
  }
}

function makeItem(overrides: Partial<LibraryItem> = {}): LibraryItem {
  return {
    key: "ITEM0001",
    title: "Test Paper",
    authors: ["Ada Lovelace"],
    year: 2025,
    venue: "NeurIPS",
    kind: "conferencePaper",
    doi: null,
    arxiv: null,
    abstract: "",
    tags: [],
    collectionKeys: [],
    primaryAttachmentKey: null,
    attachments: [],
    notes: [],
    recent: false,
    starred: false,
    readStatus: "unread",
    trashedAt: null,
    ...overrides,
  }
}

function makeKeyEvent(overrides: Record<string, unknown> = {}) {
  let prevented = false
  const ev = {
    defaultPrevented: false,
    metaKey: false,
    ctrlKey: false,
    altKey: false,
    shiftKey: false,
    isComposing: false,
    key: "",
    code: "",
    target: null,
    preventDefault() {
      prevented = true
      ev.defaultPrevented = true
    },
    ...overrides,
  }
  return { ev: ev as unknown as KeyboardEvent, wasPrevented: () => prevented }
}

function resetAllOverlayAndLibraryState() {
  state.settingsOpen.value = false
  state.commandPaletteOpen.value = false
  state.conflictsModalOpen.value = false
  state.standaloneMode.value = false
  state.studioItemKey.value = null
  state.studioFindOpen.value = false
  state.selectedCollectionKey.value = "all"
  state.selectedItemKeys.value = []
  state.deskActiveKey.value = null
  state.externalDragActive.value = null
  state.setCompanionDrawerMode(false)
  state.setCompanionOpen(false)
  closeContextMenu()
  editState.addItemModalOpen.value = false
  editState.editItemTarget.value = null
  editState.collectionModalState.value = null
  editState.tagModalState.value = null
  editState.batchTagModalKeys.value = null
  editState.confirmDialogState.value = null
  editState.dismissEditToast()
  itemsSignal.value = [
    makeItem({ key: "ITEM0001", title: "Active One" }),
    makeItem({ key: "ITEM0002", title: "Active Two" }),
  ]
  dispatchedEvents.length = 0
}

test("hasBlockingOverlay and canToggleCommandPalette respect blocking modals/drawers and ignore non-blocking popovers/menus", () => {
  resetAllOverlayAndLibraryState()
  assert.equal(hasBlockingOverlay(), false)
  assert.equal(canToggleCommandPalette(), true)

  // Non-blocking popover and menu in modalStack do NOT block shortcuts or Cmd+K
  const popoverHandle = modalStack.register({
    kind: "popover",
    rootEl: makeFakeElement(),
    dialogEl: makeFakeElement(),
    onClose: () => {},
  })
  const menuHandle = modalStack.register({
    kind: "menu",
    rootEl: makeFakeElement(),
    dialogEl: makeFakeElement(),
    onClose: () => {},
  })
  try {
    assert.equal(modalStack.hasBlockingLayer(), false)
    assert.equal(hasBlockingOverlay(), false)
    assert.equal(canToggleCommandPalette(), true)
  } finally {
    menuHandle.unregister()
    popoverHandle.unregister()
  }

  // SlideOverDrawer registered in modalStack blocks shortcuts and Cmd+K
  const drawerHandle = modalStack.register({
    kind: "drawer",
    rootEl: makeFakeElement(),
    dialogEl: makeFakeElement(),
    onClose: () => {},
  })
  try {
    assert.equal(modalStack.hasBlockingLayer(), true)
    assert.equal(hasBlockingOverlay(), true)
    assert.equal(canToggleCommandPalette(), false)
  } finally {
    drawerHandle.unregister()
  }

  // Synchronous overlay signals also trigger hasBlockingOverlay before layout effects register
  for (const [label, enable, disable] of [
    ["settingsOpen", () => (state.settingsOpen.value = true), () => (state.settingsOpen.value = false)],
    ["conflictsModalOpen", () => (state.conflictsModalOpen.value = true), () => (state.conflictsModalOpen.value = false)],
    ["addItemModalOpen", () => (editState.addItemModalOpen.value = true), () => (editState.addItemModalOpen.value = false)],
    ["commandPaletteOpen", () => (state.commandPaletteOpen.value = true), () => (state.commandPaletteOpen.value = false)],
  ] as const) {
    enable()
    try {
      assert.equal(hasBlockingOverlay(), true, `Expected hasBlockingOverlay() to be true for ${label}`)
    } finally {
      disable()
    }
  }
})

test("onKeyDown and triggerShortcutKey block background shortcuts behind ConflictsModal, CommandPalette, Settings, edit modals, and SlideOverDrawer", () => {
  const overlays: Array<{ name: string; open: () => () => void }> = [
    {
      name: "ConflictsModal",
      open: () => {
        state.conflictsModalOpen.value = true
        return () => {
          state.conflictsModalOpen.value = false
        }
      },
    },
    {
      name: "CommandPalette",
      open: () => {
        state.commandPaletteOpen.value = true
        return () => {
          state.commandPaletteOpen.value = false
        }
      },
    },
    {
      name: "Settings",
      open: () => {
        state.settingsOpen.value = true
        return () => {
          state.settingsOpen.value = false
        }
      },
    },
    {
      name: "EditModal",
      open: () => {
        editState.addItemModalOpen.value = true
        return () => {
          editState.addItemModalOpen.value = false
        }
      },
    },
    {
      name: "SlideOverDrawer",
      open: () => {
        const handle = modalStack.register({
          kind: "drawer",
          rootEl: makeFakeElement(),
          dialogEl: makeFakeElement(),
          onClose: () => {},
        })
        return () => handle.unregister()
      },
    },
  ]

  for (const overlay of overlays) {
    resetAllOverlayAndLibraryState()
    state.deskActiveKey.value = "ITEM0001"
    state.selectedItemKeys.value = ["ITEM0001"]
    const closeOverlay = overlay.open()

    try {
      // Cmd+Shift+O (open in new window)
      {
        const { ev, wasPrevented } = makeKeyEvent({ metaKey: true, shiftKey: true, key: "o" })
        onKeyDown(ev)
        assert.equal(wasPrevented(), false, `${overlay.name}: Cmd+Shift+O must be blocked`)
      }
      // Cmd+A (select all)
      {
        const { ev, wasPrevented } = makeKeyEvent({ metaKey: true, key: "a" })
        onKeyDown(ev)
        assert.equal(wasPrevented(), false, `${overlay.name}: Cmd+A must be blocked`)
        assert.deepEqual(state.selectedItemKeys.value, ["ITEM0001"])
      }
      // Backspace / Delete (trash selected)
      for (const key of ["Backspace", "Delete"]) {
        const { ev, wasPrevented } = makeKeyEvent({ key })
        onKeyDown(ev)
        assert.equal(wasPrevented(), false, `${overlay.name}: ${key} must be blocked`)
        assert.equal(itemsSignal.value[0]!.trashedAt, null)
        assert.equal(editState.editToast.value, null)
      }
      // Escape (clear desk selection)
      {
        const { ev, wasPrevented } = makeKeyEvent({ key: "Escape" })
        onKeyDown(ev)
        assert.equal(wasPrevented(), false, `${overlay.name}: Escape desk clearing must be blocked`)
        assert.deepEqual(state.selectedItemKeys.value, ["ITEM0001"])
      }
      // ArrowDown / ArrowUp
      for (const key of ["ArrowDown", "ArrowUp"]) {
        const { ev, wasPrevented } = makeKeyEvent({ key })
        onKeyDown(ev)
        assert.equal(wasPrevented(), false, `${overlay.name}: ${key} must be blocked`)
        assert.equal(state.deskActiveKey.value, "ITEM0001")
      }
      // Enter (open studio)
      {
        const { ev, wasPrevented } = makeKeyEvent({ key: "Enter" })
        onKeyDown(ev)
        assert.equal(wasPrevented(), false, `${overlay.name}: Enter must be blocked`)
        assert.equal(state.studioItemKey.value, null)
      }
      // triggerShortcutKey (non-k shortcuts)
      for (const shortcut of ["n", "\\", "i", "1", "2"]) {
        assert.equal(triggerShortcutKey(shortcut), false, `${overlay.name}: triggerShortcutKey("${shortcut}") must return false`)
      }
    } finally {
      closeOverlay()
    }
  }
})

test("Cmd+K opens CommandPalette when unblocked, closes it when sole active overlay, and is ignored behind other modals or drawers", () => {
  resetAllOverlayAndLibraryState()

  // Opens when unblocked
  {
    const { ev, wasPrevented } = makeKeyEvent({ metaKey: true, key: "k" })
    onKeyDown(ev)
    assert.equal(wasPrevented(), true)
    assert.equal(state.commandPaletteOpen.value, true)
  }

  // Closes when CommandPalette is the sole active overlay (including with its modal registered in modalStack)
  const paletteHandle = modalStack.register({
    kind: "modal",
    rootEl: makeFakeElement(),
    dialogEl: makeFakeElement(),
    onClose: () => {
      state.commandPaletteOpen.value = false
    },
  })
  try {
    const { ev, wasPrevented } = makeKeyEvent({ metaKey: true, key: "k" })
    onKeyDown(ev)
    assert.equal(wasPrevented(), true)
    assert.equal(state.commandPaletteOpen.value, false)
  } finally {
    paletteHandle.unregister()
  }

  // Ignored when Settings is open
  state.settingsOpen.value = true
  try {
    const { ev, wasPrevented } = makeKeyEvent({ metaKey: true, key: "k" })
    onKeyDown(ev)
    assert.equal(wasPrevented(), false)
    assert.equal(state.commandPaletteOpen.value, false)
  } finally {
    state.settingsOpen.value = false
  }

  // Ignored when ConflictsModal is open
  state.conflictsModalOpen.value = true
  try {
    const { ev, wasPrevented } = makeKeyEvent({ ctrlKey: true, key: "k" })
    onKeyDown(ev)
    assert.equal(wasPrevented(), false)
    assert.equal(state.commandPaletteOpen.value, false)
  } finally {
    state.conflictsModalOpen.value = false
  }

  // Ignored when SlideOverDrawer is open
  const drawerHandle = modalStack.register({
    kind: "drawer",
    rootEl: makeFakeElement(),
    dialogEl: makeFakeElement(),
    onClose: () => {},
  })
  try {
    const { ev, wasPrevented } = makeKeyEvent({ metaKey: true, key: "k" })
    onKeyDown(ev)
    assert.equal(wasPrevented(), false)
    assert.equal(state.commandPaletteOpen.value, false)

    // Even if CommandPalette is somehow open on top of a drawer, Cmd+K is ignored while another blocking layer exists
    state.commandPaletteOpen.value = true
    const stackedPaletteHandle = modalStack.register({
      kind: "modal",
      rootEl: makeFakeElement(),
      dialogEl: makeFakeElement(),
      onClose: () => {},
    })
    try {
      const { ev: stackedEv, wasPrevented: stackedPrevented } = makeKeyEvent({ metaKey: true, key: "k" })
      onKeyDown(stackedEv)
      assert.equal(stackedPrevented(), false)
      assert.equal(state.commandPaletteOpen.value, true)
    } finally {
      stackedPaletteHandle.unregister()
      state.commandPaletteOpen.value = false
    }
  } finally {
    drawerHandle.unregister()
  }
})

test("PdfJsStage Ctrl+F/Cmd+F and PdfView isPdfFindBlocked respect modalStack blocking layers and occlusion", () => {
  resetAllOverlayAndLibraryState()

  // Unblocked: Ctrl+F dispatches quillore:pdf-find and isPdfFindBlocked is false
  assert.equal(isPdfFindBlocked(), false)
  {
    const { ev, wasPrevented } = makeKeyEvent({ ctrlKey: true, key: "f" })
    assert.equal(handlePdfJsFindKeyDown(ev), true)
    assert.equal(wasPrevented(), true)
    assert.equal(dispatchedEvents.length, 1)
    assert.equal(dispatchedEvents[0]!.type, "quillore:pdf-find")
  }

  // Blocked by modalStack drawer layer
  const drawerHandle = modalStack.register({
    kind: "drawer",
    rootEl: makeFakeElement(),
    dialogEl: makeFakeElement(),
    onClose: () => {},
  })
  try {
    dispatchedEvents.length = 0
    assert.equal(isPdfFindBlocked(), true)
    const { ev, wasPrevented } = makeKeyEvent({ metaKey: true, key: "f" })
    assert.equal(handlePdfJsFindKeyDown(ev), false)
    assert.equal(wasPrevented(), false)
    assert.equal(dispatchedEvents.length, 0)
  } finally {
    drawerHandle.unregister()
  }

  // Blocked by ConflictsModal / CommandPalette / Settings
  state.conflictsModalOpen.value = true
  try {
    dispatchedEvents.length = 0
    assert.equal(isPdfFindBlocked(), true)
    const { ev, wasPrevented } = makeKeyEvent({ ctrlKey: true, key: "f" })
    assert.equal(handlePdfJsFindKeyDown(ev), false)
    assert.equal(wasPrevented(), false)
    assert.equal(dispatchedEvents.length, 0)
  } finally {
    state.conflictsModalOpen.value = false
  }

  // PdfView occlusion (e.g. companion drawer open) also blocks pdf-find
  state.setCompanionDrawerMode(true)
  state.setCompanionOpen(true)
  try {
    assert.equal(isPdfFindBlocked(), true)
  } finally {
    state.setCompanionOpen(false)
    state.setCompanionDrawerMode(false)
  }
})

test("Delete and Backspace in Trash collection do not call items.trash, mutate trashedAt, or show toast", () => {
  resetAllOverlayAndLibraryState()
  const requests: Array<{ method: string; params: unknown }> = []
  const transport = new MockTransport()
  transport.onRequest = (req) => {
    requests.push({ method: req.method, params: req.params })
    transport.respond(req.id, { ok: true })
  }
  setBridgeTransport(transport)

  try {
    const originalTrashedAt = 1700000000000
    itemsSignal.value = [makeItem({ key: "TRASH001", trashedAt: originalTrashedAt })]
    state.selectedCollectionKey.value = "trash"
    state.selectedItemKeys.value = ["TRASH001"]

    for (const key of ["Delete", "Backspace"]) {
      const { ev, wasPrevented } = makeKeyEvent({ key })
      onKeyDown(ev)
      assert.equal(wasPrevented(), false, `${key} in Trash must not be handled as move-to-trash`)
      assert.equal(itemsSignal.value[0]!.trashedAt, originalTrashedAt)
      assert.equal(requests.length, 0)
      assert.equal(editState.editToast.value, null)
    }
  } finally {
    setBridgeTransport(null)
    resetAllOverlayAndLibraryState()
  }
})

test("trashItems is a no-op for already-trashed items and only trashes active items in mixed selections", async () => {
  resetAllOverlayAndLibraryState()
  const requests: Array<{ method: string; params: unknown }> = []
  const transport = new MockTransport()
  transport.onRequest = (req) => {
    requests.push({ method: req.method, params: req.params })
    transport.respond(req.id, { ok: true })
  }
  setBridgeTransport(transport)

  try {
    const originalTrashedAt = 1700000000000
    itemsSignal.value = [
      makeItem({ key: "ACTIVE01", trashedAt: null }),
      makeItem({ key: "TRASH001", trashedAt: originalTrashedAt }),
      makeItem({ key: "TRASH002", trashedAt: originalTrashedAt + 500 }),
    ]
    state.selectedItemKeys.value = ["TRASH001", "TRASH002"]

    // All already-trashed -> safe no-op
    await editState.trashItems(["TRASH001", "TRASH002"])
    assert.equal(requests.length, 0, "items.trash must not be called when all items are already trashed")
    assert.equal(itemsSignal.value.find((i) => i.key === "TRASH001")?.trashedAt, originalTrashedAt)
    assert.equal(itemsSignal.value.find((i) => i.key === "TRASH002")?.trashedAt, originalTrashedAt + 500)
    assert.deepEqual(state.selectedItemKeys.value, ["TRASH001", "TRASH002"])
    assert.equal(editState.editToast.value, null)

    // Mix of active and trashed -> only active item is trashed
    await editState.trashItems(["ACTIVE01", "TRASH001"])
    assert.equal(requests.length, 1)
    assert.equal(requests[0]!.method, "items.trash")
    assert.deepEqual(requests[0]!.params, { itemKeys: ["ACTIVE01"] })
    assert.notEqual(itemsSignal.value.find((i) => i.key === "ACTIVE01")?.trashedAt, null)
    assert.equal(itemsSignal.value.find((i) => i.key === "TRASH001")?.trashedAt, originalTrashedAt)
    assert.ok(editState.editToast.value?.message.includes("1"), `Expected toast for 1 item, got: ${editState.editToast.value?.message}`)
  } finally {
    setBridgeTransport(null)
    resetAllOverlayAndLibraryState()
  }
})

test("Delete and Backspace trash focused deskActiveKey when no multi-selection is active inside a non-header grid paper cell", async () => {
  resetAllOverlayAndLibraryState()
  const requests: Array<{ method: string; params: unknown }> = []
  const transport = new MockTransport()
  transport.onRequest = (req) => {
    requests.push({ method: req.method, params: req.params })
    transport.respond(req.id, { ok: true })
  }
  setBridgeTransport(transport)

  const makeGridTarget = (selectors: string[]) => ({
    tagName: "BUTTON",
    isContentEditable: false,
    closest(sel: string) {
      return selectors.includes(sel) ? this : null
    },
  })

  try {
    itemsSignal.value = [
      makeItem({ key: "PAPER001", trashedAt: null }),
      makeItem({ key: "PAPER002", trashedAt: null }),
    ]
    state.deskOrderedKeys.value = ["PAPER001", "PAPER002"]
    state.selectedItemKeys.value = []
    state.deskActiveKey.value = "PAPER001"

    // 1. Focus outside [role="grid"] -> ignored
    {
      const { ev, wasPrevented } = makeKeyEvent({ key: "Delete", target: makeGridTarget([]) })
      onKeyDown(ev)
      assert.equal(wasPrevented(), false)
      assert.equal(requests.length, 0)
    }

    // 2. Focus on group header ([role="rowheader"]) -> ignored
    {
      const { ev, wasPrevented } = makeKeyEvent({
        key: "Delete",
        target: makeGridTarget(['[role="grid"]', '[role="rowheader"]']),
      })
      onKeyDown(ev)
      assert.equal(wasPrevented(), false)
      assert.equal(requests.length, 0)
    }

    // 3. Focus in an input -> ignored
    {
      const { ev, wasPrevented } = makeKeyEvent({
        key: "Backspace",
        target: {
          tagName: "INPUT",
          isContentEditable: false,
          closest: () => ({}),
        },
      })
      onKeyDown(ev)
      assert.equal(wasPrevented(), false)
      assert.equal(requests.length, 0)
    }

    // 4. Blocking modal open -> ignored
    state.settingsOpen.value = true
    {
      const { ev, wasPrevented } = makeKeyEvent({
        key: "Delete",
        target: makeGridTarget(['[role="grid"]', "[data-paper-key]"]),
      })
      onKeyDown(ev)
      assert.equal(wasPrevented(), false)
      assert.equal(requests.length, 0)
    }
    state.settingsOpen.value = false

    // 5. Non-header paper cell inside [role="grid"] with Delete -> trashes focused paper & shows undo toast
    {
      const { ev, wasPrevented } = makeKeyEvent({
        key: "Delete",
        target: makeGridTarget(['[role="grid"]', "[data-paper-key]"]),
      })
      onKeyDown(ev)
      assert.equal(wasPrevented(), true)
      await new Promise((resolve) => setTimeout(resolve, 0))
      assert.equal(requests.length, 1)
      assert.equal(requests[0]!.method, "items.trash")
      assert.deepEqual(requests[0]!.params, { itemKeys: ["PAPER001"] })
      assert.notEqual(itemsSignal.value.find((i) => i.key === "PAPER001")?.trashedAt, null)
      assert.ok(editState.editToast.value?.undo, "Expected undo toast after trashing focused paper")
    }

    // 6. Non-header paper cell inside [role="grid"] with Backspace -> trashes PAPER002
    state.deskActiveKey.value = "PAPER002"
    {
      const { ev, wasPrevented } = makeKeyEvent({
        key: "Backspace",
        target: makeGridTarget(['[role="grid"]', "[data-paper-key]"]),
      })
      onKeyDown(ev)
      assert.equal(wasPrevented(), true)
      await new Promise((resolve) => setTimeout(resolve, 0))
      assert.equal(requests.length, 2)
      assert.deepEqual(requests[1]!.params, { itemKeys: ["PAPER002"] })
    }

    // 7. In Trash collection -> never re-trashes even on grid paper cell
    state.selectedCollectionKey.value = "trash"
    state.deskActiveKey.value = "PAPER001"
    {
      const { ev, wasPrevented } = makeKeyEvent({
        key: "Delete",
        target: makeGridTarget(['[role="grid"]', "[data-paper-key]"]),
      })
      onKeyDown(ev)
      assert.equal(wasPrevented(), false)
      assert.equal(requests.length, 2)
    }
  } finally {
    setBridgeTransport(null)
    resetAllOverlayAndLibraryState()
  }
})
