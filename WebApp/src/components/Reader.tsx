import { signal } from "@preact/signals"
import { useEffect, useRef } from "preact/hooks"
import { bridgeAvailable, callBridge } from "../bridge"
import { approveNoteLeave, attachPdfToItem, deleteAttachment, discardNoteDraft, noteDraft, noteDraftDirty, openEditItemModal, revealAttachment } from "../edit-state"
import { t, type MessageKey } from "../i18n"
import { attachmentKind, attachmentKindLabel, authorFull, availability, bibtex, findItem, formatBytes, kindLabel, primaryPdf } from "../library"
import { markdownPreview } from "../markdown/render"
import {
  activateTab,
  activeTabId,
  closeOtherTabs,
  closeTab,
  closeTabsToRight,
  focusMode,
  focusedChildKey,
  openChild,
  openItemInNewWindow,
  openTabs,
  pinTab,
  readerPage,
  readerTab,
  selectedItem,
  selectedItemKey,
  setBeforeLeaveGuard,
  setReaderTab,
} from "../state"
import type { ReaderTab } from "../state"
import type { Attachment, LibraryItem } from "../types"
import { copyToClipboard, ItemMetadataFacts } from "./Annotations"
import { AttachmentIcon, AvailabilityBadge } from "./Children"
import { openContextMenu } from "./ContextMenu"
import { EditToast } from "./EditToast"
import { CheckIcon, ChevronRightIcon, CloseIcon, CopyIcon, DocIcon, ExternalIcon, NoteIcon, PaperclipIcon, PenIcon, SidebarIcon } from "./Icons"
import { NotesPane } from "./NotesPane"
import { PdfView } from "./PdfView"
import "./tabs.css"

setBeforeLeaveGuard(approveNoteLeave)

const copied = signal<string | null>(null)
let copiedTimer = 0

async function copyText(label: string, text: string): Promise<void> {
  await copyToClipboard(text)
  copied.value = label
  window.clearTimeout(copiedTimer)
  copiedTimer = window.setTimeout(() => (copied.value = null), 1400)
}

const tabs: { id: ReaderTab; labelKey: MessageKey }[] = [
  { id: "read", labelKey: "tabRead" },
  { id: "overview", labelKey: "tabOverview" },
  { id: "notes", labelKey: "tabNotes" },
  { id: "cite", labelKey: "tabCite" },
]

function Overview({ item }: { item: LibraryItem }) {
  const abstract = item.abstract.trim()
  const pdf = primaryPdf(item)
  return (
    <>
      <div className="overview-actions">
        {pdf ? (
          <button
            type="button"
            className="tool-btn overview-action-primary"
            onClick={() => openChild(item.key, pdf.key, "attachment")}
          >
            <DocIcon size={13} />
            {t("openPdfReading")}
          </button>
        ) : null}
        <button
          type="button"
          className={copied.value === "overview-cite" ? "tool-btn copied" : "tool-btn"}
          onClick={() => void copyText("overview-cite", bibtex(item))}
        >
          {copied.value === "overview-cite" ? <CheckIcon size={13} /> : <CopyIcon size={13} />}
          {copied.value === "overview-cite" ? t("copiedBibtex") : t("copyBibtex")}
        </button>
      </div>
      <dl className="facts">
        <ItemMetadataFacts item={item} variant="overview" />
      </dl>

      <section className="prose-block">
        <h3>
          {t("attachments")}<span className="h-count">{item.attachments.length}</span>
          <button type="button" className="text-btn" onClick={() => void attachPdfToItem(item.key)}>
            <PaperclipIcon size={12} />
            {t("attachPdf")}
          </button>
        </h3>
        {item.attachments.length === 0 ? (
          <p className="muted block-empty">{t("noAttachments")}</p>
        ) : (
          <ul className="attachments">
            {item.attachments.map((attachment) => (
              <AttachmentCard key={attachment.key} itemKey={item.key} attachment={attachment} />
            ))}
          </ul>
        )}
      </section>

      <section className="prose-block">
        <h3>{t("abstract")}</h3>
        {abstract ? <p className="prose">{abstract}</p> : <p className="muted block-empty">{t("noAbstract")}</p>}
      </section>

      <section className="prose-block">
        <h3>
          {t("notes")}<span className="h-count">{item.notes.length}</span>
          {item.notes.length > 0 ? (
            <button type="button" className="text-btn" onClick={() => setReaderTab("notes")}>
              {t("viewAll")}
              <ChevronRightIcon size={12} />
            </button>
          ) : null}
        </h3>
        {item.notes.length === 0 ? (
          <p className="muted block-empty">{t("noNotes")}</p>
        ) : (
          <ul className="note-list">
            {item.notes.map((note) => (
              <li key={note.key}>
                <button type="button" className="note-card" onClick={() => openChild(item.key, note.key, "note")}>
                  <span className="note-card-head">
                    <NoteIcon size={14} />
                    <span className="note-card-title">{note.title}</span>
                    <span className="note-card-date">{note.updatedAt}</span>
                  </span>
                  <span className="note-card-body">{markdownPreview(note.markdown)}</span>
                </button>
              </li>
            ))}
          </ul>
        )}
      </section>
    </>
  )
}

