import type { JSX } from "preact"
import { useEffect, useId, useMemo, useRef, useState } from "preact/hooks"
import {
  addItemDefaultCollection,
  addItemModalOpen,
  closeAddItemModal,
  closeCollectionModal,
  closeEditItemModal,
  closeTagModal,
  collectionModalState,
  createCollection,
  createItem,
  editItemTarget,
  importLocalPdf,
  ingestItem,
  lastEditError,
  renameCollection,
  renameTagGlobal,
  tagModalState,
  updateItem,
} from "../edit-state"
import { locale, t, type MessageKey } from "../i18n"
import { collectionPath } from "../library"
import { collectionsSignal } from "../library-data"
import { TabList, TabPanel } from "./AriaPrimitives"
import { FormField } from "./FormField"
import { CloseIcon } from "./Icons"
import { ModalAlert, ModalDialog } from "./ModalDialog"
import { usePresenceSnapshot } from "./useAnimatedPresence"
import "./menus-modals.css"

const ITEM_TYPE_OPTIONS: { value: string; labelKey: MessageKey }[] = [
  { value: "journalArticle", labelKey: "kindJournalArticle" },
  { value: "conferencePaper", labelKey: "kindConferencePaper" },
  { value: "preprint", labelKey: "kindPreprint" },
  { value: "book", labelKey: "kindBook" },
  { value: "bookSection", labelKey: "kindBookSection" },
  { value: "thesis", labelKey: "kindThesis" },
  { value: "report", labelKey: "kindReport" },
  { value: "webpage", labelKey: "kindWebpage" },
  { value: "document", labelKey: "kindDocument" },
]

type AddTab = "identifier" | "pdf" | "manual"

function parseAuthors(raw: string): string[] {
  const result: string[] = []
  for (const chunk of raw.split(/[\n;；]+/)) {
    const trimmed = chunk.trim()
    if (!trimmed) continue
    const commaParts = trimmed.split(",").map((part) => part.trim()).filter(Boolean)
    if (commaParts.length >= 3 || (commaParts.length === 2 && /\s/.test(commaParts[0]) && /\s/.test(commaParts[1]))) {
      result.push(...commaParts)
    } else {
      result.push(trimmed)
    }
  }
  return result
}

function parseTags(raw: string): string[] {
  const seen = new Set<string>()
  const tags: string[] = []
  for (const part of raw.split(/[,，]+/)) {
    const tag = part.trim()
    if (!tag || seen.has(tag)) continue
    seen.add(tag)
    tags.push(tag)
  }
  return tags
}

function parseYearFromDate(dateRaw: string): number | undefined {
  const match = dateRaw.match(/\b(1\d{3}|20\d{2})\b/)
  if (!match) return undefined
  const parsed = Number.parseInt(match[1], 10)
  return Number.isFinite(parsed) ? parsed : undefined
}

function useSortedCollectionOptions(): { key: string; label: string }[] {
  const collections = collectionsSignal.value
  const currentLocale = locale.value
  return useMemo(() => {
    const loc = currentLocale === "zh" ? "zh-CN" : "en-US"
    return collections
      .map((collection) => ({
        key: collection.key,
        label: collectionPath(collection.key) || collection.name,
      }))
      .sort((left, right) => left.label.localeCompare(right.label, loc))
  }, [collections, currentLocale])
}

function ModalHeader({
  title,
  titleId,
  onClose,
  disabled,
}: {
  title: string
  titleId: string
  onClose: () => void
  disabled?: boolean
}) {
  return (
    <header className="modal-head">
      <h2 id={titleId} className="modal-title">
        {title}
      </h2>
      <button
        type="button"
        className="icon-btn"
        aria-label={t("close")}
        title={`${t("close")} (Esc)`}
        disabled={disabled}
        onClick={onClose}
      >
        <CloseIcon size={14} />
      </button>
    </header>
  )
}

