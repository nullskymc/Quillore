import type { TargetedEvent } from "preact"
import { useEffect, useRef } from "preact/hooks"
import { approveNoteLeave, collectionDrop, itemDragType } from "../edit-state"
import { attachmentSummary, authorShort, availability, availabilityLabel, collectionName, primaryPdf, tagHue } from "../library"
import { libraryPhase } from "../library-data"
import { runLibrarySearch } from "../search"
import {
  focusedChildKey,
  openChild,
  openSearchHit,
  query,
  searchHits,
  searchMode,
  searchWarning,
  selectItem,
  selectedCollectionKey,
  selectedItemKey,
  visibleItems,
} from "../state"
import type { LibraryItem, SearchMode } from "../types"
import { AttachmentIcon, AvailabilityIcon } from "./Children"
import { NoteIcon, SearchIcon } from "./Icons"

const modes: { id: SearchMode; label: string }[] = [
  { id: "hybrid", label: "混合" },
  { id: "semantic", label: "语义" },
  { id: "lexical", label: "关键词" },
]

function escapeRegExp(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
}

function renderSnippet(snippet: string, queryText: string) {
  const tokens = [...new Set(queryText.trim().split(/\s+/).filter((token) => token.length >= 2 || /[^\x00-\x7f]/.test(token)))]
  if (tokens.length === 0) return snippet
  tokens.sort((left, right) => right.length - left.length)
  const pattern = new RegExp(`(${tokens.map(escapeRegExp).join("|")})`, "gi")
  const parts = snippet.split(pattern)
  if (parts.length === 1) return snippet
  const lookup = new Set(tokens.map((token) => token.toLowerCase()))
  return parts.map((part, index) => (lookup.has(part.toLowerCase()) ? <mark key={index} className="snippet-hit">{part}</mark> : part))
}

export const searchInput = { current: null as HTMLInputElement | null }

