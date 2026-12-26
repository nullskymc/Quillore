export interface ModalElementLike {
  tabIndex?: number
  disabled?: boolean
  inert?: boolean
  isConnected?: boolean
  parentElement: ModalElementLike | null
  children?: ArrayLike<ModalElementLike>
  style?: { display?: string; visibility?: string }
  focus: (options?: FocusOptions) => void
  contains: (node: unknown) => boolean
  querySelectorAll: (selector: string) => ArrayLike<ModalElementLike>
  getAttribute: (name: string) => string | null
  hasAttribute: (name: string) => boolean
  setAttribute: (name: string, value: string) => void
  removeAttribute: (name: string) => void
  closest?: (selector: string) => ModalElementLike | null
  getClientRects?: () => ArrayLike<unknown>
}

export interface ModalDocumentLike {
  activeElement: ModalElementLike | null
  defaultView?: {
    getComputedStyle?: (el: ModalElementLike) => { display?: string; visibility?: string }
  } | null
}

export interface ModalWindowLike {
  addEventListener: (type: "keydown", listener: (event: KeyboardEvent) => void, capture?: boolean) => void
  removeEventListener: (type: "keydown", listener: (event: KeyboardEvent) => void, capture?: boolean) => void
}

export type OverlayKind = "modal" | "drawer" | "popover" | "menu"

export interface ModalRegistration {
  kind?: OverlayKind
  rootEl: ModalElementLike
  dialogEl: ModalElementLike
  initialFocusEl?: ModalElementLike | null
  onClose: () => void
  dismissDisabled?: boolean
  trapFocus?: boolean
  inertSiblings?: boolean
  autoFocus?: boolean
  restoreFocusOnUnregister?: boolean
}

export interface ModalHandle {
  update: (patch: Partial<Pick<ModalRegistration, "onClose" | "dismissDisabled" | "initialFocusEl">>) => void
  isTopmost: () => boolean
  handleBackdropMouseDown: (event: { target: unknown; currentTarget: unknown }) => void
  unregister: () => void
}

interface ModalStackEntry {
  id: number
  kind: OverlayKind
  rootEl: ModalElementLike
  dialogEl: ModalElementLike
  initialFocusEl: ModalElementLike | null
  onClose: () => void
  dismissDisabled: boolean
  trapFocus: boolean
  inertSiblings: boolean
  autoFocus: boolean
  restoreFocusOnUnregister: boolean
  previousFocus: ModalElementLike | null
}

const FOCUSABLE_SELECTOR = [
  "a[href]",
  "area[href]",
  "button:not([disabled])",
  "input:not([disabled]):not([type='hidden'])",
  "select:not([disabled])",
  "textarea:not([disabled])",
  "iframe",
  "object",
  "embed",
  "[contenteditable]:not([contenteditable='false'])",
  "[tabindex]",
].join(",")

function isHiddenOrDisabled(el: ModalElementLike, doc?: ModalDocumentLike | null): boolean {
  if (el.disabled === true || el.hasAttribute("disabled")) return true
  if (el.inert === true || el.hasAttribute("inert")) return true
  if (el.hasAttribute("hidden")) return true
  if (el.closest?.("[hidden],[inert],fieldset[disabled]")) {
    // Allow controls inside the first <legend> of a disabled fieldset per HTML spec.
    const disabledFieldset = el.closest("fieldset[disabled]")
    if (!disabledFieldset) return true
    const legend = el.closest("legend")
    if (!legend || disabledFieldset.children?.[0] !== legend) return true
  }

  const rawTabIndex = el.getAttribute("tabindex")
  if (rawTabIndex !== null) {
    const parsed = Number.parseInt(rawTabIndex, 10)
    if (Number.isNaN(parsed) || parsed < 0) return true
  } else if (typeof el.tabIndex === "number" && el.tabIndex < 0) {
    return true
  }

  if (el.style?.display === "none" || el.style?.visibility === "hidden" || el.style?.visibility === "collapse") {
    return true
  }

  const getComputed =
    doc?.defaultView?.getComputedStyle ??
    (typeof globalThis.getComputedStyle === "function"
      ? (node: ModalElementLike) => globalThis.getComputedStyle(node as unknown as Element)
      : null)
  if (getComputed) {
    const computed = getComputed(el)
    if (computed.display === "none" || computed.visibility === "hidden" || computed.visibility === "collapse") {
      return true
    }
  }

  // In real browsers, elements inside a display:none ancestor have no client rects.
  if (typeof el.getClientRects === "function" && el.getClientRects().length === 0) {
    return true
  }

  return false
}

export function getFocusableElements(
  container: ModalElementLike,
  doc?: ModalDocumentLike | null,
): ModalElementLike[] {
  const candidates = Array.from(container.querySelectorAll(FOCUSABLE_SELECTOR))
  const result: ModalElementLike[] = []
  for (const candidate of candidates) {
    if (!isHiddenOrDisabled(candidate, doc)) {
      result.push(candidate)
    }
  }
  return result
}