function AttachmentCard({ itemKey, attachment }: { itemKey: string; attachment: Attachment }) {
  const kind = attachmentKind(attachment)
  const focused = focusedChildKey.value === attachment.key
  const openPdf = kind === "pdf" ? () => openChild(itemKey, attachment.key, "attachment") : undefined
  const details = [
    kind === "pdf" ? null : attachmentKindLabel(kind),
    attachment.linkMode === "linked_file" ? t("linkedFile") : null,
    attachment.filename,
    formatBytes(attachment.sizeBytes),
    attachment.pageCount ? t("pageCount", attachment.pageCount) : null,
    attachment.annotationCount > 0 ? t("annotationCount", attachment.annotationCount) : null,
  ].filter((part): part is string => Boolean(part))
  return (
    <li
      className={focused ? "attachment-card focused" : openPdf ? "attachment-card action" : "attachment-card"}
      data-child={attachment.key}
      onClick={openPdf}
      onContextMenu={(event) => {
        const isPdf = kind === "pdf"
        const isLocal = availability(attachment) === "local"
        openContextMenu(event, [
          ...(isPdf
            ? [
                {
                  type: "item" as const,
                  label: t("openForReading"),
                  onSelect: () => openChild(itemKey, attachment.key, "attachment"),
                },
              ]
            : []),
          ...(isLocal
            ? [
                {
                  type: "item" as const,
                  label: t("revealInFinder"),
                  onSelect: () => void revealAttachment(attachment.key),
                },
              ]
            : []),
          { type: "separator" },
          {
            type: "item",
            label: t("deleteAttachmentDots"),
            danger: true,
            onSelect: () => void deleteAttachment(itemKey, attachment.key),
          },
        ])
      }}
    >
      <span className={`attachment-icon kind-${kind}`}>
        <AttachmentIcon attachment={attachment} size={18} />
      </span>
      <span className="attachment-copy">
        <span className="attachment-name">{attachment.title}</span>
        <span className="attachment-meta">{details.join(" · ")}</span>
      </span>
      <span className="attachment-side">
        {kind === "link" || kind === "snapshot" ? null : <AvailabilityBadge attachment={attachment} />}
        {attachment.url ? (
          <a
            className="link attachment-open"
            href={attachment.url}
            target="_blank"
            rel="noreferrer"
            title={attachment.url}
            onClick={(event) => event.stopPropagation()}
          >
            {t("openLink")}
            <ExternalIcon size={12} />
          </a>
        ) : null}
      </span>
    </li>
  )
}

