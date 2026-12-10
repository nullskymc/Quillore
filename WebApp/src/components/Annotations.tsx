import { useEffect, useState } from "preact/hooks"
import { ZOTERO_COLORS } from "../annotation-geometry"
import {
  annotationSidebarOpen,
  annotations,
  highlightColor,
  highlightMode,
  type PdfAnnotation,
} from "../annotations-state"
import { openEditItemModal } from "../edit-state"
import { t } from "../i18n"
import { authorFull, citeKey, kindLabel } from "../library"
import { persistedSignal } from "../storage"
import type { LibraryItem } from "../types"
import { AnnotationsIcon, CheckIcon, ChevronIcon, CopyIcon, ExternalIcon, HighlighterIcon, InfoIcon, PenIcon, SyncIcon } from "./Icons"
import { CollectionEditor, TagEditor } from "./MetaEditors"
import "./annotations.css"
import "./reader-inspector.css"

export type RightInspectorTab = "annotations" | "info"

export const rightInspectorTab = persistedSignal<RightInspectorTab>(
  "quillore.rightInspectorTab",
  "annotations",
  (raw) => (raw === "info" ? "info" : "annotations"),
)

export async function copyToClipboard(text: string): Promise<void> {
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
}

export function formatVolumeIssue(volume?: string | null, issue?: string | null): string | null {
  const v = volume?.trim()
  const i = issue?.trim()
  if (v && i) return `${v} (${i})`
  if (v) return v
  if (i) return `No. ${i}`
  return null
}

export function safeExternalUrl(url?: string | null): string | null {
  const trimmed = url?.trim()
  if (!trimmed) return null
  return /^https?:\/\//i.test(trimmed) ? trimmed : null
}

function toggleRightTab(target: RightInspectorTab): void {
  if (annotationSidebarOpen.value && rightInspectorTab.value === target) {
    annotationSidebarOpen.value = false
    return
  }
  rightInspectorTab.value = target
  annotationSidebarOpen.value = true
}

export function AnnotationTools() {
  const open = annotationSidebarOpen.value
  const tab = rightInspectorTab.value
  const active = highlightMode.value
  const color = highlightColor.value
  const count = annotations.value.length
  const annotationsActive = open && tab === "annotations"
  const infoActive = open && tab === "info"

  return (
    <div className="ann-tools">
      <button
        type="button"
        className={active ? "icon-btn active" : "icon-btn"}
        aria-pressed={active}
        aria-label={t("highlight")}
        title={t("highlight")}
        onClick={() => (highlightMode.value = !highlightMode.value)}
      >
        <HighlighterIcon size={15} />
      </button>
      <div className="ann-swatches" role="radiogroup" aria-label={t("highlightColorAria")}>
        {ZOTERO_COLORS.map((swatch) => (
          <button
            key={swatch}
            type="button"
            className={color === swatch ? "ann-swatch active" : "ann-swatch"}
            style={{ background: swatch }}
            role="radio"
            aria-checked={color === swatch}
            aria-label={swatch}
            onClick={() => {
              highlightColor.value = swatch
              highlightMode.value = true
            }}
          />
        ))}
      </div>
      <button
        type="button"
        className={annotationsActive ? (count > 0 ? "tool-btn active" : "icon-btn active") : (count > 0 ? "tool-btn" : "icon-btn")}
        style={count > 0 ? { padding: "0 8px", gap: "4px" } : undefined}
        aria-pressed={annotationsActive}
        aria-label={count > 0 ? t("annotationsWithCount", count) : t("annotations")}
        title={count > 0 ? t("annotationsWithCount", count) : t("annotations")}
        onClick={() => toggleRightTab("annotations")}
      >
        <AnnotationsIcon size={15} />
        {count > 0 ? <span className="tool-btn-badge">{count}</span> : null}
      </button>
      <button
        type="button"
        className={infoActive ? "icon-btn active" : "icon-btn"}
        aria-pressed={infoActive}
        aria-label={t("info")}
        title={t("info")}
        onClick={() => toggleRightTab("info")}
      >
        <InfoIcon size={15} />
      </button>
    </div>
  )
}