export function AddItemModal(): JSX.Element | null {
  const open = addItemModalOpen.value
  const collectionOptions = useSortedCollectionOptions()
  const [tab, setTab] = useState<AddTab>("identifier")
  const [busy, setBusy] = useState(false)
  const [localError, setLocalError] = useState("")

  // Shared target collection & tags across tabs
  const [collectionKey, setCollectionKey] = useState("")
  const [tagsText, setTagsText] = useState("")

  // Tab 1: Identifier ingest
  const [source, setSource] = useState("")

  // Tab 3: Manual creation
  const [title, setTitle] = useState("")
  const [itemType, setItemType] = useState("journalArticle")
  const [authorsText, setAuthorsText] = useState("")
  const [dateRaw, setDateRaw] = useState("")
  const [venue, setVenue] = useState("")
  const [publisher, setPublisher] = useState("")
  const [doi, setDoi] = useState("")
  const [arxiv, setArxiv] = useState("")
  const [url, setUrl] = useState("")
  const [abstractText, setAbstractText] = useState("")

  const sourceInputRef = useRef<HTMLInputElement>(null)
  const titleInputRef = useRef<HTMLInputElement>(null)
  const identifierErrorId = useId()
  const pdfErrorId = useId()
  const manualErrorId = useId()

  useEffect(() => {
    if (!open) return
    setTab("identifier")
    setBusy(false)
    setLocalError("")
    setCollectionKey(addItemDefaultCollection.value ?? "")
    setTagsText("")
    setSource("")
    setTitle("")
    setItemType("journalArticle")
    setAuthorsText("")
    setDateRaw("")
    setVenue("")
    setPublisher("")
    setDoi("")
    setArxiv("")
    setUrl("")
    setAbstractText("")
  }, [open])

  useEffect(() => {
    if (!open) return
    if (tab === "identifier") requestAnimationFrame(() => sourceInputRef.current?.focus())
    else if (tab === "manual") requestAnimationFrame(() => titleInputRef.current?.focus())
  }, [open, tab])

  const collectionKeys = collectionKey ? [collectionKey] : []
  const tags = parseTags(tagsText)
  const displayError = localError || lastEditError.value || ""

  async function handleIngestSubmit(event: Event): Promise<void> {
    event.preventDefault()
    if (busy) return
    const trimmed = source.trim()
    if (!trimmed) {
      setLocalError(t("enterIdentifierModal"))
      return
    }
    setLocalError("")
    setBusy(true)
    try {
      const result = await ingestItem(trimmed, collectionKeys, tags)
      if (result) closeAddItemModal()
    } finally {
      setBusy(false)
    }
  }

  async function handlePdfImport(): Promise<void> {
    if (busy) return
    setLocalError("")
    setBusy(true)
    try {
      const itemKey = await importLocalPdf(collectionKeys, tags)
      if (itemKey) closeAddItemModal()
    } finally {
      setBusy(false)
    }
  }

  async function handleManualSubmit(event: Event): Promise<void> {
    event.preventDefault()
    if (busy) return
    const trimmedTitle = title.trim()
    if (!trimmedTitle) {
      setLocalError(t("enterItemTitle"))
      return
    }
    setLocalError("")
    setBusy(true)
    try {
      const trimmedDate = dateRaw.trim()
      const payload: Record<string, unknown> = {
        itemType,
        title: trimmedTitle,
        authors: parseAuthors(authorsText),
        dateRaw: trimmedDate || undefined,
        year: trimmedDate ? parseYearFromDate(trimmedDate) : undefined,
        venue: venue.trim() || undefined,
        publisher: publisher.trim() || undefined,
        doi: doi.trim() || undefined,
        arxiv: arxiv.trim() || undefined,
        url: url.trim() || undefined,
        abstract: abstractText.trim() || undefined,
        collectionKeys,
        tags,
      }
      const key = await createItem(payload)
      if (key) closeAddItemModal()
    } finally {
      setBusy(false)
    }
  }

  function submitOnCmdEnter(event: KeyboardEvent): void {
    if ((event.metaKey || event.ctrlKey) && event.key === "Enter") {
      event.preventDefault()
      const form = (event.currentTarget as HTMLElement | null)?.closest("form")
      form?.requestSubmit()
    }
  }

  const targetMetaFields = (
    <div className="modal-grid modal-grid-2 modal-grid-spaced">
      <label className="modal-field">
        <span className="modal-label">{t("targetCollection")}</span>
        <select
          className="modal-select"
          value={collectionKey}
          disabled={busy}
          onChange={(event) => setCollectionKey(event.currentTarget.value)}
        >
          <option value="">{t("noCollectionUnfiled")}</option>
          {collectionOptions.map((option) => (
            <option key={option.key} value={option.key}>
              {option.label}
            </option>
          ))}
        </select>
      </label>
      <label className="modal-field">
        <span className="modal-label">{t("tagsCommaSeparated")}</span>
        <input
          type="text"
          className="modal-input"
          placeholder={t("tagsExamplePlaceholder")}
          value={tagsText}
          disabled={busy}
          onInput={(event) => setTagsText(event.currentTarget.value)}
        />
      </label>
    </div>
  )

  return (
    <ModalDialog
      open={open}
      backdropClassName="modal-backdrop"
      dialogClassName="modal-window"
      ariaLabelledBy="add-item-title"
      initialFocusRef={sourceInputRef}
      dismissDisabled={busy}
      onClose={closeAddItemModal}
    >
        <ModalHeader title={t("addItem")} titleId="add-item-title" onClose={closeAddItemModal} disabled={busy} />
        <div className="modal-tabs-wrap">
          <TabList
            idPrefix="add-item"
            label={t("addItemMethodAria")}
            value={tab}
            disabled={busy}
            className="modal-segmented"
            tabClassName="modal-seg-btn"
            activeTabClassName="modal-seg-btn active"
            options={[
              { id: "identifier", content: t("addTabIdentifier") },
              { id: "pdf", content: t("addTabPdf") },
              { id: "manual", content: t("addTabManual") },
            ]}
            onChange={(next) => {
              setLocalError("")
              setTab(next)
            }}
          />
        </div>

        <TabPanel idPrefix="add-item" tabId="identifier" active={tab === "identifier"} className="modal-form">
          <form className="modal-form" noValidate onSubmit={(e) => void handleIngestSubmit(e)}>
            <div className="modal-body">
              <FormField
                variant="modal"
                required
                label={t("identifierFieldLabel")}
                hint={t("identifierHint")}
                invalid={Boolean(displayError)}
                describedBy={displayError ? identifierErrorId : undefined}
              >
                {(controlProps) => (
                  <input
                    {...controlProps}
                    ref={sourceInputRef}
                    type="text"
                    className="modal-input mono"
                    placeholder={t("identifierPlaceholder")}
                    value={source}
                    disabled={busy}
                    onInput={(event) => setSource(event.currentTarget.value)}
                  />
                )}
              </FormField>
              <div className="modal-examples">
                <button
                  type="button"
                  className="modal-example-chip"
                  disabled={busy}
                  onClick={() => setSource("2602.15927")}
                >
                  {t("exampleChip", "2602.15927")}
                </button>
                <button
                  type="button"
                  className="modal-example-chip"
                  disabled={busy}
                  onClick={() => setSource("10.18653/v1/2023.acl-long.1")}
                >
                  {t("exampleChip", "10.18653/v1/2023.acl-long.1")}
                </button>
              </div>
              {targetMetaFields}
              <ModalAlert id={identifierErrorId}>{displayError}</ModalAlert>
            </div>
            <footer className="modal-foot">
              <button type="button" className="modal-btn secondary" disabled={busy} onClick={closeAddItemModal}>
                {t("cancel")}
              </button>
              <button type="submit" className="modal-btn primary" disabled={busy || !source.trim()}>
                {busy ? <span className="modal-spinner" aria-hidden="true" /> : null}
                {busy ? t("fetchingMetaAndPdf") : t("importItemBtn")}
              </button>
            </footer>
          </form>
        </TabPanel>

        <TabPanel idPrefix="add-item" tabId="pdf" active={tab === "pdf"} className="modal-form">
            <div className="modal-body">
              <div className="modal-pdf-box">
                <p className="modal-pdf-title">{t("pickLocalPdfTitle")}</p>
                <p className="modal-pdf-desc">
                  {t("pickLocalPdfDesc")}
                </p>
                <button
                  type="button"
                  className="modal-btn primary"
                  disabled={busy}
                  aria-describedby={displayError ? pdfErrorId : undefined}
                  onClick={() => void handlePdfImport()}
                >
                  {busy ? <span className="modal-spinner" aria-hidden="true" /> : null}
                  {busy ? t("importingAndArchiving") : t("choosePdfFileDots")}
                </button>
              </div>
              {targetMetaFields}
              <ModalAlert id={pdfErrorId}>{displayError}</ModalAlert>
            </div>
            <footer className="modal-foot">
              <button type="button" className="modal-btn secondary" disabled={busy} onClick={closeAddItemModal}>
                {t("close")}
              </button>
            </footer>
        </TabPanel>

        <TabPanel idPrefix="add-item" tabId="manual" active={tab === "manual"} className="modal-form">
          <form className="modal-form" noValidate onSubmit={(e) => void handleManualSubmit(e)}>
            <div className="modal-body">
              <FormField
                variant="modal"
                required
                label={t("fieldTitle")}
                invalid={Boolean(displayError)}
                describedBy={displayError ? manualErrorId : undefined}
              >
                {(controlProps) => (
                  <input
                    {...controlProps}
                    ref={titleInputRef}
                    type="text"
                    className="modal-input"
                    placeholder={t("titlePlaceholder")}
                    value={title}
                    disabled={busy}
                    onInput={(event) => setTitle(event.currentTarget.value)}
                  />
                )}
              </FormField>

              <div className="modal-grid modal-grid-2">
                <label className="modal-field">
                  <span className="modal-label">{t("fieldItemType")}</span>
                  <select
                    className="modal-select"
                    value={itemType}
                    disabled={busy}
                    onChange={(event) => setItemType(event.currentTarget.value)}
                  >
                    {ITEM_TYPE_OPTIONS.map((opt) => (
                      <option key={opt.value} value={opt.value}>
                        {t(opt.labelKey)}
                      </option>
                    ))}
                  </select>
                </label>
                <label className="modal-field">
                  <span className="modal-label">{t("fieldYearDate")}</span>
                  <input
                    type="text"
                    className="modal-input"
                    placeholder={t("yearDatePlaceholder")}
                    value={dateRaw}
                    disabled={busy}
                    onInput={(event) => setDateRaw(event.currentTarget.value)}
                  />
                </label>
              </div>

              <label className="modal-field">
                <span className="modal-label">{t("fieldAuthorsMultiline")}</span>
                <textarea
                  className="modal-textarea"
                  rows={2}
                  placeholder={"Ashish Vaswani\nNoam Shazeer"}
                  value={authorsText}
                  disabled={busy}
                  onInput={(event) => setAuthorsText(event.currentTarget.value)}
                  onKeyDown={submitOnCmdEnter}
                />
              </label>

              <div className="modal-grid modal-grid-2">
                <label className="modal-field">
                  <span className="modal-label">{t("fieldVenueFull")}</span>
                  <input
                    type="text"
                    className="modal-input"
                    placeholder={t("venuePlaceholder")}
                    value={venue}
                    disabled={busy}
                    onInput={(event) => setVenue(event.currentTarget.value)}
                  />
                </label>
                <label className="modal-field">
                  <span className="modal-label">{t("publisher")}</span>
                  <input
                    type="text"
                    className="modal-input"
                    placeholder={t("publisherPlaceholder")}
                    value={publisher}
                    disabled={busy}
                    onInput={(event) => setPublisher(event.currentTarget.value)}
                  />
                </label>
              </div>

              <div className="modal-grid modal-grid-2">
                <label className="modal-field">
                  <span className="modal-label">DOI</span>
                  <input
                    type="text"
                    className="modal-input mono"
                    placeholder="10.xxxx/..."
                    value={doi}
                    disabled={busy}
                    onInput={(event) => setDoi(event.currentTarget.value)}
                  />
                </label>
                <label className="modal-field">
                  <span className="modal-label">arXiv ID</span>
                  <input
                    type="text"
                    className="modal-input mono"
                    placeholder="2501.01234"
                    value={arxiv}
                    disabled={busy}
                    onInput={(event) => setArxiv(event.currentTarget.value)}
                  />
                </label>
              </div>

              <label className="modal-field">
                <span className="modal-label">{t("fieldUrlFull")}</span>
                <input
                  type="url"
                  className="modal-input mono"
                  placeholder="https://..."
                  value={url}
                  disabled={busy}
                  onInput={(event) => setUrl(event.currentTarget.value)}
                />
              </label>

              {targetMetaFields}

              <label className="modal-field">
                <span className="modal-label">{t("abstract")}</span>
                <textarea
                  className="modal-textarea"
                  rows={3}
                  placeholder={t("abstractPlaceholder")}
                  value={abstractText}
                  disabled={busy}
                  onInput={(event) => setAbstractText(event.currentTarget.value)}
                  onKeyDown={submitOnCmdEnter}
                />
              </label>

              <ModalAlert id={manualErrorId}>{displayError}</ModalAlert>
            </div>
            <footer className="modal-foot">
              <button type="button" className="modal-btn secondary" disabled={busy} onClick={closeAddItemModal}>
                {t("cancel")}
              </button>
              <button type="submit" className="modal-btn primary" disabled={busy || !title.trim()}>
                {busy ? <span className="modal-spinner" aria-hidden="true" /> : null}
                {busy ? t("creating") : t("createItemBtn")}
              </button>
            </footer>
          </form>
        </TabPanel>
    </ModalDialog>
  )
}

