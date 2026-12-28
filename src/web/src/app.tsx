import type { ComponentChildren } from "preact"
import { useEffect, useRef, useState } from "preact/hooks"
import {
  bridgeAvailable,
  callBridge,
  extractExternalDropErrorMessage,
  lastVaultChange,
  setDeepLinkListener,
  setExternalDropErrorListener,
  setExternalFileDragListener,
  setIngestProgressListener,
  setPdfExcerptToNoteListener,
  setPdfShortcutListener,
  vaultRevision,
} from "./bridge"
import { Collections } from "./components/Collections"
import { ConfirmDialog } from "./components/ConfirmDialog"
import { GlobalContextMenu } from "./components/ContextMenu"
import { EditToast } from "./components/EditToast"
import { FolderIcon } from "./components/Icons"
import { IngestQueuePill } from "./components/IngestQueuePill"
import { LazyOverlay } from "./components/LazyOverlay"
import { LibraryBootSkeleton, StandaloneReaderSkeleton } from "./components/LoadingSkeletons"
import { LiveAnnouncer } from "./components/a11y/LiveAnnouncer"
import { PaneResizer } from "./components/a11y/PaneResizer"
import { SkipLink } from "./components/a11y/SkipLink"
import { StatusRegion } from "./components/a11y/StatusRegion"
import { usePaneResizeDrag } from "./components/a11y/usePaneResizeDrag"
import { PaneErrorBoundary, PaneErrorFallback } from "./components/PaneErrorBoundary"
import type { Reader as ReaderComponent } from "./components/Reader"
import { SlideOverDrawer } from "./components/SlideOverDrawer"
import { TopicDesk } from "./components/TopicDesk"
import { useAnimatedPresence } from "./components/useAnimatedPresence"
import {
  addItemModalOpen,
  batchTagModalKeys,
  closeAddItemModal,
  closeBatchTagModal,
  closeCollectionModal,
  closeEditItemModal,
  closeTagModal,
  collectionModalState,
  dismissEditToast,
  editItemTarget,
  editToast,
  openAddItemModal,
  showEditToast,
  tagModalState,
  trashItems,
  triggerEditToastUndo,
} from "./edit-state"
import { t } from "./i18n"
import { findItem, isVirtualCollection } from "./library"
import { canToggleCommandPalette, hasBlockingOverlay } from "./lib/blocking-overlay"
import { scrollDeskToKey } from "./lib/desk-navigation"
import { getPdfController, invokePdfController } from "./lib/pdfController"
import { clampSidebarWidth, getMaxSidebarWidth, isDeskDrawerViewport, isNarrowViewportWidth, useNarrowViewport } from "./lib/viewport"
import { resolveNextKeyboardKey } from "./lib/virtual-list"
import { libraryPhase, loadSampleFixtures, type LibraryPhase } from "./library-data"
import { refreshLibrary } from "./load-library"
import {
  applyDeepLink,
  clearDeskSelection,
  closeSettings,
  commandPaletteOpen,
  companionTab,
  conflictsModalOpen,
  deskActiveKey,
  deskOrderedKeyIndex,
  deskOrderedKeys,
  enqueuePdfExcerpt,
  enterStudio,
  externalDragActive,
  flushPendingDeepLink,
  focusMode,
  ingestJobs,
  isCompanionVisible,
  openCompanionTab,
  openItemInNewWindow,
  openSettings,
  outlineSidebarOpen,
  parseDeepLinkPayload,
  selectedCollectionKey,
  selectedItemKeys,
  setCompanionOpen,
  setDeskDrawerMode,
  setDeskView,
  setOutlineSidebarOpen,
  setSidebarDrawerMode,
  setSidebarDrawerOpen,
  setSidebarWidth,
  settingsOpen,
  SIDEBAR_WIDTH_DEFAULT,
  SIDEBAR_WIDTH_MIN,
  sidebarDrawerOpen,
  sidebarWidth,
  standaloneMode,
  studioItemKey,
  studioPdfState,
  toggleCompanionPane,
  toggleDeskInspector,
  toggleSidebar,
  visibleSelectedItemKeys,
} from "./state"
import type { DeepLinkPayload, IngestJobStatus } from "./types"

