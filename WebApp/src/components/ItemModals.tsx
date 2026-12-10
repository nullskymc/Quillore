import type { JSX } from "preact"
import { useEffect, useMemo, useRef, useState } from "preact/hooks"
import {
  addItemDefaultCollection,
  addItemModalOpen,
  closeAddItemModal,
  closeCollectionModal,
  closeEditItemModal,
  collectionModalState,
  createCollection,
  createItem,
  editItemTarget,
  importLocalPdf,
  ingestItem,
  lastEditError,
  renameCollection,
  updateItem,
} from "../edit-state"
import { collectionPath } from "../library"
import { collectionsSignal } from "../library-data"
import { CloseIcon } from "./Icons"
import "./menus-modals.css"

const ITEM_TYPE_OPTIONS: { value: string; label: string }[] = [
  { value: "journalArticle", label: "期刊论文" },
  { value: "conferencePaper", label: "会议论文" },
  { value: "preprint", label: "预印本" },
  { value: "book", label: "图书" },
  { value: "bookSection", label: "书章节" },
  { value: "thesis", label: "学位论文" },
  { value: "report", label: "报告" },
  { value: "webpage", label: "网页" },
  { value: "document", label: "文档" },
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
  return useMemo(() => {
    return collections
      .map((collection) => ({
        key: collection.key,
        label: collectionPath(collection.key) || collection.name,
      }))
      .sort((left, right) => left.label.localeCompare(right.label, "zh"))
  }, [collections])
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
        aria-label="关闭"
        title="关闭 (Esc)"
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
    requestAnimationFrame(() => sourceInputRef.current?.focus())
  }, [open])

  useEffect(() => {
    if (!open) return
    if (tab === "identifier") requestAnimationFrame(() => sourceInputRef.current?.focus())
    else if (tab === "manual") requestAnimationFrame(() => titleInputRef.current?.focus())
  }, [open, tab])

  useEffect(() => {
    if (!open) return
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || busy) return
      event.preventDefault()
      event.stopPropagation()
      closeAddItemModal()
    }
    window.addEventListener("keydown", onKeyDown, true)
    return () => window.removeEventListener("keydown", onKeyDown, true)
  }, [open, busy])

  if (!open) return null

  const collectionKeys = collectionKey ? [collectionKey] : []
  const tags = parseTags(tagsText)
  const displayError = localError || lastEditError.value || ""

  async function handleIngestSubmit(event: Event): Promise<void> {
    event.preventDefault()
    if (busy) return
    const trimmed = source.trim()
    if (!trimmed) {
      setLocalError("请输入 DOI、arXiv ID 或论文链接")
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
      setLocalError("请输入文献标题")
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
    <div className="modal-grid modal-grid-2" style={{ marginTop: "12px" }}>
      <label className="modal-field" style={{ marginTop: 0 }}>
        <span className="modal-label">目标分类</span>
        <select
          className="modal-select"
          value={collectionKey}
          disabled={busy}
          onChange={(event) => setCollectionKey(event.currentTarget.value)}
        >
          <option value="">不加入分类（未归类）</option>
          {collectionOptions.map((option) => (
            <option key={option.key} value={option.key}>
              {option.label}
            </option>
          ))}
        </select>
      </label>
      <label className="modal-field" style={{ marginTop: 0 }}>
        <span className="modal-label">标签（逗号分隔）</span>
        <input
          type="text"
          className="modal-input"
          placeholder="例如：LLM, 精读"
          value={tagsText}
          disabled={busy}
          onInput={(event) => setTagsText(event.currentTarget.value)}
        />
      </label>
    </div>
  )

  return (
    <div
      className="modal-backdrop"
      onMouseDown={(event) => {
        if (!busy && event.target === event.currentTarget) closeAddItemModal()
      }}
    >
      <div className="modal-window" role="dialog" aria-modal="true" aria-labelledby="add-item-title">
        <ModalHeader title="新增文献" titleId="add-item-title" onClose={closeAddItemModal} disabled={busy} />
        <div className="modal-tabs-wrap">
          <div className="modal-segmented" role="tablist" aria-label="新增文献方式">
            <button
              type="button"
              role="tab"
              aria-selected={tab === "identifier"}
              className={tab === "identifier" ? "modal-seg-btn active" : "modal-seg-btn"}
              disabled={busy}
              onClick={() => {
                setLocalError("")
                setTab("identifier")
              }}
            >
              标识符导入
            </button>
            <button
              type="button"
              role="tab"
              aria-selected={tab === "pdf"}
              className={tab === "pdf" ? "modal-seg-btn active" : "modal-seg-btn"}
              disabled={busy}
              onClick={() => {
                setLocalError("")
                setTab("pdf")
              }}
            >
              导入本地 PDF
            </button>
            <button
              type="button"
              role="tab"
              aria-selected={tab === "manual"}
              className={tab === "manual" ? "modal-seg-btn active" : "modal-seg-btn"}
              disabled={busy}
              onClick={() => {
                setLocalError("")
                setTab("manual")
              }}
            >
              手动新建
            </button>
          </div>
        </div>

        {tab === "identifier" ? (
          <form className="modal-form" onSubmit={(e) => void handleIngestSubmit(e)}>
            <div className="modal-body">
              <label className="modal-field">
                <span className="modal-label">
                  DOI / arXiv ID / 论文链接<span className="modal-label-req">*</span>
                </span>
                <input
                  ref={sourceInputRef}
                  type="text"
                  className="modal-input mono"
                  placeholder="10.18653/v1/2023.acl-long.1 或 2602.15927"
                  value={source}
                  disabled={busy}
                  onInput={(event) => setSource(event.currentTarget.value)}
                />
              </label>
              <p className="modal-hint">支持标准 DOI、arXiv 编号（含链接）或论文页面 URL，会自动抓取元数据并归档可获取的 PDF。</p>
              <div className="modal-examples">
                <button
                  type="button"
                  className="modal-example-chip"
                  disabled={busy}
                  onClick={() => setSource("2602.15927")}
                >
                  示例: 2602.15927
                </button>
                <button
                  type="button"
                  className="modal-example-chip"
                  disabled={busy}
                  onClick={() => setSource("10.18653/v1/2023.acl-long.1")}
                >
                  示例: 10.18653/v1/2023.acl-long.1
                </button>
              </div>
              {targetMetaFields}
              {displayError ? <div className="modal-error">{displayError}</div> : null}
            </div>
            <footer className="modal-foot">
              <button type="button" className="modal-btn secondary" disabled={busy} onClick={closeAddItemModal}>
                取消
              </button>
              <button type="submit" className="modal-btn primary" disabled={busy || !source.trim()}>
                {busy ? <span className="modal-spinner" aria-hidden="true" /> : null}
                {busy ? "正在抓取元数据与 PDF…" : "导入文献"}
              </button>
            </footer>
          </form>
        ) : null}

        {tab === "pdf" ? (
          <div className="modal-form">
            <div className="modal-body">
              <div className="modal-pdf-box">
                <p className="modal-pdf-title">从本地选取 PDF 文件</p>
                <p className="modal-pdf-desc">
                  Quillore 会自动从 PDF 内容中识别 DOI、arXiv 编号与标题作者元数据，并将文件复制归档到当前文献库 Vault。
                </p>
                <button
                  type="button"
                  className="modal-btn primary"
                  disabled={busy}
                  onClick={() => void handlePdfImport()}
                >
                  {busy ? <span className="modal-spinner" aria-hidden="true" /> : null}
                  {busy ? "正在导入并归档…" : "选择 PDF 文件…"}
                </button>
              </div>
              {targetMetaFields}
              {displayError ? <div className="modal-error">{displayError}</div> : null}
            </div>
            <footer className="modal-foot">
              <button type="button" className="modal-btn secondary" disabled={busy} onClick={closeAddItemModal}>
                关闭
              </button>
            </footer>
          </div>
        ) : null}

        {tab === "manual" ? (
          <form className="modal-form" onSubmit={(e) => void handleManualSubmit(e)}>
            <div className="modal-body">
              <label className="modal-field">
                <span className="modal-label">
                  标题<span className="modal-label-req">*</span>
                </span>
                <input
                  ref={titleInputRef}
                  type="text"
                  className="modal-input"
                  placeholder="输入论文或文献标题"
                  value={title}
                  disabled={busy}
                  onInput={(event) => setTitle(event.currentTarget.value)}
                />
              </label>

              <div className="modal-grid modal-grid-2">
                <label className="modal-field" style={{ marginTop: 0 }}>
                  <span className="modal-label">文献类型</span>
                  <select
                    className="modal-select"
                    value={itemType}
                    disabled={busy}
                    onChange={(event) => setItemType(event.currentTarget.value)}
                  >
                    {ITEM_TYPE_OPTIONS.map((opt) => (
                      <option key={opt.value} value={opt.value}>
                        {opt.label}
                      </option>
                    ))}
                  </select>
                </label>
                <label className="modal-field" style={{ marginTop: 0 }}>
                  <span className="modal-label">年份 / 日期</span>
                  <input
                    type="text"
                    className="modal-input"
                    placeholder="例如：2025 或 2025-03-15"
                    value={dateRaw}
                    disabled={busy}
                    onInput={(event) => setDateRaw(event.currentTarget.value)}
                  />
                </label>
              </div>

              <label className="modal-field">
                <span className="modal-label">作者（每行一位，或用分号分隔）</span>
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
                <label className="modal-field" style={{ marginTop: 0 }}>
                  <span className="modal-label">来源 / 期刊 / 会议</span>
                  <input
                    type="text"
                    className="modal-input"
                    placeholder="例如：NeurIPS 2024"
                    value={venue}
                    disabled={busy}
                    onInput={(event) => setVenue(event.currentTarget.value)}
                  />
                </label>
                <label className="modal-field" style={{ marginTop: 0 }}>
                  <span className="modal-label">出版社</span>
                  <input
                    type="text"
                    className="modal-input"
                    placeholder="例如：ACL / PMLR"
                    value={publisher}
                    disabled={busy}
                    onInput={(event) => setPublisher(event.currentTarget.value)}
                  />
                </label>
              </div>

              <div className="modal-grid modal-grid-2">
                <label className="modal-field" style={{ marginTop: 0 }}>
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
                <label className="modal-field" style={{ marginTop: 0 }}>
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
                <span className="modal-label">网址 (URL)</span>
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
                <span className="modal-label">摘要</span>
                <textarea
                  className="modal-textarea"
                  rows={3}
                  placeholder="可选填写论文摘要…"
                  value={abstractText}
                  disabled={busy}
                  onInput={(event) => setAbstractText(event.currentTarget.value)}
                  onKeyDown={submitOnCmdEnter}
                />
              </label>

              {displayError ? <div className="modal-error">{displayError}</div> : null}
            </div>
            <footer className="modal-foot">
              <button type="button" className="modal-btn secondary" disabled={busy} onClick={closeAddItemModal}>
                取消
              </button>
              <button type="submit" className="modal-btn primary" disabled={busy || !title.trim()}>
                {busy ? <span className="modal-spinner" aria-hidden="true" /> : null}
                {busy ? "正在创建…" : "创建文献"}
              </button>
            </footer>
          </form>
        ) : null}
      </div>
    </div>
  )
}