export function ItemMetadataFacts({
  item,
  variant,
}: {
  item: LibraryItem
  variant: "overview" | "inspector"
}) {
  const [copiedCite, setCopiedCite] = useState(false)
  const venue = item.venue?.trim() || ""
  const publisher = item.publisher?.trim() || ""
  const showPublisher = Boolean(publisher) && (variant === "inspector" || publisher !== venue)
  const dateText = item.dateRaw?.trim() || (variant === "inspector" && item.year > 0 ? String(item.year) : "")
  const volIssue = formatVolumeIssue(item.volume, item.issue)
  const pages = item.pages?.trim() || ""
  const place = item.place?.trim() || ""
  const arxiv = item.arxiv?.trim() || ""
  const doi = item.doi?.trim() || ""
  const url = safeExternalUrl(item.url)
  const key = citeKey(item)
  const linkClass = variant === "inspector" ? "inspector-link" : "link"
  const iconSize = variant === "inspector" ? 11 : 12

  useEffect(() => setCopiedCite(false), [item.key])

  const copyCite = () => {
    void copyToClipboard(key).then(() => {
      setCopiedCite(true)
      window.setTimeout(() => setCopiedCite(false), 1400)
    })
  }

  return (
    <>
      {venue ? (
        <div>
          <dt>{t("venue")}</dt>
          <dd>{venue}</dd>
        </div>
      ) : null}
      <div>
        <dt>{variant === "inspector" ? t("itemType") : t("type")}</dt>
        <dd>{kindLabel(item.kind)}</dd>
      </div>
      {showPublisher ? (
        <div>
          <dt>{t("publisher")}</dt>
          <dd>{publisher}</dd>
        </div>
      ) : null}
      {dateText ? (
        <div>
          <dt>{t("date")}</dt>
          <dd>{dateText}</dd>
        </div>
      ) : null}
      {volIssue ? (
        <div>
          <dt>{t("volumeIssue")}</dt>
          <dd>{volIssue}</dd>
        </div>
      ) : null}
      {pages ? (
        <div>
          <dt>{t("pages")}</dt>
          <dd>{pages}</dd>
        </div>
      ) : null}
      {place ? (
        <div>
          <dt>{t("place")}</dt>
          <dd>{place}</dd>
        </div>
      ) : null}
      <div>
        <dt>{t("citeKey")}</dt>
        <dd>
          {variant === "inspector" ? (
            <span className="inspector-cite-row">
              <span className="cite-pill mono">{key}</span>
              <button
                type="button"
                className={copiedCite ? "inspector-copy-btn copied" : "inspector-copy-btn"}
                onClick={copyCite}
                title={copiedCite ? t("copied") : t("copyCiteKey")}
                aria-label={copiedCite ? t("copied") : t("copyCiteKey")}
              >
                {copiedCite ? <CheckIcon size={12} /> : <CopyIcon size={12} />}
              </button>
            </span>
          ) : (
            <span className="cite-pill mono">{key}</span>
          )}
        </dd>
      </div>
      {arxiv ? (
        <div>
          <dt>arXiv</dt>
          <dd>
            <a className={linkClass} href={`https://arxiv.org/abs/${arxiv}`} target="_blank" rel="noreferrer">
              <span>{arxiv}</span>
              <ExternalIcon size={iconSize} />
            </a>
          </dd>
        </div>
      ) : null}
      {doi ? (
        <div>
          <dt>DOI</dt>
          <dd>
            <a className={linkClass} href={`https://doi.org/${doi}`} target="_blank" rel="noreferrer">
              <span>{doi}</span>
              <ExternalIcon size={iconSize} />
            </a>
          </dd>
        </div>
      ) : null}
      {url ? (
        <div>
          <dt>{t("url")}</dt>
          <dd>
            <a className={linkClass} href={url} target="_blank" rel="noreferrer" title={url}>
              <span>{url}</span>
              <ExternalIcon size={iconSize} />
            </a>
          </dd>
        </div>
      ) : null}
      <CollectionEditor item={item} />
      <TagEditor item={item} />
    </>
  )
}

function InfoInspector({ item }: { item: LibraryItem }) {
  const [abstractOpen, setAbstractOpen] = useState(true)
  const abstract = item.abstract.trim()

  return (
    <div className="pdf-inspector">
      <header className="inspector-header">
        <div className="inspector-header-top">
          <h3 className="inspector-title">{item.title}</h3>
          <button
            type="button"
            className="inspector-edit-btn"
            title={t("editItemInfo")}
            aria-label={t("editItemInfo")}
            onClick={() => openEditItemModal(item)}
          >
            <PenIcon size={13} />
          </button>
        </div>
        <p className="inspector-authors">{authorFull(item.authors)}</p>
      </header>
      <dl className="inspector-facts">
        <ItemMetadataFacts item={item} variant="inspector" />
      </dl>
      <section className="inspector-abstract">
        <button
          type="button"
          className="inspector-abstract-toggle"
          aria-expanded={abstractOpen}
          onClick={() => setAbstractOpen((value) => !value)}
        >
          <span>{t("abstract")}</span>
          <ChevronIcon open={abstractOpen} size={12} />
        </button>
        {abstractOpen ? (
          abstract ? (
            <div className="inspector-abstract-body">{abstract}</div>
          ) : (
            <p className="inspector-abstract-empty">{t("noAbstract")}</p>
          )
        ) : null}
      </section>
    </div>
  )
}

