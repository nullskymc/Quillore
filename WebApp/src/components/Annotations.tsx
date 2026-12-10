import { useEffect, useState } from "preact/hooks"
import type { PDFDocumentProxy } from "pdfjs-dist"
import { viewportRectangle, ZOTERO_COLORS } from "../annotation-geometry"
import {
  annotationSidebarOpen,
  annotations,
  deleteAnnotation,
  highlightColor,
  highlightMode,
  updateAnnotation,
  type PdfAnnotation,
} from "../annotations-state"
import { CopyIcon, SidebarIcon } from "./Icons"
import "./annotations.css"

export function AnnotationTools() {
  const open = annotationSidebarOpen.value
  const active = highlightMode.value
  const color = highlightColor.value
  const count = annotations.value.length
  return (
    <div className="ann-tools">
      <button
        type="button"
        className={active ? "tool-btn active" : "tool-btn"}
        aria-pressed={active}
        onClick={() => (highlightMode.value = !highlightMode.value)}
      >
        高亮
      </button>
      <div className="ann-swatches" role="radiogroup" aria-label="高亮颜色">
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
        className={open ? "tool-btn active" : "tool-btn"}
        aria-pressed={open}
        onClick={() => (annotationSidebarOpen.value = !open)}
      >
        <SidebarIcon size={14} />
        {count > 0 ? `批注 ${count}` : "批注"}
      </button>
    </div>
  )
}

export function AnnotationLayer({
  doc,
  pageNumber,
  scale,
  selecting,
  onOpen,
}: {
  doc: PDFDocumentProxy | null
  pageNumber: number
  scale: number
  selecting: boolean
  onOpen: (key: string, rect: DOMRect) => void
}) {
  const pageAnnotations = annotations.value.filter((item) => item.pageIndex === pageNumber - 1)
  const signature = pageAnnotations.map((item) => `${item.key}:${item.color}:${item.rects.join(";")}`).join("|")
  const [placed, setPlaced] = useState<Placed[]>([])

  useEffect(() => {
    if (!doc || pageAnnotations.length === 0) {
      setPlaced([])
      return
    }
    let cancelled = false
    void doc.getPage(pageNumber).then((page) => {
      if (cancelled) return
      const viewport = page.getViewport({ scale })
      const next: Placed[] = []
      for (const item of pageAnnotations) {
        item.rects.forEach((rect, index) => {
          const box = viewportRectangle(viewport, rect)
          next.push({
            key: `${item.key}:${index}`,
            annotationKey: item.key,
            type: item.type,
            color: item.color,
            left: box.left,
            top: box.top,
            width: Math.max(1, box.right - box.left),
            height: Math.max(1, box.bottom - box.top),
          })
        })
      }
      setPlaced(next)
    })
    return () => {
      cancelled = true
    }
  }, [doc, pageNumber, scale, signature])

  return (
    <div className="ann-layer">
      {placed.map((mark) =>
        mark.type === "note" ? (
          <button
            key={mark.key}
            type="button"
            className="ann-note"
            data-ann={mark.annotationKey}
            style={{ left: `${mark.left}px`, top: `${mark.top}px`, width: `${mark.width}px`, height: `${mark.height}px`, ["--ann-color" as string]: mark.color }}
            aria-label="便签"
            onClick={(event) => onOpen(mark.annotationKey, event.currentTarget.getBoundingClientRect())}
          >
            <NoteGlyph />
          </button>
        ) : (
          <button
            key={mark.key}
            type="button"
            className={mark.type === "underline" ? "ann-mark underline" : "ann-mark"}
            data-ann={mark.annotationKey}
            style={{
              left: `${mark.left}px`,
              top: `${mark.top}px`,
              width: `${mark.width}px`,
              height: `${mark.height}px`,
              background: mark.type === "underline" ? "transparent" : hexAlpha(mark.color, 0.45),
              ["--ann-color" as string]: mark.color,
              pointerEvents: selecting ? "none" : "auto",
            }}
            aria-label="批注"
            onClick={(event) => {
              if (selecting) return
              onOpen(mark.annotationKey, event.currentTarget.getBoundingClientRect())
            }}
          />
        ),
      )}
    </div>
  )
}

