import { Button, SegmentedControl, Separator } from "@radix-ui/themes"
import { memo } from "preact/compat"
import { useCallback, useEffect, useRef, useState } from "preact/hooks"
import type { PdfAnnotation } from "../annotations-state"
import { bridgeAvailable, callBridge } from "../bridge"
import { openEditItemModal, showEditToast, updateItemState } from "../edit-state"
import { t } from "../i18n"
import { loadNotionNoteEditor, prefetchNotionNoteEditor } from "../lib/chunk-prefetch"
import { authorFull, primaryExternalEntry } from "../library"
import { applyLibraryDelta } from "../load-library"
import { COMPANION_WIDTH_DEFAULT, companionOpen, companionTab, focusedChildKey, standaloneMode } from "../state"
import type { LibraryItem } from "../types"
import { copyToClipboard } from "./Annotations"
import { CopyableHeading } from "./a11y/CopyableHeading"
import {
  CloseIcon,
  ExternalIcon,
  InfoIcon,
  NoteIcon,
  PenIcon,
  RefreshIcon,
  StarIcon,
} from "./Icons"
import { CollectionEditor, TagEditor } from "./MetaEditors"
import { NoteEditorSkeleton } from "./LoadingSkeletons"
import { AttachmentList } from "./AttachmentList"
import { AccessibleIconButton } from "./a11y/AccessibleIconButton"
import { useHoverFocusTooltip } from "./a11y/useHoverFocusTooltip"
import { isRectVisibleInContainer, type AnchorRectLike } from "./anchored-position"
import { AnchoredPopover } from "./AnchoredPopover"
import type { WikiHoverTrigger } from "../markdown/live-preview-widgets"
import type { NotionNoteEditor as NotionNoteEditorComponent, WikiTooltipData } from "./NotionNoteEditor"
import { PaneErrorBoundary, PaneErrorFallback } from "./PaneErrorBoundary"
import { usePresenceSnapshot } from "./useAnimatedPresence"

type MetadataDiff = {
  field: string
  oldValue?: string | null
  newValue?: string | null
}

type RefreshPreview = {
  source: string
  changes: MetadataDiff[]
}

function noop() {}

export function WikiHoverCard({
  tooltip,
  id,
  onClose,
  onMouseEnter,
  onMouseLeave,
}: {
  tooltip: WikiTooltipData | null
  id?: string
  onClose?: () => void
  onMouseEnter?: () => void
  onMouseLeave?: () => void
}) {
  const open = Boolean(tooltip)
  const displayedTooltip = usePresenceSnapshot(tooltip, true)
  const tooltipRef = useRef(tooltip)
  tooltipRef.current = tooltip
  const onCloseRef = useRef(onClose)
  onCloseRef.current = onClose

  const getAnchorRect = useCallback((): AnchorRectLike | null => {
    const active = tooltipRef.current
    if (!active) return null
    const anchorEl = active.anchorEl
    if (anchorEl) {
      if (anchorEl.isConnected === false) {
        if (onCloseRef.current) {
          queueMicrotask(() => {
            if (tooltipRef.current === active && active.anchorEl?.isConnected === false) {
              onCloseRef.current?.()
            }
          })
        }
        return null
      }
      const rect = anchorEl.getBoundingClientRect()
      if (rect.width === 0 && rect.height === 0) return null
      const anchorRect: AnchorRectLike = {
        left: rect.left,
        top: rect.top,
        right: rect.right,
        bottom: rect.bottom,
        width: rect.width,
        height: rect.height,
      }
      const scrollContainer = active.scrollContainerEl
      if (scrollContainer && scrollContainer.isConnected !== false) {
        const containerDomRect = scrollContainer.getBoundingClientRect()
        const containerRect: AnchorRectLike = {
          left: containerDomRect.left,
          top: containerDomRect.top,
          right: containerDomRect.right,
          bottom: containerDomRect.bottom,
          width: containerDomRect.width,
          height: containerDomRect.height,
        }
        if (!isRectVisibleInContainer(anchorRect, containerRect)) {
          return null
        }
      }
      return anchorRect
    }
    return active.anchorRect ?? null
  }, [tooltip])

  return (
    <AnchoredPopover
      open={open}
      onClose={onClose ?? noop}
      getAnchorRect={getAnchorRect}
      side="top"
      align="start"
      offset={8}
      padding={12}
      id={id}
      className="wiki-hover-card"
      role="tooltip"
      autoFocusOnOpen={false}
      restoreFocusOnClose={false}
      registerInModalStack={false}
      inertExempt={true}
      onMouseEnter={onMouseEnter}
      onMouseLeave={onMouseLeave}
    >
      {displayedTooltip ? (
        <>
          <div className="wiki-hover-title">{displayedTooltip.title}</div>
          {displayedTooltip.excerpt ? <div className="wiki-hover-insight">{displayedTooltip.excerpt}</div> : null}
        </>
      ) : null}
    </AnchoredPopover>
  )
}