export function EditItemModal(): JSX.Element | null {
  const target = editItemTarget.value
  const snapshot = usePresenceSnapshot(target)
  const [busy, setBusy] = useState(false)
  const [localError, setLocalError] = useState("")

  const [title, setTitle] = useState("")
  const [itemType, setItemType] = useState("journalArticle")
  const [authorsText, setAuthorsText] = useState("")
  const [dateRaw, setDateRaw] = useState("")
  const [venue, setVenue] = useState("")
  const [publisher, setPublisher] = useState("")
  const [volume, setVolume] = useState("")
  const [issue, setIssue] = useState("")
  const [pages, setPages] = useState("")
  const [place, setPlace] = useState("")
  const [doi, setDoi] = useState("")
  const [arxiv, setArxiv] = useState("")
  const [url, setUrl] = useState("")
  const [abstractText, setAbstractText] = useState("")

  const titleRef = useRef<HTMLInputElement>(null)
  const editErrorId = useId()

  useEffect(() => {
    if (!target) return
    setBusy(false)
    setLocalError("")
    setTitle(target.title)
    setItemType(target.kind || "journalArticle")
    setAuthorsText(target.authors.join("\n"))
    setDateRaw(target.dateRaw ?? (target.year > 0 ? String(target.year) : ""))
    setVenue(target.venue ?? "")
    setPublisher(target.publisher ?? "")
    setVolume(target.volume ?? "")
    setIssue(target.issue ?? "")
    setPages(target.pages ?? "")
    setPlace(target.place ?? "")
    setDoi(target.doi ?? "")
    setArxiv(target.arxiv ?? "")
    setUrl(target.url ?? "")
    setAbstractText(target.abstract ?? "")
  }, [target])

  if (!snapshot) return null

  const typeOptions: { value: string; label: string }[] = ITEM_TYPE_OPTIONS.map((option) => ({
    value: option.value,
    label: t(option.labelKey),
  }))
  if (!typeOptions.some((option) => option.value === itemType)) {
    typeOptions.push({ value: itemType, label: itemType })
  }
  const displayError = localError || lastEditError.value || ""

  async function handleSave(event: Event): Promise<void> {
    event.preventDefault()
    if (!target || busy) return
    const trimmedTitle = title.trim()
    if (!trimmedTitle) {
      setLocalError(t("enterItemTitle"))
      return
    }
    setLocalError("")
    setBusy(true)
    try {
      const trimmedDate = dateRaw.trim()
      const parsedYear = trimmedDate ? parseYearFromDate(trimmedDate) : 0
      const payload: Record<string, unknown> = {
        title: trimmedTitle,
        itemType,
        authors: parseAuthors(authorsText),
        dateRaw: trimmedDate,
        venue: venue.trim(),
        publisher: publisher.trim(),
        volume: volume.trim(),
        issue: issue.trim(),
        pages: pages.trim(),
        place: place.trim(),
        doi: doi.trim(),
        arxiv: arxiv.trim(),
        url: url.trim(),
        abstract: abstractText.trim(),
      }
      if (parsedYear !== undefined) payload.year = parsedYear
      const ok = await updateItem(target.key, payload)
      if (ok) closeEditItemModal()
    } finally {
      setBusy(false)
    }
  }

  function submitOnCmdEnter(event: KeyboardEvent): void {
    if ((event.metaKey || event.ctrlKey) && event.key === "Enter") {
      event.preventDefault()
      const form = (event.currentTarget as HTMLElement | null)?.closest("form")
      form?.requestSubmit()
    }
  }

  return (
    <ModalDialog
      open={Boolean(target)}
      backdropClassName="modal-backdrop"
      dialogClassName="modal-window wide"
      ariaLabelledBy="edit-item-title"
      initialFocusRef={titleRef}
      dismissDisabled={busy}
      onClose={closeEditItemModal}
    >
        <ModalHeader title={t("editItemInfo")} titleId="edit-item-title" onClose={closeEditItemModal} disabled={busy} />
        <form className="modal-form" noValidate onSubmit={(e) => void handleSave(e)}>
          <div className="modal-body">
            <FormField
              variant="modal"
              required
              label={t("fieldTitle")}
              invalid={Boolean(displayError)}
              describedBy={displayError ? editErrorId : undefined}
            >
              {(controlProps) => (
                <input
                  {...controlProps}
                  ref={titleRef}
                  type="text"
                  className="modal-input"
                  value={title}
                  disabled={busy}
                  onInput={(event) => setTitle(event.currentTarget.value)}
                />
              )}
            </FormField>

            <div className="modal-grid modal-grid-2">
              <label className="modal-field">
                <span className="modal-label">{t("fieldItemType")}</span>
                <select
                  className="modal-select"
                  value={itemType}
                  disabled={busy}
                  onChange={(event) => setItemType(event.currentTarget.value)}
                >
                  {typeOptions.map((opt) => (
                    <option key={opt.value} value={opt.value}>
                      {opt.label}
                    </option>
                  ))}
                </select>
              </label>
              <label className="modal-field">
                <span className="modal-label">{t("dateYearLabel")}</span>
                <input
                  type="text"
                  className="modal-input"
                  placeholder={t("dateYearPlaceholder")}
                  value={dateRaw}
                  disabled={busy}
                  onInput={(event) => setDateRaw(event.currentTarget.value)}
                />
              </label>
            </div>

            <label className="modal-field">
              <span className="modal-label">{t("fieldAuthorsLines")}</span>
              <textarea
                className="modal-textarea"
                rows={3}
                value={authorsText}
                disabled={busy}
                onInput={(event) => setAuthorsText(event.currentTarget.value)}
                onKeyDown={submitOnCmdEnter}
              />
            </label>

            <div className="modal-grid modal-grid-2">
              <label className="modal-field">
                <span className="modal-label">{t("venue")}</span>
                <input
                  type="text"
                  className="modal-input"
                  value={venue}
                  disabled={busy}
                  onInput={(event) => setVenue(event.currentTarget.value)}
                />
              </label>
              <label className="modal-field">
                <span className="modal-label">{t("publisher")}</span>
                <input
                  type="text"
                  className="modal-input"
                  value={publisher}
                  disabled={busy}
                  onInput={(event) => setPublisher(event.currentTarget.value)}
                />
              </label>
            </div>

            <div className="modal-grid modal-grid-3">
              <label className="modal-field">
                <span className="modal-label">{t("fieldVolume")}</span>
                <input
                  type="text"
                  className="modal-input"
                  value={volume}
                  disabled={busy}
                  onInput={(event) => setVolume(event.currentTarget.value)}
                />
              </label>
              <label className="modal-field">
                <span className="modal-label">{t("fieldIssue")}</span>
                <input
                  type="text"
                  className="modal-input"
                  value={issue}
                  disabled={busy}
                  onInput={(event) => setIssue(event.currentTarget.value)}
                />
              </label>
              <label className="modal-field">
                <span className="modal-label">{t("pages")}</span>
                <input
                  type="text"
                  className="modal-input"
                  placeholder="1-14"
                  value={pages}
                  disabled={busy}
                  onInput={(event) => setPages(event.currentTarget.value)}
                />
              </label>
            </div>

            <div className="modal-grid modal-grid-3">
              <label className="modal-field">
                <span className="modal-label">{t("place")}</span>
                <input
                  type="text"
                  className="modal-input"
                  value={place}
                  disabled={busy}
                  onInput={(event) => setPlace(event.currentTarget.value)}
                />
              </label>
              <label className="modal-field">
                <span className="modal-label">DOI</span>
                <input
                  type="text"
                  className="modal-input mono"
                  value={doi}
                  disabled={busy}
                  onInput={(event) => setDoi(event.currentTarget.value)}
                />
              </label>
              <label className="modal-field">
                <span className="modal-label">arXiv</span>
                <input
                  type="text"
                  className="modal-input mono"
                  value={arxiv}
                  disabled={busy}
                  onInput={(event) => setArxiv(event.currentTarget.value)}
                />
              </label>
            </div>

            <label className="modal-field">
              <span className="modal-label">{t("url")}</span>
              <input
                type="url"
                className="modal-input mono"
                value={url}
                disabled={busy}
                onInput={(event) => setUrl(event.currentTarget.value)}
              />
            </label>

            <label className="modal-field">
              <span className="modal-label">{t("abstract")}</span>
              <textarea
                className="modal-textarea"
                rows={4}
                value={abstractText}
                disabled={busy}
                onInput={(event) => setAbstractText(event.currentTarget.value)}
                onKeyDown={submitOnCmdEnter}
              />
            </label>

            <ModalAlert id={editErrorId}>{displayError}</ModalAlert>
          </div>
          <footer className="modal-foot">
            <button type="button" className="modal-btn secondary" disabled={busy} onClick={closeEditItemModal}>
              {t("cancel")}
            </button>
            <button type="submit" className="modal-btn primary" disabled={busy || !title.trim()}>
              {busy ? <span className="modal-spinner" aria-hidden="true" /> : null}
              {busy ? t("savingChanges") : t("saveChanges")}
            </button>
          </footer>
        </form>
    </ModalDialog>
  )
}

