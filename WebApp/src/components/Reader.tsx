import { signal } from "@preact/signals"
import { useEffect, useRef } from "preact/hooks"
import { approveNoteLeave, attachPdfToItem, deleteAttachment, discardNoteDraft, noteDraft, noteDraftDirty, openEditItemModal, revealAttachment } from "../edit-state"
import { attachmentKind, attachmentKindLabel, authorFull, availability, bibtex, findItem, formatBytes, kindLabel, primaryPdf } from "../library"
import {
  activateTab,
  activeTabId,
  closeOtherTabs,
  closeTab,
  closeTabsToRight,
  focusMode,
  focusedChildKey,
  openChild,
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
import { CloseIcon, CopyIcon, DocIcon, ExternalIcon, NoteIcon, PenIcon, SidebarIcon } from "./Icons"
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

const tabs: { id: ReaderTab; label: string }[] = [
  { id: "read", label: "阅读" },
  { id: "overview", label: "概览" },
  { id: "notes", label: "笔记" },
  { id: "cite", label: "引用" },
]

function Overview({ item }: { item: LibraryItem }) {
  const abstract = item.abstract.trim()
  return (
    <>
      <dl className="facts">
        <ItemMetadataFacts item={item} variant="overview" />
      </dl>

      <section className="prose-block">
        <h3>
          附件<span className="h-count">{item.attachments.length}</span>
          <button type="button" className="text-btn" onClick={() => void attachPdfToItem(item.key)}>
            附加 PDF
          </button>
        </h3>
        {item.attachments.length === 0 ? (
          <p className="muted block-empty">这篇文献没有附件。</p>
        ) : (
          <ul className="attachments">
            {item.attachments.map((attachment) => (
              <AttachmentCard key={attachment.key} itemKey={item.key} attachment={attachment} />
            ))}
          </ul>
        )}
      </section>

      <section className="prose-block">
        <h3>摘要</h3>
        {abstract ? <p className="prose">{abstract}</p> : <p className="muted block-empty">暂无摘要。</p>}
      </section>

      <section className="prose-block">
        <h3>
          笔记<span className="h-count">{item.notes.length}</span>
          {item.notes.length > 0 ? (
            <button type="button" className="text-btn" onClick={() => setReaderTab("notes")}>
              查看全部
            </button>
          ) : null}
        </h3>
        {item.notes.length === 0 ? (
          <p className="muted block-empty">还没有笔记。</p>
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
                  <span className="note-card-body">{note.markdown.split(/\n{2,}/)[0]}</span>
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
    attachment.linkMode === "linked_file" ? "链接文件" : null,
    attachment.filename,
    formatBytes(attachment.sizeBytes),
    attachment.pageCount ? `${attachment.pageCount} 页` : null,
    attachment.annotationCount > 0 ? `${attachment.annotationCount} 条批注` : null,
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
                  label: "打开阅读",
                  onSelect: () => openChild(itemKey, attachment.key, "attachment"),
                },
              ]
            : []),
          ...(isLocal
            ? [
                {
                  type: "item" as const,
                  label: "在 Finder 中显示",
                  onSelect: () => void revealAttachment(attachment.key),
                },
              ]
            : []),
          { type: "separator" },
          {
            type: "item",
            label: "删除附件…",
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
            打开链接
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
          <button type="button" className="text-btn" onClick={() => void copyText("bibtex", text)}>
            <CopyIcon size={13} />
            {copied.value === "bibtex" ? "已复制" : "复制"}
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
      <p className="reader-empty-title">选择一篇文献</p>
      <p className="reader-empty-copy">在列表中选择论文，查看元数据、摘要、笔记与引用。</p>
      <ul className="shortcuts">
        <li>
          <kbd>⌘K</kbd>搜索
        </li>
        <li>
          <kbd>↑</kbd>
          <kbd>↓</kbd>切换文献
        </li>
        <li>
          <kbd>⌘\</kbd>专注阅读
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
    <div className="doc-tabs" aria-label="打开的文献标签页">
      {focused ? (
        <button
          type="button"
          className="icon-btn doc-tabs-focus-btn"
          title="显示侧栏 (⌘\)"
          aria-label="显示侧栏与列表"
          onClick={() => (focusMode.value = false)}
        >
          <SidebarIcon />
        </button>
      ) : null}
      <div className="doc-tabs-track" role="tablist" aria-label="文献标签页" ref={trackRef}>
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
                          label: "固定标签",
                          onSelect: () => pinTab(tab.id),
                        },
                        { type: "separator" as const },
                      ]
                    : []),
                  {
                    type: "item",
                    label: "关闭标签",
                    shortcut: "⌘W",
                    onSelect: () => closeTab(tab.id),
                  },
                  {
                    type: "item",
                    label: "关闭其他标签",
                    disabled: tabs.length <= 1,
                    onSelect: () => closeOtherTabs(tab.id),
                  },
                  {
                    type: "item",
                    label: "关闭右侧标签",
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
                aria-label="关闭标签"
                title="关闭标签 (⌘W)"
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

export function Reader() {
  const item = selectedItem.value
  const tab = readerTab.value
  const focused = focusMode.value
  const child = focusedChildKey.value
  const hasTabs = openTabs.value.length > 0
  const draft = noteDraft.value
  const scrollRef = useRef<HTMLDivElement>(null)
  const anchor = useRef({ key: selectedItemKey.value, tab })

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
        const keep = !window.confirm("这条笔记还有未保存的修改。离开后会丢弃这些修改。")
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
    <main className={hasTabs ? "pane reader has-doc-tabs" : "pane reader"} aria-label="阅读">
      {hasTabs ? <DocumentTabStrip focused={focused} /> : null}
      <header className="pane-bar reader-bar">
        {focused && !hasTabs ? (
          <button type="button" className="icon-btn" title="显示侧栏 (⌘\)" aria-label="显示侧栏与列表" onClick={() => (focusMode.value = false)}>
            <SidebarIcon />
          </button>
        ) : null}
        {focused && !hasTabs && item ? (
          <span className="reader-focus-title" title={item.title}>
            {item.title}
          </span>
        ) : null}
        {item ? (
          <div className="segmented" role="tablist" aria-label="阅读视图">
            {tabs.map((entry) => (
              <button
                key={entry.id}
                type="button"
                role="tab"
                aria-selected={tab === entry.id}
                className={tab === entry.id ? "segment active" : "segment"}
                onClick={() => {
                  if (entry.id === tab) return
                  setReaderTab(entry.id)
                }}
              >
                {entry.label}
              </button>
            ))}
          </div>
        ) : null}
        <span className="bar-spacer" />
        {item ? (
          <>
            <button type="button" className="tool-btn" onClick={() => openEditItemModal(item)} title="编辑文献信息">
              <PenIcon size={14} />
              编辑
            </button>
            <button type="button" className="tool-btn" onClick={() => void copyText("cite", bibtex(item))} title="复制 BibTeX">
              <CopyIcon size={14} />
              {copied.value === "cite" ? "已复制" : "复制引用"}
            </button>
          </>
        ) : null}
      </header>
      <div className={tab === "read" ? "scroll reader-scroll reading" : "scroll reader-scroll"} ref={scrollRef}>
        {item && tab === "read" ? (
          <PdfView item={item} initialPage={readerPage.value} />
        ) : item ? (
          <article className="paper" data-reader={item.key}>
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
