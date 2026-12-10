import { useEffect, useRef, useState } from "preact/hooks"
import { bridgeAvailable, setPdfShortcutListener, vaultRevision } from "./bridge"
import { Collections } from "./components/Collections"
import { ConflictsPanel } from "./components/Conflicts"
import { GlobalContextMenu } from "./components/ContextMenu"
import { ItemList, searchInput } from "./components/ItemList"
import { AddItemModal, CollectionModal, EditItemModal } from "./components/ItemModals"
import { Onboarding } from "./components/Onboarding"
import { Reader } from "./components/Reader"
import { SettingsPanel } from "./components/Settings"
import { anyEditModalOpen, approveNoteLeave, contextMenuOpen, openAddItemModal } from "./edit-state"
import { t } from "./i18n"
import { libraryPhase } from "./library-data"
import { refreshLibrary } from "./load-library"
import {
  activeTabId,
  closeTab,
  conflictsOpen,
  focusMode,
  LIST_WIDTH_DEFAULT,
  LIST_WIDTH_MAX,
  LIST_WIDTH_MIN,
  listWidth,
  moveSelection,
  openSettings,
  openTabs,
  query,
  selectedCollectionKey,
  setBeforeLeaveGuard,
  setListWidth,
  setReaderTab,
  setSidebarWidth,
  settingsOpen,
  SIDEBAR_WIDTH_DEFAULT,
  SIDEBAR_WIDTH_MAX,
  SIDEBAR_WIDTH_MIN,
  sidebarWidth,
  switchTabRelative,
} from "./state"
import type { ReaderTab } from "./state"

setBeforeLeaveGuard(approveNoteLeave)

const tabKeys: Record<string, ReaderTab> = { "1": "read", "2": "overview", "3": "notes", "4": "cite" }

function typingIn(target: EventTarget | null): boolean {
  return target instanceof HTMLElement && (target.isContentEditable || target.tagName === "TEXTAREA" || target.tagName === "INPUT")
}

function activeRealCollectionKey(): string | null {
  const key = selectedCollectionKey.value
  return key === "all" || key === "recent" || key === "unfiled" ? null : key
}

function triggerShortcutKey(key: string): boolean {
  if (conflictsOpen.value || settingsOpen.value || anyEditModalOpen()) return false
  if (key === "n") {
    openAddItemModal(activeRealCollectionKey())
    return true
  }
  if (key === "k") {
    focusMode.value = false
    requestAnimationFrame(() => searchInput.current?.select())
    return true
  }
  if (key === "\\") {
    focusMode.value = !focusMode.value
    return true
  }
  if (key === "w") {
    const activeId = activeTabId.value
    if (openTabs.value.length === 0 || !activeId) return false
    closeTab(activeId)
    return true
  }
  if (key === "prev-tab") {
    switchTabRelative(-1)
    return true
  }
  if (key === "next-tab") {
    switchTabRelative(1)
    return true
  }
  if (tabKeys[key]) {
    setReaderTab(tabKeys[key] as ReaderTab)
    return true
  }
  return false
}

function onKeyDown(event: KeyboardEvent): void {
  const mod = event.metaKey || event.ctrlKey
  if (mod && event.key === "," && !event.altKey && !event.shiftKey) {
    event.preventDefault()
    openSettings()
    return
  }
  if (conflictsOpen.value || settingsOpen.value || anyEditModalOpen()) return
  if (event.ctrlKey && !event.metaKey && !event.altKey && event.key === "Tab") {
    event.preventDefault()
    switchTabRelative(event.shiftKey ? -1 : 1)
    return
  }
  if (event.metaKey && event.shiftKey && !event.altKey && !event.ctrlKey) {
    if (event.key === "[" || event.key === "{" || event.code === "BracketLeft") {
      event.preventDefault()
      switchTabRelative(-1)
      return
    }
    if (event.key === "]" || event.key === "}" || event.code === "BracketRight") {
      event.preventDefault()
      switchTabRelative(1)
      return
    }
  }
  if (mod && !event.altKey && !event.shiftKey && triggerShortcutKey(event.key.toLowerCase())) {
    event.preventDefault()
    return
  }
  if (contextMenuOpen.value) return
  const inSearch = event.target === searchInput.current
  if (event.key === "Escape" && inSearch) {
    if (query.value) query.value = ""
    else searchInput.current?.blur()
    return
  }
  if ((event.key === "ArrowDown" || event.key === "ArrowUp") && (inSearch || !typingIn(event.target))) {
    event.preventDefault()
    moveSelection(event.key === "ArrowDown" ? 1 : -1)
  }
}

function onboardingPreview(): string | null {
  const value = new URLSearchParams(window.location.search).get("onboarding")
  return value && value.trim() ? value : null
}

