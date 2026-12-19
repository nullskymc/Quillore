import { Button, IconButton, SegmentedControl, Separator } from "@radix-ui/themes"
import type { JSX } from "preact"
import { useEffect, useLayoutEffect, useMemo, useRef, useState } from "preact/hooks"
import { bridgeAvailable, callBridge } from "../bridge"
import { openEditItemModal, restoreItems, showEditToast, updateItemState } from "../edit-state"
import { locale, t } from "../i18n"
import { abbreviateVenue, authorFull, bibtex, citeKey, primaryExternalEntry, primaryPdf } from "../library"
import { itemsSignal } from "../library-data"
import { MarkdownView } from "../markdown/render"
import {
  deskInspectorTab,
  enterStudio,
  openCompanionTab,
  setDeskInspectorTab,
  toggleDeskInspector,
} from "../state"
import type { LibraryItem } from "../types"
import { copyToClipboard } from "./Annotations"
import { compactNoteLabel } from "./CompanionPane"
import { openContextMenuAt } from "./ContextMenu"
import { ChevronIcon, CopyIcon, ExternalIcon, PanelRightIcon, RefreshIcon, RestoreIcon, StarIcon } from "./Icons"
import { CollectionEditor, TagEditor } from "./MetaEditors"
import { AttachmentList } from "./AttachmentList"

