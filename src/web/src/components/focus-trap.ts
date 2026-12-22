export const FOCUSABLE_SELECTOR = [
  "a[href]",
  "button:not(:disabled)",
  "input:not(:disabled):not([type='hidden'])",
  "select:not(:disabled)",
  "textarea:not(:disabled)",
  "[tabindex]:not([tabindex='-1'])",
].join(", ")

const NON_VISUAL_TAGS = new Set(["SCRIPT", "STYLE", "LINK", "META", "NOSCRIPT", "TEMPLATE"])

export type FocusTrapControllerOptions = {
  container: HTMLElement
  initialFocus?: () => HTMLElement | null
  selectInitialFocus?: boolean
  onEscape?: () => void
  escapeDisabled?: () => boolean
  restoreFocus?: boolean
  documentRef?: Document
}

type TrapEntry = {
  id: symbol
  container: HTMLElement
  doc: Document
}

type InertSnapshot = {
  el: HTMLElement
  usedInert: boolean
  hadInertAttr: boolean
  prevInert: boolean
  prevAriaHidden: string | null
}

const activeTraps: TrapEntry[] = []
const inertSnapshots = new Map<HTMLElement, InertSnapshot>()

function supportsInert(el: HTMLElement): boolean {
  return "inert" in el
}

function isElementInert(el: HTMLElement): boolean {
  if ("inert" in el && (el as HTMLElement & { inert?: boolean }).inert === true) return true
  if (el.hasAttribute("inert")) return true
  if (typeof el.closest === "function" && el.closest("[inert]")) return true
  return false
}

export function isFocusableElement(el: HTMLElement, root?: HTMLElement): boolean {
  if (!el) return false
  if ((el as HTMLButtonElement).disabled === true || el.hasAttribute("disabled")) return false
  const tabindexAttr = el.getAttribute("tabindex")
  if (tabindexAttr !== null) {
    const parsed = Number.parseInt(tabindexAttr, 10)
    if (Number.isFinite(parsed) && parsed < 0) return false
  }
  if (el.hasAttribute("hidden")) return false
  if (typeof el.closest === "function") {
    const hiddenAncestor = el.closest("[hidden]")
    if (hiddenAncestor && (!root || root.contains(hiddenAncestor) || hiddenAncestor === root)) {
      return false
    }
    const inertAncestor = el.closest("[inert]")
    if (inertAncestor && (!root || root.contains(inertAncestor) || inertAncestor === root)) {
      return false
    }
  }
  if ("inert" in el && (el as HTMLElement & { inert?: boolean }).inert === true) return false

  const win = el.ownerDocument?.defaultView ?? (typeof window !== "undefined" ? window : null)
  if (win && typeof win.getComputedStyle === "function") {
    const style = win.getComputedStyle(el)
    if (style.display === "none" || style.visibility === "hidden") return false
  }
  return true
}

export function getFocusableElements(container: HTMLElement): HTMLElement[] {
  const nodes = Array.from(container.querySelectorAll<HTMLElement>(FOCUSABLE_SELECTOR))
  return nodes.filter((el) => isFocusableElement(el, container))
}

function clearInertSnapshots(): void {
  for (const snap of inertSnapshots.values()) {
    const { el, usedInert, hadInertAttr, prevInert, prevAriaHidden } = snap
    if (usedInert) {
      ;(el as HTMLElement & { inert: boolean }).inert = prevInert
      if (!hadInertAttr && !prevInert) {
        el.removeAttribute("inert")
      }
    } else if (prevAriaHidden === null) {
      el.removeAttribute("aria-hidden")
    } else {
      el.setAttribute("aria-hidden", prevAriaHidden)
    }
  }
  inertSnapshots.clear()
}

function syncBackgroundInert(): void {
  clearInertSnapshots()
  const top = activeTraps[activeTraps.length - 1]
  if (!top) return

  const { container, doc } = top
  let current: HTMLElement | null = container
  while (current && current.parentElement && current !== doc.body) {
    const parent: HTMLElement = current.parentElement
    const children = Array.from(parent.children)
    for (const child of children) {
      if (child === current) continue
      const el = child as HTMLElement
      if (!el || NON_VISUAL_TAGS.has(el.tagName)) continue
      if (inertSnapshots.has(el)) continue
      const useInert = supportsInert(el)
      inertSnapshots.set(el, {
        el,
        usedInert: useInert,
        hadInertAttr: el.hasAttribute("inert"),
        prevInert: useInert ? Boolean((el as HTMLElement & { inert?: boolean }).inert) : false,
        prevAriaHidden: el.getAttribute("aria-hidden"),
      })
      if (useInert) {
        ;(el as HTMLElement & { inert: boolean }).inert = true
      } else {
        el.setAttribute("aria-hidden", "true")
      }
    }
    current = parent
  }
}