const loadSettingsPanel = () => import("./components/Settings").then((m) => m.SettingsPanel)
const loadAddItemModal = () => import("./components/ItemModals").then((m) => m.AddItemModal)
const loadEditItemModal = () => import("./components/ItemModals").then((m) => m.EditItemModal)
const loadCollectionModal = () => import("./components/ItemModals").then((m) => m.CollectionModal)
const loadTagModal = () => import("./components/ItemModals").then((m) => m.TagModal)
const loadBatchTagModal = () => import("./components/BatchTagModal").then((m) => m.BatchTagModal)
const loadConflictsModal = () => import("./components/ConflictsModal").then((m) => m.ConflictsModal)
const loadCommandPalette = () => import("./components/CommandPalette").then((m) => m.CommandPalette)
const loadOnboarding = () => import("./components/Onboarding").then((m) => m.Onboarding)

const closeConflictsModal = () => {
  conflictsModalOpen.value = false
}
const closeCommandPalette = () => {
  commandPaletteOpen.value = false
}

export function resolveBootGate(phase: LibraryPhase, preview: boolean): "boot" | "onboarding" | "main" {
  if (preview) return "onboarding"
  if (phase === "loading") return "boot"
  if (phase === "unconfigured") return "onboarding"
  return "main"
}

function typingIn(target: EventTarget | null): boolean {
  return target instanceof HTMLElement && (target.isContentEditable || target.tagName === "TEXTAREA" || target.tagName === "INPUT")
}

function activeRealCollectionKey(): string | null {
  const key = selectedCollectionKey.value
  return isVirtualCollection(key) ? null : key
}

function parseStandaloneStartup(): { standalone: boolean; initialLink: DeepLinkPayload | null } {
  const params = new URLSearchParams(window.location.search)
  const standalone = params.get("standalone") === "1"
  const itemKey = params.get("item")?.trim() || ""
  if (!standalone || !itemKey) {
    return { standalone, initialLink: null }
  }
  const rawTab = params.get("tab")?.trim().toLowerCase()
  const tab = rawTab === "read" || rawTab === "overview" || rawTab === "notes" || rawTab === "cite" ? rawTab : undefined
  const rawPage = params.get("page")
  const parsedPage = rawPage ? Number.parseInt(rawPage, 10) : NaN
  const page = Number.isFinite(parsedPage) && parsedPage >= 1 ? parsedPage : undefined
  const noteKey = params.get("note")?.trim() || undefined
  const annotationKey = params.get("annotation")?.trim() || undefined
  return {
    standalone: true,
    initialLink: {
      action: "open",
      itemKey,
      tab,
      page,
      noteKey,
      annotationKey,
    },
  }
}

const startupInfo = parseStandaloneStartup()
if (startupInfo.standalone) {
  standaloneMode.value = true
}

export function triggerShortcutKey(key: string): boolean {
  if (key === "k") {
    if (!canToggleCommandPalette()) return false
    commandPaletteOpen.value = !commandPaletteOpen.value
    return true
  }
  if (hasBlockingOverlay()) return false
  if (standaloneMode.value) {
    if (key === "f" && studioItemKey.value) {
      window.dispatchEvent(new CustomEvent("quillore:pdf-find"))
      return true
    }
    if (key === "outline") {
      setOutlineSidebarOpen(!outlineSidebarOpen.value)
      return true
    }
    if (key === "\\") {
      toggleCompanionPane()
      return true
    }
    if (key === "i") {
      if (isCompanionVisible() && companionTab.value === "overview") {
        setCompanionOpen(false)
      } else {
        openCompanionTab("overview")
      }
      return true
    }
    if (key === "w") {
      if (bridgeAvailable()) void callBridge("window.close").catch(() => {})
      else window.close()
      return true
    }
    // A reader window always shows the PDF; the digits pick what sits beside it.
    if (key === "1") {
      setCompanionOpen(false)
      return true
    }
    if (key === "2") {
      openCompanionTab("overview")
      return true
    }
    if (key === "3") {
      openCompanionTab("notes")
      return true
    }
    return false
  }
  if (key === "n") {
    openAddItemModal(activeRealCollectionKey())
    return true
  }
  if (key === "\\") {
    toggleSidebar()
    return true
  }
  if (key === "i") {
    toggleDeskInspector()
    return true
  }
  if (key === "1") {
    setDeskView("list")
    return true
  }
  if (key === "2") {
    setDeskView("cards")
    return true
  }
  return false
}