export function CollectionModal(): JSX.Element | null {
  const state = collectionModalState.value
  const snapshot = usePresenceSnapshot(state)
  const [name, setName] = useState("")
  const [busy, setBusy] = useState(false)
  const [localError, setLocalError] = useState("")
  const inputRef = useRef<HTMLInputElement>(null)
  const collectionErrorId = useId()

  useEffect(() => {
    if (!state) return
    setBusy(false)
    setLocalError("")
    setName(state.mode === "rename" ? state.collection.name : "")
    if (state.mode === "rename") {
      requestAnimationFrame(() => inputRef.current?.select())
    }
  }, [state])

  if (!snapshot) return null

  const parentLabel = snapshot.mode === "create" && snapshot.parentKey ? collectionPath(snapshot.parentKey) : ""
  const title = snapshot.mode === "rename" ? t("renameCollection") : parentLabel ? t("newSubcollection") : t("newCollection")
  const displayError = localError || lastEditError.value || ""

  async function handleSubmit(event: Event): Promise<void> {
    event.preventDefault()
    if (!state || busy) return
    const trimmed = name.trim()
    if (!trimmed) {
      setLocalError(t("enterCollectionName"))
      return
    }
    setLocalError("")
    setBusy(true)
    try {
      if (state.mode === "create") {
        const key = await createCollection(trimmed, state.parentKey)
        if (key) closeCollectionModal()
      } else {
        const ok = await renameCollection(state.collection.key, trimmed)
        if (ok) closeCollectionModal()
      }
    } finally {
      setBusy(false)
    }
  }

  return (
    <ModalDialog
      open={Boolean(state)}
      backdropClassName="modal-backdrop"
      dialogClassName="modal-window compact"
      ariaLabelledBy="collection-modal-title"
      initialFocusRef={inputRef}
      dismissDisabled={busy}
      onClose={closeCollectionModal}
    >
        <ModalHeader title={title} titleId="collection-modal-title" onClose={closeCollectionModal} disabled={busy} />
        <form className="modal-form" noValidate onSubmit={(e) => void handleSubmit(e)}>
          <div className="modal-body">
            {parentLabel ? <div className="modal-parent-pill">{t("parentCollectionLabel", parentLabel)}</div> : null}
            <FormField
              variant="modal"
              required
              label={t("collectionNameField")}
              invalid={Boolean(displayError)}
              describedBy={displayError ? collectionErrorId : undefined}
            >
              {(controlProps) => (
                <input
                  {...controlProps}
                  ref={inputRef}
                  type="text"
                  className="modal-input"
                  placeholder={t("collectionNamePlaceholder")}
                  value={name}
                  disabled={busy}
                  onInput={(event) => setName(event.currentTarget.value)}
                />
              )}
            </FormField>
            <ModalAlert id={collectionErrorId}>{displayError}</ModalAlert>
          </div>
          <footer className="modal-foot">
            <button type="button" className="modal-btn secondary" disabled={busy} onClick={closeCollectionModal}>
              {t("cancel")}
            </button>
            <button type="submit" className="modal-btn primary" disabled={busy || !name.trim()}>
              {busy ? <span className="modal-spinner" aria-hidden="true" /> : null}
              {snapshot.mode === "rename" ? t("save") : t("create")}
            </button>
          </footer>
        </form>
    </ModalDialog>
  )
}