export function EditItemModal(): JSX.Element | null {
  const target = editItemTarget.value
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
    requestAnimationFrame(() => titleRef.current?.focus())
  }, [target])

  useEffect(() => {
    if (!target) return
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || busy) return
      event.preventDefault()
      event.stopPropagation()
      closeEditItemModal()
    }
    window.addEventListener("keydown", onKeyDown, true)
    return () => window.removeEventListener("keydown", onKeyDown, true)
  }, [target, busy])

  if (!target) return null

  const typeOptions = ITEM_TYPE_OPTIONS.some((option) => option.value === itemType)
    ? ITEM_TYPE_OPTIONS
    : [...ITEM_TYPE_OPTIONS, { value: itemType, label: itemType }]
  const displayError = localError || lastEditError.value || ""

  async function handleSave(event: Event): Promise<void> {
    event.preventDefault()
    if (!target || busy) return
    const trimmedTitle = title.trim()
    if (!trimmedTitle) {
      setLocalError("请输入文献标题")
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
    <div
      className="modal-backdrop"
      onMouseDown={(event) => {
        if (!busy && event.target === event.currentTarget) closeEditItemModal()
      }}
    >
      <div className="modal-window wide" role="dialog" aria-modal="true" aria-labelledby="edit-item-title">
        <ModalHeader title="编辑文献信息" titleId="edit-item-title" onClose={closeEditItemModal} disabled={busy} />
        <form className="modal-form" onSubmit={(e) => void handleSave(e)}>
          <div className="modal-body">
            <label className="modal-field">
              <span className="modal-label">
                标题<span className="modal-label-req">*</span>
              </span>
              <input
                ref={titleRef}
                type="text"
                className="modal-input"
                value={title}
                disabled={busy}
                onInput={(event) => setTitle(event.currentTarget.value)}
              />
            </label>

            <div className="modal-grid modal-grid-2">
              <label className="modal-field" style={{ marginTop: 0 }}>
                <span className="modal-label">文献类型</span>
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
              <label className="modal-field" style={{ marginTop: 0 }}>
                <span className="modal-label">日期 / 年份</span>
                <input
                  type="text"
                  className="modal-input"
                  placeholder="例如：2024 或 2024-06-01"
                  value={dateRaw}
                  disabled={busy}
                  onInput={(event) => setDateRaw(event.currentTarget.value)}
                />
              </label>
            </div>

            <label className="modal-field">
              <span className="modal-label">作者（每行一位）</span>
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
              <label className="modal-field" style={{ marginTop: 0 }}>
                <span className="modal-label">来源</span>
                <input
                  type="text"
                  className="modal-input"
                  value={venue}
                  disabled={busy}
                  onInput={(event) => setVenue(event.currentTarget.value)}
                />
              </label>
              <label className="modal-field" style={{ marginTop: 0 }}>
                <span className="modal-label">出版社</span>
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
              <label className="modal-field" style={{ marginTop: 0 }}>
                <span className="modal-label">卷</span>
                <input
                  type="text"
                  className="modal-input"
                  value={volume}
                  disabled={busy}
                  onInput={(event) => setVolume(event.currentTarget.value)}
                />
              </label>
              <label className="modal-field" style={{ marginTop: 0 }}>
                <span className="modal-label">期</span>
                <input
                  type="text"
                  className="modal-input"
                  value={issue}
                  disabled={busy}
                  onInput={(event) => setIssue(event.currentTarget.value)}
                />
              </label>
              <label className="modal-field" style={{ marginTop: 0 }}>
                <span className="modal-label">页码</span>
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
              <label className="modal-field" style={{ marginTop: 0 }}>
                <span className="modal-label">地点</span>
                <input
                  type="text"
                  className="modal-input"
                  value={place}
                  disabled={busy}
                  onInput={(event) => setPlace(event.currentTarget.value)}
                />
              </label>
              <label className="modal-field" style={{ marginTop: 0 }}>
                <span className="modal-label">DOI</span>
                <input
                  type="text"
                  className="modal-input mono"
                  value={doi}
                  disabled={busy}
                  onInput={(event) => setDoi(event.currentTarget.value)}
                />
              </label>
              <label className="modal-field" style={{ marginTop: 0 }}>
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
              <span className="modal-label">网址</span>
              <input
                type="url"
                className="modal-input mono"
                value={url}
                disabled={busy}
                onInput={(event) => setUrl(event.currentTarget.value)}
              />
            </label>

            <label className="modal-field">
              <span className="modal-label">摘要</span>
              <textarea
                className="modal-textarea"
                rows={4}
                value={abstractText}
                disabled={busy}
                onInput={(event) => setAbstractText(event.currentTarget.value)}
                onKeyDown={submitOnCmdEnter}
              />
            </label>

            {displayError ? <div className="modal-error">{displayError}</div> : null}
          </div>
          <footer className="modal-foot">
            <button type="button" className="modal-btn secondary" disabled={busy} onClick={closeEditItemModal}>
              取消
            </button>
            <button type="submit" className="modal-btn primary" disabled={busy || !title.trim()}>
              {busy ? <span className="modal-spinner" aria-hidden="true" /> : null}
              {busy ? "正在保存…" : "保存修改"}
            </button>
          </footer>
        </form>
      </div>
    </div>
  )
}