export function SelectionMenu({
  x,
  y,
  onHighlight,
  onComment,
  onCopy,
}: {
  x: number
  y: number
  onHighlight: () => void
  onComment: () => void
  onCopy: () => void
}) {
  return (
    <div className="ann-menu" style={{ left: clampX(x), top: clampY(y) }} role="menu">
      <button type="button" className="tool-btn" onMouseDown={keepSelection} onClick={onHighlight}>
        高亮
      </button>
      <button type="button" className="tool-btn" onMouseDown={keepSelection} onClick={onComment}>
        高亮并评论
      </button>
      <button type="button" className="tool-btn" onMouseDown={keepSelection} onClick={onCopy}>
        <CopyIcon size={14} />
        复制
      </button>
    </div>
  )
}

export function AnnotationCard({
  attachmentKey,
  annotation,
  x,
  y,
  onClose,
}: {
  attachmentKey: string
  annotation: PdfAnnotation
  x: number
  y: number
  onClose: () => void
}) {
  const [comment, setComment] = useState(annotation.comment)
  const [busy, setBusy] = useState(false)
  useEffect(() => setComment(annotation.comment), [annotation.key, annotation.comment])

  async function save(patch: { color?: string; comment?: string }) {
    setBusy(true)
    try {
      await updateAnnotation(attachmentKey, annotation.key, patch)
    } finally {
      setBusy(false)
    }
  }

  return (
    <div className="ann-card" style={{ left: clampX(x), top: clampY(y) }} role="dialog" aria-label="批注">
      <div className="ann-swatches" role="radiogroup" aria-label="颜色">
        {ZOTERO_COLORS.map((swatch) => (
          <button
            key={swatch}
            type="button"
            className={annotation.color === swatch ? "ann-swatch active" : "ann-swatch"}
            style={{ background: swatch }}
            aria-label={swatch}
            disabled={busy}
            onClick={() => void save({ color: swatch })}
          />
        ))}
      </div>
      <textarea
        value={comment}
        placeholder="写一条评论"
        onInput={(event) => setComment((event.currentTarget as HTMLTextAreaElement).value)}
      />
      <div className="ann-card-actions">
        <button type="button" className="tool-btn danger" disabled={busy} onClick={() => void deleteAnnotation(attachmentKey, annotation.key).then(onClose)}>
          删除
        </button>
        <span className="spacer" />
        <button type="button" className="tool-btn" onClick={onClose}>
          关闭
        </button>
        <button type="button" className="tool-btn active" disabled={busy} onClick={() => void save({ comment }).then(onClose)}>
          完成
        </button>
      </div>
    </div>
  )
}

