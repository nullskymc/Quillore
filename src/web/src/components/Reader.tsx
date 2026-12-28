import { Button, TextField } from "@radix-ui/themes"
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "preact/hooks"
import { AccessibleIconButton } from "./a11y/AccessibleIconButton"
import type { PdfAnnotation } from "../annotations-state"
import { bridgeAvailable, callBridge } from "../bridge"
import { prefetchCommandPalette, prefetchNotionNoteEditor } from "../lib/chunk-prefetch"
import { getPdfController, invokePdfController } from "../lib/pdfController"
import { handleReaderEscape, isReaderEscapeBlocked, restoreReaderFocus } from "../lib/reader-escape"
import { clampCompanionWidth, isCompanionDrawerViewport, useNarrowViewport } from "../lib/viewport"
import { attachPdfToItem, isAttachPdfPending, openEditItemModal, showEditToast } from "../edit-state"
import { t } from "../i18n"
import { attachmentKind, authorFull, bibtex, citeKey, kindLabel, primaryPdf, splitPaperTitle } from "../library"
import {
  COMPANION_WIDTH_MAX,
  COMPANION_WIDTH_MIN,
  companionDrawerMode,
  companionDrawerOpen,
  companionOpen,
  companionTab,
  companionWidth,
  focusChild,
  focusedChildKey,
  openCompanionTab,
  outlineSidebarOpen,
  readerPage,
  resetCompanionWidth,
  setCompanionDrawerMode,
  setCompanionOpen,
  setCompanionWidth,
  setOutlineSidebarOpen,
  studioFindOpen,
  studioItem,
  studioPdfState,
  toggleCompanionPane,
} from "../state"
import type { LibraryItem } from "../types"
import { copyToClipboard, safeExternalUrl } from "./Annotations"
import { CompanionPane } from "./CompanionPane"
import { DisclosureIconButton } from "./a11y/DisclosureIconButton"
import { MenuTriggerButton } from "./a11y/MenuTriggerButton"
import { PaneResizer } from "./a11y/PaneResizer"
import { MAIN_CONTENT_ID } from "./a11y/SkipLink"
import { usePaneResizeDrag } from "./a11y/usePaneResizeDrag"
import { openContextMenuAt, useContextMenuTriggerState } from "./ContextMenu"
import {
  ChevronIcon,
  ChevronLeftIcon,
  ChevronRightIcon,
  CopyIcon,
  CropIcon,
  DocIcon,
  InfoIcon,
  OutlineIcon,
  PanelRightIcon,
  PaperclipIcon,
  SearchIcon,
} from "./Icons"
import { PdfView, type PdfViewControlsHandle } from "./PdfView"
import { PaneErrorBoundary } from "./PaneErrorBoundary"
import { SlideOverDrawer } from "./SlideOverDrawer"

const READER_ATTACHMENT_MENU_ID = "reader-attachment-menu"
const READER_VIEW_PAPER_MENU_ID = "reader-view-paper-menu"
const READER_CITE_MENU_ID = "reader-cite-menu"

function NoPdfStudioStage({ item }: { item: LibraryItem }) {
  const attachPdfPending = isAttachPdfPending(item.key)
  return (
    <div className="studio-no-pdf">
      <div className="studio-no-pdf-card">
        <p className="kicker">
          <span className="kind">{kindLabel(item.kind)}</span>
          {item.venue ? <span>{item.venue}</span> : null}
          {item.year > 0 ? <span>{item.year}</span> : null}
        </p>
        <h1>{item.title}</h1>
        <p className="authors">{authorFull(item.authors)}</p>
        {item.abstract.trim() ? <p className="prose">{item.abstract}</p> : <p className="muted">{t("noAbstract")}</p>}
        <div className="studio-no-pdf-actions">
          <Button
            type="button"
            size="2"
            variant="solid"
            disabled={attachPdfPending}
            aria-busy={attachPdfPending ? "true" : undefined}
            onClick={() => void attachPdfToItem(item.key)}
          >
            <PaperclipIcon size={13} />
            {t("attachPdf")}
          </Button>
        </div>
      </div>
    </div>
  )
}