export function onKeyDown(event: KeyboardEvent): void {
  if (event.defaultPrevented) return
  const mod = event.metaKey || event.ctrlKey
  if (hasBlockingOverlay()) {
    if (mod && !event.altKey && !event.shiftKey && !event.isComposing && event.key.toLowerCase() === "k" && triggerShortcutKey("k")) {
      event.preventDefault()
    }
    return
  }
  if (mod && event.key === "," && !event.altKey && !event.shiftKey && !standaloneMode.value) {
    event.preventDefault()
    openSettings()
    return
  }
  if (
    mod &&
    !event.altKey &&
    !event.shiftKey &&
    !event.isComposing &&
    event.key.toLowerCase() === "z" &&
    !typingIn(event.target) &&
    !commandPaletteOpen.value &&
    !conflictsModalOpen.value &&
    editToast.value?.undo
  ) {
    event.preventDefault()
    triggerEditToastUndo()
    return
  }
  if (mod && event.shiftKey && !event.altKey && event.key.toLowerCase() === "o") {
    const key = deskActiveKey.value ?? visibleSelectedItemKeys.value[0]
    if (key && !standaloneMode.value) {
      event.preventDefault()
      openItemInNewWindow(key)
    }
    return
  }
  if (!standaloneMode.value && !typingIn(event.target)) {
    if (mod && !event.shiftKey && !event.altKey && event.key.toLowerCase() === "a") {
      event.preventDefault()
      selectedItemKeys.value = [...new Set(deskOrderedKeys.value)]
      return
    }
    if (
      (event.key === "Backspace" || event.key === "Delete") &&
      !mod &&
      selectedCollectionKey.value !== "trash"
    ) {
      const selected = visibleSelectedItemKeys.value
      if (selected.length > 0) {
        event.preventDefault()
        void trashItems(selected)
        return
      }
      const activeKey = deskActiveKey.value
      const target = event.target as HTMLElement | null
      const inGridPaperCell = Boolean(
        target &&
          typeof target.closest === "function" &&
          target.closest('[role="grid"]') &&
          !target.closest('[role="rowheader"]') &&
          target.closest("[data-paper-key]"),
      )
      if (activeKey && inGridPaperCell) {
        const activeItem = findItem(activeKey)
        if (activeItem && activeItem.trashedAt == null) {
          event.preventDefault()
          void trashItems([activeKey])
          return
        }
      }
    }
    if (event.key === "Escape" && visibleSelectedItemKeys.value.length > 0) {
      event.preventDefault()
      clearDeskSelection()
      return
    }
    if (!mod && !event.shiftKey && !event.altKey && !commandPaletteOpen.value && !conflictsModalOpen.value) {
      if (event.defaultPrevented) return
      const keyTarget = event.target as HTMLElement | null
      if (keyTarget?.closest?.('[role="grid"]')) {
        return
      }
      if (event.key === "ArrowDown" || event.key === "ArrowUp") {
        const keys = deskOrderedKeys.value
        if (keys.length === 0) return
        event.preventDefault()
        const selected = visibleSelectedItemKeys.value
        const nextKey = resolveNextKeyboardKey(
          keys,
          deskOrderedKeyIndex.value,
          deskActiveKey.value,
          selected,
          event.key === "ArrowDown" ? "down" : "up",
        )
        if (nextKey) {
          if (selected.length > 0) clearDeskSelection()
          deskActiveKey.value = nextKey
          if (!scrollDeskToKey(nextKey, { focus: true })) {
            const escapedKey = typeof CSS !== "undefined" && typeof CSS.escape === "function" ? CSS.escape(nextKey) : nextKey
            const nextEl = document.querySelector<HTMLElement>(`[data-paper-key="${escapedKey}"]`)
            if (nextEl) {
              nextEl.scrollIntoView({ block: "nearest" })
              const focusTarget = nextEl.querySelector<HTMLElement>('[data-grid-primary="true"], button') ?? nextEl
              focusTarget.focus({ preventScroll: true })
            }
          }
        }
        return
      }
      if (event.key === "Enter") {
        const target = event.target as HTMLElement | null
        if (
          target?.closest(
            'button, a, input, select, textarea, summary, [role="separator"], [role="button"], [role="link"], [role="menuitem"], [role="option"], [role="tab"]',
          )
        ) {
          return
        }
        const keys = deskOrderedKeys.value
        if (keys.length === 0) return
        const active = deskActiveKey.value
        const targetKey = active && deskOrderedKeyIndex.value.has(active) ? active : keys[0]
        const targetItem = targetKey ? findItem(targetKey) : null
        if (targetItem && targetItem.trashedAt == null) {
          event.preventDefault()
          enterStudio(targetItem.key)
          return
        }
      }
    }
  }
  if (standaloneMode.value && mod && !event.altKey) {
    const k = event.key.toLowerCase()
    if (event.shiftKey && k === "a") {
      if (!getPdfController()?.capabilities.areaSelect) return
      event.preventDefault()
      void invokePdfController("setViewOptions", (ctrl) =>
        ctrl.setViewOptions({ areaSelectMode: !studioPdfState.value.areaSelectMode }),
      )
      return
    }
    if (!event.shiftKey && (k === "[" || event.code === "BracketLeft")) {
      event.preventDefault()
      void invokePdfController("goBack", (ctrl) => ctrl.goBack())
      return
    }
    if (!event.shiftKey && (k === "]" || event.code === "BracketRight")) {
      event.preventDefault()
      void invokePdfController("goForward", (ctrl) => ctrl.goForward())
      return
    }
  }
  if (
    event.key === "Escape" &&
    !event.isComposing &&
    !typingIn(event.target) &&
    !commandPaletteOpen.value &&
    !conflictsModalOpen.value &&
    editToast.value
  ) {
    event.preventDefault()
    dismissEditToast()
    return
  }
  if (mod && !event.altKey && !event.shiftKey && triggerShortcutKey(event.key.toLowerCase())) {
    event.preventDefault()
    return
  }
}

