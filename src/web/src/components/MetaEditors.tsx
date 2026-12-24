import type { JSX } from "preact"
import { useEffect, useRef, useState } from "preact/hooks"
import { addItemCollection, addItemTag, knownTags, removeItemCollection, removeItemTag } from "../edit-state"
import { t } from "../i18n"
import { childCollections, collectionPath, tagHue } from "../library"
import type { Collection, LibraryItem } from "../types"
import { CloseIcon, PlusIcon } from "./Icons"
import { usePopoverFocusRestore } from "./popover-focus"
import "./editing.css"

export function CollectionEditor({ item }: { item: LibraryItem }) {
  const [open, setOpen] = useState(false)
  const [query, setQuery] = useState("")
  const box = useRef<HTMLDivElement>(null)
  const triggerRef = useRef<HTMLButtonElement>(null)
  const { suppressNextRestore } = usePopoverFocusRestore({ open, triggerRef })

  useEffect(() => {
    if (!open) return
    const close = (event: PointerEvent) => {
      if (box.current && event.target instanceof Node && !box.current.contains(event.target)) {
        suppressNextRestore()
        setOpen(false)
      }
    }
    const onKey = (event: KeyboardEvent) => {
      if (event.key === "Escape") setOpen(false)
    }
    document.addEventListener("pointerdown", close)
    window.addEventListener("keydown", onKey)
    return () => {
      document.removeEventListener("pointerdown", close)
      window.removeEventListener("keydown", onKey)
    }
  }, [open, suppressNextRestore])

  return (
    <div>
      <dt>{t("collections")}</dt>
      <dd className="chips meta-anchor" ref={box}>
        {item.collectionKeys.length === 0 ? <span className="muted">{t("unfiled")}</span> : null}
        {item.collectionKeys.map((key) => (
          <span key={key} className="chip chip-edit">
            {collectionPath(key)}
            <button type="button" className="chip-x" aria-label={t("removeFromCollectionAria", collectionPath(key))} onClick={() => removeItemCollection(item.key, key)}>
              <CloseIcon size={10} />
            </button>
          </span>
        ))}
        <button
          ref={triggerRef}
          type="button"
          className="chip chip-add"
          aria-label={t("addCollectionAria")}
          aria-expanded={open}
          onClick={() => {
            setQuery("")
            setOpen((value) => !value)
          }}
        >
          <PlusIcon size={11} />
        </button>
        {open ? (
          <div className="edit-pop" role="dialog" aria-label={t("chooseCollectionAria")}>
            <input
              className="edit-field"
              placeholder={t("searchCollection")}
              aria-label={t("searchCollection")}
              value={query}
              spellcheck={false}
              autoFocus
              onInput={(event) => setQuery(event.currentTarget.value)}
            />
            <ul className="edit-tree">
              <CollectionChoices
                parentKey={null}
                depth={0}
                query={query.trim().toLowerCase()}
                taken={new Set(item.collectionKeys)}
                onPick={(key) => {
                  addItemCollection(item.key, key)
                  setOpen(false)
                }}
              />
            </ul>
          </div>
        ) : null}
      </dd>
    </div>
  )
}

function CollectionChoices({
  parentKey,
  depth,
  query,
  taken,
  onPick,
}: {
  parentKey: string | null
  depth: number
  query: string
  taken: Set<string>
  onPick: (key: string) => void
}): JSX.Element {
  const rows = childCollections(parentKey).filter((collection) => !query || collectionVisible(collection, query))
  return (
    <>
      {rows.map((collection) => {
        const added = taken.has(collection.key)
        const hasVisibleChildren = childCollections(collection.key).some((child) => !query || collectionVisible(child, query))
        return (
          <li key={collection.key}>
            <button type="button" disabled={added} style={{ paddingLeft: `${8 + depth * 14}px` }} onClick={() => onPick(collection.key)}>
              <span>{collection.name}</span>
              {added ? <span className="muted">{t("added")}</span> : null}
            </button>
            {hasVisibleChildren ? (
              <ul className="edit-tree-sub">
                <CollectionChoices parentKey={collection.key} depth={depth + 1} query={query} taken={taken} onPick={onPick} />
              </ul>
            ) : null}
          </li>
        )
      })}
      {depth === 0 && rows.length === 0 ? <li className="edit-empty">{t("noMatchingCollections")}</li> : null}
    </>
  )
}

