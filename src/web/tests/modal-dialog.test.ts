import assert from "node:assert/strict"
import test from "node:test"
import {
  createModalStackManager,
  getFocusableElements,
  type ModalDocumentLike,
  type ModalElementLike,
  type ModalWindowLike,
} from "../src/components/modal-focus"

class FakeElement implements ModalElementLike {
  readonly tagName: string
  readonly id: string
  tabIndex?: number
  disabled?: boolean
  inert?: boolean
  isConnected = true
  parentElement: FakeElement | null = null
  children: FakeElement[] = []
  style: { display?: string; visibility?: string } = {}
  attrs = new Map<string, string>()
  focusCount = 0
  private readonly doc: FakeDocument

  constructor(doc: FakeDocument, tagName: string, id: string, opts?: { tabIndex?: number; disabled?: boolean; inert?: boolean }) {
    this.doc = doc
    this.tagName = tagName.toLowerCase()
    this.id = id
    if (opts?.tabIndex !== undefined) this.tabIndex = opts.tabIndex
    if (opts?.disabled !== undefined) {
      this.disabled = opts.disabled
      if (opts.disabled) this.attrs.set("disabled", "")
    }
    if (opts?.inert !== undefined) {
      this.inert = opts.inert
      if (opts.inert) this.attrs.set("inert", "")
    }
  }

  appendChild(child: FakeElement): FakeElement {
    child.parentElement = this
    this.children.push(child)
    return child
  }

  focus(): void {
    this.focusCount += 1
    this.doc.activeElement = this
  }

  contains(node: unknown): boolean {
    if (node === this) return true
    for (const child of this.children) {
      if (child.contains(node)) return true
    }
    return false
  }

  getAttribute(name: string): string | null {
    return this.attrs.get(name) ?? null
  }

  hasAttribute(name: string): boolean {
    return this.attrs.has(name)
  }

  setAttribute(name: string, value: string): void {
    this.attrs.set(name, value)
    if (name === "inert") this.inert = true
    if (name === "disabled") this.disabled = true
  }

  removeAttribute(name: string): void {
    this.attrs.delete(name)
    if (name === "inert") this.inert = false
    if (name === "disabled") this.disabled = false
  }

  closest(selector: string): FakeElement | null {
    const parts = selector.split(",").map((s) => s.trim())
    let cur: FakeElement | null = this
    while (cur) {
      for (const part of parts) {
        if (part === "[hidden]" && cur.hasAttribute("hidden")) return cur
        if (part === "[inert]" && (cur.inert === true || cur.hasAttribute("inert"))) return cur
        if (part === "fieldset[disabled]" && cur.tagName === "fieldset" && (cur.disabled || cur.hasAttribute("disabled"))) return cur
        if (part === "legend" && cur.tagName === "legend") return cur
      }
      cur = cur.parentElement
    }
    return null
  }

  querySelectorAll(_selector: string): FakeElement[] {
    const out: FakeElement[] = []
    const walk = (el: FakeElement) => {
      for (const child of el.children) {
        const isCandidate =
          child.tagName === "button" ||
          child.tagName === "input" ||
          child.tagName === "select" ||
          child.tagName === "textarea" ||
          (child.tagName === "a" && child.hasAttribute("href")) ||
          child.hasAttribute("tabindex")
        if (isCandidate) out.push(child)
        walk(child)
      }
    }
    walk(this)
    return out
  }
}

class FakeDocument implements ModalDocumentLike {
  activeElement: FakeElement | null = null
  defaultView = null
}

class FakeWindow implements ModalWindowLike {
  private listeners: Array<(event: KeyboardEvent) => void> = []

  addEventListener(_type: "keydown", listener: (event: KeyboardEvent) => void): void {
    this.listeners.push(listener)
  }

  removeEventListener(_type: "keydown", listener: (event: KeyboardEvent) => void): void {
    this.listeners = this.listeners.filter((item) => item !== listener)
  }

  dispatchKeyDown(init: { key: string; shiftKey?: boolean; isComposing?: boolean }) {
    let defaultPrevented = false
    let propagationStopped = false
    const event = {
      key: init.key,
      shiftKey: Boolean(init.shiftKey),
      isComposing: Boolean(init.isComposing),
      preventDefault() {
        defaultPrevented = true
      },
      stopPropagation() {
        propagationStopped = true
      },
      get defaultPrevented() {
        return defaultPrevented
      },
    } as unknown as KeyboardEvent
    for (const listener of [...this.listeners]) {
      listener(event)
    }
    return { defaultPrevented, propagationStopped }
  }