function Cite({ item }: { item: LibraryItem }) {
  const text = bibtex(item)
  return (
    <section className="prose-block">
      <div className="code-card">
        <div className="code-head">
          <span>BibTeX</span>
          <button
            type="button"
            className={copied.value === "bibtex" ? "icon-btn copied" : "icon-btn"}
            style={{ width: "24px", height: "24px" }}
            title={copied.value === "bibtex" ? t("copied") : t("copy")}
            aria-label={copied.value === "bibtex" ? t("copied") : t("copy")}
            onClick={() => void copyText("bibtex", text)}
          >
            {copied.value === "bibtex" ? <CheckIcon size={13} /> : <CopyIcon size={13} />}
          </button>
        </div>
        <pre className="code">{text}</pre>
      </div>
    </section>
  )
}

function EmptyReader() {
  return (
    <div className="reader-empty">
      <span className="reader-empty-icon">
        <DocIcon size={28} />
      </span>
      <p className="reader-empty-title">{t("selectPaperTitle")}</p>
      <p className="reader-empty-copy">{t("selectPaperCopy")}</p>
      <ul className="shortcuts">
        <li>
          <kbd>⌘K</kbd>{t("shortcutSearch")}
        </li>
        <li>
          <kbd>↑</kbd>
          <kbd>↓</kbd>{t("shortcutSwitchPaper")}
        </li>
        <li>
          <kbd>⌘\</kbd>{t("shortcutFocus")}
        </li>
      </ul>
    </div>
  )
}

function DocumentTabStrip({ focused }: { focused: boolean }) {
  const tabs = openTabs.value
  const activeId = activeTabId.value
  const trackRef = useRef<HTMLDivElement>(null)

  useEffect(() => {
    if (!activeId) return
    const activeEl = trackRef.current?.querySelector(`[data-doc-tab="${activeId}"]`)
    if (activeEl instanceof HTMLElement) {
      activeEl.scrollIntoView({ block: "nearest", inline: "nearest", behavior: "smooth" })
    }
  }, [activeId, tabs.length])

  return (
    <div className="doc-tabs" aria-label={t("openTabsAria")}>
      {focused ? (
        <button
          type="button"
          className="icon-btn doc-tabs-focus-btn"
          title={t("showSidebarShortcut")}
          aria-label={t("showSidebar")}
          onClick={() => (focusMode.value = false)}
        >
          <SidebarIcon />
        </button>
      ) : null}
      <div className="doc-tabs-track" role="tablist" aria-label={t("docTabsAria")} ref={trackRef}>
        {tabs.map((tab, index) => {
          const item = findItem(tab.itemKey)
          const title = item?.title?.trim() || tab.itemKey
          const hasPdf = item ? primaryPdf(item) !== null : false
          const isActive = tab.id === activeId
          const isLast = index === tabs.length - 1
          const tabClass = [
            "doc-tab",
            isActive ? "active" : "",
            !tab.pinned ? "preview" : "",
          ]
            .filter(Boolean)
            .join(" ")

          return (
            <div
              key={tab.id}
              data-doc-tab={tab.id}
              role="tab"
              aria-selected={isActive}
              tabIndex={isActive ? 0 : -1}
              className={tabClass}
              title={title}
              onClick={() => activateTab(tab.id)}
              onDblClick={() => pinTab(tab.id)}
              onMouseDown={(event) => {
                if (event.button === 1) event.preventDefault()
              }}
              onAuxClick={(event) => {
                if (event.button !== 1) return
                event.preventDefault()
                event.stopPropagation()
                closeTab(tab.id)
              }}
              onKeyDown={(event) => {
                if (event.key === "Enter" || event.key === " ") {
                  event.preventDefault()
                  activateTab(tab.id)
                }
              }}
              onContextMenu={(event) => {
                openContextMenu(event, [
                  ...(!tab.pinned
                    ? [
                        {
                          type: "item" as const,
                          label: t("pinTab"),
                          onSelect: () => pinTab(tab.id),
                        },
                      ]
                    : []),
                  {
                    type: "item",
                    label: t("moveToNewWindow"),
                    onSelect: () => {
                      openItemInNewWindow(tab.itemKey, {
                        tab: tab.view,
                        page: tab.page,
                        noteKey: tab.view === "notes" ? tab.childKey : null,
                      })
                      closeTab(tab.id)
                    },
                  },
                  { type: "separator" },
                  {
                    type: "item",
                    label: t("closeTab"),
                    shortcut: "⌘W",
                    onSelect: () => closeTab(tab.id),
                  },
                  {
                    type: "item",
                    label: t("closeOtherTabs"),
                    disabled: tabs.length <= 1,
                    onSelect: () => closeOtherTabs(tab.id),
                  },
                  {
                    type: "item",
                    label: t("closeTabsToRight"),
                    disabled: isLast,
                    onSelect: () => closeTabsToRight(tab.id),
                  },
                ])
              }}
            >
              <span className="doc-tab-icon" aria-hidden="true">
                {tab.view === "notes" ? <NoteIcon size={11} /> : hasPdf ? <DocIcon size={11} /> : <span className="doc-tab-dot" />}
              </span>
              <span className="doc-tab-title">{title}</span>
              <button
                type="button"
                className="doc-tab-close"
                aria-label={t("closeTab")}
                title={t("closeTabShortcut")}
                onClick={(event) => {
                  event.stopPropagation()
                  closeTab(tab.id)
                }}
                onMouseDown={(event) => event.stopPropagation()}
                onAuxClick={(event) => event.stopPropagation()}
              >
                <CloseIcon size={10} />
              </button>
            </div>
          )
        })}
      </div>
    </div>
  )
}

