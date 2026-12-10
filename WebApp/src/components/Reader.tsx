import { signal } from "@preact/signals"
import { useEffect, useRef } from "preact/hooks"
import { approveNoteLeave, discardNoteDraft, noteDraft, noteDraftDirty } from "../edit-state"
import { attachmentKind, attachmentKindLabel, authorFull, bibtex, citeKey, formatBytes, kindLabel } from "../library"
import { focusMode, focusedChildKey, openChild, readerPage, readerTab, selectedItem, selectedItemKey } from "../state"
import type { ReaderTab } from "../state"
import type { Attachment, LibraryItem } from "../types"
import { AttachmentIcon, AvailabilityBadge } from "./Children"
import { EditToast } from "./EditToast"
import { CopyIcon, DocIcon, ExternalIcon, NoteIcon, SidebarIcon } from "./Icons"
import { CollectionEditor, TagEditor } from "./MetaEditors"
import { NotesPane } from "./NotesPane"
import { PdfView } from "./PdfView"

const copied = signal<string | null>(null)
let copiedTimer = 0

async function copyText(label: string, text: string): Promise<void> {
  try {
    await navigator.clipboard.writeText(text)
  } catch {
    const area = document.createElement("textarea")
    area.value = text
    area.style.position = "fixed"
    area.style.opacity = "0"
    document.body.append(area)
    area.select()
    document.execCommand("copy")
    area.remove()
  }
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
  return (
    <>
      <dl className="facts">
        {item.venue ? (
          <div>
            <dt>来源</dt>
            <dd>{item.venue}</dd>
          </div>
        ) : null}
        <div>
          <dt>类型</dt>
          <dd>{kindLabel(item.kind)}</dd>
        </div>
        <div>
          <dt>引用键</dt>
          <dd>
            <span className="cite-pill mono">{citeKey(item)}</span>
          </dd>
        </div>
        {item.arxiv ? (
          <div>
            <dt>arXiv</dt>
            <dd>
              <a className="link" href={`https://arxiv.org/abs/${item.arxiv}`} target="_blank" rel="noreferrer">
                {item.arxiv}
                <ExternalIcon size={12} />
              </a>
            </dd>
          </div>
        ) : null}
        {item.doi ? (
          <div>
            <dt>DOI</dt>
            <dd>
              <a className="link" href={`https://doi.org/${item.doi}`} target="_blank" rel="noreferrer">
                {item.doi}
                <ExternalIcon size={12} />
              </a>
            </dd>
          </div>
        ) : null}
        <CollectionEditor item={item} />
        <TagEditor item={item} />
      </dl>

      <section className="prose-block">
        <h3>
          附件<span className="h-count">{item.attachments.length}</span>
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
        <p className="prose">{item.abstract}</p>
      </section>

      <section className="prose-block">
        <h3>
          笔记<span className="h-count">{item.notes.length}</span>
          {item.notes.length > 0 ? (
            <button type="button" className="text-btn" onClick={() => (readerTab.value = "notes")}>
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

export function Reader() {
  const item = selectedItem.value
  const tab = readerTab.value
  const focused = focusMode.value
  const child = focusedChildKey.value
  const scrollRef = useRef<HTMLDivElement>(null)
  const anchor = useRef({ key: selectedItemKey.value, tab })

  useEffect(() => {
    const nextKey = selectedItemKey.value
    const nextTab = readerTab.value
    if (anchor.current.key === nextKey && anchor.current.tab === nextTab) return
    if (noteDraftDirty()) {
      const keep = !window.confirm("这条笔记还有未保存的修改。离开后会丢弃这些修改。")
      if (keep) {
        selectedItemKey.value = anchor.current.key
        readerTab.value = anchor.current.tab
        return
      }
      discardNoteDraft()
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
    <main className="pane reader" aria-label="阅读">
      <header className="pane-bar reader-bar">
        {focused ? (
          <button type="button" className="icon-btn" title="显示侧栏 (⌘\)" aria-label="显示侧栏与列表" onClick={() => (focusMode.value = false)}>
            <SidebarIcon />
          </button>
        ) : null}
        {focused && item ? (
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
                  if (!approveNoteLeave()) return
                  readerTab.value = entry.id
                }}
              >
                {entry.label}
              </button>
            ))}
          </div>
        ) : null}
        <span className="bar-spacer" />
        {item ? (
          <button type="button" className="tool-btn" onClick={() => void copyText("cite", bibtex(item))} title="复制 BibTeX">
            <CopyIcon size={14} />
            {copied.value === "cite" ? "已复制" : "复制引用"}
          </button>
        ) : null}
      </header>
      <div className={tab === "read" ? "scroll reader-scroll reading" : "scroll reader-scroll"} ref={scrollRef}>
        {item && tab === "read" ? (
          <PdfView item={item} scrollRef={scrollRef} initialPage={readerPage.value} />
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
