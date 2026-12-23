import type { JSX } from "preact"
import { useEffect, useMemo, useRef, useState } from "preact/hooks"
import {
  batchOrganizeItems,
  batchTagModalItemKeys,
  closeBatchTagModal,
  knownTags,
  lastEditError,
} from "../edit-state"
import { t } from "../i18n"
import { CloseIcon } from "./Icons"
import { ModalAlert, ModalDialog } from "./ModalDialog"
import "./menus-modals.css"

export function BatchTagModal(): JSX.Element | null {
  const itemKeys = batchTagModalItemKeys.value
  const [query, setQuery] = useState("")
  const [activeIndex, setActiveIndex] = useState(-1)
  const [busy, setBusy] = useState(false)
  const [localError, setLocalError] = useState("")
  const inputRef = useRef<HTMLInputElement>(null)

  useEffect(() => {
    if (!itemKeys) return
    setQuery("")
    setActiveIndex(-1)
    setBusy(false)
    setLocalError("")
  }, [itemKeys])

  const allTags = itemKeys ? knownTags() : []
  const suggestions = useMemo(() => {
    const q = query.trim().toLowerCase()
    if (!q) return allTags
    return allTags.filter((tag) => tag.toLowerCase().includes(q))
  }, [allTags, query])

  useEffect(() => {
    if (activeIndex >= suggestions.length) {
      setActiveIndex(suggestions.length > 0 ? suggestions.length - 1 : -1)
    }
  }, [activeIndex, suggestions.length])

  if (!itemKeys) return null

  const displayError = localError || lastEditError.value || ""

  async function applyTag(rawTag: string): Promise<void> {
    if (!itemKeys || busy) return
    const tag = rawTag.trim()
    if (!tag) {
      setLocalError(t("batchTagPlaceholder"))
      return
    }
    setLocalError("")
    setBusy(true)
    try {
      await batchOrganizeItems(itemKeys, { addTags: [tag] }, t("batchTagAdded", tag))
      closeBatchTagModal()
    } finally {
      setBusy(false)
    }
  }

  function handleSubmit(event: Event): void {
    event.preventDefault()
    const chosen = activeIndex >= 0 && activeIndex < suggestions.length ? suggestions[activeIndex] : query
    void applyTag(chosen)
  }

  function handleInputKeyDown(event: KeyboardEvent): void {
    if (suggestions.length === 0) return
    if (event.key === "ArrowDown") {
      event.preventDefault()
      setActiveIndex((prev) => (prev + 1 >= suggestions.length ? 0 : prev + 1))
    } else if (event.key === "ArrowUp") {
      event.preventDefault()
      setActiveIndex((prev) => (prev <= 0 ? suggestions.length - 1 : prev - 1))
    }
  }

  return (
    <ModalDialog
      open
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
          title={t("close")}
          aria-label={t("close")}
          disabled={busy}
          onClick={closeBatchTagModal}
        >
          <CloseIcon size={14} />
        </button>
      </header>
      <form className="modal-form" onSubmit={handleSubmit}>
        <div className="modal-body">
          <div className="modal-parent-pill">{t("batchSelectedCount", itemKeys.length)}</div>
          <label className="modal-field">
            <span className="modal-label">
              {t("tags")}
              <span className="modal-label-req">*</span>
            </span>
            <input
              ref={inputRef}
              type="text"
              className="modal-input"
              role="combobox"
              aria-autocomplete="list"
              aria-expanded={suggestions.length > 0}
              aria-controls="batch-tag-suggestions"
              aria-activedescendant={activeIndex >= 0 ? `batch-tag-opt-${activeIndex}` : undefined}
              placeholder={t("batchTagPlaceholder")}
              value={query}
              disabled={busy}
              onInput={(event) => {
                setQuery(event.currentTarget.value)
                setActiveIndex(-1)
                setLocalError("")
              }}
              onKeyDown={handleInputKeyDown}
            />
          </label>
          {suggestions.length > 0 ? (
            <ul
              id="batch-tag-suggestions"
              className="batch-tag-suggest"
              role="listbox"
              aria-label={t("batchTagSuggestionsAria")}
            >
              {suggestions.map((tag, index) => (
                <li
                  key={tag}
                  id={`batch-tag-opt-${index}`}
                  role="option"
                  aria-selected={index === activeIndex}
                >
                  <button
                    type="button"
                    className={index === activeIndex ? "batch-tag-option active" : "batch-tag-option"}
                    disabled={busy}
                    onMouseEnter={() => setActiveIndex(index)}
                    onClick={() => void applyTag(tag)}
                  >
                    #{tag}
                  </button>
                </li>
              ))}
            </ul>
          ) : null}
          <ModalAlert>{displayError}</ModalAlert>
        </div>
        <footer className="modal-foot">
          <button type="button" className="modal-btn secondary" disabled={busy} onClick={closeBatchTagModal}>
            {t("cancel")}
          </button>
          <button
            type="submit"
            className="modal-btn primary"
            disabled={busy || (!query.trim() && activeIndex < 0)}
          >
            {busy ? <span className="modal-spinner" aria-hidden="true" /> : null}
            {t("add")}
          </button>
        </footer>
      </form>
    </ModalDialog>
  )
}