function transitionReaderTab(current: ReaderTab, next: ReaderTab): void {
  if (current === next) return
  const doc = document as Document & { startViewTransition?: (cb: () => void) => unknown }
  const reduced = window.matchMedia?.("(prefers-reduced-motion: reduce)").matches
  if (
    typeof doc.startViewTransition === "function" &&
    !reduced &&
    current !== "read" &&
    next !== "read"
  ) {
    doc.startViewTransition(() => setReaderTab(next))
    return
  }
  setReaderTab(next)
}

export function Reader({ standalone = false }: { standalone?: boolean } = {}) {
  const item = selectedItem.value
  const tab = readerTab.value
  const focused = focusMode.value
  const child = focusedChildKey.value
  const hasTabs = !standalone && openTabs.value.length > 1
  const draft = noteDraft.value
  const scrollRef = useRef<HTMLDivElement>(null)
  const anchor = useRef({ key: selectedItemKey.value, tab })

  useEffect(() => {
    if (!standalone) return
    const nextTitle = item?.title?.trim() || "Quillore"
    document.title = nextTitle
    if (bridgeAvailable()) {
      void callBridge("window.setTitle", { title: nextTitle }).catch(() => {})
    }
  }, [standalone, item?.title])

  useEffect(() => {
    if (draft) pinTab(draft.itemKey)
  }, [draft?.itemKey, draft?.noteKey])

  useEffect(() => {
    const nextKey = selectedItemKey.value
    const nextTab = readerTab.value
    if (anchor.current.key === nextKey && anchor.current.tab === nextTab) return
    if (noteDraftDirty()) {
      if (noteDraft.value && !findItem(noteDraft.value.itemKey)) {
        discardNoteDraft()
      } else {
        const keep = !window.confirm(t("unsavedNoteConfirm"))
        if (keep) {
          if (anchor.current.key) activateTab(anchor.current.key)
          else selectedItemKey.value = anchor.current.key
          setReaderTab(anchor.current.tab)
          return
        }
        discardNoteDraft()
      }
    } else if (noteDraft.value && (noteDraft.value.itemKey !== nextKey || nextTab !== "notes")) {
      noteDraft.value = null
    }
    anchor.current = { key: selectedItemKey.value, tab: readerTab.value }
  }, [item?.key, tab])

  useEffect(() => {
    if (tab === "read") return
    const scroller = scrollRef.current
    if (!scroller) return
    const target = child ? scroller.querySelector(`[data-child="${child}"]`) : null
    if (target) target.scrollIntoView({ block: "center", behavior: "smooth" })
    else scroller.scrollTop = 0
  }, [item?.key, tab, child])

  return (
    <main className={[hasTabs ? "pane reader has-doc-tabs" : "pane reader", standalone ? "reader-standalone" : ""].filter(Boolean).join(" ")} aria-label={t("readerAria")}>
      {hasTabs ? <DocumentTabStrip focused={focused} /> : null}
      <header className={item ? "pane-bar reader-bar" : "pane-bar reader-bar reader-bar-empty"}>
        {!standalone && focused && !hasTabs ? (
          <button type="button" className="icon-btn" title={t("showSidebarShortcut")} aria-label={t("showSidebar")} onClick={() => (focusMode.value = false)}>
            <SidebarIcon />
          </button>
        ) : null}
        {(standalone || (focused && !hasTabs)) && item ? (
          <span className="reader-focus-title" title={item.title}>
            {item.title}
          </span>
        ) : null}
        {item ? (
          <div className="segmented" role="tablist" aria-label={t("readerViewsAria")}>
            {tabs.map((entry) => (
              <button
                key={entry.id}
                type="button"
                role="tab"
                aria-selected={tab === entry.id}
                className={tab === entry.id ? "segment active" : "segment"}
                onClick={() => transitionReaderTab(tab, entry.id)}
              >
                {t(entry.labelKey)}
              </button>
            ))}
          </div>
        ) : null}
        <span className="bar-spacer" />
        {item ? (
          <>
            {!standalone ? (
              <button
                type="button"
                className="icon-btn"
                onClick={() => openItemInNewWindow(item.key, { tab, page: readerPage.value })}
                title={t("openInNewWindowShortcut")}
                aria-label={t("openInNewWindow")}
              >
                <ExternalIcon size={14} />
              </button>
            ) : null}
            <button
              type="button"
              className="icon-btn"
              onClick={() => openEditItemModal(item)}
              title={t("editItemInfo")}
              aria-label={t("editItemInfo")}
            >
              <PenIcon size={15} />
            </button>
            <button
              type="button"
              className={copied.value === "cite" ? "icon-btn copied" : "icon-btn"}
              onClick={() => void copyText("cite", bibtex(item))}
              title={copied.value === "cite" ? t("copiedBibtex") : t("copyBibtexTitle")}
              aria-label={t("copyCitation")}
            >
              {copied.value === "cite" ? <CheckIcon size={15} /> : <CopyIcon size={15} />}
            </button>
          </>
        ) : null}
      </header>
      <div className={tab === "read" ? "scroll reader-scroll reading" : "scroll reader-scroll"} ref={scrollRef}>
        {item && tab === "read" ? (
          <PdfView item={item} initialPage={readerPage.value} />
        ) : item ? (
          <article className={tab === "overview" ? "paper" : "paper paper-compact"} data-reader={item.key}>
            <p className="kicker">
              <span className="kind">{kindLabel(item.kind)}</span>
              {item.venue ? <span>{item.venue}</span> : null}
              {item.year > 0 ? <span>{item.year}</span> : null}
            </p>
            <h1>{item.title}</h1>
            <p className="authors">{authorFull(item.authors)}</p>
            {tab === "overview" ? <Overview item={item} /> : tab === "notes" ? <NotesPane item={item} /> : <Cite item={item} />}
          </article>
        ) : (
          <EmptyReader />
        )}
      </div>
      <EditToast />
    </main>
  )
}
