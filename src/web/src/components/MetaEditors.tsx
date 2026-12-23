import type { JSX } from "preact"
import { useRef, useState } from "preact/hooks"
import { addItemCollection, addItemTag, knownTags, removeItemCollection, removeItemTag } from "../edit-state"
import { t } from "../i18n"
import { childCollections, collectionPath, tagHue } from "../library"
import type { Collection, LibraryItem } from "../types"
import { AnchoredPopover } from "./AnchoredPopover"
import { computeRovingIndex } from "./AriaPrimitives"
import { CloseIcon, PlusIcon } from "./Icons"
import "./editing.css"

function collectVisibleCollections(
  parentKey: string | null,
  query: string,
  out: Collection[] = [],
): Collection[] {
  const rows = childCollections(parentKey).filter((collection) => !query || collectionVisible(collection, query))
  for (const collection of rows) {
    out.push(collection)
    collectVisibleCollections(collection.key, query, out)
  }
  return out
}

export function CollectionEditor({ item }: { item: LibraryItem }) {
  const [open, setOpen] = useState(false)
  const [query, setQuery] = useState("")
  const triggerRef = useRef<HTMLButtonElement>(null)
  const inputRef = useRef<HTMLInputElement>(null)
  const optionRefs = useRef<Array<HTMLButtonElement | null>>([])

  const trimmedQuery = query.trim().toLowerCase()
  const taken = new Set(item.collectionKeys)
  const visibleCollections = open ? collectVisibleCollections(null, trimmedQuery) : []
  const keyToIndex = new Map<string, number>()
  visibleCollections.forEach((col, idx) => keyToIndex.set(col.key, idx))
  const disabledFlags = visibleCollections.map((col) => taken.has(col.key))

  function focusChoice(index: number | null) {
    if (index === null) return
    optionRefs.current[index]?.focus()
  }

  function handleInputKeyDown(event: JSX.TargetedKeyboardEvent<HTMLInputElement>) {
    if (event.isComposing || event.metaKey || event.ctrlKey || event.altKey) return
    if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      const edgeKey = event.key === "ArrowDown" ? "Home" : "End"
      const targetIdx = computeRovingIndex(0, visibleCollections.length, edgeKey, {
        disabled: disabledFlags,
        orientation: "vertical",
      })
      if (targetIdx !== null) {
        event.preventDefault()
        event.stopPropagation()
        focusChoice(targetIdx)
      }
    }
  }

  function handleOptionKeyDown(index: number, event: JSX.TargetedKeyboardEvent<HTMLButtonElement>) {
    if (event.isComposing || event.metaKey || event.ctrlKey || event.altKey) return
    const nextIdx = computeRovingIndex(index, visibleCollections.length, event.key, {
      disabled: disabledFlags,
      orientation: "vertical",
    })
    if (nextIdx === null) return
    event.preventDefault()
    event.stopPropagation()
    focusChoice(nextIdx)
  }

  return (
    <div>
      <dt>{t("collections")}</dt>
      <dd className="chips meta-anchor">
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
        <AnchoredPopover
          open={open}
          onClose={() => setOpen(false)}
          anchorRef={triggerRef}
          triggerRef={triggerRef}
          initialFocusRef={inputRef}
          preferredSide="bottom"
          align="start"
          offset={6}
          padding={12}
          className="edit-pop"
          role="dialog"
          ariaLabel={t("chooseCollectionAria")}
        >
          <input
            ref={inputRef}
            className="edit-field"
            placeholder={t("searchCollection")}
            aria-label={t("searchCollection")}
            value={query}
            spellcheck={false}
            onInput={(event) => setQuery(event.currentTarget.value)}
            onKeyDown={handleInputKeyDown}
          />
          <ul className="edit-tree">
            <CollectionChoices
              parentKey={null}
              depth={0}
              query={trimmedQuery}
              taken={taken}
              keyToIndex={keyToIndex}
              optionRefs={optionRefs}
              onOptionKeyDown={handleOptionKeyDown}
              onPick={(key) => {
                addItemCollection(item.key, key)
                setOpen(false)
              }}
            />
          </ul>
        </AnchoredPopover>
      </dd>
    </div>
  )
}