function collectionVisible(collection: Collection, query: string): boolean {
  if (collection.name.toLowerCase().includes(query)) return true
  return childCollections(collection.key).some((child) => collectionVisible(child, query))
}

export function TagEditor({ item }: { item: LibraryItem }) {
  const [open, setOpen] = useState(false)
  const [text, setText] = useState("")
  const box = useRef<HTMLDivElement>(null)
  const triggerRef = useRef<HTMLButtonElement>(null)
  const { suppressNextRestore } = usePopoverFocusRestore({ open, triggerRef })
  const query = text.trim().toLowerCase()
  const suggestions = knownTags().filter((tag) => !item.tags.includes(tag) && (!query || tag.toLowerCase().includes(query))).slice(0, 8)

  useEffect(() => {
    if (!open) return
    const close = (event: PointerEvent) => {
      if (box.current && event.target instanceof Node && !box.current.contains(event.target)) {
        suppressNextRestore()
        setOpen(false)
      }
    }
    const onKey = (event: KeyboardEvent) => {
      if (event.key === "Escape") setOpen(false)
    }
    document.addEventListener("pointerdown", close)
    window.addEventListener("keydown", onKey)
    return () => {
      document.removeEventListener("pointerdown", close)
      window.removeEventListener("keydown", onKey)
    }
  }, [open, suppressNextRestore])

  const commit = (value: string) => {
    addItemTag(item.key, value)
    setText("")
    setOpen(false)
  }

  return (
    <div>
      <dt>{t("tags")}</dt>
      <dd className="chips meta-anchor" ref={box}>
        {item.tags.length === 0 ? <span className="muted">{t("noTags")}</span> : null}
        {item.tags.map((tag) => (
          <span key={tag} className="tag tag-edit" style={{ "--tag-hue": tagHue(tag) }}>
            {tag}
            <button type="button" className="tag-x" aria-label={t("removeTagAria", tag)} onClick={() => removeItemTag(item.key, tag)}>
              <CloseIcon size={10} />
            </button>
          </span>
        ))}
        <button
          ref={triggerRef}
          type="button"
          className="chip chip-add tag-add"
          aria-label={t("addTagAria")}
          aria-expanded={open}
          onClick={() => {
            setText("")
            setOpen((value) => !value)
          }}
        >
          <PlusIcon size={11} />
        </button>
        {open ? (
          <div className="edit-pop" role="dialog" aria-label={t("addTagAria")}>
            <input
              className="edit-field"
              placeholder={t("tagInputPlaceholder")}
              aria-label={t("newTagAria")}
              value={text}
              spellcheck={false}
              autoFocus
              onInput={(event) => setText(event.currentTarget.value)}
              onKeyDown={(event) => {
                if (event.key === "Enter") {
                  event.preventDefault()
                  const exact = suggestions.find((tag) => tag.toLowerCase() === text.trim().toLowerCase())
                  commit(exact ?? text)
                } else if (event.key === "Escape") {
                  event.preventDefault()
                  setOpen(false)
                }
              }}
            />
            {suggestions.length > 0 ? (
              <ul className="edit-suggest">
                {suggestions.map((tag) => (
                  <li key={tag}>
                    <button type="button" onClick={() => commit(tag)}>
                      <span className="tag" style={{ "--tag-hue": tagHue(tag) }}>
                        {tag}
                      </span>
                    </button>
                  </li>
                ))}
              </ul>
            ) : null}
          </div>
        ) : null}
      </dd>
    </div>
  )
}