  get listenerCount(): number {
    return this.listeners.length
  }
}

function createHarness() {
  const doc = new FakeDocument()
  const win = new FakeWindow()
  const rootContainer = new FakeElement(doc, "div", "theme-root")
  const appEl = rootContainer.appendChild(new FakeElement(doc, "div", "app"))
  const triggerBtn = appEl.appendChild(new FakeElement(doc, "button", "trigger"))
  const preexistingInert = rootContainer.appendChild(new FakeElement(doc, "div", "pre-inert", { inert: true }))
  const manager = createModalStackManager(doc, win)
  return { doc, win, rootContainer, appEl, triggerBtn, preexistingInert, manager }
}

test("ModalDialog focus trap wraps Tab and Shift+Tab within visible, enabled controls", () => {
  const { doc, win, rootContainer, triggerBtn, manager } = createHarness()
  triggerBtn.focus()

  const backdrop = rootContainer.appendChild(new FakeElement(doc, "div", "backdrop"))
  const dialog = backdrop.appendChild(new FakeElement(doc, "div", "dialog", { tabIndex: -1 }))
  const firstBtn = dialog.appendChild(new FakeElement(doc, "button", "first"))
  const disabledBtn = dialog.appendChild(new FakeElement(doc, "button", "disabled", { disabled: true }))
  const hiddenInput = dialog.appendChild(new FakeElement(doc, "input", "hidden"))
  hiddenInput.style.display = "none"
  const negativeTab = dialog.appendChild(new FakeElement(doc, "div", "neg"))
  negativeTab.setAttribute("tabindex", "-1")
  const lastBtn = dialog.appendChild(new FakeElement(doc, "button", "last"))

  const focusables = getFocusableElements(dialog, doc)
  assert.deepEqual(
    focusables.map((el) => (el as FakeElement).id),
    ["first", "last"],
  )
  assert.equal(disabledBtn.disabled, true)

  const handle = manager.register({
    rootEl: backdrop,
    dialogEl: dialog,
    onClose: () => {},
  })

  // Falls back to first focusable descendant when no initialFocusEl is provided.
  assert.equal(doc.activeElement, firstBtn)

  // Shift+Tab on first wraps to last.
  const shiftTabFirst = win.dispatchKeyDown({ key: "Tab", shiftKey: true })
  assert.equal(shiftTabFirst.defaultPrevented, true)
  assert.equal(doc.activeElement, lastBtn)

  // Tab on last wraps to first.
  const tabLast = win.dispatchKeyDown({ key: "Tab" })
  assert.equal(tabLast.defaultPrevented, true)
  assert.equal(doc.activeElement, firstBtn)

  // Focus escaping outside dialog snaps back in on Tab.
  doc.activeElement = triggerBtn
  const tabOutside = win.dispatchKeyDown({ key: "Tab" })
  assert.equal(tabOutside.defaultPrevented, true)
  assert.equal(doc.activeElement, firstBtn)

  handle.unregister()
})

test("ModalDialog places initial focus via initialFocusEl or falls back to dialog container", () => {
  const { doc, rootContainer, triggerBtn, manager } = createHarness()
  triggerBtn.focus()

  // Case 1: explicit initialFocusEl
  const backdrop1 = rootContainer.appendChild(new FakeElement(doc, "div", "backdrop1"))
  const dialog1 = backdrop1.appendChild(new FakeElement(doc, "div", "dialog1", { tabIndex: -1 }))
  dialog1.appendChild(new FakeElement(doc, "button", "close"))
  const input1 = dialog1.appendChild(new FakeElement(doc, "input", "primary-input"))

  const h1 = manager.register({
    rootEl: backdrop1,
    dialogEl: dialog1,
    initialFocusEl: input1,
    onClose: () => {},
  })
  assert.equal(doc.activeElement, input1)
  h1.unregister()

  // Case 2: empty dialog falls back to dialog container itself
  const backdrop2 = rootContainer.appendChild(new FakeElement(doc, "div", "backdrop2"))
  const dialog2 = backdrop2.appendChild(new FakeElement(doc, "div", "dialog2", { tabIndex: -1 }))
  const h2 = manager.register({
    rootEl: backdrop2,
    dialogEl: dialog2,
    onClose: () => {},
  })
  assert.equal(doc.activeElement, dialog2)
  h2.unregister()
})

