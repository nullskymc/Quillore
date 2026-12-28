import { Button, SegmentedControl } from "@radix-ui/themes"
import type { JSX } from "preact"
import { useEffect, useRef, useState } from "preact/hooks"
import { bridgeAvailable, callBridge } from "../bridge"
import { openEditItemModal, restoreItems, showEditToast, updateItemState } from "../edit-state"
import { t } from "../i18n"
import { figureUrl } from "../lib/assetUrl"
import { formatShortcut } from "../lib/platform"
import { abbreviateVenue, authorFull, bibtex, citeKey, primaryExternalEntry, primaryPdf } from "../library"
import { applyLibraryDelta } from "../load-library"
import {
  deskInspectorTab,
  enterStudio,
  openCompanionTab,
  setDeskInspectorTab,
  toggleDeskInspector,
} from "../state"
import type { LibraryItem } from "../types"
import { copyToClipboard } from "./Annotations"
import { AccessibleIconButton } from "./a11y/AccessibleIconButton"
import { CopyableHeading } from "./a11y/CopyableHeading"
import { MenuTriggerButton } from "./a11y/MenuTriggerButton"
import { compactNoteLabel } from "./note-label"
import { openContextMenuAt, useContextMenuTriggerState } from "./ContextMenu"
import { ChevronIcon, CloseIcon, CopyIcon, ExternalIcon, PanelRightIcon, RefreshIcon, RestoreIcon, StarIcon } from "./Icons"
import { CollectionEditor, TagEditor } from "./MetaEditors"
import { AttachmentList } from "./AttachmentList"

const INSPECTOR_CITE_MENU_ID = "inspector-cite-menu"

