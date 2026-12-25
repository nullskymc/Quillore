import type { JSX } from "preact"
import { useEffect, useId, useMemo, useRef, useState } from "preact/hooks"
import {
  batchOrganizeItems,
  batchTagModalKeys,
  closeBatchTagModal,
  knownTags,
  lastEditError,
} from "../edit-state"
import { t } from "../i18n"
import { tagHue } from "../library"
import { itemsSignal } from "../library-data"
import { FormField } from "./FormField"
import { CloseIcon } from "./Icons"
import { ModalAlert, ModalDialog } from "./ModalDialog"
import { usePresenceSnapshot } from "./useAnimatedPresence"
import "./menus-modals.css"

const MAX_SUGGESTIONS = 12

export function BatchTagModal(): JSX.Element | null {
  const keys = batchTagModalKeys.value
  const activeKeys = keys && keys.length > 0 ? keys : null
  const snapshotKeys = usePresenceSnapshot(activeKeys)
  const allItems = itemsSignal.value
  const [text, setText] = useState("")
  const [activeIndex, setActiveIndex] = useState(-1)
  const [busy, setBusy] = useState(false)
  const [localError, setLocalError] = useState("")
  const inputRef = useRef<HTMLInputElement>(null)
  const errorId = useId()

  useEffect(() => {
    if (!keys) return
    setText("")
    setActiveIndex(-1)
    setBusy(false)
    setLocalError("")
  }, [keys])

  const allTags = useMemo(() => {
    void allItems
    return knownTags()
  }, [allItems])

  const query = text.trim().toLowerCase()
  const suggestions = useMemo(() => {
    return allTags
      .filter((tag) => !query || tag.toLowerCase().includes(query))
      .slice(0, MAX_SUGGESTIONS)
  }, [allTags, query])

  useEffect(() => {
    if (activeIndex >= suggestions.length) {
      setActiveIndex(suggestions.length > 0 ? suggestions.length - 1 : -1)
    }
  }, [activeIndex, suggestions.length])

  if (!snapshotKeys) return null

  const displayError = localError || lastEditError.value || ""

  async function commitTag(rawTag: string): Promise<void> {
    if (!activeKeys || busy) return
    const trimmed = rawTag.trim()
    if (!trimmed) {
      setLocalError(t("newTagNamePlaceholder"))
      return
    }
    setLocalError("")
    setBusy(true)
    try {
      await batchOrganizeItems(activeKeys, { addTags: [trimmed] }, t("batchTagAdded", trimmed))
      closeBatchTagModal()
    } finally {
      setBusy(false)
    }
  }

  function handleSubmit(event: Event): void {
    event.preventDefault()
    if (busy) return
    if (activeIndex >= 0 && activeIndex < suggestions.length) {
      void commitTag(suggestions[activeIndex])
      return
    }
    const exact = suggestions.find((tag) => tag.toLowerCase() === query)
    void commitTag(exact ?? text)
  }

  function handleInputKeyDown(event: KeyboardEvent): void {
    if (event.isComposing) return
    if (event.key === "ArrowDown") {
      if (suggestions.length === 0) return
      event.preventDefault()
      setActiveIndex((prev) => (prev + 1) % suggestions.length)
    } else if (event.key === "ArrowUp") {
      if (suggestions.length === 0) return
      event.preventDefault()
      setActiveIndex((prev) => (prev <= 0 ? suggestions.length - 1 : prev - 1))
    }
  }

  const activeOptionId =
    activeIndex >= 0 && activeIndex < suggestions.length ? `batch-tag-option-${activeIndex}` : undefined

  return (
    <ModalDialog
      open={Boolean(keys && keys.length > 0)}
      backdropClassName="modal-backdrop"
      dialogClassName="modal-window compact"
      ariaLabelledBy="batch-tag-modal-title"
      initialFocusRef={inputRef}
      dismissDisabled={busy}
      onClose={closeBatchTagModal}
    >
      <header className="modal-head">
        <h2 id="batch-tag-modal-title" className="modal-title">
          {t("batchAddTagTitle")}
        </h2>
        <button
          type="button"
          className="icon-btn"
          aria-label={t("close")}
          title={`${t("close")} (Esc)`}
          disabled={busy}
          onClick={closeBatchTagModal}
        >
          <CloseIcon size={14} />
        </button>
      </header>
      <form className="modal-form" noValidate onSubmit={handleSubmit}>
        <div className="modal-body">
          <div className="modal-parent-pill">{t("batchSelectedCount", snapshotKeys.length)}</div>
          <FormField
            variant="modal"
            required
            label={t("batchEnterTagPrompt")}
            invalid={Boolean(displayError)}
            describedBy={displayError ? errorId : undefined}
          >
            {(controlProps) => (
              <input
                {...controlProps}
                ref={inputRef}
                type="text"
                className="modal-input"
                role="combobox"
                aria-autocomplete="list"
                aria-expanded={suggestions.length > 0}
                aria-controls={suggestions.length > 0 ? "batch-tag-suggestions" : undefined}
                aria-activedescendant={activeOptionId}
                placeholder={t("tagInputPlaceholder")}
                value={text}
                spellcheck={false}
                disabled={busy}
                onInput={(event) => {
                  setText(event.currentTarget.value)
                  setActiveIndex(-1)
                  if (localError) setLocalError("")
                }}
                onKeyDown={handleInputKeyDown}
              />
            )}
          </FormField>
          {suggestions.length > 0 ? (
            <ul
              id="batch-tag-suggestions"
              className="batch-tag-suggestions"
              role="listbox"
              aria-label={t("tags")}
            >
              {suggestions.map((tag, index) => {
                const selected = index === activeIndex
                return (
                  <li key={tag} role="presentation">
                    <button
                      id={`batch-tag-option-${index}`}
                      type="button"
                      role="option"
                      aria-selected={selected}
                      className={selected ? "batch-tag-option active" : "batch-tag-option"}
                      disabled={busy}
                      onMouseEnter={() => setActiveIndex(index)}
                      onClick={() => void commitTag(tag)}
                    >
                      <span className="tag" style={{ "--tag-hue": tagHue(tag) }}>
                        {tag}
                      </span>
                    </button>
                  </li>
                )
              })}
            </ul>
          ) : text.trim() ? (
            <p className="modal-hint">{t("batchTagSuggestionsEmpty")}</p>
          ) : null}
          <ModalAlert id={errorId}>{displayError}</ModalAlert>
        </div>
        <footer className="modal-foot">
          <button type="button" className="modal-btn secondary" disabled={busy} onClick={closeBatchTagModal}>
            {t("cancel")}
          </button>
          <button
            type="submit"
            className="modal-btn primary"
            disabled={busy || (!text.trim() && activeIndex < 0)}
          >
            {busy ? <span className="modal-spinner" aria-hidden="true" /> : null}
            {t("add")}
          </button>
        </footer>
      </form>
    </ModalDialog>
  )
}
