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

interface FlatCollectionChoice {
  collection: Collection
  depth: number
  disabled: boolean
}

function collectVisibleCollections(
  parentKey: string | null,
  depth: number,
  query: string,
  taken: Set<string>,
  out: FlatCollectionChoice[] = [],
): FlatCollectionChoice[] {
  const rows = childCollections(parentKey).filter((collection) => !query || collectionVisible(collection, query))
  for (const collection of rows) {
    out.push({ collection, depth, disabled: taken.has(collection.key) })
    collectVisibleCollections(collection.key, depth + 1, query, taken, out)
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
  const choices = open ? collectVisibleCollections(null, 0, trimmedQuery, new Set(item.collectionKeys)) : []
  const disabledFlags = choices.map((choice) => choice.disabled)

  const focusChoice = (idx: number | null) => {
    if (idx === null) return
    optionRefs.current[idx]?.focus()
  }

  const handleInputKeyDown = (event: JSX.TargetedKeyboardEvent<HTMLInputElement>) => {
    if (event.isComposing || event.metaKey || event.ctrlKey || event.altKey) return
    if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      const targetKey = event.key === "ArrowDown" ? "Home" : "End"
      const nextIdx = computeRovingIndex(0, choices.length, targetKey, {
        disabled: disabledFlags,
        orientation: "vertical",
      })
      if (nextIdx !== null) {
        event.preventDefault()
        event.stopPropagation()
        focusChoice(nextIdx)
      }
    }
  }

  const handleOptionKeyDown = (index: number, event: JSX.TargetedKeyboardEvent<HTMLButtonElement>) => {
    if (event.isComposing || event.metaKey || event.ctrlKey || event.altKey) return
    const nextIdx = computeRovingIndex(index, choices.length, event.key, {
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
          <span key={key} className="chip chip-edit" title={collectionPath(key)}>
            <span className="chip-label">{collectionPath(key)}</span>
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
          side="bottom"
          align="start"
          offset={6}
          padding={8}
          initialFocusRef={inputRef}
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
            {choices.length === 0 ? (
              <li className="edit-empty">{t("noMatchingCollections")}</li>
            ) : (
              choices.map(({ collection, depth, disabled }, index) => (
                <li key={collection.key}>
                  <button
                    ref={(el) => {
                      optionRefs.current[index] = el
                    }}
                    type="button"
                    disabled={disabled}
                    style={{ paddingLeft: `${8 + depth * 14}px` }}
                    onClick={() => {
                      addItemCollection(item.key, collection.key)
                      setOpen(false)
                    }}
                    onKeyDown={(event) => handleOptionKeyDown(index, event)}
                  >
                    <span>{collection.name}</span>
                    {disabled ? <span className="muted">{t("added")}</span> : null}
                  </button>
                </li>
              ))
            )}
          </ul>
        </AnchoredPopover>
      </dd>
    </div>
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

  const focusSuggestion = (idx: number | null) => {
    if (idx === null) return
    optionRefs.current[idx]?.focus()
  }

  const handleOptionKeyDown = (index: number, event: JSX.TargetedKeyboardEvent<HTMLButtonElement>) => {
    if (event.isComposing || event.metaKey || event.ctrlKey || event.altKey) return
    const nextIdx = computeRovingIndex(index, suggestions.length, event.key, {
      orientation: "vertical",
    })
    if (nextIdx === null) return
    event.preventDefault()
    event.stopPropagation()
    focusSuggestion(nextIdx)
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
          side="bottom"
          align="start"
          offset={6}
          padding={8}
          initialFocusRef={inputRef}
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
              } else if ((event.key === "ArrowDown" || event.key === "ArrowUp") && !event.metaKey && !event.ctrlKey && !event.altKey) {
                const targetKey = event.key === "ArrowDown" ? "Home" : "End"
                const nextIdx = computeRovingIndex(0, suggestions.length, targetKey, {
                  orientation: "vertical",
                })
                if (nextIdx !== null) {
                  event.preventDefault()
                  event.stopPropagation()
                  focusSuggestion(nextIdx)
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