export function App() {
  useEffect(() => {
    window.addEventListener("keydown", onKeyDown)
    setPdfShortcutListener((payload) => {
      if (!payload || typeof payload !== "object") return
      const key = (payload as { key?: unknown }).key
      if (typeof key === "string") triggerShortcutKey(key.toLowerCase())
    })
    return () => {
      window.removeEventListener("keydown", onKeyDown)
      setPdfShortcutListener(() => {})
    }
  }, [])

  const revision = vaultRevision.value
  useEffect(() => {
    if (!bridgeAvailable() && !__QUILLORE_DEV_PDF__) return
    void refreshLibrary()
  }, [revision])

  const preview = onboardingPreview()
  const phase = libraryPhase.value
  const [gate, setGate] = useState<"boot" | "onboarding" | "main">(() => {
    if (preview) return "onboarding"
    if (libraryPhase.value === "loading") return "boot"
    if (libraryPhase.value === "unconfigured") return "onboarding"
    return "main"
  })

  useEffect(() => {
    if (preview || gate !== "boot") return
    if (phase === "loading") return
    setGate(phase === "unconfigured" ? "onboarding" : "main")
  }, [phase, gate, preview])

  const appRef = useRef<HTMLDivElement>(null)
  const [resizingPane, setResizingPane] = useState<"sidebar" | "list" | null>(null)
  const dragCleanupRef = useRef<(() => void) | null>(null)

  useEffect(() => () => dragCleanupRef.current?.(), [])

  if (gate === "onboarding") {
    return <Onboarding preview={preview} onDone={() => setGate("main")} />
  }

  const settingsVisible = settingsOpen.value
  if (gate === "boot") {
    return (
      <div className="library-gate">
        <p className="reader-empty-title">{t("openingLibrary")}</p>
      </div>
    )
  }

  function beginResize(which: "sidebar" | "list", event: PointerEvent): void {
    if (event.button !== 0 || focusMode.value) return
    event.preventDefault()
    dragCleanupRef.current?.()
    const root = appRef.current
    const startX = event.clientX
    const sidebarEl = root?.querySelector(".sidebar") as HTMLElement | null
    const listEl = root?.querySelector(".list") as HTMLElement | null
    const startSidebar = sidebarWidth.value ?? (sidebarEl ? Math.round(sidebarEl.getBoundingClientRect().width) : SIDEBAR_WIDTH_DEFAULT)
    const startList = listWidth.value ?? (listEl ? Math.round(listEl.getBoundingClientRect().width) : LIST_WIDTH_DEFAULT)
    setResizingPane(which)
    document.body.style.cursor = "col-resize"

    const onMove = (moveEvent: PointerEvent) => {
      const delta = moveEvent.clientX - startX
      const viewportW = window.innerWidth
      if (which === "sidebar") {
        const maxAllowed = Math.max(SIDEBAR_WIDTH_MIN, Math.min(SIDEBAR_WIDTH_MAX, viewportW - startList - 240))
        setSidebarWidth(Math.min(maxAllowed, Math.max(SIDEBAR_WIDTH_MIN, startSidebar + delta)))
      } else {
        const currentSidebar = sidebarWidth.value ?? startSidebar
        const maxAllowed = Math.max(LIST_WIDTH_MIN, Math.min(LIST_WIDTH_MAX, viewportW - currentSidebar - 240))
        setListWidth(Math.min(maxAllowed, Math.max(LIST_WIDTH_MIN, startList + delta)))
      }
    }

    const cleanup = () => {
      window.removeEventListener("pointermove", onMove)
      window.removeEventListener("pointerup", cleanup)
      window.removeEventListener("pointercancel", cleanup)
      document.body.style.cursor = ""
      setResizingPane(null)
      dragCleanupRef.current = null
    }

    dragCleanupRef.current = cleanup
    window.addEventListener("pointermove", onMove)
    window.addEventListener("pointerup", cleanup)
    window.addEventListener("pointercancel", cleanup)
  }

  const appClass = [
    "app",
    focusMode.value ? "focus" : "",
    resizingPane ? "resizing" : "",
  ]
    .filter(Boolean)
    .join(" ")

  const appStyle: Record<string, string> = {}
  if (sidebarWidth.value !== null) appStyle["--sidebar-w"] = `${sidebarWidth.value}px`
  if (listWidth.value !== null) appStyle["--list-w"] = `${listWidth.value}px`

  return (
    <>
      <div ref={appRef} className={appClass} style={appStyle} data-vault-revision={vaultRevision.value}>
        <Collections />
        <ItemList />
        <Reader />
        <div
          className={resizingPane === "sidebar" ? "pane-resizer resizer-sidebar active" : "pane-resizer resizer-sidebar"}
          role="separator"
          aria-orientation="vertical"
          aria-label={t("resizeSidebar")}
          title={t("resizeTitle")}
          onPointerDown={(event) => beginResize("sidebar", event)}
          onDblClick={() => setSidebarWidth(null)}
        />
        <div
          className={resizingPane === "list" ? "pane-resizer resizer-list active" : "pane-resizer resizer-list"}
          role="separator"
          aria-orientation="vertical"
          aria-label={t("resizeList")}
          title={t("resizeTitle")}
          onPointerDown={(event) => beginResize("list", event)}
          onDblClick={() => setListWidth(null)}
        />
      </div>
      {settingsVisible ? <SettingsPanel /> : null}
      {conflictsOpen.value ? <ConflictsPanel /> : null}
      <AddItemModal />
      <EditItemModal />
      <CollectionModal />
      <GlobalContextMenu />
    </>
  )
}