function EmptyStudio() {
  return (
    <div className="reader-empty">
      <p className="reader-empty-title">{t("itemNotFound")}</p>
    </div>
  )
}

interface PageEditControlsHandle {
  isEditingPage: () => boolean
  cancelPageEdit: () => void
}

function ReaderCenterPdfControls({
  hasActivePdf,
  viewAndPaperExpanded,
  viewAndPaperControls,
  pageEditControlsRef,
  findButtonRef,
  readerShellRef,
}: {
  hasActivePdf: boolean
  viewAndPaperExpanded: boolean
  viewAndPaperControls: string | undefined
  pageEditControlsRef: { current: PageEditControlsHandle | null }
  findButtonRef: { current: HTMLButtonElement | null }
  readerShellRef: { current: HTMLElement | null }
}) {
  const pdfState = studioPdfState.value
  const pdfReady = hasActivePdf && pdfState.phase === "ready"
  const pdfCapabilities = getPdfController()?.capabilities ?? { autoCrop: false, areaSelect: false }
  const [editingPage, setEditingPage] = useState(false)
  const [pageDraft, setPageDraft] = useState("1")
  const pageInputRef = useRef<HTMLInputElement>(null)
  const pageButtonRef = useRef<HTMLButtonElement>(null)
  const restorePageBtnFocusRef = useRef(false)
  const suppressPageBlurRef = useRef(false)
  const editingPageRef = useRef(editingPage)
  editingPageRef.current = editingPage
  const zoomPercentLabel = pdfReady ? `${Math.round(pdfState.scale * 100)}%` : "100%"

  function beginPageEdit() {
    if (!pdfReady) return
    suppressPageBlurRef.current = false
    restorePageBtnFocusRef.current = false
    setPageDraft(String(pdfState.currentPage))
    setEditingPage(true)
    requestAnimationFrame(() => {
      pageInputRef.current?.focus()
      pageInputRef.current?.select()
    })
  }

  function cancelPageEdit() {
    suppressPageBlurRef.current = true
    restorePageBtnFocusRef.current = true
    setEditingPage(false)
  }

  function commitPageEdit(options?: { restoreFocus?: boolean }) {
    const restoreFocus = options?.restoreFocus === true
    if (restoreFocus) {
      suppressPageBlurRef.current = true
      restorePageBtnFocusRef.current = true
    }
    setEditingPage(false)
    const num = Number.parseInt(pageDraft.trim(), 10)
    if (!Number.isFinite(num) || num < 1) return
    const clamped = pdfState.pageCount > 0 ? Math.min(pdfState.pageCount, num) : num
    void invokePdfController("goToPage", (ctrl) => ctrl.goToPage(clamped))
  }

  const cancelPageEditRef = useRef(cancelPageEdit)
  cancelPageEditRef.current = cancelPageEdit

  useLayoutEffect(() => {
    if (editingPage || !restorePageBtnFocusRef.current) return
    restorePageBtnFocusRef.current = false
    restoreReaderFocus(pageButtonRef.current, [findButtonRef.current, readerShellRef.current])
  }, [editingPage, findButtonRef, readerShellRef])

  useEffect(() => {
    pageEditControlsRef.current = {
      isEditingPage: () => editingPageRef.current,
      cancelPageEdit: () => cancelPageEditRef.current(),
    }
    return () => {
      pageEditControlsRef.current = null
    }
  }, [pageEditControlsRef])
  function openViewAndPaperMenu(event: MouseEvent) {
    if (!pdfReady) return
    const triggerElement = event.currentTarget as HTMLElement
    const rect = triggerElement.getBoundingClientRect()
    openContextMenuAt(
      rect.left,
      rect.bottom + 4,
      [
        {
          type: "item",
          label: t("zoomIn"),
          onSelect: () => void invokePdfController("zoom", (ctrl) => ctrl.zoom({ action: "in" })),
        },
        {
          type: "item",
          label: t("zoomOut"),
          onSelect: () => void invokePdfController("zoom", (ctrl) => ctrl.zoom({ action: "out" })),
        },
        {
          type: "item",
          label: t("resetZoom100"),
          checked: pdfState.zoomMode === "manual" && Math.abs(pdfState.scale - 1) < 0.02,
          onSelect: () => void invokePdfController("zoom", (ctrl) => ctrl.zoom({ mode: "actual" })),
        },
        {
          type: "item",
          label: t("fitWidth"),
          checked: pdfState.zoomMode === "fit-width",
          onSelect: () => void invokePdfController("zoom", (ctrl) => ctrl.zoom({ mode: "fit-width" })),
        },
        {
          type: "item",
          label: t("fitPage"),
          checked: pdfState.zoomMode === "fit-page",
          onSelect: () => void invokePdfController("zoom", (ctrl) => ctrl.zoom({ mode: "fit-page" })),
        },
        { type: "separator" },
        {
          type: "item",
          label: t("pdfDisplaySingle"),
          checked: pdfState.displayMode !== "twoUp",
          onSelect: () =>
            void invokePdfController("setViewOptions", (ctrl) => ctrl.setViewOptions({ displayMode: "single" })),
        },
        {
          type: "item",
          label: t("pdfDisplayTwoUp"),
          checked: pdfState.displayMode === "twoUp",
          onSelect: () =>
            void invokePdfController("setViewOptions", (ctrl) => ctrl.setViewOptions({ displayMode: "twoUp" })),
        },
        ...(pdfCapabilities.autoCrop
          ? [
              { type: "separator" as const },
              {
                type: "item" as const,
                label: t("autoCropMargins"),
                checked: pdfState.autoCrop === true,
                onSelect: () =>
                  void invokePdfController("setViewOptions", (ctrl) =>
                    ctrl.setViewOptions({ autoCrop: !(pdfState.autoCrop === true) }),
                  ),
              },
            ]
          : []),
        { type: "separator" },
        {
          type: "item",
          label: t("paperToneWarmMatte"),
          checked: pdfState.paperTone === "warmMatte" || !pdfState.paperTone,
          onSelect: () =>
            void invokePdfController("setViewOptions", (ctrl) => ctrl.setViewOptions({ paperTone: "warmMatte" })),
        },
        {
          type: "item",
          label: t("paperTonePureWhite"),
          checked: pdfState.paperTone === "pureWhite",
          onSelect: () =>
            void invokePdfController("setViewOptions", (ctrl) => ctrl.setViewOptions({ paperTone: "pureWhite" })),
        },
        {
          type: "item",
          label: t("paperToneSmartDark"),
          checked: pdfState.paperTone === "smartDark",
          onSelect: () =>
            void invokePdfController("setViewOptions", (ctrl) => ctrl.setViewOptions({ paperTone: "smartDark" })),
        },
        { type: "separator" },
        {
          type: "item",
          label: t("rotateLeft"),
          onSelect: () =>
            void invokePdfController("setViewOptions", (ctrl) => ctrl.setViewOptions({ rotateDelta: -90 })),
        },
        {
          type: "item",
          label: t("rotateRight"),
          onSelect: () =>
            void invokePdfController("setViewOptions", (ctrl) => ctrl.setViewOptions({ rotateDelta: 90 })),
        },
      ],
      {
        triggerId: READER_VIEW_PAPER_MENU_ID,
        menuId: READER_VIEW_PAPER_MENU_ID,
        triggerElement,
      },
    )
  }

  return (
    <div className="studio-top-center">
      <div className="studio-history-group">
        <AccessibleIconButton
          size="1"
          variant="ghost"
          color="gray"
          label={t("jumpBack")}
          disabled={!pdfReady || !pdfState.canGoBack}
          onClick={() => void invokePdfController("goBack", (ctrl) => ctrl.goBack())}
        >
          <ChevronLeftIcon size={13} />
        </AccessibleIconButton>
        <AccessibleIconButton
          size="1"
          variant="ghost"
          color="gray"
          label={t("jumpForward")}
          disabled={!pdfReady || !pdfState.canGoForward}
          onClick={() => void invokePdfController("goForward", (ctrl) => ctrl.goForward())}
        >
          <ChevronRightIcon size={13} />
        </AccessibleIconButton>
      </div>

      {editingPage ? (
        <form
          className="studio-page-form"
          onSubmit={(event) => {
            event.preventDefault()
            commitPageEdit({ restoreFocus: true })
          }}
        >
          <TextField.Root
            ref={pageInputRef}
            size="1"
            type="text"
            inputMode="numeric"
            className="studio-page-input"
            value={pageDraft}
            aria-label={t("goToPageLabel")}
            title={t("pageInputHint")}
            onInput={(e) => setPageDraft((e.currentTarget as HTMLInputElement).value)}
            onBlur={() => {
              if (suppressPageBlurRef.current) {
                suppressPageBlurRef.current = false
                return
              }
              commitPageEdit({ restoreFocus: false })
            }}
            onKeyDown={(e) => {
              if (e.key === "Escape" && !e.isComposing && !e.defaultPrevented && !isReaderEscapeBlocked()) {
                e.preventDefault()
                e.stopPropagation()
                cancelPageEdit()
              }
            }}
          />
          <span className="studio-page-total">/ {pdfState.pageCount}</span>
        </form>
      ) : (
        <Button
          ref={pageButtonRef}
          type="button"
          size="1"
          variant="ghost"
          color="gray"
          className="studio-page-btn"
          disabled={!pdfReady || pdfState.pageCount === 0}
          title={t("pageInputHint")}
          onClick={beginPageEdit}
        >
          {pdfReady && pdfState.pageCount > 0 ? `${pdfState.currentPage} / ${pdfState.pageCount}` : "—"}
        </Button>
      )}

      <MenuTriggerButton
        size="1"
        variant="soft"
        color="gray"
        disabled={!pdfReady}
        title={t("viewAndPaperMenu")}
        label={t("viewAndPaperMenu")}
        visibleLabel={zoomPercentLabel}
        expanded={viewAndPaperExpanded}
        controls={viewAndPaperControls}
        onClick={openViewAndPaperMenu}
      >
        <span>{zoomPercentLabel}</span>
        <ChevronIcon open={false} size={10} />
      </MenuTriggerButton>
    </div>
  )
}