export function AnnotationSidebar({
  attachmentKey,
  onJump,
}: {
  attachmentKey: string
  onJump: (annotation: PdfAnnotation) => void
}) {
  const [colorFilter, setColorFilter] = useState<string | null>(null)
  useEffect(() => setColorFilter(null), [attachmentKey])

  if (!annotationSidebarOpen.value) return null
  const all = annotations.value
  const list = colorFilter ? all.filter((item) => item.color.toLowerCase() === colorFilter.toLowerCase()) : all
  return (
    <aside className="ann-sidebar" aria-label="批注列表" data-attachment={attachmentKey}>
      <div className="ann-side-head">
        <span className="ann-side-label">批注</span>
        <span className="ann-side-count">{colorFilter ? `${list.length}/${all.length}` : all.length}</span>
        {all.length > 0 ? (
          <div className="ann-filter-dots" role="group" aria-label="按颜色筛选批注">
            {ZOTERO_COLORS.map((swatch) => {
              const selected = colorFilter === swatch
              return (
                <button
                  key={swatch}
                  type="button"
                  className={selected ? "ann-filter-dot active" : "ann-filter-dot"}
                  style={{ background: swatch }}
                  aria-pressed={selected}
                  aria-label={`筛选 ${swatch}`}
                  onClick={() => setColorFilter((current) => (current === swatch ? null : swatch))}
                />
              )
            })}
          </div>
        ) : null}
      </div>
      {all.length === 0 ? (
        <p className="ann-empty">选中文字可以高亮。评论会跟这条高亮一起同步。</p>
      ) : list.length === 0 ? (
        <p className="ann-empty">当前颜色下没有批注。</p>
      ) : null}
      {list.map((item) => (
        <button key={item.key} type="button" className="ann-row" style={{ ["--ann-color" as string]: item.color }} onClick={() => onJump(item)}>
          <span className="ann-row-bar" />
          <span className="ann-row-body">
            <span className="ann-row-meta">
              <span className="ann-row-page">p.{item.pageLabel}</span>
              {item.syncState === "dirty" ? <span className="ann-dirty">未同步</span> : null}
            </span>
            <span className="ann-row-quote">{item.text || (item.type === "note" ? "便签" : "高亮")}</span>
            {item.comment ? <span className="ann-row-comment">{item.comment}</span> : null}
          </span>
        </button>
      ))}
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
        <div className="pdf-dl-kicker">{phase === "failed" ? "下载没有完成" : "正在从云端下载"}</div>
        <p className="pdf-dl-title">{title || "PDF"}</p>
        {phase === "failed" ? <p className="pdf-dl-copy warn">{message || "下载失败"}</p> : <p className="pdf-dl-copy">文件会保存在这台 Mac 上，完成后自动打开。</p>}
        {phase === "downloading" ? (
          <>
            <div className={total > 0 ? "ann-progress" : "ann-progress indeterminate"} role="progressbar" aria-valuemin={0} aria-valuemax={100} aria-valuenow={percent}>
              <span style={total > 0 ? { width: `${percent}%` } : undefined} />
            </div>
            <div className="pdf-dl-meta">
              <span>{total > 0 ? `${percent}%` : "正在连接"}</span>
              <span>
                {formatMB(completed)} / {total > 0 ? formatMB(total) : "—"}
              </span>
            </div>
          </>
        ) : (
          <div className="pdf-dl-actions">
            <button type="button" className="tool-btn active" onClick={onRetry}>
              重试
            </button>
          </div>
        )}
      </div>
    </div>
  )
}

type Placed = {
  key: string
  annotationKey: string
  type: string
  color: string
  left: number
  top: number
  width: number
  height: number
}

function NoteGlyph() {
  return (
    <svg width="18" height="18" viewBox="0 0 16 16" aria-hidden="true">
      <path d="M3 2.5 H10.2 L13 5.3 V13.5 H3 Z" fill="currentColor" fillOpacity="0.9" />
      <path d="M10.2 2.5 V5.3 H13" fill="none" stroke="rgba(0,0,0,0.35)" strokeWidth="0.8" />
    </svg>
  )
}

function keepSelection(event: Event) {
  event.preventDefault()
}

function clampX(value: number): number {
  const pane = document.querySelector(".pdf-view")?.getBoundingClientRect()
  const min = (pane?.left ?? 0) + 8
  const max = (pane?.right ?? window.innerWidth) - 288
  return Math.max(min, Math.min(value, max))
}

function clampY(value: number): number {
  return Math.max(56, Math.min(value, window.innerHeight - 48))
}

function hexAlpha(color: string, alpha: number): string {
  const hex = color.replace("#", "")
  if (hex.length !== 6) return color
  const red = Number.parseInt(hex.slice(0, 2), 16)
  const green = Number.parseInt(hex.slice(2, 4), 16)
  const blue = Number.parseInt(hex.slice(4, 6), 16)
  return `rgba(${red}, ${green}, ${blue}, ${alpha})`
}

function formatMB(bytes: number): string {
  const mb = bytes / (1024 * 1024)
  if (!Number.isFinite(mb) || mb <= 0) return "0 MB"
  return `${mb.toFixed(1)} MB`
}
