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

export interface ModalRegistration {
  rootEl: ModalElementLike
  dialogEl: ModalElementLike
  initialFocusEl?: ModalElementLike | null
  onClose: () => void
  dismissDisabled?: boolean
}

export interface ModalHandle {
  update: (patch: Partial<Pick<ModalRegistration, "onClose" | "dismissDisabled" | "initialFocusEl">>) => void
  isTopmost: () => boolean
  handleBackdropMouseDown: (event: { target: unknown; currentTarget: unknown }) => void
  unregister: () => void
}

interface ModalStackEntry {
  id: number
  rootEl: ModalElementLike
  dialogEl: ModalElementLike
  initialFocusEl: ModalElementLike | null
  onClose: () => void
  dismissDisabled: boolean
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

export function createModalStackManager(doc: ModalDocumentLike | null, win: ModalWindowLike | null) {
  let nextId = 1
  const stack: ModalStackEntry[] = []
  const managedInert = new Set<ModalElementLike>()
  let listening = false

  function syncInertState(): void {
    if (stack.length === 0) {
      for (const el of managedInert) {
        setInert(el, false)
      }
      managedInert.clear()
      return
    }

    const top = stack[stack.length - 1]
    const parent = top.rootEl.parentElement
    const desired = new Set<ModalElementLike>()
    if (parent && parent.children) {
      for (let i = 0; i < parent.children.length; i += 1) {
        const sibling = parent.children[i]
        if (sibling && sibling !== top.rootEl) {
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

    if (event.key === "Escape") {
      event.preventDefault()
      event.stopPropagation()
      if (!top.dismissDisabled) {
        top.onClose()
      }
      return
    }

    if (event.key === "Tab") {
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
    const active = doc?.activeElement ?? null
    const previousFocus = active && typeof active.focus === "function" ? active : null
    const entry: ModalStackEntry = {
      id: nextId++,
      rootEl: reg.rootEl,
      dialogEl: reg.dialogEl,
      initialFocusEl: reg.initialFocusEl ?? null,
      onClose: reg.onClose,
      dismissDisabled: Boolean(reg.dismissDisabled),
      previousFocus,
    }

    stack.push(entry)
    ensureListening()
    syncInertState()
    focusInitial(entry)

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

        if (stack.length === 0) {
          if (entry.previousFocus && entry.previousFocus.isConnected !== false) {
            entry.previousFocus.focus()
          }
          return
        }

        const newTop = stack[stack.length - 1]
        if (!wasTop) {
          // A lower modal unmounted while a newer modal is on top (e.g. CommandPalette -> AddItemModal).
          // Transfer the original trigger if the newer modal captured focus from the closing modal.
          if (
            newTop.previousFocus &&
            (newTop.previousFocus.isConnected === false || entry.rootEl.contains(newTop.previousFocus))
          ) {
            newTop.previousFocus = entry.previousFocus
          }
          return
        }

        // The topmost modal closed while another modal remains beneath it.
        if (
          entry.previousFocus &&
          entry.previousFocus.isConnected !== false &&
          newTop.dialogEl.contains(entry.previousFocus)
        ) {
          entry.previousFocus.focus()
        } else {
          focusInitial(newTop)
        }
      },
    }
  }

  return {
    register,
    getStackSize: () => stack.length,
    getManagedInertCount: () => managedInert.size,
  }
}

export const modalStack = createModalStackManager(
  typeof document !== "undefined" ? (document as unknown as ModalDocumentLike) : null,
  typeof window !== "undefined" ? (window as unknown as ModalWindowLike) : null,
)