function ReadOnlyMarkdown({
  markdown,
  onLinkClick,
}: {
  markdown: string
  onLinkClick?: (event: MouseEvent) => void
}): JSX.Element {
  const ref = useRef<HTMLDivElement>(null)
  const view = useRef<MarkdownView | null>(null)
  const currentLocale = locale.value

  useLayoutEffect(() => {
    const root = ref.current
    if (!root) return
    view.current = new MarkdownView(root)
    return () => view.current?.dispose()
  }, [])

  useLayoutEffect(() => {
    view.current?.set(markdown, currentLocale)
  }, [markdown, currentLocale])

  return <div ref={ref} className="desk-insp-md" onClick={onLinkClick} />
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
}: {
  item: LibraryItem | null
  style?: Record<string, string>
}): JSX.Element | null {
  if (!item) return null

  const activeTab = deskInspectorTab.value
  const [selectedNoteKey, setSelectedNoteKey] = useState<string | null>(() => item.notes[0]?.key ?? null)
  const [refreshing, setRefreshing] = useState(false)
  const [applying, setApplying] = useState(false)
  const [refreshPreview, setRefreshPreview] = useState<RefreshPreview | null>(null)
  const [refreshNote, setRefreshNote] = useState<string | null>(null)

  useEffect(() => {
    setSelectedNoteKey(item.notes[0]?.key ?? null)
    setRefreshPreview(null)
    setRefreshNote(null)
  }, [item.key])

  const activeNote = useMemo(() => {
    if (item.notes.length === 0) return null
    if (selectedNoteKey) {
      const found = item.notes.find((n) => n.key === selectedNoteKey)
      if (found) return found
    }
    return item.notes[0] ?? null
  }, [item.notes, selectedNoteKey])

  const isTrashed = item.trashedAt != null
  const starred = Boolean(item.starred)
  const pdf = primaryPdf(item)
  const page = pdf?.lastReadPage ?? 0
  const total = pdf?.pageCount ?? 0
  const readingPageBadge =
    page > 0 ? (total > 0 ? `p.${page}/${total}` : `p.${page}`) : ""
  const extEntry = primaryExternalEntry(item)
  const sourceText = [item.venue || abbreviateVenue(item), item.year > 0 ? String(item.year) : ""]
    .filter(Boolean)
    .join(" · ")

  function openCiteMenu(event: MouseEvent): void {
    if (!item) return
    const rect = (event.currentTarget as HTMLElement).getBoundingClientRect()
    const key = citeKey(item)
    openContextMenuAt(rect.left, rect.bottom + 4, [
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
    ])
  }

  function handleNoteLinkClick(event: MouseEvent): void {
    const anchor = event.target instanceof Element ? event.target.closest("a") : null
    if (!anchor || !item) return
    const href = anchor.getAttribute("href") ?? ""
    if (href.startsWith("quillore://open")) {
      event.preventDefault()
      try {
        const parsed = new URL(href)
        const targetItemKey = parsed.searchParams.get("item") || item.key
        const pageStr = parsed.searchParams.get("page")
        const targetPage = pageStr ? Number.parseInt(pageStr, 10) : NaN
        const annKey = parsed.searchParams.get("annotation")
        enterStudio(targetItemKey, {
          tab: "read",
          page: Number.isFinite(targetPage) ? targetPage : null,
          annotationKey: annKey ?? null,
        })
      } catch {
        // Ignore malformed deep-link.
      }
      return
    }
    const wikiKey = anchor.getAttribute("data-cite-key")
    if (wikiKey || href.startsWith("quillore://cite/")) {
      event.preventDefault()
      const key = (wikiKey ?? decodeURIComponent(href.slice("quillore://cite/".length))).trim().toLowerCase()
      const target = itemsSignal.value.find((c) => citeKey(c).toLowerCase() === key && !c.trashedAt)
      if (target) enterStudio(target.key)
    }
  }

  async function checkPublishedMetadata(): Promise<void> {
    if (!item) return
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

  async function applyPublishedMetadata(): Promise<void> {
    if (!item || !bridgeAvailable()) return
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


  return (
    <aside className="desk-inspector" style={style} aria-label={item.title}>
      <header className="desk-insp-topbar">
        {isTrashed ? (
          <Button
            type="button"
            size="1"
            variant="solid"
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
            onClick={() => enterStudio(item.key)}
          >
            <span>{t("openInStudioEnter")}</span>
          </Button>
        )}

        <div className="desk-insp-top-actions">
          <Button
            type="button"
            size="1"
            variant="soft"
            color="gray"
            title={t("copyCitation")}
            onClick={openCiteMenu}
          >
            <CopyIcon size={12} />
            <span>{t("quickCite")}</span>
            <ChevronIcon open={false} size={10} />
          </Button>
          {!isTrashed ? (
            <IconButton
              type="button"
              size="1"
              variant={starred ? "soft" : "ghost"}
              color={starred ? "amber" : "gray"}
              aria-pressed={starred}
              title={starred ? t("unstarPaper") : t("starPaper")}
              aria-label={starred ? t("unstarPaper") : t("starPaper")}
              onClick={() => void updateItemState(item.key, { starred: !starred })}
            >
              <StarIcon filled={starred} size={14} />
            </IconButton>
          ) : null}
          <IconButton
            type="button"
            size="1"
            variant="ghost"
            color="gray"
            aria-pressed={true}
            title={`${t("toggleInspector")} (⌘I)`}
            aria-label={t("toggleInspector")}
            onClick={toggleDeskInspector}
          >
            <PanelRightIcon size={15} />
          </IconButton>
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
                src={`quillore://figure/${item.coverAnnotationKey}`}
                alt={item.title}
                loading="lazy"
              />
            </button>
          ) : null}

          <h2
            className="desk-insp-title"
            title={t("copy")}
            onClick={() => {
              void copyToClipboard(item.title)
              showEditToast(t("copied"))
            }}
          >
            {item.title}
          </h2>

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
              {readingPageBadge ? <span className="overview-progress-pill">{readingPageBadge}</span> : null}
            </div>
          ) : null}
        </section>

        <Separator size="4" className="desk-insp-sep" />

        <section className="desk-insp-org">
          <dl className="facts facts-compact overview-facts">
            <CollectionEditor item={item} />
            <TagEditor item={item} />
          </dl>
        </section>

        <Separator size="4" className="desk-insp-sep" />

        <section className="desk-insp-preview">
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
                  {refreshNote ? <p className="icp-refresh-note">{refreshNote}</p> : null}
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
              {item.notes.length > 0 && activeNote ? (
                <>
                  <div className="desk-insp-notes-head">
                    {item.notes.length > 1 ? (
                      <div className="notes-pill-scroll scroll">
                        {item.notes.map((note) => (
                          <button
                            key={note.key}
                            type="button"
                            className={activeNote.key === note.key ? "notes-pill active" : "notes-pill"}
                            onClick={() => setSelectedNoteKey(note.key)}
                          >
                            {compactNoteLabel(note, item.title)}
                          </button>
                        ))}
                      </div>
                    ) : <span />}
                    {!isTrashed ? (
                      <button
                        type="button"
                        className="text-btn"
                        onClick={() => {
                          openCompanionTab("notes")
                          enterStudio(item.key)
                        }}
                      >
                        {t("editNoteInStudio")}
                      </button>
                    ) : null}
                  </div>
                  <ReadOnlyMarkdown markdown={activeNote.markdown} onLinkClick={handleNoteLinkClick} />
                </>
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
    </aside>
  )
}