function onboardingPreview(): string | null {
  const value = new URLSearchParams(window.location.search).get("onboarding")
  return value && value.trim() ? value : null
}

function SidebarResizer({
  onPointerDown,
}: {
  onPointerDown: (event: PointerEvent) => void
}) {
  const currentSidebarWidth = sidebarWidth.value ?? SIDEBAR_WIDTH_DEFAULT
  const getSidebarMax = () => getMaxSidebarWidth(window.innerWidth)

  return (
    <PaneResizer
      className="pane-resizer resizer-sidebar"
      label={t("resizeSidebar")}
      title={t("resizeTitle")}
      value={currentSidebarWidth}
      min={SIDEBAR_WIDTH_MIN}
      max={getSidebarMax()}
      getMax={getSidebarMax}
      step={16}
      largeStep={64}
      onChange={(next) => setSidebarWidth(next)}
      onReset={() => setSidebarWidth(null)}
      onPointerDown={onPointerDown}
    />
  )
}

export function App() {
  const isNarrowViewport = useNarrowViewport()
  useEffect(() => {
    window.addEventListener("keydown", onKeyDown)
    setPdfShortcutListener((payload) => {
      if (!payload || typeof payload !== "object") return
      const key = (payload as { key?: unknown }).key
      if (typeof key === "string") triggerShortcutKey(key.toLowerCase())
    })
    setPdfExcerptToNoteListener((payload) => {
      enqueuePdfExcerpt(payload)
    })
    setDeepLinkListener((payload) => {
      const parsed = parseDeepLinkPayload(payload)
      if (parsed) applyDeepLink(parsed)
    })
    setIngestProgressListener((payload) => {
      if (!payload || typeof payload !== "object") return
      const row = payload as Record<string, unknown>
      const jobId = typeof row.jobId === "string" ? row.jobId : ""
      if (!jobId) return
      const status: IngestJobStatus =
        row.status === "queued" || row.status === "running" || row.status === "done" || row.status === "failed"
          ? row.status
          : "queued"
      const nextJob = {
        jobId,
        source: typeof row.source === "string" ? row.source : "",
        title: typeof row.title === "string" ? row.title : "",
        status,
        itemKey: typeof row.itemKey === "string" ? row.itemKey : null,
        duplicate: row.duplicate === true,
        error: typeof row.error === "string" ? row.error : null,
      }
      const existing = ingestJobs.value
      const idx = existing.findIndex((j) => j.jobId === jobId)
      ingestJobs.value =
        idx >= 0 ? existing.map((j, i) => (i === idx ? nextJob : j)) : [...existing, nextJob]
    })
    setExternalFileDragListener((payload) => {
      if (!payload || typeof payload !== "object") {
        externalDragActive.value = null
        return
      }
      const row = payload as {
        active?: unknown
        count?: unknown
        extensions?: unknown
        target?: unknown
        itemKey?: unknown
      }
      if (row.active === true) {
        externalDragActive.value = {
          count: typeof row.count === "number" ? row.count : 1,
          extensions: Array.isArray(row.extensions)
            ? row.extensions.filter((x): x is string => typeof x === "string")
            : [],
          target: row.target === "attachment" ? "attachment" : "global",
          itemKey: typeof row.itemKey === "string" ? row.itemKey : undefined,
        }
      } else {
        externalDragActive.value = null
      }
    })
    setExternalDropErrorListener((payload) => {
      showEditToast(extractExternalDropErrorMessage(payload))
    })
    if (startupInfo.initialLink) {
      applyDeepLink(startupInfo.initialLink)
    }
    return () => {
      window.removeEventListener("keydown", onKeyDown)
      setPdfShortcutListener(() => {})
      setPdfExcerptToNoteListener(() => {})
      setDeepLinkListener(() => {})
      setIngestProgressListener(() => {})
      setExternalFileDragListener(() => {})
      setExternalDropErrorListener(() => {})
    }
  }, [])

  const revision = vaultRevision.value
  useEffect(() => {
    if (!bridgeAvailable() && !__QUILLORE_DEV_PDF__) {
      void loadSampleFixtures()
      return
    }
    if (revision > 0 && lastVaultChange.value.source === "local") return
    void refreshLibrary()
  }, [revision])

  const preview = onboardingPreview()
  const phase = libraryPhase.value

  useEffect(() => {
    if (phase !== "loading") {
      flushPendingDeepLink()
    }
  }, [phase, revision])

  const [gate, setGate] = useState<"boot" | "onboarding" | "main">(() =>
    resolveBootGate(libraryPhase.value, Boolean(preview)),
  )

  useEffect(() => {
    if (preview || gate !== "boot") return
    if (phase === "loading") return
    setGate(resolveBootGate(phase, false))
  }, [phase, gate, preview])

  const appRef = useRef<HTMLDivElement>(null)
  const [viewportWidth, setViewportWidth] = useState<number>(() =>
    typeof window !== "undefined" ? window.innerWidth : 1280,
  )
  const [ReaderMod, setReaderMod] = useState<typeof ReaderComponent | null>(null)
  const [readerLoadError, setReaderLoadError] = useState<unknown | null>(null)
  const [readerImportAttempt, setReaderImportAttempt] = useState(0)

  useEffect(() => {
    setSidebarDrawerMode(isNarrowViewport)
  }, [isNarrowViewport])

  useEffect(() => {
    const syncViewport = () => {
      const next = Math.round(appRef.current?.getBoundingClientRect().width || window.innerWidth)
      setViewportWidth(next)
      setDeskDrawerMode(isDeskDrawerViewport(next))
      setSidebarDrawerMode(isNarrowViewportWidth(next))
    }
    syncViewport()
    window.addEventListener("resize", syncViewport)
    const root = appRef.current
    const observer =
      root && typeof ResizeObserver !== "undefined" ? new ResizeObserver(() => syncViewport()) : null
    if (observer && root) observer.observe(root)
    return () => {
      window.removeEventListener("resize", syncViewport)
      observer?.disconnect()
    }
  }, [gate])

  useEffect(() => {
    if (!startupInfo.standalone || ReaderMod || readerLoadError) return
    let cancelled = false
    void import("./components/Reader")
      .then((m) => {
        if (!cancelled) {
          setReaderLoadError(null)
          setReaderMod(() => m.Reader)
        }
      })
      .catch((error: unknown) => {
        if (cancelled) return
        console.error("[Quillore ErrorBoundary:Reader] Failed to load Reader", error)
        setReaderLoadError(error)
      })
    return () => {
      cancelled = true
    }
  }, [ReaderMod, readerLoadError, readerImportAttempt])

  const desktopSidebarOpen = !isNarrowViewport && !focusMode.value
  const sidebarPresence = useAnimatedPresence(desktopSidebarOpen)
  const sidebarCollapsed = !isNarrowViewport && focusMode.value && !sidebarPresence.mounted
  const sidebarClosing = !isNarrowViewport && focusMode.value && sidebarPresence.mounted
  const sidebarWasCollapsedRef = useRef(sidebarCollapsed)
  if (sidebarCollapsed) {
    sidebarWasCollapsedRef.current = true
  }
  const sidebarPresenceState = sidebarClosing
    ? "closing"
    : !isNarrowViewport && !focusMode.value && sidebarWasCollapsedRef.current
      ? "open"
      : undefined

  const { onPointerDown: beginResize } = usePaneResizeDrag({
    containerRef: appRef,
    cssVar: "--sidebar-w",
    disabled: focusMode.value,
    canStart: () => !focusMode.value,
    initDrag: (_event, root) => {
      const sidebarEl = root.querySelector(".sidebar") as HTMLElement | null
      const startSidebar = sidebarEl
        ? Math.round(sidebarEl.getBoundingClientRect().width)
        : (clampSidebarWidth(sidebarWidth.value, viewportWidth) ?? SIDEBAR_WIDTH_DEFAULT)
      return { initialValue: startSidebar, state: undefined }
    },
    computeValue: (moveEvent, { startX, initialValue }) => {
      const delta = moveEvent.clientX - startX
      const maxAllowed = getMaxSidebarWidth(window.innerWidth)
      return Math.round(Math.min(maxAllowed, Math.max(SIDEBAR_WIDTH_MIN, initialValue + delta)))
    },
    formatValue: (width) => `${width}px`,
    onCommit: (width) => setSidebarWidth(width),
  })

  let shell: ComponentChildren
  if (gate === "onboarding") {
    shell = (
      <LazyOverlay
        active
        load={loadOnboarding}
        paneName="Onboarding"
        variant="root"
        loadingFallback={
          <div className="library-gate">
            <StatusRegion as="p" className="reader-empty-title">
              {t("loadingStatus")}
            </StatusRegion>
          </div>
        }
        componentProps={{ preview, onDone: () => setGate("main") }}
      />
    )
  } else if (gate === "boot") {
    shell = (
      <div className="library-gate library-gate-skeleton">
        <LibraryBootSkeleton label={t("openingLibrary")} />
      </div>
    )
  } else if (startupInfo.standalone) {
    shell = (
      <>
        <div ref={appRef} className="app standalone" data-vault-revision={vaultRevision.value}>
          <SkipLink />
          {readerLoadError ? (
            <PaneErrorFallback
              paneName="Reader"
              error={readerLoadError}
              onRetry={() => {
                setReaderLoadError(null)
                setReaderImportAttempt((attempt) => attempt + 1)
              }}
            />
          ) : ReaderMod ? (
            <ReaderMod standalone />
          ) : (
            <div className="library-gate library-gate-skeleton">
              <StandaloneReaderSkeleton label={t("loadingStatus")} />
            </div>
          )}
        </div>
        <LazyOverlay
          active={editItemTarget.value !== null}
          load={loadEditItemModal}
          paneName="EditItemModal"
          onDismiss={closeEditItemModal}
        />
        <LazyOverlay
          active={commandPaletteOpen.value}
          load={loadCommandPalette}
          paneName="CommandPalette"
          onDismiss={closeCommandPalette}
        />
        <GlobalContextMenu />
      </>
    )
  } else {
    const appClass = [
      "app",
      "browse",
      sidebarCollapsed ? "focus" : "",
      sidebarClosing ? "sidebar-closing" : "",
    ]
      .filter(Boolean)
      .join(" ")

    const effectiveSidebarWidth = clampSidebarWidth(sidebarWidth.value, viewportWidth)
    const appStyle: Record<string, string> = {}
    if (!isNarrowViewport && effectiveSidebarWidth !== null) {
      appStyle["--sidebar-w"] = `${effectiveSidebarWidth}px`
    }

    shell = (
      <>
        <div ref={appRef} className={appClass} style={appStyle} data-vault-revision={vaultRevision.value}>
          <SkipLink />
          {isNarrowViewport ? (
            <SlideOverDrawer
              open={sidebarDrawerOpen.value}
              onClose={() => setSidebarDrawerOpen(false)}
              backdropClassName="sidebar-drawer-backdrop"
              panelClassName="sidebar-drawer-panel"
              ariaLabel={t("collections")}
            >
              <Collections inDrawer onCloseDrawer={() => setSidebarDrawerOpen(false)} />
            </SlideOverDrawer>
          ) : (
            <Collections
              presenceState={sidebarPresenceState}
              onTransitionEnd={sidebarPresence.onTransitionEnd}
            />
          )}
          <PaneErrorBoundary paneName="TopicDesk">
            <TopicDesk />
          </PaneErrorBoundary>
          <SidebarResizer onPointerDown={beginResize} />
        </div>
        <LazyOverlay
          active={settingsOpen.value}
          load={loadSettingsPanel}
          paneName="SettingsPanel"
          onDismiss={closeSettings}
        />
        <LazyOverlay
          active={addItemModalOpen.value}
          load={loadAddItemModal}
          paneName="AddItemModal"
          onDismiss={closeAddItemModal}
        />
        <LazyOverlay
          active={editItemTarget.value !== null}
          load={loadEditItemModal}
          paneName="EditItemModal"
          onDismiss={closeEditItemModal}
        />
        <LazyOverlay
          active={collectionModalState.value !== null}
          load={loadCollectionModal}
          paneName="CollectionModal"
          onDismiss={closeCollectionModal}
        />
        <LazyOverlay
          active={tagModalState.value !== null}
          load={loadTagModal}
          paneName="TagModal"
          onDismiss={closeTagModal}
        />
        <LazyOverlay
          active={batchTagModalKeys.value !== null && batchTagModalKeys.value.length > 0}
          load={loadBatchTagModal}
          paneName="BatchTagModal"
          onDismiss={closeBatchTagModal}
        />
        <LazyOverlay
          active={conflictsModalOpen.value}
          load={loadConflictsModal}
          paneName="ConflictsModal"
          onDismiss={closeConflictsModal}
        />
        <LazyOverlay
          active={commandPaletteOpen.value}
          load={loadCommandPalette}
          paneName="CommandPalette"
          onDismiss={closeCommandPalette}
        />
        <GlobalContextMenu />
        <IngestQueuePill />
        {externalDragActive.value && externalDragActive.value.target !== "attachment" ? (
          <div className="external-drop-overlay" aria-hidden="true">
            <div className="external-drop-card">
              <FolderIcon size={28} />
              <strong>{t("dropFilesHint")}</strong>
              <span>{t("dropFilesSub")}</span>
            </div>
          </div>
        ) : null}
      </>
    )
  }

  return (
    <>
      {shell}
      <ConfirmDialog />
      <div className="toast-layer" data-toast-layer="" data-inert-exempt="">
        <EditToast />
      </div>
      <LiveAnnouncer />
    </>
  )
}
