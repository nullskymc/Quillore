import { Button, IconButton, TextField } from "@radix-ui/themes"
import { useEffect, useMemo, useRef, useState } from "preact/hooks"
import type { PdfAnnotation } from "../annotations-state"
import { bridgeAvailable, callBridge } from "../bridge"
import { getPdfController, invokePdfController } from "../lib/pdfController"
import { clampCompanionWidth, isCompanionDrawerViewport, useNarrowViewport } from "../lib/viewport"
import { attachPdfToItem, openEditItemModal, showEditToast } from "../edit-state"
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
import { getContextMenuTriggerState, openContextMenuAt } from "./ContextMenu"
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
import { PdfView } from "./PdfView"
import { PaneErrorBoundary } from "./PaneErrorBoundary"
import { SlideOverDrawer } from "./SlideOverDrawer"

const READER_ATTACHMENT_MENU_ID = "reader-attachment-menu"
const READER_VIEW_PAPER_MENU_ID = "reader-view-paper-menu"
const READER_CITE_MENU_ID = "reader-cite-menu"

function NoPdfStudioStage({ item }: { item: LibraryItem }) {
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
          <Button type="button" size="2" variant="solid" onClick={() => void attachPdfToItem(item.key)}>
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

export function Reader({ standalone = true }: { standalone?: boolean } = {}) {
  const isNarrowViewport = useNarrowViewport()
  const item = studioItem.value
  const pdfState = studioPdfState.value
  const isCompanionDrawer = companionDrawerMode.value
  const companion = isCompanionDrawer ? companionDrawerOpen.value : companionOpen.value
  const outlineOpen = outlineSidebarOpen.value
  const findOpen = studioFindOpen.value
  const activeCompTab = companionTab.value

  const [editingPage, setEditingPage] = useState(false)
  const [pageDraft, setPageDraft] = useState("1")
  const [resizingCompanion, setResizingCompanion] = useState(false)
  const [containerWidth, setContainerWidth] = useState<number>(() =>
    typeof window !== "undefined" ? window.innerWidth : 1280,
  )
  const pageInputRef = useRef<HTMLInputElement>(null)
  const studioBodyRef = useRef<HTMLDivElement>(null)
  const effectiveCompanionWidth = clampCompanionWidth(companionWidth.value, containerWidth)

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

  const pdfReady = Boolean(activePdf) && pdfState.phase === "ready"
  const pdfCapabilities = getPdfController()?.capabilities ?? { autoCrop: false, areaSelect: false }
  const shortTitle = item ? splitPaperTitle(item.title).shortName || item.title : "Quillore"

  function beginPageEdit() {
    if (!pdfReady) return
    setPageDraft(String(pdfState.currentPage))
    setEditingPage(true)
    requestAnimationFrame(() => {
      pageInputRef.current?.focus()
      pageInputRef.current?.select()
    })
  }

  function commitPageEdit() {
    setEditingPage(false)
    const num = Number.parseInt(pageDraft.trim(), 10)
    if (!Number.isFinite(num) || num < 1) return
    const clamped = pdfState.pageCount > 0 ? Math.min(pdfState.pageCount, num) : num
    void invokePdfController("goToPage", (ctrl) => ctrl.goToPage(clamped))
  }

  const attachmentMenu = getContextMenuTriggerState(READER_ATTACHMENT_MENU_ID)
  const viewAndPaperMenu = getContextMenuTriggerState(READER_VIEW_PAPER_MENU_ID)
  const citeMenu = getContextMenuTriggerState(READER_CITE_MENU_ID)
  const zoomPercentLabel = pdfReady ? `${Math.round(pdfState.scale * 100)}%` : "100%"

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

  function jumpPage(page: number) {
    void invokePdfController("goToPage", (ctrl) => ctrl.goToPage(page))
  }

  function focusAnnotation(ann: PdfAnnotation) {
    void invokePdfController("focusAnnotation", (ctrl) => ctrl.focusAnnotation(ann.key))
  }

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

        <div className="studio-top-center">
          <div className="studio-history-group">
            <IconButton
              type="button"
              size="1"
              variant="ghost"
              color="gray"
              title={t("jumpBack")}
              aria-label={t("jumpBack")}
              disabled={!pdfReady || !pdfState.canGoBack}
              onClick={() => void invokePdfController("goBack", (ctrl) => ctrl.goBack())}
            >
              <ChevronLeftIcon size={13} />
            </IconButton>
            <IconButton
              type="button"
              size="1"
              variant="ghost"
              color="gray"
              title={t("jumpForward")}
              aria-label={t("jumpForward")}
              disabled={!pdfReady || !pdfState.canGoForward}
              onClick={() => void invokePdfController("goForward", (ctrl) => ctrl.goForward())}
            >
              <ChevronRightIcon size={13} />
            </IconButton>
          </div>

          {editingPage ? (
            <form
              className="studio-page-form"
              onSubmit={(event) => {
                event.preventDefault()
                commitPageEdit()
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
                onBlur={commitPageEdit}
                onKeyDown={(e) => {
                  if (e.key === "Escape") {
                    e.preventDefault()
                    setEditingPage(false)
                  }
                }}
              />
              <span className="studio-page-total">/ {pdfState.pageCount}</span>
            </form>
          ) : (
            <Button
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
            aria-label={`${t("viewAndPaperMenu")} (${zoomPercentLabel})`}
            expanded={viewAndPaperMenu.expanded}
            controls={viewAndPaperMenu.controls}
            onClick={openViewAndPaperMenu}
          >
            <span>{zoomPercentLabel}</span>
            <ChevronIcon open={false} size={10} />
          </MenuTriggerButton>
        </div>

        <div className="studio-top-right">
          <IconButton
            type="button"
            size="1"
            variant={outlineOpen ? "soft" : "ghost"}
            color={outlineOpen ? "indigo" : "gray"}
            aria-pressed={outlineOpen}
            title={outlineOpen ? t("hideOutline") : t("showOutline")}
            aria-label={t("outline")}
            disabled={!pdfReady}
            onClick={() => setOutlineSidebarOpen(!outlineOpen)}
          >
            <OutlineIcon size={14} />
          </IconButton>
          <IconButton
            type="button"
            size="1"
            variant={findOpen ? "soft" : "ghost"}
            color={findOpen ? "indigo" : "gray"}
            aria-pressed={findOpen}
            title={t("findInPdf")}
            aria-label={t("findInPdf")}
            disabled={!pdfReady}
            onClick={() => {
              if (findOpen) {
                studioFindOpen.value = false
              } else {
                window.dispatchEvent(new CustomEvent("quillore:pdf-find"))
              }
            }}
          >
            <SearchIcon size={14} />
          </IconButton>
          {pdfCapabilities.areaSelect ? (
            <IconButton
              type="button"
              size="1"
              variant={pdfState.areaSelectMode ? "soft" : "ghost"}
              color={pdfState.areaSelectMode ? "indigo" : "gray"}
              aria-pressed={pdfState.areaSelectMode === true}
              title={t("areaSelectTool")}
              aria-label={t("areaSelectTool")}
              disabled={!pdfReady}
              onClick={() =>
                void invokePdfController("setViewOptions", (ctrl) =>
                  ctrl.setViewOptions({ areaSelectMode: !pdfState.areaSelectMode }),
                )
              }
            >
              <CropIcon size={14} />
            </IconButton>
          ) : null}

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
              <IconButton
                type="button"
                size="1"
                variant={companion && activeCompTab === "overview" ? "soft" : "ghost"}
                color={companion && activeCompTab === "overview" ? "indigo" : "gray"}
                aria-pressed={companion && activeCompTab === "overview"}
                title={t("companionTabOverview")}
                aria-label={t("companionTabOverview")}
                onClick={() => {
                  if (companion && activeCompTab === "overview") {
                    setCompanionOpen(false)
                  } else {
                    openCompanionTab("overview")
                  }
                }}
              >
                <InfoIcon size={14} />
              </IconButton>
            </>
          ) : null}

          <DisclosureIconButton
            size="1"
            variant={companion && isCompanionDrawer ? "soft" : "ghost"}
            color={companion && isCompanionDrawer ? "indigo" : "gray"}
            expanded={companion}
            label={t("companionToggle")}
            onClick={toggleCompanionPane}
          >
            <PanelRightIcon size={15} />
          </DisclosureIconButton>
        </div>
      </header>

      <div ref={studioBodyRef} className={resizingCompanion ? "studio-body resizing" : "studio-body"}>
        <div className="studio-main-stage">
          {!item ? (
            <EmptyStudio />
          ) : activePdf ? (
            <PaneErrorBoundary key={item.key} paneName="PdfView">
              <PdfView item={item} initialPage={readerPage.value} />
            </PaneErrorBoundary>
          ) : (
            <NoPdfStudioStage item={item} />
          )}
        </div>
        {item && companion && !isCompanionDrawer ? (
          <PaneResizer
            className="companion-resizer"
            active={resizingCompanion}
            label={t("resizeCompanion")}
            title={t("resizeTitle")}
            value={effectiveCompanionWidth}
            min={COMPANION_WIDTH_MIN}
            max={
              studioBodyRef.current
                ? Math.max(
                    COMPANION_WIDTH_MIN,
                    Math.min(COMPANION_WIDTH_MAX, Math.round(studioBodyRef.current.getBoundingClientRect().width * 0.68)),
                  )
                : COMPANION_WIDTH_MAX
            }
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
            onPointerDown={(event) => {
              const body = studioBodyRef.current
              if (!body) return
              event.preventDefault()
              const target = event.currentTarget as HTMLElement
              target.setPointerCapture(event.pointerId)
              setResizingCompanion(true)
              const rect = body.getBoundingClientRect()
              const maxAllowed = Math.max(
                COMPANION_WIDTH_MIN,
                Math.min(COMPANION_WIDTH_MAX, Math.round(rect.width * 0.68)),
              )
              const onMove = (moveEvent: PointerEvent) => {
                const next = Math.min(maxAllowed, Math.max(COMPANION_WIDTH_MIN, rect.right - moveEvent.clientX))
                setCompanionWidth(next)
              }
              const onUp = () => {
                setResizingCompanion(false)
                window.removeEventListener("pointermove", onMove)
                window.removeEventListener("pointerup", onUp)
                window.removeEventListener("pointercancel", onUp)
              }
              window.addEventListener("pointermove", onMove)
              window.addEventListener("pointerup", onUp)
              window.addEventListener("pointercancel", onUp)
            }}
          />
        ) : null}
        {item && isCompanionDrawer ? (
          <SlideOverDrawer
            open={companion}
            onClose={() => setCompanionOpen(false)}
            backdropClassName="companion-drawer-backdrop"
            panelClassName="companion-pane is-drawer"
            panelStyle={isNarrowViewport ? undefined : { width: `${effectiveCompanionWidth}px` }}
            ariaLabel={t("companionToggle")}
          >
            <PaneErrorBoundary
              key={item.key}
              paneName="CompanionPane"
              onDismiss={() => setCompanionOpen(false)}
            >
              <CompanionPane
                item={item}
                attachmentKey={activePdf?.key ?? null}
                currentPage={pdfReady ? pdfState.currentPage : null}
                width={isNarrowViewport ? null : effectiveCompanionWidth}
                open={companion}
                isDrawer
                onClose={() => setCompanionOpen(false)}
                onJumpPage={jumpPage}
                onFocusAnnotation={focusAnnotation}
              />
            </PaneErrorBoundary>
          </SlideOverDrawer>
        ) : item ? (
          <PaneErrorBoundary
            key={item.key}
            paneName="CompanionPane"
            className="companion-pane"
            style={isNarrowViewport ? undefined : { width: `${effectiveCompanionWidth}px` }}
          >
            <CompanionPane
              item={item}
              attachmentKey={activePdf?.key ?? null}
              currentPage={pdfReady ? pdfState.currentPage : null}
              width={isNarrowViewport ? null : effectiveCompanionWidth}
              open={companion}
              onClose={() => setCompanionOpen(false)}
              onJumpPage={jumpPage}
              onFocusAnnotation={focusAnnotation}
            />
          </PaneErrorBoundary>
        ) : null}
      </div>
    </main>
  )
}