export function CollectionModal(): JSX.Element | null {
  const state = collectionModalState.value
  const [name, setName] = useState("")
  const [busy, setBusy] = useState(false)
  const [localError, setLocalError] = useState("")
  const inputRef = useRef<HTMLInputElement>(null)

  useEffect(() => {
    if (!state) return
    setBusy(false)
    setLocalError("")
    setName(state.mode === "rename" ? state.collection.name : "")
    requestAnimationFrame(() => {
      inputRef.current?.focus()
      if (state.mode === "rename") inputRef.current?.select()
    })
  }, [state])

  useEffect(() => {
    if (!state) return
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || busy) return
      event.preventDefault()
      event.stopPropagation()
      closeCollectionModal()
    }
    window.addEventListener("keydown", onKeyDown, true)
    return () => window.removeEventListener("keydown", onKeyDown, true)
  }, [state, busy])

  if (!state) return null

  const parentLabel = state.mode === "create" && state.parentKey ? collectionPath(state.parentKey) : ""
  const title = state.mode === "rename" ? "重命名分类" : parentLabel ? "新建子分类" : "新建分类"
  const displayError = localError || lastEditError.value || ""

  async function handleSubmit(event: Event): Promise<void> {
    event.preventDefault()
    if (!state || busy) return
    const trimmed = name.trim()
    if (!trimmed) {
      setLocalError("请输入分类名称")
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
    <div
      className="modal-backdrop"
      onMouseDown={(event) => {
        if (!busy && event.target === event.currentTarget) closeCollectionModal()
      }}
    >
      <div className="modal-window compact" role="dialog" aria-modal="true" aria-labelledby="collection-modal-title">
        <ModalHeader title={title} titleId="collection-modal-title" onClose={closeCollectionModal} disabled={busy} />
        <form className="modal-form" onSubmit={(e) => void handleSubmit(e)}>
          <div className="modal-body">
            {parentLabel ? <div className="modal-parent-pill">上级分类：{parentLabel}</div> : null}
            <label className="modal-field">
              <span className="modal-label">
                分类名称<span className="modal-label-req">*</span>
              </span>
              <input
                ref={inputRef}
                type="text"
                className="modal-input"
                placeholder="例如：Test-Time Adaptation"
                value={name}
                disabled={busy}
                onInput={(event) => setName(event.currentTarget.value)}
              />
            </label>
            {displayError ? <div className="modal-error">{displayError}</div> : null}
          </div>
          <footer className="modal-foot">
            <button type="button" className="modal-btn secondary" disabled={busy} onClick={closeCollectionModal}>
              取消
            </button>
            <button type="submit" className="modal-btn primary" disabled={busy || !name.trim()}>
              {busy ? <span className="modal-spinner" aria-hidden="true" /> : null}
              {state.mode === "rename" ? "保存" : "创建"}
            </button>
          </footer>
        </form>
      </div>
    </div>
  )
}
