import { Button, SegmentedControl, Separator } from "@radix-ui/themes"
import { useEffect, useLayoutEffect, useRef, useState } from "preact/hooks"
import type { PdfAnnotation } from "../annotations-state"
import { bridgeAvailable, callBridge } from "../bridge"
import { openEditItemModal, showEditToast, updateItemState } from "../edit-state"
import { t } from "../i18n"
import { authorFull, primaryExternalEntry } from "../library"
import { COMPANION_WIDTH_DEFAULT, companionOpen, companionTab, standaloneMode } from "../state"
import type { LibraryItem } from "../types"
import { copyToClipboard } from "./Annotations"
import { CopyableHeading } from "./a11y/CopyableHeading"
import {
  ExternalIcon,
  InfoIcon,
  NoteIcon,
  PenIcon,
  RefreshIcon,
  StarIcon,
} from "./Icons"
import { CollectionEditor, TagEditor } from "./MetaEditors"
import { AttachmentList } from "./AttachmentList"
import { AccessibleIconButton } from "./a11y/AccessibleIconButton"
import { computeAnchoredPosition, type AnchoredPositionResult } from "./anchored-position"
import type { NotionNoteEditor as NotionNoteEditorComponent, WikiTooltipData } from "./NotionNoteEditor"
import { PaneErrorBoundary, PaneErrorFallback } from "./PaneErrorBoundary"

type MetadataDiff = {
  field: string
  oldValue?: string | null
  newValue?: string | null
}

type RefreshPreview = {
  source: string
  changes: MetadataDiff[]
}

function WikiHoverCard({ tooltip }: { tooltip: WikiTooltipData }) {
  const cardRef = useRef<HTMLDivElement>(null)
  const [pos, setPos] = useState<AnchoredPositionResult | null>(null)

  useLayoutEffect(() => {
    const update = () => {
      const el = cardRef.current
      if (!el || typeof window === "undefined") return
      const rect = el.getBoundingClientRect()
      const width = rect.width || el.offsetWidth || 280
      const height = rect.height || el.offsetHeight || 80
      setPos(
        computeAnchoredPosition({
          anchor: tooltip.anchorRect,
          overlay: { width, height },
          viewport: { width: window.innerWidth, height: window.innerHeight },
          side: "top",
          align: "start",
          offset: 8,
          padding: 12,
        }),
      )
    }
    update()
    window.addEventListener("resize", update)
    return () => window.removeEventListener("resize", update)
  }, [tooltip])

  return (
    <div
      ref={cardRef}
      className="wiki-hover-card"
      data-side={pos?.side ?? "top"}
      style={
        pos
          ? { left: `${pos.left}px`, top: `${pos.top}px` }
          : { left: "0px", top: "0px", visibility: "hidden" }
      }
      role="tooltip"
    >
      <div className="wiki-hover-title">{tooltip.title}</div>
      {tooltip.excerpt ? <div className="wiki-hover-insight">{tooltip.excerpt}</div> : null}
    </div>
  )
}

export function CompanionPane({
  item,
  attachmentKey,
  currentPage = null,
  width = COMPANION_WIDTH_DEFAULT,
  onJumpPage,
  onFocusAnnotation,
}: {
  item: LibraryItem
  attachmentKey: string | null
  currentPage?: number | null
  width?: number
  onJumpPage: (page: number) => void
  onFocusAnnotation: (ann: PdfAnnotation) => void
}) {
  const isOpen = companionOpen.value
  const activeTab = companionTab.value
  const [NoteEditorMod, setNoteEditorMod] = useState<typeof NotionNoteEditorComponent | null>(null)
  const [noteEditorLoadError, setNoteEditorLoadError] = useState<unknown | null>(null)
  const [noteEditorImportAttempt, setNoteEditorImportAttempt] = useState(0)
  const [wikiTooltip, setWikiTooltip] = useState<WikiTooltipData | null>(null)

  const [refreshing, setRefreshing] = useState(false)
  const [applying, setApplying] = useState(false)
  const [refreshPreview, setRefreshPreview] = useState<RefreshPreview | null>(null)
  const [refreshNote, setRefreshNote] = useState<string | null>(null)

  useEffect(() => {
    if (!isOpen || activeTab !== "notes" || NoteEditorMod || noteEditorLoadError) return
    let cancelled = false
    void import("./NotionNoteEditor")
      .then((m) => {
        if (!cancelled) {
          setNoteEditorLoadError(null)
          setNoteEditorMod(() => m.NotionNoteEditor)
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
    setRefreshPreview(null)
    setRefreshNote(null)
  }, [item.key])

  if (!isOpen) return null

  async function checkPublishedMetadata() {
    if (!bridgeAvailable()) {
      showEditToast(t("runInApp"))
      return
    }
    setRefreshing(true)
    setRefreshNote(null)
    setRefreshPreview(null)
    try {
      const result = (await callBridge("items.refreshMetadata", { itemKey: item.key, apply: false }, 25000)) as {
        changes?: MetadataDiff[]
        source?: string
      }
      const changes = Array.isArray(result?.changes) ? result.changes : []
      if (changes.length === 0) {
        setRefreshNote(t("refreshMetaNoChanges"))
      } else {
        setRefreshPreview({ source: result?.source ?? "Crossref / arXiv", changes })
      }
    } catch (error) {
      setRefreshNote(error instanceof Error ? error.message : t("operationFailed"))
    } finally {
      setRefreshing(false)
    }
  }

  async function applyPublishedMetadata() {
    if (!bridgeAvailable()) return
    setApplying(true)
    try {
      await callBridge("items.refreshMetadata", { itemKey: item.key, apply: true }, 25000)
      setRefreshPreview(null)
      setRefreshNote(t("refreshMetaApplied"))
      showEditToast(t("refreshMetaApplied"))
    } catch (error) {
      setRefreshNote(error instanceof Error ? error.message : t("operationFailed"))
    } finally {
      setApplying(false)
    }
  }

  const starred = Boolean(item.starred)
  const extEntry = primaryExternalEntry(item)

  return (
    <aside className="companion-pane" style={{ width: `${width}px` }} aria-label={t("companionToggle")}>
      <div className="companion-tabs">
        <SegmentedControl.Root
          size="1"
          className="companion-seg"
          value={activeTab}
          onValueChange={(value) => (companionTab.value = value as "notes" | "overview")}
        >
          <SegmentedControl.Item value="notes">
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
              paneWidth={width}
              onJumpPage={onJumpPage}
              onFocusAnnotation={onFocusAnnotation}
              onWikiTooltip={setWikiTooltip}
            />
          ) : (
            <div className="reader-loading">
              <p className="reader-empty-title">{t("loadingStatus")}</p>
            </div>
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

      {wikiTooltip ? <WikiHoverCard tooltip={wikiTooltip} /> : null}
    </aside>
  )
}