export function canFocusElement(el: ModalElementLike | null | undefined, dialogEl: ModalElementLike, doc?: ModalDocumentLike | null): el is ModalElementLike {
  if (!el || typeof el.focus !== "function") return false
  if (el.isConnected === false) return false
  if (el !== dialogEl && !dialogEl.contains(el)) return false
  if (el.disabled === true || el.hasAttribute("disabled")) return false
  if (el.inert === true || el.hasAttribute("inert")) return false
  if (el.hasAttribute("hidden")) return false
  if (el.style?.display === "none" || el.style?.visibility === "hidden") return false
  if (typeof el.getClientRects === "function" && el.getClientRects().length === 0) return false
  const getComputed =
    doc?.defaultView?.getComputedStyle ??
    (typeof globalThis.getComputedStyle === "function"
      ? (node: ModalElementLike) => globalThis.getComputedStyle(node as unknown as Element)
      : null)
  if (getComputed) {
    const computed = getComputed(el)
    if (computed.display === "none" || computed.visibility === "hidden") return false
  }
  return true
}

function setInert(el: ModalElementLike, value: boolean): void {
  el.inert = value
  if (value) {
    el.setAttribute("inert", "")
  } else {
    el.removeAttribute("inert")
  }
}

function isInertExempt(el: ModalElementLike): boolean {
  return (
    el.hasAttribute("data-inert-exempt") ||
    el.hasAttribute("data-toast-layer") ||
    el.hasAttribute("data-live-announcer")
  )
}