export function ItemList() {
  const items = visibleItems.value
  const hits = searchHits.value
  const current = selectedItemKey.value
  const listRef = useRef<HTMLDivElement>(null)
  const searching = hits !== null

  useEffect(() => {
    if (!current) return
    listRef.current?.querySelector(`[data-item="${current}"]`)?.scrollIntoView({ block: "nearest" })
  }, [current])

  useEffect(() => {
    const text = query.value.trim()
    if (!text) {
      searchHits.value = null
      searchWarning.value = null
      return
    }
    const timer = window.setTimeout(() => {
      void runLibrarySearch()
    }, 300)
    return () => window.clearTimeout(timer)
  }, [query.value, searchMode.value, selectedCollectionKey.value])

  return (
    <section className="pane list" aria-label="文献列表">
      <header className="pane-bar list-bar">
        <h2 className="list-title">{searching ? "检索结果" : collectionName(selectedCollectionKey.value)}</h2>
        <span className="list-count">{items.length} 篇</span>
      </header>
      <div className="search-wrap">
        <label className="search">
          <SearchIcon size={14} />
          <input
            ref={(node) => {
              searchInput.current = node
            }}
            type="search"
            placeholder="搜索题名、作者或标签"
            aria-label="搜索文献"
            value={query.value}
            spellcheck={false}
            onInput={(event: TargetedEvent<HTMLInputElement>) => {
              searchHits.value = null
              query.value = event.currentTarget.value
            }}
          />
          {query.value ? null : <kbd>⌘K</kbd>}
        </label>
        <div className="search-modes" role="radiogroup" aria-label="检索模式" hidden={!query.value.trim()}>
          <div className="segmented">
            {modes.map((mode) => (
              <button
                key={mode.id}
                type="button"
                role="radio"
                aria-checked={searchMode.value === mode.id}
                className={searchMode.value === mode.id ? "segment active" : "segment"}
                onClick={() => {
                  searchHits.value = null
                  searchMode.value = mode.id
                }}
              >
                {mode.label}
              </button>
            ))}
          </div>
        </div>
        {searchWarning.value ? <p className="search-note">{searchWarning.value}</p> : null}
      </div>
      <div className="scroll list-scroll" ref={listRef}>
        {libraryPhase.value === "loading" ? (
          <div className="list-empty">
            <p>正在读取文献库</p>
          </div>
        ) : items.length === 0 ? (
          <div className="list-empty">
            <p>{searching ? "没有检索到文献" : "没有匹配的文献"}</p>
            {query.value ? <p className="list-empty-sub">试试更短的关键词，或切换到「全部文献」。</p> : null}
          </div>
        ) : (
          items.map((item) => {
            const hit = hits?.find((entry) => entry.itemKey === item.key)
            const selected = item.key === current
            const pdf = primaryPdf(item)
            const status = pdf ? availability(pdf) : null
            const hasSnippet = Boolean(hit?.snippet && hit.snippet.trim() !== item.title.trim())
            const kids = attachmentSummary(item)
            if (item.notes.length > 0) kids.push(`${item.notes.length} 条笔记`)
            return (
              <div key={item.key} className={selected ? "row-group open" : "row-group"}>
                <button
                  type="button"
                  className={selected ? "row selected" : "row"}
                  aria-current={selected ? "true" : undefined}
                  data-item={item.key}
                  draggable
                  onDragStart={(event) => {
                    event.dataTransfer?.setData(itemDragType, item.key)
                    event.dataTransfer?.setData("text/plain", item.key)
                    if (event.dataTransfer) event.dataTransfer.effectAllowed = "copyMove"
                  }}
                  onDragEnd={() => {
                    collectionDrop.value = null
                  }}
                  onClick={() => {
                    const leaving = item.key !== current || hit != null
                    if (leaving && !approveNoteLeave()) return
                    if (hit) openSearchHit(hit)
                    else selectItem(item.key)
                  }}
                >
                  <span className="row-title">{item.title}</span>
                  <span className="row-meta">
                    <span className="row-byline">
                      {[authorShort(item.authors), item.year > 0 ? String(item.year) : "", item.venue].filter(Boolean).join(" · ")}
                    </span>
                    {status ? (
                      <span className={`row-avail avail-${status}`} title={`主 PDF ${availabilityLabel(status)}`}>
                        <AvailabilityIcon state={status} />
                      </span>
                    ) : null}
                    {!hasSnippet && hit?.page ? <span className="row-page">p.{hit.page}</span> : null}
                  </span>
                  {hasSnippet && hit?.snippet ? (
                    <span className="row-snippet-box">
                      <span className="row-snippet">{renderSnippet(hit.snippet, query.value)}</span>
                      {hit.page ? <span className="row-page">p.{hit.page}</span> : null}
                    </span>
                  ) : null}
                  <span className="row-foot">
                    <span className="row-kids">{kids.length > 0 ? kids.join(" · ") : "无附件"}</span>
                    {item.tags.slice(0, 2).map((tag) => (
                      <span key={tag} className="tag" style={{ "--tag-hue": tagHue(tag) }}>
                        {tag}
                      </span>
                    ))}
                  </span>
                </button>
                {selected ? <ChildRows item={item} /> : null}
              </div>
            )
          })
        )}
      </div>
    </section>
  )
}

function ChildRows({ item }: { item: LibraryItem }) {
  if (item.attachments.length === 0 && item.notes.length === 0) return null
  const focused = focusedChildKey.value
  return (
    <ul className="child-rows" aria-label="附件和笔记">
      {item.attachments.map((attachment) => {
        const state = availability(attachment)
        return (
          <li key={attachment.key}>
            <button
              type="button"
              className={focused === attachment.key ? "child-row focused" : "child-row"}
              onClick={() => {
                if (!approveNoteLeave()) return
                openChild(item.key, attachment.key, "attachment")
              }}
            >
              <span className="child-icon">
                <AttachmentIcon attachment={attachment} size={14} />
              </span>
              <span className="child-title">{attachment.title}</span>
              <span className={`child-state avail-${state}`} title={availabilityLabel(state)}>
                <AvailabilityIcon state={state} size={12} />
              </span>
            </button>
          </li>
        )
      })}
      {item.notes.map((note) => (
        <li key={note.key}>
          <button
            type="button"
            className={focused === note.key ? "child-row focused" : "child-row"}
              onClick={() => {
                if (!approveNoteLeave()) return
                openChild(item.key, note.key, "note")
              }}
          >
            <span className="child-icon">
              <NoteIcon size={14} />
            </span>
            <span className="child-title">{note.title}</span>
          </button>
        </li>
      ))}
    </ul>
  )
}