function ReaderRightPdfActions({
  hasActivePdf,
  findButtonRef,
  pdfControlsRef,
}: {
  hasActivePdf: boolean
  findButtonRef: { current: HTMLButtonElement | null }
  pdfControlsRef: { current: PdfViewControlsHandle | null }
}) {
  const pdfState = studioPdfState.value
  const pdfReady = hasActivePdf && pdfState.phase === "ready"
  const outlineOpen = outlineSidebarOpen.value
  const findOpen = studioFindOpen.value
  const pdfCapabilities = getPdfController()?.capabilities ?? { autoCrop: false, areaSelect: false }

  return (
    <>
      <AccessibleIconButton
        size="1"
        variant={outlineOpen ? "soft" : "ghost"}
        color={outlineOpen ? "indigo" : "gray"}
        aria-pressed={outlineOpen}
        title={outlineOpen ? t("hideOutline") : t("showOutline")}
        label={t("outline")}
        disabled={!pdfReady}
        onClick={() => setOutlineSidebarOpen(!outlineOpen)}
      >
        <OutlineIcon size={14} />
      </AccessibleIconButton>
      <AccessibleIconButton
        ref={findButtonRef}
        size="1"
        variant={findOpen ? "soft" : "ghost"}
        color={findOpen ? "indigo" : "gray"}
        aria-pressed={findOpen}
        label={t("findInPdf")}
        disabled={!pdfReady}
        onPointerEnter={prefetchCommandPalette}
        onMouseEnter={prefetchCommandPalette}
        onFocus={prefetchCommandPalette}
        onClick={() => {
          if (findOpen) {
            if (pdfControlsRef.current) {
              pdfControlsRef.current.closeFind()
            } else {
              studioFindOpen.value = false
            }
          } else {
            window.dispatchEvent(new CustomEvent("quillore:pdf-find"))
          }
        }}
      >
        <SearchIcon size={14} />
      </AccessibleIconButton>
      {pdfCapabilities.areaSelect ? (
        <AccessibleIconButton
          size="1"
          variant={pdfState.areaSelectMode ? "soft" : "ghost"}
          color={pdfState.areaSelectMode ? "indigo" : "gray"}
          aria-pressed={pdfState.areaSelectMode === true}
          label={t("areaSelectTool")}
          disabled={!pdfReady}
          onClick={() =>
            void invokePdfController("setViewOptions", (ctrl) =>
              ctrl.setViewOptions({ areaSelectMode: !pdfState.areaSelectMode }),
            )
          }
        >
          <CropIcon size={14} />
        </AccessibleIconButton>
      ) : null}
    </>
  )
}