export function createModalStackManager(doc: ModalDocumentLike | null, win: ModalWindowLike | null) {
  let nextId = 1
  const stack: ModalStackEntry[] = []
  const managedInert = new Set<ModalElementLike>()
  let listening = false

  function findTopBlockingIndex(): number {
    for (let i = stack.length - 1; i >= 0; i -= 1) {
      if (stack[i].inertSiblings) {
        return i
      }
    }
    return -1
  }

  function syncInertState(): void {
    const blockingIndex = findTopBlockingIndex()
    if (blockingIndex < 0) {
      for (const el of managedInert) {
        setInert(el, false)
      }
      managedInert.clear()
      return
    }

    const blockingEntry = stack[blockingIndex]
    const parent = blockingEntry.rootEl.parentElement
    const activeAboveRoots: ModalElementLike[] = []
    for (let i = blockingIndex; i < stack.length; i += 1) {
      activeAboveRoots.push(stack[i].rootEl)
    }

    const desired = new Set<ModalElementLike>()
    if (parent && parent.children) {
      for (let i = 0; i < parent.children.length; i += 1) {
        const sibling = parent.children[i]
        if (!sibling) continue
        if (isInertExempt(sibling)) continue
        let keepsInteractive = false
        for (const activeRoot of activeAboveRoots) {
          if (sibling === activeRoot || sibling.contains(activeRoot)) {
            keepsInteractive = true
            break
          }
        }
        if (!keepsInteractive) {
          desired.add(sibling)
        }
      }
    }

    for (const el of Array.from(managedInert)) {
      if (!desired.has(el)) {
        setInert(el, false)
        managedInert.delete(el)
      }
    }

    for (const sibling of desired) {
      if (!managedInert.has(sibling) && sibling.inert !== true && !sibling.hasAttribute("inert")) {
        setInert(sibling, true)
        managedInert.add(sibling)
      }
    }
  }

  function focusInitial(entry: ModalStackEntry): void {
    if (canFocusElement(entry.initialFocusEl, entry.dialogEl, doc)) {
      entry.initialFocusEl.focus()
      return
    }
    const focusables = getFocusableElements(entry.dialogEl, doc)
    if (focusables.length > 0) {
      focusables[0].focus()
      return
    }
    entry.dialogEl.focus()
  }

  function handleKeyDown(event: KeyboardEvent): void {
    if (stack.length === 0) return
    if (event.isComposing) return
    const top = stack[stack.length - 1]

    // Popovers handle Escape and Tab in bubble phase so inner controls (e.g. search inputs)
    // can consume Escape first while preventing underlying drawers/modals from intercepting keys.
    if (top.kind === "popover") {
      return
    }

    if (top.kind === "menu") {
      if (event.key === "Escape") {
        const target = event.target as unknown
        if (target && top.rootEl.contains(target)) {
          // Let menu / submenu onKeyDown handle submenu-first dismissal or root dismissal.
          return
        }
        event.preventDefault()
        event.stopPropagation()
        if (!top.dismissDisabled) {
          top.onClose()
        }
      }
      return
    }

    if (event.key === "Escape") {
      event.preventDefault()
      event.stopPropagation()
      if (!top.dismissDisabled) {
        top.onClose()
      }
      return
    }

    if (event.key === "Tab" && top.trapFocus) {
      const focusables = getFocusableElements(top.dialogEl, doc)
      if (focusables.length === 0) {
        event.preventDefault()
        top.dialogEl.focus()
        return
      }

      const first = focusables[0]
      const last = focusables[focusables.length - 1]
      const active = doc?.activeElement ?? null
      const activeInside = active !== null && top.dialogEl.contains(active)

      if (event.shiftKey) {
        if (!activeInside || active === first || active === top.dialogEl) {
          event.preventDefault()
          last.focus()
        }
      } else {
        if (!activeInside || active === last || active === top.dialogEl) {
          event.preventDefault()
          first.focus()
        }
      }
    }
  }

  function ensureListening(): void {
    if (!listening && win && stack.length > 0) {
      win.addEventListener("keydown", handleKeyDown, true)
      listening = true
    }
  }

  function stopListeningIfEmpty(): void {
    if (listening && win && stack.length === 0) {
      win.removeEventListener("keydown", handleKeyDown, true)
      listening = false
    }
  }

  function register(reg: ModalRegistration): ModalHandle {
    const kind: OverlayKind = reg.kind ?? "modal"
    const isBlockingDefault = kind === "modal" || kind === "drawer"
    const active = doc?.activeElement ?? null
    const previousFocus = active && typeof active.focus === "function" ? active : null
    const entry: ModalStackEntry = {
      id: nextId++,
      kind,
      rootEl: reg.rootEl,
      dialogEl: reg.dialogEl,
      initialFocusEl: reg.initialFocusEl ?? null,
      onClose: reg.onClose,
      dismissDisabled: Boolean(reg.dismissDisabled),
      trapFocus: reg.trapFocus ?? isBlockingDefault,
      inertSiblings: reg.inertSiblings ?? isBlockingDefault,
      autoFocus: reg.autoFocus ?? isBlockingDefault,
      restoreFocusOnUnregister: reg.restoreFocusOnUnregister ?? isBlockingDefault,
      previousFocus,
    }

    stack.push(entry)
    ensureListening()
    syncInertState()
    if (entry.autoFocus) {
      focusInitial(entry)
    }

    let unregistered = false

    return {
      update(patch) {
        if (unregistered) return
        if (patch.onClose !== undefined) entry.onClose = patch.onClose
        if (patch.dismissDisabled !== undefined) entry.dismissDisabled = Boolean(patch.dismissDisabled)
        if (patch.initialFocusEl !== undefined) entry.initialFocusEl = patch.initialFocusEl ?? null
      },
      isTopmost() {
        return !unregistered && stack.length > 0 && stack[stack.length - 1].id === entry.id
      },
      handleBackdropMouseDown(event) {
        if (unregistered) return
        if (event.target !== event.currentTarget) return
        if (entry.dismissDisabled) return
        if (stack.length === 0 || stack[stack.length - 1].id !== entry.id) return
        entry.onClose()
      },
      unregister() {
        if (unregistered) return
        unregistered = true
        const idx = stack.findIndex((item) => item.id === entry.id)
        const wasTop = idx === stack.length - 1
        if (idx >= 0) {
          stack.splice(idx, 1)
        }

        // Sync inert before restoring focus so the target element is focusable.
        syncInertState()
        stopListeningIfEmpty()

        if (!entry.restoreFocusOnUnregister) {
          return
        }

        const topBlockingIdx = findTopBlockingIndex()
        if (topBlockingIdx < 0) {
          if (entry.previousFocus && entry.previousFocus.isConnected !== false) {
            entry.previousFocus.focus()
          }
          return
        }

        const newTopBlocking = stack[topBlockingIdx]
        if (!wasTop) {
          // A lower modal/drawer unmounted while a newer modal/drawer is on top (e.g. CommandPalette -> AddItemModal).
          // Transfer the original trigger if the newer modal captured focus from the closing modal.
          if (
            newTopBlocking.previousFocus &&
            (newTopBlocking.previousFocus.isConnected === false || entry.rootEl.contains(newTopBlocking.previousFocus))
          ) {
            newTopBlocking.previousFocus = entry.previousFocus
          }
          return
        }

        // The topmost blocking modal/drawer closed while another blocking modal/drawer remains beneath it.
        if (
          entry.previousFocus &&
          entry.previousFocus.isConnected !== false &&
          newTopBlocking.dialogEl.contains(entry.previousFocus)
        ) {
          entry.previousFocus.focus()
        } else {
          focusInitial(newTopBlocking)
        }
      },
    }
  }

  return {
    register,
    getStackSize: () => stack.length,
    getManagedInertCount: () => managedInert.size,
    getTopKind: (): OverlayKind | null => (stack.length > 0 ? stack[stack.length - 1].kind : null),
    getTopBlockingDialog: (): ModalElementLike | null => {
      const idx = findTopBlockingIndex()
      return idx >= 0 ? stack[idx].dialogEl : null
    },
    getTopBlockingKind: (): OverlayKind | null => {
      const idx = findTopBlockingIndex()
      return idx >= 0 ? stack[idx].kind : null
    },
    getBlockingLayerCount: (): number => {
      let count = 0
      for (let i = 0; i < stack.length; i += 1) {
        if (stack[i].inertSiblings) count += 1
      }
      return count
    },
    hasBlockingLayer: (): boolean => findTopBlockingIndex() >= 0,
  }
}

export const modalStack = createModalStackManager(
  typeof document !== "undefined" ? (document as unknown as ModalDocumentLike) : null,
  typeof window !== "undefined" ? (window as unknown as ModalWindowLike) : null,
)