export const CompanionPane = memo(function CompanionPane({
  item,
  attachmentKey,
  currentPage = null,
  width = COMPANION_WIDTH_DEFAULT,
  open,
  isDrawer = false,
  keepMounted = false,
  onClose,
  onJumpPage,
  onFocusAnnotation,
}: {
  item: LibraryItem
  attachmentKey: string | null
  currentPage?: number | null
  width?: number | null
  open?: boolean
  isDrawer?: boolean
  keepMounted?: boolean
  onClose?: () => void
  onJumpPage: (page: number) => void
  onFocusAnnotation: (ann: PdfAnnotation) => void
}) {
  const isOpen = open ?? companionOpen.value
  const hasOpenedRef = useRef(isOpen)
  if (isOpen) {
    hasOpenedRef.current = true
  }
  const activeTab = companionTab.value
  const focusedChild = focusedChildKey.value
  const focusedNoteKey =
    focusedChild && item.notes.some((note) => note.key === focusedChild) ? focusedChild : null
  const [NoteEditorMod, setNoteEditorMod] = useState<typeof NotionNoteEditorComponent | null>(null)
  const [noteEditorLoadError, setNoteEditorLoadError] = useState<unknown | null>(null)
  const [noteEditorImportAttempt, setNoteEditorImportAttempt] = useState(0)
  const {
    tooltip: wikiTooltip,
    tooltipId: wikiTooltipId,
    open: openWikiTooltip,
    scheduleClose: scheduleWikiTooltipClose,
    cancelClose: cancelWikiTooltipClose,
    dismiss: dismissWikiTooltip,
  } = useHoverFocusTooltip<WikiTooltipData>({
    id: "wiki-hover-tooltip",
    openDelayMs: 220,
    closeDelayMs: 160,
  })

  const [refreshing, setRefreshing] = useState(false)
  const [applying, setApplying] = useState(false)
  const [refreshPreview, setRefreshPreview] = useState<RefreshPreview | null>(null)
  const [refreshNote, setRefreshNote] = useState<string | null>(null)
  const metadataRequestSeq = useRef(0)
  const activeItemKeyRef = useRef(item.key)
  activeItemKeyRef.current = item.key

  useEffect(() => {
    if (!isOpen || activeTab !== "notes" || NoteEditorMod || noteEditorLoadError) return
    let cancelled = false
    void loadNotionNoteEditor()
      .then((Editor) => {
        if (!cancelled) {
          setNoteEditorLoadError(null)
          setNoteEditorMod(() => Editor)
        }
      })
      .catch((error: unknown) => {
        if (cancelled) return
        console.error("[Quillore ErrorBoundary:NotionNoteEditor] Failed to load NotionNoteEditor", error)
        setNoteEditorLoadError(error)
      })
    return () => {
      cancelled = true
    }
  }, [isOpen, activeTab, NoteEditorMod, noteEditorLoadError, noteEditorImportAttempt])

  useEffect(() => {
    metadataRequestSeq.current += 1
    setRefreshing(false)
    setApplying(false)
    setRefreshPreview(null)
    setRefreshNote(null)
    dismissWikiTooltip()
    return () => {
      metadataRequestSeq.current += 1
    }
  }, [item.key, dismissWikiTooltip])

  useEffect(() => {
    if (!isOpen || activeTab !== "notes") {
      dismissWikiTooltip()
    }
  }, [isOpen, activeTab, dismissWikiTooltip])

  const handleWikiTooltip = useCallback(
    (next: WikiTooltipData | null, anchorEl: HTMLElement | null, trigger?: WikiHoverTrigger) => {
      if (next) {
        openWikiTooltip(next, anchorEl, { immediate: trigger === "focus" })
      } else {
        scheduleWikiTooltipClose(anchorEl)
      }
    },
    [openWikiTooltip, scheduleWikiTooltipClose],
  )

  if (!isOpen && (!keepMounted || !hasOpenedRef.current)) return null

  async function checkPublishedMetadata() {
    if (!bridgeAvailable()) {
      showEditToast(t("runInApp"))
      return
    }
    const targetKey = item.key
    const requestSeq = ++metadataRequestSeq.current
    const isCurrent = () => metadataRequestSeq.current === requestSeq && activeItemKeyRef.current === targetKey
    setRefreshing(true)
    setRefreshNote(null)
    setRefreshPreview(null)
    try {
      const result = (await callBridge("items.refreshMetadata", { itemKey: targetKey, apply: false }, 25000)) as {
        changes?: MetadataDiff[]
        source?: string
      }
      if (!isCurrent()) return
      const changes = Array.isArray(result?.changes) ? result.changes : []
      if (changes.length === 0) {
        setRefreshNote(t("refreshMetaNoChanges"))
      } else {
        setRefreshPreview({ source: result?.source ?? "Crossref / arXiv", changes })
      }
    } catch (error) {
      if (!isCurrent()) return
      setRefreshNote(error instanceof Error ? error.message : t("operationFailed"))
    } finally {
      if (isCurrent()) setRefreshing(false)
    }
  }

  async function applyPublishedMetadata() {
    if (!bridgeAvailable()) return
    const targetKey = item.key
    const requestSeq = ++metadataRequestSeq.current
    const isCurrent = () => metadataRequestSeq.current === requestSeq && activeItemKeyRef.current === targetKey
    setApplying(true)
    try {
      const applied = (await callBridge("items.refreshMetadata", { itemKey: targetKey, apply: true }, 25000)) as {
        delta?: unknown
      }
      if (applied?.delta) applyLibraryDelta(applied.delta)
      if (!isCurrent()) return
      setRefreshPreview(null)
      setRefreshNote(t("refreshMetaApplied"))
      showEditToast(t("refreshMetaApplied"))
    } catch (error) {
      if (!isCurrent()) return
      setRefreshNote(error instanceof Error ? error.message : t("operationFailed"))
    } finally {
      if (isCurrent()) setApplying(false)
    }
  }

  const starred = Boolean(item.starred)
  const extEntry = primaryExternalEntry(item)

  const content = (
    <>
      <div className="companion-tabs">
        <SegmentedControl.Root
          size="1"
          className="companion-seg"
          value={activeTab}
          onValueChange={(value) => (companionTab.value = value as "notes" | "overview")}
        >
          <SegmentedControl.Item
            value="notes"
            onPointerEnter={prefetchNotionNoteEditor}
            onMouseEnter={prefetchNotionNoteEditor}
            onFocus={prefetchNotionNoteEditor}
          >
            <span className="companion-seg-label">
              <NoteIcon size={13} />
              <span>{t("notes")}</span>
              {item.notes.length > 0 ? <span className="companion-count">{item.notes.length}</span> : null}
            </span>
          </SegmentedControl.Item>
          <SegmentedControl.Item value="overview">
            <span className="companion-seg-label">
              <InfoIcon size={13} />
              <span>{t("companionTabOverview")}</span>
            </span>
          </SegmentedControl.Item>
        </SegmentedControl.Root>
        {isDrawer && onClose ? (
          <AccessibleIconButton
            size="1"
            variant="ghost"
            color="gray"
            className="companion-drawer-close"
            title={`${t("close")} (Esc)`}
            label={t("close")}
            onClick={onClose}
          >
            <CloseIcon size={14} />
          </AccessibleIconButton>
        ) : null}
      </div>

      {activeTab === "notes" ? (
        <PaneErrorBoundary key={activeTab} paneName="NotionNoteEditor">
          {noteEditorLoadError ? (
            <PaneErrorFallback
              paneName="NotionNoteEditor"
              error={noteEditorLoadError}
              onRetry={() => {
                setNoteEditorLoadError(null)
                setNoteEditorImportAttempt((attempt) => attempt + 1)
              }}
            />
          ) : NoteEditorMod ? (
            <NoteEditorMod
              item={item}
              attachmentKey={attachmentKey}
              currentPage={currentPage}
              paneWidth={width ?? COMPANION_WIDTH_DEFAULT}
              focusedNoteKey={focusedNoteKey}
              onJumpPage={onJumpPage}
              onFocusAnnotation={onFocusAnnotation}
              onWikiTooltip={handleWikiTooltip}
            />
          ) : (
            <NoteEditorSkeleton label={t("loadingStatus")} description={t("noteLoadingDesc")} />
          )}
        </PaneErrorBoundary>
      ) : (
        <div className="overview-pane scroll">
          <div className="overview-header">
            <div className="overview-title-row">
              <CopyableHeading
                className="overview-title"
                text={item.title}
                onCopy={() => {
                  void copyToClipboard(item.title)
                  showEditToast(t("copied"))
                }}
              />
              <AccessibleIconButton
                size="1"
                variant={starred ? "soft" : "ghost"}
                color={starred ? "amber" : "gray"}
                aria-pressed={starred}
                label={starred ? t("unstarPaper") : t("starPaper")}
                onClick={() => void updateItemState(item.key, { starred: !starred })}
              >
                <StarIcon filled={starred} size={15} />
              </AccessibleIconButton>
            </div>
            {item.authors.length > 0 ? <p className="overview-authors">{authorFull(item.authors)}</p> : null}
            <div className="overview-source-row">
              {item.venue || item.year > 0 ? (
                <span className="overview-venue">
                  {[item.venue, item.year > 0 ? String(item.year) : ""].filter(Boolean).join(" · ")}
                </span>
              ) : null}
              {extEntry ? (
                <a className="overview-ext-pill" href={extEntry.href} target="_blank" rel="noopener noreferrer">
                  <span>{extEntry.label}</span>
                  <ExternalIcon size={10} />
                </a>
              ) : null}
            </div>
          </div>

          <dl className="facts facts-compact overview-facts">
            <CollectionEditor item={item} />
            <TagEditor item={item} />
          </dl>

          <section className="overview-abstract-section">
            <h3 className="overview-section-label">{t("abstract")}</h3>
            {item.abstract.trim() ? (
              <p className="overview-abstract">{item.abstract}</p>
            ) : (
              <p className="overview-abstract muted">{t("noAbstract")}</p>
            )}
          </section>

          <Separator size="4" className="overview-sep" />

          <section className="overview-attachments-section">
            <AttachmentList item={item} mode="studio" activeAttachmentKey={attachmentKey} />
          </section>

          {refreshNote ? <p className="icp-refresh-note" role="status">{refreshNote}</p> : null}
          {refreshPreview ? (
            <div className="icp-refresh-preview">
              <div className="icp-refresh-head">
                <span>{refreshPreview.source}</span>
                <Button
                  type="button"
                  size="1"
                  variant="solid"
                  disabled={applying}
                  onClick={() => void applyPublishedMetadata()}
                >
                  {t("refreshMetaApply")}
                </Button>
              </div>
              <ul>
                {refreshPreview.changes.map((diff) => (
                  <li key={diff.field}>
                    <strong>{diff.field}:</strong> <span className="diff-old">{diff.oldValue || "—"}</span> →{" "}
                    <span className="diff-new">{diff.newValue || "—"}</span>
                  </li>
                ))}
              </ul>
            </div>
          ) : null}

          <div className="overview-actions">
            {!standaloneMode.value ? (
              <Button type="button" size="1" variant="soft" color="gray" onClick={() => openEditItemModal(item)}>
                <PenIcon size={12} />
                <span>{t("editItemInfoDots")}</span>
              </Button>
            ) : null}
            <Button
              type="button"
              size="1"
              variant="soft"
              color="gray"
              disabled={refreshing}
              onClick={() => void checkPublishedMetadata()}
            >
              <RefreshIcon size={12} />
              <span>{refreshing ? t("refreshMetaChecking") : t("refreshPublishedMeta")}</span>
            </Button>
          </div>
        </div>
      )}

      <WikiHoverCard
        tooltip={wikiTooltip}
        id={wikiTooltipId}
        onClose={dismissWikiTooltip}
        onMouseEnter={cancelWikiTooltipClose}
        onMouseLeave={() => scheduleWikiTooltipClose()}
      />
    </>
  )

  return content
})