function CollectionChoices({
  parentKey,
  depth,
  query,
  taken,
  keyToIndex,
  optionRefs,
  onOptionKeyDown,
  onPick,
}: {
  parentKey: string | null
  depth: number
  query: string
  taken: Set<string>
  keyToIndex: Map<string, number>
  optionRefs: { current: Array<HTMLButtonElement | null> }
  onOptionKeyDown: (index: number, event: JSX.TargetedKeyboardEvent<HTMLButtonElement>) => void
  onPick: (key: string) => void
}): JSX.Element {
  const rows = childCollections(parentKey).filter((collection) => !query || collectionVisible(collection, query))
  return (
    <>
      {rows.map((collection) => {
        const added = taken.has(collection.key)
        const hasVisibleChildren = childCollections(collection.key).some((child) => !query || collectionVisible(child, query))
        const index = keyToIndex.get(collection.key) ?? -1
        return (
          <li key={collection.key}>
            <button
              ref={(el) => {
                if (index >= 0) optionRefs.current[index] = el
              }}
              type="button"
              disabled={added}
              style={{ paddingLeft: `${8 + depth * 14}px` }}
              onClick={() => onPick(collection.key)}
              onKeyDown={(event) => {
                if (index >= 0) onOptionKeyDown(index, event)
              }}
            >
              <span>{collection.name}</span>
              {added ? <span className="muted">{t("added")}</span> : null}
            </button>
            {hasVisibleChildren ? (
              <ul className="edit-tree-sub">
                <CollectionChoices
                  parentKey={collection.key}
                  depth={depth + 1}
                  query={query}
                  taken={taken}
                  keyToIndex={keyToIndex}
                  optionRefs={optionRefs}
                  onOptionKeyDown={onOptionKeyDown}
                  onPick={onPick}
                />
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
  const triggerRef = useRef<HTMLButtonElement>(null)
  const inputRef = useRef<HTMLInputElement>(null)
  const optionRefs = useRef<Array<HTMLButtonElement | null>>([])
  const query = text.trim().toLowerCase()
  const suggestions = knownTags().filter((tag) => !item.tags.includes(tag) && (!query || tag.toLowerCase().includes(query))).slice(0, 8)

  const commit = (value: string) => {
    addItemTag(item.key, value)
    setText("")
    setOpen(false)
  }

  function handleOptionKeyDown(index: number, event: JSX.TargetedKeyboardEvent<HTMLButtonElement>) {
    if (event.isComposing || event.metaKey || event.ctrlKey || event.altKey) return
    const nextIdx = computeRovingIndex(index, suggestions.length, event.key, {
      orientation: "vertical",
    })
    if (nextIdx === null) return
    event.preventDefault()
    event.stopPropagation()
    optionRefs.current[nextIdx]?.focus()
  }

  return (
    <div>
      <dt>{t("tags")}</dt>
      <dd className="chips meta-anchor">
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
        <AnchoredPopover
          open={open}
          onClose={() => setOpen(false)}
          anchorRef={triggerRef}
          triggerRef={triggerRef}
          initialFocusRef={inputRef}
          preferredSide="bottom"
          align="start"
          offset={6}
          padding={12}
          className="edit-pop"
          role="dialog"
          ariaLabel={t("addTagAria")}
        >
          <input
            ref={inputRef}
            className="edit-field"
            placeholder={t("tagInputPlaceholder")}
            aria-label={t("newTagAria")}
            value={text}
            spellcheck={false}
            onInput={(event) => setText(event.currentTarget.value)}
            onKeyDown={(event) => {
              if (event.isComposing) return
              if (event.key === "Enter") {
                event.preventDefault()
                const exact = suggestions.find((tag) => tag.toLowerCase() === text.trim().toLowerCase())
                commit(exact ?? text)
              } else if (
                (event.key === "ArrowDown" || event.key === "ArrowUp") &&
                !event.metaKey &&
                !event.ctrlKey &&
                !event.altKey
              ) {
                const edgeKey = event.key === "ArrowDown" ? "Home" : "End"
                const targetIdx = computeRovingIndex(0, suggestions.length, edgeKey, {
                  orientation: "vertical",
                })
                if (targetIdx !== null) {
                  event.preventDefault()
                  event.stopPropagation()
                  optionRefs.current[targetIdx]?.focus()
                }
              }
            }}
          />
          {suggestions.length > 0 ? (
            <ul className="edit-suggest">
              {suggestions.map((tag, index) => (
                <li key={tag}>
                  <button
                    ref={(el) => {
                      optionRefs.current[index] = el
                    }}
                    type="button"
                    onClick={() => commit(tag)}
                    onKeyDown={(event) => handleOptionKeyDown(index, event)}
                  >
                    <span className="tag" style={{ "--tag-hue": tagHue(tag) }}>
                      {tag}
                    </span>
                  </button>
                </li>
              ))}
            </ul>
          ) : null}
        </AnchoredPopover>
      </dd>
    </div>
  )
}