export function AnnotationSidebar({
  item,
  attachmentKey,
  onJump,
}: {
  item: LibraryItem
  attachmentKey: string
  onJump: (annotation: PdfAnnotation) => void
}) {
  const [colorFilter, setColorFilter] = useState<string | null>(null)
  useEffect(() => setColorFilter(null), [attachmentKey])

  if (!annotationSidebarOpen.value) return null
  const tab = rightInspectorTab.value
  const all = annotations.value
  const list = colorFilter ? all.filter((entry) => entry.color.toLowerCase() === colorFilter.toLowerCase()) : all

  return (
    <aside
      className="ann-sidebar"
      aria-label={tab === "annotations" ? t("annotationsListAria") : t("itemInfoAria")}
      data-attachment={attachmentKey}
    >
      <div className="pdf-drawer-tabs">
        <div className="segmented" role="tablist" aria-label={t("rightInspectorAria")}>
          <button
            type="button"
            role="tab"
            aria-selected={tab === "annotations"}
            className={tab === "annotations" ? "segment active" : "segment"}
            onClick={() => (rightInspectorTab.value = "annotations")}
          >
            <span>{t("annotations")}</span>
            {all.length > 0 ? <span className="pdf-drawer-count">{all.length}</span> : null}
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={tab === "info"}
            className={tab === "info" ? "segment active" : "segment"}
            onClick={() => (rightInspectorTab.value = "info")}
          >
            {t("info")}
          </button>
        </div>
      </div>
      <div className="pdf-drawer-scroll">
        {tab === "info" ? (
          <InfoInspector item={item} />
        ) : (
          <>
            <div className="ann-side-head">
              <span className="ann-side-label">{t("annotations")}</span>
              <span className="ann-side-count">{colorFilter ? `${list.length}/${all.length}` : all.length}</span>
              {all.length > 0 ? (
                <div className="ann-filter-dots" role="group" aria-label={t("filterAnnotationsByColorAria")}>
                  {ZOTERO_COLORS.map((swatch) => {
                    const selected = colorFilter === swatch
                    return (
                      <button
                        key={swatch}
                        type="button"
                        className={selected ? "ann-filter-dot active" : "ann-filter-dot"}
                        style={{ background: swatch }}
                        aria-pressed={selected}
                        aria-label={t("filterSwatchAria", swatch)}
                        onClick={() => setColorFilter((current) => (current === swatch ? null : swatch))}
                      />
                    )
                  })}
                </div>
              ) : null}
            </div>
            {all.length === 0 ? (
              <p className="ann-empty">{t("annotationsEmpty")}</p>
            ) : list.length === 0 ? (
              <p className="ann-empty">{t("annotationsEmptyColor")}</p>
            ) : null}
            {list.map((entry) => (
              <button
                key={entry.key}
                type="button"
                className="ann-row"
                style={{ ["--ann-color" as string]: entry.color }}
                onClick={() => onJump(entry)}
              >
                <span className="ann-row-bar" />
                <span className="ann-row-body">
                  <span className="ann-row-meta">
                    <span className="ann-row-page">p.{entry.pageLabel}</span>
                    {entry.syncState === "dirty" ? <span className="ann-dirty">{t("unsynced")}</span> : null}
                  </span>
                  <span className="ann-row-quote">{entry.text || (entry.type === "note" ? t("stickyNote") : t("highlight"))}</span>
                  {entry.comment ? <span className="ann-row-comment">{entry.comment}</span> : null}
                </span>
              </button>
            ))}
          </>
        )}
      </div>
    </aside>
  )
}

export function DownloadPanel({
  title,
  phase,
  completed,
  total,
  message,
  onRetry,
}: {
  title: string
  phase: "downloading" | "failed"
  completed: number
  total: number
  message?: string
  onRetry?: () => void
}) {
  const percent = total > 0 ? Math.max(0, Math.min(100, Math.round((completed / total) * 100))) : 0
  return (
    <div className="pdf-dl">
      <div className="pdf-dl-card">
        <div className="pdf-dl-kicker">{phase === "failed" ? t("downloadIncomplete") : t("downloadingFromCloud")}</div>
        <p className="pdf-dl-title">{title || "PDF"}</p>
        {phase === "failed" ? (
          <p className="pdf-dl-copy warn">{message || t("downloadFailed")}</p>
        ) : (
          <p className="pdf-dl-copy">{t("downloadSaveHint")}</p>
        )}
        {phase === "downloading" ? (
          <>
            <div
              className={total > 0 ? "ann-progress" : "ann-progress indeterminate"}
              role="progressbar"
              aria-valuemin={0}
              aria-valuemax={100}
              aria-valuenow={percent}
            >
              <span style={total > 0 ? { width: `${percent}%` } : undefined} />
            </div>
            <div className="pdf-dl-meta">
              <span>{total > 0 ? `${percent}%` : t("connecting")}</span>
              <span>
                {formatMB(completed)} / {total > 0 ? formatMB(total) : "—"}
              </span>
            </div>
          </>
        ) : (
          <div className="pdf-dl-actions">
            <button type="button" className="tool-btn active" onClick={onRetry}>
              <SyncIcon size={13} />
              {t("retry")}
            </button>
          </div>
        )}
      </div>
    </div>
  )
}

function formatMB(bytes: number): string {
  const mb = bytes / (1024 * 1024)
  if (!Number.isFinite(mb) || mb <= 0) return "0 MB"
  return `${mb.toFixed(1)} MB`
}