test("ModalDialog captures and restores activeElement on close when connected", () => {
  const { doc, rootContainer, triggerBtn, manager } = createHarness()
  triggerBtn.focus()

  const backdrop = rootContainer.appendChild(new FakeElement(doc, "div", "backdrop"))
  const dialog = backdrop.appendChild(new FakeElement(doc, "div", "dialog", { tabIndex: -1 }))
  const input = dialog.appendChild(new FakeElement(doc, "input", "input"))

  const handle = manager.register({
    rootEl: backdrop,
    dialogEl: dialog,
    initialFocusEl: input,
    onClose: () => {},
  })
  assert.equal(doc.activeElement, input)

  handle.unregister()
  assert.equal(doc.activeElement, triggerBtn)

  // Disconnected trigger should not be focused on close.
  const detachedBtn = new FakeElement(doc, "button", "detached")
  detachedBtn.focus()
  const handle2 = manager.register({
    rootEl: backdrop,
    dialogEl: dialog,
    initialFocusEl: input,
    onClose: () => {},
  })
  detachedBtn.isConnected = false
  const beforeCount = detachedBtn.focusCount
  handle2.unregister()
  assert.equal(detachedBtn.focusCount, beforeCount)
})

test("ModalDialog toggles inert on background siblings and preserves pre-existing inert", () => {
  const { doc, rootContainer, appEl, preexistingInert, triggerBtn, manager } = createHarness()
  triggerBtn.focus()

  const backdrop = rootContainer.appendChild(new FakeElement(doc, "div", "backdrop"))
  const dialog = backdrop.appendChild(new FakeElement(doc, "div", "dialog", { tabIndex: -1 }))
  dialog.appendChild(new FakeElement(doc, "button", "ok"))

  assert.equal(appEl.inert, undefined)
  assert.equal(appEl.hasAttribute("inert"), false)
  assert.equal(preexistingInert.inert, true)

  const handle = manager.register({
    rootEl: backdrop,
    dialogEl: dialog,
    onClose: () => {},
  })

  assert.equal(appEl.inert, true)
  assert.equal(appEl.hasAttribute("inert"), true)
  assert.equal(backdrop.inert, undefined)
  assert.equal(preexistingInert.inert, true)

  handle.unregister()

  assert.equal(appEl.inert, false)
  assert.equal(appEl.hasAttribute("inert"), false)
  // Pre-existing inert element stays inert!
  assert.equal(preexistingInert.inert, true)
  assert.equal(preexistingInert.hasAttribute("inert"), true)
  assert.equal(manager.getManagedInertCount(), 0)
})

test("ModalDialog respects dismissDisabled for Escape and backdrop mousedown", () => {
  const { doc, win, rootContainer, manager } = createHarness()
  const backdrop = rootContainer.appendChild(new FakeElement(doc, "div", "backdrop"))
  const dialog = backdrop.appendChild(new FakeElement(doc, "div", "dialog", { tabIndex: -1 }))
  dialog.appendChild(new FakeElement(doc, "button", "submit"))

  let closedCount = 0
  const handle = manager.register({
    rootEl: backdrop,
    dialogEl: dialog,
    dismissDisabled: true,
    onClose: () => {
      closedCount += 1
    },
  })

  const escBlocked = win.dispatchKeyDown({ key: "Escape" })
  assert.equal(escBlocked.defaultPrevented, true)
  assert.equal(escBlocked.propagationStopped, true)
  assert.equal(closedCount, 0)

  handle.handleBackdropMouseDown({ target: backdrop, currentTarget: backdrop })
  assert.equal(closedCount, 0)

  // Once dismissDisabled becomes false, both Escape and backdrop click dismiss.
  handle.update({ dismissDisabled: false })
  handle.handleBackdropMouseDown({ target: dialog, currentTarget: backdrop })
  assert.equal(closedCount, 0)

  handle.handleBackdropMouseDown({ target: backdrop, currentTarget: backdrop })
  assert.equal(closedCount, 1)

  win.dispatchKeyDown({ key: "Escape" })
  assert.equal(closedCount, 2)

  // Non-Escape/Tab keys and IME composition pass through untouched.
  const arrow = win.dispatchKeyDown({ key: "ArrowDown" })
  assert.equal(arrow.defaultPrevented, false)
  const composingEsc = win.dispatchKeyDown({ key: "Escape", isComposing: true })
  assert.equal(composingEsc.defaultPrevented, false)
  assert.equal(closedCount, 2)

  handle.unregister()
  assert.equal(win.listenerCount, 0)
})