function noteSnippet(markdown: string): string {
  return markdown
    .replace(/^---[\s\S]*?---\s*/, "")
    .replace(/^#+\s+.*$/gm, "")
    .replace(/\[([^\]]+)\]\([^)]+\)/g, "$1")
    .replace(/[`*_>#|]/g, "")
    .replace(/\s+/g, " ")
    .trim()
}

type MetadataDiff = {
  field: string
  oldValue?: string | null
  newValue?: string | null
}

type RefreshPreview = {
  source: string
  changes: MetadataDiff[]
}

export function DeskInspector({
  item,
  style,
  isDrawer = false,
}: {
  item: LibraryItem | null
  style?: Record<string, string>
  isDrawer?: boolean
}): JSX.Element | null {
  const citeMenu = useContextMenuTriggerState(item ? INSPECTOR_CITE_MENU_ID : null)
  if (!item) return null

  const activeTab = deskInspectorTab.value
  const [refreshing, setRefreshing] = useState(false)
  const [applying, setApplying] = useState(false)
  const [refreshPreview, setRefreshPreview] = useState<RefreshPreview | null>(null)
  const [refreshNote, setRefreshNote] = useState<string | null>(null)
  const metadataRequestSeq = useRef(0)
  const activeItemKeyRef = useRef(item.key)
  activeItemKeyRef.current = item.key

  useEffect(() => {
    metadataRequestSeq.current += 1
    setRefreshing(false)
    setApplying(false)
    setRefreshPreview(null)
    setRefreshNote(null)
    return () => {
      metadataRequestSeq.current += 1
    }
  }, [item.key])

  const isTrashed = item.trashedAt != null
  const starred = Boolean(item.starred)
  const pdf = primaryPdf(item)
  const page = pdf?.lastReadPage ?? 0
  const total = pdf?.pageCount ?? 0
  const progressRatio = page > 0 && total > 0 ? Math.min(1, Math.max(0, page / total)) : 0
  const readingPageBadge =
    page > 0 ? (total > 0 ? `p.${page}/${total}` : `p.${page}`) : ""
  const extEntry = primaryExternalEntry(item)
  const sourceText = [item.venue || abbreviateVenue(item), item.year > 0 ? String(item.year) : ""]
    .filter(Boolean)
    .join(" · ")

  function openCiteMenu(event: MouseEvent): void {
    if (!item) return
    const triggerElement = event.currentTarget as HTMLElement
    const rect = triggerElement.getBoundingClientRect()
    const key = citeKey(item)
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
        triggerId: INSPECTOR_CITE_MENU_ID,
        menuId: INSPECTOR_CITE_MENU_ID,
        triggerElement,
      },
    )
  }

  async function checkPublishedMetadata(): Promise<void> {
    if (!item) return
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

  async function applyPublishedMetadata(): Promise<void> {
    if (!item || !bridgeAvailable()) return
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


  const content = (
    <>
      <header className="desk-insp-topbar">
        {isTrashed ? (
          <Button
            type="button"
            size="1"
            variant="solid"
            className="desk-primary-cta"
            onClick={() => void restoreItems([item.key])}
          >
            <RestoreIcon size={13} />
            <span>{t("restoreFromTrash")}</span>
          </Button>
        ) : (
          <Button
            type="button"
            size="1"
            variant="solid"
            className="desk-primary-cta"
            onClick={() => enterStudio(item.key)}
          >
            <span>{t("openInStudioEnter")}</span>
          </Button>
        )}

        <div className="desk-insp-top-actions">
          <MenuTriggerButton
            size="1"
            variant="soft"
            color="gray"
            expanded={citeMenu.expanded}
            controls={citeMenu.controls}
            title={t("copyCitation")}
            onClick={openCiteMenu}
          >
            <CopyIcon size={12} />
            <span>{t("quickCite")}</span>
            <ChevronIcon open={false} size={10} />
          </MenuTriggerButton>
          {!isTrashed ? (
            <AccessibleIconButton
              size="1"
              variant={starred ? "soft" : "ghost"}
              color={starred ? "amber" : "gray"}
              aria-pressed={starred}
              label={starred ? t("unstarPaper") : t("starPaper")}
              onClick={() => void updateItemState(item.key, { starred: !starred })}
            >
              <StarIcon filled={starred} size={14} />
            </AccessibleIconButton>
          ) : null}
          <AccessibleIconButton
            size="1"
            variant="ghost"
            color="gray"
            aria-pressed={isDrawer ? undefined : true}
            title={isDrawer ? `${t("close")} (Esc)` : `${t("toggleInspector")} (${formatShortcut(["mod", "I"])})`}
            label={isDrawer ? t("close") : t("toggleInspector")}
            onClick={toggleDeskInspector}
          >
            {isDrawer ? <CloseIcon size={14} /> : <PanelRightIcon size={15} />}
          </AccessibleIconButton>
        </div>
      </header>

      <div className="desk-insp-body scroll">
        <section className="desk-insp-hero">
          {item.coverAnnotationKey ? (
            <button
              type="button"
              className="desk-insp-cover"
              title={t("openForReading")}
              onClick={() => {
                if (!isTrashed) enterStudio(item.key)
              }}
            >
              <img
                src={figureUrl(item.coverAnnotationKey)}
                alt={item.title}
                loading="lazy"
              />
            </button>
          ) : null}

          <CopyableHeading
            className="desk-insp-title"
            text={item.title}
            onCopy={() => {
              void copyToClipboard(item.title)
              showEditToast(t("copied"))
            }}
          />

          {item.authors.length > 0 ? <p className="desk-insp-authors">{authorFull(item.authors)}</p> : null}

          {(sourceText || extEntry || readingPageBadge) ? (
            <div className="overview-source-row">
              {sourceText ? <span className="overview-venue">{sourceText}</span> : null}
              {extEntry ? (
                <a className="overview-ext-pill" href={extEntry.href} target="_blank" rel="noopener noreferrer">
                  <span>{extEntry.label}</span>
                  <ExternalIcon size={10} />
                </a>
              ) : null}
              {readingPageBadge ? (
                <span className="overview-progress-pill">
                  {total > 0 ? (
                    <span className="overview-progress-track" aria-hidden="true">
                      <span
                        className="overview-progress-fill"
                        style={{ transform: `scaleX(${progressRatio})` }}
                      />
                    </span>
                  ) : null}
                  <span>{readingPageBadge}</span>
                </span>
              ) : null}
            </div>
          ) : null}
        </section>

        <section className="desk-insp-org">
          <dl className="facts facts-compact overview-facts">
            <CollectionEditor item={item} />
            <TagEditor item={item} />
          </dl>
        </section>

        <section className="desk-insp-preview">
          <div className="desk-insp-tabbar">
            <SegmentedControl.Root
              size="1"
              className="desk-insp-seg"
              value={activeTab}
              onValueChange={(value) => setDeskInspectorTab(value as "abstract" | "notes")}
            >
              <SegmentedControl.Item value="abstract">
                {t("companionTabOverview")}
              </SegmentedControl.Item>
              <SegmentedControl.Item value="notes">
                {item.notes.length > 0
                  ? `${t("inspectorTabNotes")} · ${item.notes.length}`
                  : t("inspectorTabNotes")}
              </SegmentedControl.Item>
            </SegmentedControl.Root>
          </div>

          {activeTab === "abstract" ? (
            <div className="desk-insp-abstract-wrap">
              {item.abstract.trim() ? (
                <p className="desk-insp-abstract">{item.abstract}</p>
              ) : (
                <div className="desk-insp-empty-block">
                  <p className="desk-insp-empty">{t("noAbstract")}</p>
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
                </div>
              )}
              <div className="desk-insp-attachments-section">
                <AttachmentList item={item} mode="desk" showTitle />
              </div>
            </div>
          ) : (
            <div className="desk-insp-notes-wrap">
              {item.notes.length > 0 ? (
                <div className="desk-insp-note-list">
                  {item.notes.map((note) => {
                    const snippet = note.preview ?? (note.markdown ? noteSnippet(note.markdown) : "")
                    return (
                      <button
                        key={note.key}
                        type="button"
                        className="desk-insp-note-row"
                        disabled={isTrashed}
                        onClick={() => {
                          openCompanionTab("notes")
                          enterStudio(item.key, { tab: "notes", noteKey: note.key })
                        }}
                      >
                        <div className="desk-insp-note-row-top">
                          <span className="desk-insp-note-title">{compactNoteLabel(note, item.title)}</span>
                          <span className="desk-insp-note-open" aria-hidden="true">→</span>
                        </div>
                        {snippet ? <p className="desk-insp-note-snippet">{snippet}</p> : null}
                      </button>
                    )
                  })}
                </div>
              ) : (
                <div className="desk-insp-empty-block">
                  <p className="desk-insp-empty">{t("noNotes")}</p>
                  {!isTrashed ? (
                    <Button
                      type="button"
                      size="1"
                      variant="soft"
                      color="gray"
                      onClick={() => {
                        openCompanionTab("notes")
                        enterStudio(item.key)
                      }}
                    >
                      <span>{t("newNote")} →</span>
                    </Button>
                  ) : null}
                </div>
              )}
            </div>
          )}
        </section>
      </div>
    </>
  )

  if (isDrawer) return content

  return (
    <aside className="desk-inspector" style={style} aria-label={item.title}>
      {content}
    </aside>
  )
}