function focusElement(el: HTMLElement, selectText: boolean): void {
  el.focus()
  if (selectText && typeof (el as HTMLInputElement).select === "function") {
    ;(el as HTMLInputElement).select()
  }
}

function restoreFocusFallback(doc: Document): void {
  const main = doc.querySelector<HTMLElement>("main, [role='main']")
  if (main && main.isConnected && !isElementInert(main)) {
    if (!main.hasAttribute("tabindex")) {
      main.setAttribute("tabindex", "-1")
    }
    main.focus()
    return
  }
  const body = doc.body
  if (body && body.isConnected) {
    if (!body.hasAttribute("tabindex")) {
      body.setAttribute("tabindex", "-1")
    }
    body.focus()
  }
}

export function createFocusTrap(options: FocusTrapControllerOptions): () => void {
  const {
    container,
    initialFocus,
    selectInitialFocus = false,
    onEscape,
    escapeDisabled,
    restoreFocus = true,
  } = options
  const doc = options.documentRef ?? container.ownerDocument ?? document
  const previousElement = doc.activeElement && doc.activeElement !== doc.body
    ? (doc.activeElement as HTMLElement)
    : null

  const entry: TrapEntry = {
    id: Symbol("focus-trap"),
    container,
    doc,
  }
  activeTraps.push(entry)
  syncBackgroundInert()

  function isTopmost(): boolean {
    return activeTraps[activeTraps.length - 1]?.id === entry.id
  }

  function focusInitial(): void {
    const requested = initialFocus?.() ?? null
    if (requested && requested.isConnected && container.contains(requested) && isFocusableElement(requested, container)) {
      focusElement(requested, selectInitialFocus)
      return
    }
    if (requested && requested === container && container.isConnected) {
      if (!container.hasAttribute("tabindex")) {
        container.setAttribute("tabindex", "-1")
      }
      container.focus()
      return
    }
    const focusables = getFocusableElements(container)
    if (focusables.length > 0) {
      focusElement(focusables[0], selectInitialFocus)
      return
    }
    if (!container.hasAttribute("tabindex")) {
      container.setAttribute("tabindex", "-1")
    }
    container.focus()
  }

  function onKeyDown(event: KeyboardEvent): void {
    if (!isTopmost()) return

    if (event.key === "Escape") {
      event.preventDefault()
      event.stopPropagation()
      if (escapeDisabled?.()) return
      onEscape?.()
      return
    }

    if (event.key !== "Tab") return

    const focusables = getFocusableElements(container)
    if (focusables.length === 0) {
      event.preventDefault()
      if (!container.hasAttribute("tabindex")) {
        container.setAttribute("tabindex", "-1")
      }
      container.focus()
      return
    }

    const first = focusables[0]
    const last = focusables[focusables.length - 1]
    const activeEl = doc.activeElement as HTMLElement | null

    if (!activeEl || !container.contains(activeEl)) {
      event.preventDefault()
      ;(event.shiftKey ? last : first).focus()
      return
    }

    if (activeEl === container) {
      event.preventDefault()
      ;(event.shiftKey ? last : first).focus()
      return
    }

    if (event.shiftKey) {
      if (activeEl === first) {
        event.preventDefault()
        last.focus()
      }
    } else if (activeEl === last) {
      event.preventDefault()
      first.focus()
    }
  }

  function onFocusIn(event: FocusEvent): void {
    if (!isTopmost()) return
    const target = event.target as HTMLElement | null
    if (!target || container.contains(target)) return
    const focusables = getFocusableElements(container)
    if (focusables.length > 0) {
      focusables[0].focus()
    } else {
      if (!container.hasAttribute("tabindex")) {
        container.setAttribute("tabindex", "-1")
      }
      container.focus()
    }
  }

  doc.addEventListener("keydown", onKeyDown, true)
  doc.addEventListener("focusin", onFocusIn, true)
  focusInitial()

  let cleanedUp = false
  return () => {
    if (cleanedUp) return
    cleanedUp = true
    doc.removeEventListener("keydown", onKeyDown, true)
    doc.removeEventListener("focusin", onFocusIn, true)

    const idx = activeTraps.findIndex((item) => item.id === entry.id)
    if (idx !== -1) activeTraps.splice(idx, 1)
    syncBackgroundInert()

    if (restoreFocus && activeTraps.length === 0) {
      if (previousElement && previousElement.isConnected && !isElementInert(previousElement)) {
        previousElement.focus()
      } else {
        restoreFocusFallback(doc)
      }
    }
  }
}

export function getActiveTrapCount(): number {
  return activeTraps.length
}