test("ModalDialog LIFO stack routes Escape and Tab only to topmost modal and handles stacked inert", () => {
  const { doc, win, rootContainer, appEl, triggerBtn, manager } = createHarness()
  triggerBtn.focus()

  const backdrop1 = rootContainer.appendChild(new FakeElement(doc, "div", "backdrop1"))
  const dialog1 = backdrop1.appendChild(new FakeElement(doc, "div", "dialog1", { tabIndex: -1 }))
  const btn1A = dialog1.appendChild(new FakeElement(doc, "button", "m1-a"))
  const btn1B = dialog1.appendChild(new FakeElement(doc, "button", "m1-b"))

  let close1 = 0
  const h1 = manager.register({
    rootEl: backdrop1,
    dialogEl: dialog1,
    onClose: () => {
      close1 += 1
    },
  })
  assert.equal(doc.activeElement, btn1A)
  btn1B.focus()

  const backdrop2 = rootContainer.appendChild(new FakeElement(doc, "div", "backdrop2"))
  const dialog2 = backdrop2.appendChild(new FakeElement(doc, "div", "dialog2", { tabIndex: -1 }))
  const btn2A = dialog2.appendChild(new FakeElement(doc, "button", "m2-a"))
  const btn2B = dialog2.appendChild(new FakeElement(doc, "button", "m2-b"))

  let close2 = 0
  const h2 = manager.register({
    rootEl: backdrop2,
    dialogEl: dialog2,
    onClose: () => {
      close2 += 1
    },
  })

  // Modal 2 is topmost: app and modal 1 are inert, modal 2 is active.
  assert.equal(h1.isTopmost(), false)
  assert.equal(h2.isTopmost(), true)
  assert.equal(appEl.inert, true)
  assert.equal(backdrop1.inert, true)
  assert.equal(backdrop2.inert, undefined)
  assert.equal(doc.activeElement, btn2A)

  // Tab wraps strictly inside modal 2.
  win.dispatchKeyDown({ key: "Tab", shiftKey: true })
  assert.equal(doc.activeElement, btn2B)

  // Escape routes only to modal 2.
  win.dispatchKeyDown({ key: "Escape" })
  assert.equal(close2, 1)
  assert.equal(close1, 0)

  // Closing modal 2 un-inerts modal 1 and restores focus to btn1B inside modal 1.
  h2.unregister()
  assert.equal(h1.isTopmost(), true)
  assert.equal(backdrop1.inert, false)
  assert.equal(appEl.inert, true)
  assert.equal(doc.activeElement, btn1B)

  // Closing modal 1 un-inerts app and restores focus to triggerBtn.
  h1.unregister()
  assert.equal(appEl.inert, false)
  assert.equal(doc.activeElement, triggerBtn)
})

test("ModalDialog handoff transfers original trigger when lower modal unmounts under a new modal", () => {
  const { doc, rootContainer, triggerBtn, manager } = createHarness()
  triggerBtn.focus()

  const paletteBackdrop = rootContainer.appendChild(new FakeElement(doc, "div", "palette-backdrop"))
  const paletteDialog = paletteBackdrop.appendChild(new FakeElement(doc, "div", "palette-dialog", { tabIndex: -1 }))
  const paletteInput = paletteDialog.appendChild(new FakeElement(doc, "input", "palette-input"))

  const hPalette = manager.register({
    rootEl: paletteBackdrop,
    dialogEl: paletteDialog,
    initialFocusEl: paletteInput,
    onClose: () => {},
  })
  assert.equal(doc.activeElement, paletteInput)

  // AddItemModal mounts before CommandPalette unmounts (simulating tree order in app.tsx).
  const addBackdrop = rootContainer.appendChild(new FakeElement(doc, "div", "add-backdrop"))
  const addDialog = addBackdrop.appendChild(new FakeElement(doc, "div", "add-dialog", { tabIndex: -1 }))
  const addInput = addDialog.appendChild(new FakeElement(doc, "input", "add-input"))

  const hAdd = manager.register({
    rootEl: addBackdrop,
    dialogEl: addDialog,
    initialFocusEl: addInput,
    onClose: () => {},
  })
  assert.equal(doc.activeElement, addInput)

  // CommandPalette unmounts: must NOT steal focus from AddItemModal.
  hPalette.unregister()
  assert.equal(doc.activeElement, addInput)

  // When AddItemModal closes, focus returns to the original triggerBtn in .app.
  hAdd.unregister()
  assert.equal(doc.activeElement, triggerBtn)
})