export function Reader({ standalone = true }: { standalone?: boolean } = {}) {
  const isNarrowViewport = useNarrowViewport()
  const item = studioItem.value
  const isCompanionDrawer = companionDrawerMode.value
  const companion = isCompanionDrawer ? companionDrawerOpen.value : companionOpen.value
  const activeCompTab = companionTab.value

  const [containerWidth, setContainerWidth] = useState<number>(() =>
    typeof window !== "undefined" ? window.innerWidth : 1280,
  )
  const studioBodyRef = useRef<HTMLDivElement>(null)
  const findButtonRef = useRef<HTMLButtonElement>(null)
  const readerShellRef = useRef<HTMLElement>(null)
  const pdfControlsRef = useRef<PdfViewControlsHandle>(null)
  const pageEditControlsRef = useRef<PageEditControlsHandle | null>(null)

  useEffect(() => {
    const onDocumentKeyDown = (event: KeyboardEvent) => {
      handleReaderEscape(event, {
        isEditingPage: () => Boolean(pageEditControlsRef.current?.isEditingPage()),
        cancelPageEdit: () => {
          pageEditControlsRef.current?.cancelPageEdit()
        },
        isFindOpen: () => studioFindOpen.value,
        closeFind: () => {
          if (pdfControlsRef.current) {
            pdfControlsRef.current.closeFind()
          } else {
            studioFindOpen.value = false
          }
        },
        hasNotice: () => Boolean(pdfControlsRef.current?.hasNotice()),
        dismissNotice: () => {
          pdfControlsRef.current?.dismissNotice()
        },
      })
    }
    document.addEventListener("keydown", onDocumentKeyDown)
    return () => document.removeEventListener("keydown", onDocumentKeyDown)
  }, [])
  const effectiveCompanionWidth = clampCompanionWidth(companionWidth.value, containerWidth)
  const maxCompanionWidth = Math.max(
    COMPANION_WIDTH_MIN,
    Math.min(COMPANION_WIDTH_MAX, Math.round(containerWidth * 0.68)),
  )
  const showCompanionResizer = Boolean(item && companion && !isCompanionDrawer)

  const { onPointerDown: beginCompanionResize } = usePaneResizeDrag({
    containerRef: studioBodyRef,
    cssVar: "--companion-w",
    disabled: !showCompanionResizer,
    initDrag: (_event, body) => {
      const rect = body.getBoundingClientRect()
      const maxAllowed = Math.max(
        COMPANION_WIDTH_MIN,
        Math.min(COMPANION_WIDTH_MAX, Math.round(rect.width * 0.68)),
      )
      return {
        initialValue: effectiveCompanionWidth,
        state: { right: rect.right, maxAllowed },
      }
    },
    computeValue: (moveEvent, { state }) =>
      Math.round(Math.min(state.maxAllowed, Math.max(COMPANION_WIDTH_MIN, state.right - moveEvent.clientX))),
    formatValue: (width) => `${width}px`,
    onCommit: (width) => setCompanionWidth(width),
  })

  useEffect(() => {
    const syncContainer = () => {
      const next = Math.round(studioBodyRef.current?.getBoundingClientRect().width || window.innerWidth)
      setContainerWidth(next)
      setCompanionDrawerMode(isCompanionDrawerViewport(next))
    }
    syncContainer()
    window.addEventListener("resize", syncContainer)
    const body = studioBodyRef.current
    const observer =
      body && typeof ResizeObserver !== "undefined" ? new ResizeObserver(() => syncContainer()) : null
    if (observer && body) observer.observe(body)
    return () => {
      window.removeEventListener("resize", syncContainer)
      observer?.disconnect()
    }
  }, [])

  useEffect(() => {
    if (!standalone) return
    const nextTitle = item?.title?.trim() || "Quillore"
    document.title = nextTitle
    if (bridgeAvailable()) {
      void callBridge("window.setTitle", { title: nextTitle }).catch(() => {})
    }
  }, [standalone, item?.title])

  const pdfAttachments = useMemo(
    () => (item ? item.attachments.filter((att) => attachmentKind(att) === "pdf") : []),
    [item?.attachments],
  )
  const activePdf = useMemo(() => {
    if (!item) return null
    const focused = focusedChildKey.value
    if (focused) {
      const matched = pdfAttachments.find((a) => a.key === focused)
      if (matched) return matched
    }
    return primaryPdf(item)
  }, [item, pdfAttachments, focusedChildKey.value])

  const shortTitle = item ? splitPaperTitle(item.title).shortName || item.title : "Quillore"

  const attachmentMenu = useContextMenuTriggerState(READER_ATTACHMENT_MENU_ID)
  const viewAndPaperMenu = useContextMenuTriggerState(READER_VIEW_PAPER_MENU_ID)
  const citeMenu = useContextMenuTriggerState(READER_CITE_MENU_ID)

  function openAttachmentPicker(event: MouseEvent) {
    if (!item || pdfAttachments.length <= 1) return
    const triggerElement = event.currentTarget as HTMLElement
    const rect = triggerElement.getBoundingClientRect()
    openContextMenuAt(
      rect.left,
      rect.bottom + 4,
      pdfAttachments.map((att) => ({
        type: "item" as const,
        label: att.title || att.filename || "PDF",
        checked: activePdf?.key === att.key,
        onSelect: () => focusChild(att.key),
      })),
      {
        triggerId: READER_ATTACHMENT_MENU_ID,
        menuId: READER_ATTACHMENT_MENU_ID,
        triggerElement,
      },
    )
  }

  const handleCloseCompanion = useCallback(() => {
    setCompanionOpen(false)
  }, [])

  const jumpPage = useCallback((page: number) => {
    void invokePdfController("goToPage", (ctrl) => ctrl.goToPage(page))
  }, [])

  const focusAnnotation = useCallback((ann: PdfAnnotation) => {
    void invokePdfController("focusAnnotation", (ctrl) => ctrl.focusAnnotation(ann.key))
  }, [])

  function openCiteMenu(event: MouseEvent) {
    if (!item) return
    const triggerElement = event.currentTarget as HTMLElement
    const rect = triggerElement.getBoundingClientRect()
    const key = citeKey(item)
    const extUrl =
      safeExternalUrl(item.url) ??
      (item.doi ? `https://doi.org/${item.doi}` : item.arxiv ? `https://arxiv.org/abs/${item.arxiv}` : null)
    openContextMenuAt(
      rect.left,
      rect.bottom + 4,
      [
      {
        type: "item",
        label: t("copyCiteKey"),
        onSelect: () => {
          void copyToClipboard(`\\cite{${key}}`)
          showEditToast(t("copied"))
        },
      },
      {
        type: "item",
        label: t("citePandoc"),
        onSelect: () => {
          void copyToClipboard(`[@${key}]`)
          showEditToast(t("copied"))
        },
      },
      {
        type: "item",
        label: t("copyBibtex"),
        onSelect: () => {
          void copyToClipboard(bibtex(item))
          showEditToast(t("copied"))
        },
      },
      {
        type: "item",
        label: t("copyAgentRef"),
        onSelect: () => {
          void copyToClipboard(`[[${key}]] (quillore://open?item=${item.key})`)
          showEditToast(t("copied"))
        },
      },
      { type: "separator" },
      ...(extUrl
        ? [
            {
              type: "item" as const,
              label: t("openLink"),
              onSelect: () => {
                if (bridgeAvailable()) {
                  void callBridge("system.openExternal", { url: extUrl }).catch(() => {})
                } else {
                  window.open(extUrl, "_blank", "noopener,noreferrer")
                }
              },
            },
          ]
        : []),
      ...(bridgeAvailable()
        ? [
            {
              type: "item" as const,
              label: t("revealInFinder"),
              onSelect: () => void callBridge("items.reveal", { itemKey: item.key }).catch(() => {}),
            },
          ]
        : []),
      {
        type: "item",
        label: t("editItemInfoDots"),
        onSelect: () => openEditItemModal(item),
      },
      ],
      {
        triggerId: READER_CITE_MENU_ID,
        menuId: READER_CITE_MENU_ID,
        triggerElement,
      },
    )
  }

  return (
    <main
      id={MAIN_CONTENT_ID}
      ref={readerShellRef}
      tabIndex={-1}
      className={standalone ? "studio-shell standalone" : "studio-shell"}
      aria-label={t("readerAria")}
    >
      <header className="studio-topbar">
        <div className="studio-top-left">
          {item ? (
            standalone && Boolean(activePdf) ? (
              <h1 className="studio-standalone-title" title={item.title}>
                {shortTitle}
              </h1>
            ) : (
              <span className="studio-standalone-title" title={item.title}>
                {shortTitle}
              </span>
            )
          ) : null}

          {pdfAttachments.length > 1 && activePdf ? (
            <MenuTriggerButton
              size="1"
              variant="soft"
              color="gray"
              expanded={attachmentMenu.expanded}
              controls={attachmentMenu.controls}
              onClick={openAttachmentPicker}
            >
              <DocIcon size={12} />
              <span>{activePdf.title || activePdf.filename || "PDF"}</span>
              <ChevronIcon open={false} size={10} />
            </MenuTriggerButton>
          ) : null}
        </div>

        <ReaderCenterPdfControls
          hasActivePdf={Boolean(activePdf)}
          viewAndPaperExpanded={viewAndPaperMenu.expanded}
          viewAndPaperControls={viewAndPaperMenu.controls}
          pageEditControlsRef={pageEditControlsRef}
          findButtonRef={findButtonRef}
          readerShellRef={readerShellRef}
        />

        <div className="studio-top-right">
          <ReaderRightPdfActions
            hasActivePdf={Boolean(activePdf)}
            findButtonRef={findButtonRef}
            pdfControlsRef={pdfControlsRef}
          />

          {item ? (
            <>
              <MenuTriggerButton
                size="1"
                variant="soft"
                color="gray"
                expanded={citeMenu.expanded}
                controls={citeMenu.controls}
                title={t("copyCitation")}
                aria-label={t("quickCite")}
                onClick={openCiteMenu}
              >
                <CopyIcon size={12} />
                <span>{t("quickCite")}</span>
                <ChevronIcon open={false} size={10} />
              </MenuTriggerButton>
              <AccessibleIconButton
                size="1"
                variant={companion && activeCompTab === "overview" ? "soft" : "ghost"}
                color={companion && activeCompTab === "overview" ? "indigo" : "gray"}
                aria-pressed={companion && activeCompTab === "overview"}
                label={t("companionTabOverview")}
                onClick={() => {
                  if (companion && activeCompTab === "overview") {
                    setCompanionOpen(false)
                  } else {
                    openCompanionTab("overview")
                  }
                }}
              >
                <InfoIcon size={14} />
              </AccessibleIconButton>
            </>
          ) : null}

          <DisclosureIconButton
            size="1"
            variant={companion && isCompanionDrawer ? "soft" : "ghost"}
            color={companion && isCompanionDrawer ? "indigo" : "gray"}
            expanded={companion}
            label={t("companionToggle")}
            onPointerEnter={prefetchNotionNoteEditor}
            onMouseEnter={prefetchNotionNoteEditor}
            onFocus={prefetchNotionNoteEditor}
            onClick={toggleCompanionPane}
          >
            <PanelRightIcon size={15} />
          </DisclosureIconButton>
        </div>
      </header>

      <div
        ref={studioBodyRef}
        className="studio-body"
        style={isNarrowViewport ? undefined : { "--companion-w": `${effectiveCompanionWidth}px` }}
      >
        <div className="studio-main-stage">
          {!item ? (
            <EmptyStudio />
          ) : activePdf ? (
            <PaneErrorBoundary key={item.key} paneName="PdfView">
              <PdfView
                item={item}
                initialPage={readerPage.value}
                controlsRef={pdfControlsRef}
                findTriggerRef={findButtonRef}
                fallbackFocusRef={readerShellRef}
              />
            </PaneErrorBoundary>
          ) : (
            <NoPdfStudioStage item={item} />
          )}
        </div>
        {showCompanionResizer ? (
          <PaneResizer
            className="companion-resizer"
            label={t("resizeCompanion")}
            title={t("resizeTitle")}
            value={effectiveCompanionWidth}
            min={COMPANION_WIDTH_MIN}
            max={maxCompanionWidth}
            getMax={() => {
              const body = studioBodyRef.current
              if (!body) return COMPANION_WIDTH_MAX
              return Math.max(
                COMPANION_WIDTH_MIN,
                Math.min(COMPANION_WIDTH_MAX, Math.round(body.getBoundingClientRect().width * 0.68)),
              )
            }}
            step={16}
            largeStep={64}
            invertHorizontal
            onChange={(next) => setCompanionWidth(next)}
            onReset={resetCompanionWidth}
            onPointerDown={beginCompanionResize}
          />
        ) : null}
        {item ? (
          <SlideOverDrawer
            open={companion}
            asDrawer={isCompanionDrawer}
            keepMounted
            onClose={handleCloseCompanion}
            backdropClassName="companion-drawer-backdrop"
            panelClassName="companion-pane is-drawer"
            inlinePanelClassName="companion-pane"
            panelStyle={
              isCompanionDrawer && !isNarrowViewport
                ? { "--companion-w": `${effectiveCompanionWidth}px` }
                : undefined
            }
            ariaLabel={t("companionToggle")}
          >
            <PaneErrorBoundary
              key={item.key}
              paneName="CompanionPane"
              onDismiss={isCompanionDrawer ? handleCloseCompanion : undefined}
            >
              <CompanionPane
                item={item}
                attachmentKey={activePdf?.key ?? null}
                width={isNarrowViewport ? null : effectiveCompanionWidth}
                open={companion}
                isDrawer={isCompanionDrawer}
                keepMounted
                onClose={handleCloseCompanion}
                onJumpPage={jumpPage}
                onFocusAnnotation={focusAnnotation}
              />
            </PaneErrorBoundary>
          </SlideOverDrawer>
        ) : null}
      </div>
    </main>
  )
}