export function TagModal(): JSX.Element | null {
  const state = tagModalState.value
  const snapshot = usePresenceSnapshot(state)
  const [name, setName] = useState("")
  const [busy, setBusy] = useState(false)
  const [localError, setLocalError] = useState("")
  const inputRef = useRef<HTMLInputElement>(null)
  const tagErrorId = useId()

  useEffect(() => {
    if (!state) return
    setBusy(false)
    setLocalError("")
    setName(state.mode === "rename" ? state.tag : "")
    if (state.mode === "rename") {
      requestAnimationFrame(() => inputRef.current?.select())
    }
  }, [state])

  if (!snapshot) return null

  const title = snapshot.mode === "merge" ? t("mergeTagTitle") : t("renameTagTitle")
  const placeholder = snapshot.mode === "merge" ? t("mergeTargetTagPlaceholder") : t("newTagNamePlaceholder")
  const displayError = localError || lastEditError.value || ""

  async function handleSubmit(event: Event): Promise<void> {
    event.preventDefault()
    if (!state || busy) return
    const trimmed = name.trim()
    if (!trimmed) {
      setLocalError(placeholder)
      return
    }
    setLocalError("")
    setBusy(true)
    try {
      const ok = await renameTagGlobal(state.tag, trimmed)
      if (ok) closeTagModal()
    } finally {
      setBusy(false)
    }
  }

  return (
    <ModalDialog
      open={Boolean(state)}
      backdropClassName="modal-backdrop"
      dialogClassName="modal-window compact"
      ariaLabelledBy="tag-modal-title"
      initialFocusRef={inputRef}
      dismissDisabled={busy}
      onClose={closeTagModal}
    >
        <ModalHeader title={title} titleId="tag-modal-title" onClose={closeTagModal} disabled={busy} />
        <form className="modal-form" noValidate onSubmit={(e) => void handleSubmit(e)}>
          <div className="modal-body">
            <div className="modal-parent-pill">#{snapshot.tag}</div>
            <FormField
              variant="modal"
              required
              label={title}
              invalid={Boolean(displayError)}
              describedBy={displayError ? tagErrorId : undefined}
            >
              {(controlProps) => (
                <input
                  {...controlProps}
                  ref={inputRef}
                  type="text"
                  className="modal-input"
                  placeholder={placeholder}
                  value={name}
                  disabled={busy}
                  onInput={(event) => setName(event.currentTarget.value)}
                />
              )}
            </FormField>
            <ModalAlert id={tagErrorId}>{displayError}</ModalAlert>
          </div>
          <footer className="modal-foot">
            <button type="button" className="modal-btn secondary" disabled={busy} onClick={closeTagModal}>
              {t("cancel")}
            </button>
            <button type="submit" className="modal-btn primary" disabled={busy || !name.trim()}>
              {busy ? <span className="modal-spinner" aria-hidden="true" /> : null}
              {t("save")}
            </button>
          </footer>
        </form>
    </ModalDialog>
  )
}