test("SlideOverDrawer traps focus, marks workspace sibling inert, dismisses on Escape/backdrop only, and supports nested EditItemModal", () => {
  const { doc, win, rootContainer, appEl, manager } = createHarness()

  // Simulate Browse workspace (.desk-workspace) inside .app with .desk-main-col and a trigger button.
  const workspace = appEl.appendChild(new FakeElement(doc, "div", "desk-workspace"))
  const mainCol = workspace.appendChild(new FakeElement(doc, "div", "desk-main-col"))
  const inspectorToggle = mainCol.appendChild(new FakeElement(doc, "button", "toggle-inspector"))
  inspectorToggle.focus()

  // Open SlideOverDrawer inside .desk-workspace (one root backdrop wrapping the dialog panel).
  const drawerBackdrop = workspace.appendChild(new FakeElement(doc, "div", "desk-drawer-backdrop"))
  const drawerPanel = drawerBackdrop.appendChild(new FakeElement(doc, "aside", "desk-inspector-drawer", { tabIndex: -1 }))
  const openStudioBtn = drawerPanel.appendChild(new FakeElement(doc, "button", "open-studio"))
  const editPaperBtn = drawerPanel.appendChild(new FakeElement(doc, "button", "edit-paper"))

  let drawerCloseCount = 0
  const hDrawer = manager.register({
    rootEl: drawerBackdrop,
    dialogEl: drawerPanel,
    onClose: () => {
      drawerCloseCount += 1
    },
  })

  // Focus moves inside drawer; sibling .desk-main-col becomes inert.
  assert.equal(doc.activeElement, openStudioBtn)
  assert.equal(mainCol.inert, true)
  assert.equal(drawerBackdrop.inert, undefined)

  // Tab and Shift+Tab wrap inside the drawer.
  win.dispatchKeyDown({ key: "Tab", shiftKey: true })
  assert.equal(doc.activeElement, editPaperBtn)
  win.dispatchKeyDown({ key: "Tab" })
  assert.equal(doc.activeElement, openStudioBtn)

  // Clicking inside the drawer panel does NOT dismiss it; clicking backdrop does.
  hDrawer.handleBackdropMouseDown({ target: editPaperBtn, currentTarget: drawerBackdrop })
  assert.equal(drawerCloseCount, 0)
  hDrawer.handleBackdropMouseDown({ target: drawerBackdrop, currentTarget: drawerBackdrop })
  assert.equal(drawerCloseCount, 1)

  // Focus editPaperBtn inside the drawer and open a nested EditItemModal at rootContainer level.
  editPaperBtn.focus()
  const editBackdrop = rootContainer.appendChild(new FakeElement(doc, "div", "edit-modal-backdrop"))
  const editDialog = editBackdrop.appendChild(new FakeElement(doc, "div", "edit-modal-dialog", { tabIndex: -1 }))
  const titleInput = editDialog.appendChild(new FakeElement(doc, "input", "edit-title"))
  const saveBtn = editDialog.appendChild(new FakeElement(doc, "button", "edit-save"))

  let editCloseCount = 0
  const hEdit = manager.register({
    rootEl: editBackdrop,
    dialogEl: editDialog,
    initialFocusEl: titleInput,
    onClose: () => {
      editCloseCount += 1
    },
  })

  // EditItemModal is topmost: .app is inert, Tab/Escape stay inside EditItemModal.
  assert.equal(hEdit.isTopmost(), true)
  assert.equal(hDrawer.isTopmost(), false)
  assert.equal(appEl.inert, true)
  assert.equal(doc.activeElement, titleInput)

  win.dispatchKeyDown({ key: "Tab", shiftKey: true })
  assert.equal(doc.activeElement, saveBtn)

  win.dispatchKeyDown({ key: "Escape" })
  assert.equal(editCloseCount, 1)
  assert.equal(drawerCloseCount, 1)

  // Closing EditItemModal un-inerts .app, re-inerts .desk-main-col, and restores focus to editPaperBtn inside the drawer.
  hEdit.unregister()
  assert.equal(hDrawer.isTopmost(), true)
  assert.equal(appEl.inert, false)
  assert.equal(mainCol.inert, true)
  assert.equal(doc.activeElement, editPaperBtn)

  // Escape now closes the drawer and restores focus to the inspector toggle trigger.
  win.dispatchKeyDown({ key: "Escape" })
  assert.equal(drawerCloseCount, 2)
  hDrawer.unregister()
  assert.equal(mainCol.inert, false)
  assert.equal(doc.activeElement, inspectorToggle)
  assert.equal(manager.getStackSize(), 0)
})
