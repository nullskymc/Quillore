import { getDocument, GlobalWorkerOptions, TextLayer, type PDFDocumentProxy, type RenderTask } from "pdfjs-dist"
import { useEffect, useRef, useState } from "preact/hooks"
import workerUrl from "pdfjs-dist/build/pdf.worker.min.mjs?url"
import { mergeLineRects, normalizePdfRect } from "../annotation-geometry"
import {
  annotations,
  createAnnotation,
  highlightColor,
  highlightMode,
  loadAnnotations,
  materializeAttachment,
  parseDownloadEvent,
  type PdfAnnotation,
} from "../annotations-state"
import { bridgeAvailable, setAttachmentDownloadListener, vaultRevision } from "../bridge"
import { attachmentKind, availability, availabilityLabel, primaryPdf } from "../library"
import { focusedChildKey } from "../state"
import type { Attachment, LibraryItem } from "../types"
import { AnnotationCard, AnnotationLayer, AnnotationSidebar, AnnotationTools, DownloadPanel, SelectionMenu } from "./Annotations"

GlobalWorkerOptions.workerSrc = workerUrl

type PageBox = { width: number; height: number }
type Phase = "loading" | "ready" | "error" | "downloading" | "download-failed" | "unavailable"
type MenuState = { x: number; y: number; text: string; rects: number[][]; pageIndex: number; pageHeight: number }
type CardState = { key: string; x: number; y: number }

function pdfURL(key: string): string | null {
  if (bridgeAvailable()) return `quillore://pdf/${encodeURIComponent(key)}`
  if (import.meta.env.DEV && __QUILLORE_DEV_PDF__) return `/pdf/${encodeURIComponent(key)}`
  return null
}

function chosenPdf(item: LibraryItem): Attachment | null {
  const focused = focusedChildKey.value
  if (focused) {
    const match = item.attachments.find((attachment) => attachment.key === focused && attachmentKind(attachment) === "pdf")
    if (match) return match
  }
  return primaryPdf(item)
}

function downloadDemo(): "progress" | "failed" | null {
  if (!import.meta.env.DEV) return null
  const demo = new URLSearchParams(window.location.search).get("demo")
  if (demo === "download") return "progress"
  if (demo === "download-failed") return "failed"
  return null
}

export function PdfView({
  item,
  scrollRef,
  initialPage = null,
}: {
  item: LibraryItem
  scrollRef: { current: HTMLElement | null }
  initialPage?: number | null
}) {
  const attachment = chosenPdf(item)
  const stageRef = useRef<HTMLDivElement>(null)
  const pagesRef = useRef<HTMLDivElement>(null)
  const docRef = useRef<PDFDocumentProxy | null>(null)
  const [doc, setDoc] = useState<PDFDocumentProxy | null>(null)
  const [boxes, setBoxes] = useState<PageBox[]>([])
  const [stageWidth, setStageWidth] = useState(0)
  const [mode, setMode] = useState<"fit" | number>("fit")
  const [visible, setVisible] = useState<number[]>([])
  const [current, setCurrent] = useState(1)
  const [phase, setPhase] = useState<Phase>("loading")
  const [message, setMessage] = useState("")
  const [progress, setProgress] = useState({ completed: 0, total: 0 })
  const [reloadToken, setReloadToken] = useState(0)
  const [menu, setMenu] = useState<MenuState | null>(null)
  const [card, setCard] = useState<CardState | null>(null)
  const demo = downloadDemo()

  const url = attachment ? pdfURL(attachment.key) : null
  const baseWidth = boxes[0]?.width ?? 612
  const fitScale = stageWidth > 64 ? Math.min(2.5, Math.max(0.4, (stageWidth - 48) / baseWidth)) : 1
  const scale = mode === "fit" ? fitScale : mode
  const selecting = highlightMode.value
  const revision = vaultRevision.value

  useEffect(() => {
    const stage = pagesRef.current ?? stageRef.current
    if (!stage) return
    const observer = new ResizeObserver(() => setStageWidth(stage.clientWidth))
    observer.observe(stage)
    setStageWidth(stage.clientWidth)
    return () => observer.disconnect()
  }, [url, phase])

  useEffect(() => {
    if (!attachment) return
    void loadAnnotations(attachment.key)
  }, [attachment?.key, revision])

  useEffect(() => {
    if (!attachment || !url || demo) return
    let cancelled = false
    let task: ReturnType<typeof getDocument> | null = null
    setPhase("loading")
    setMessage("")
    setBoxes([])
    setVisible([])
    setCurrent(1)
    setMenu(null)
    setCard(null)

    void (async () => {
      const probe = await probePDF(url)
      if (cancelled) return
      if (probe.kind === "missing") {
        if (!probe.downloadable) {
          setPhase("unavailable")
          return
        }
        setPhase("downloading")
        setProgress({ completed: 0, total: probe.total || 0 })
        let failure = ""
        setAttachmentDownloadListener((payload) => {
          const event = parseDownloadEvent(payload)
          if (!event || event.attachmentKey !== attachment.key) return
          setProgress({ completed: event.bytesCompleted, total: event.totalBytes })
          if (event.state === "failed") failure = event.message || "下载失败"
        })
        try {
          await materializeAttachment(attachment.key)
          if (cancelled) return
          setReloadToken((value) => value + 1)
        } catch (error) {
          if (cancelled) return
          setMessage(failure || (error instanceof Error ? error.message : "下载失败"))
          setPhase("download-failed")
        } finally {
          setAttachmentDownloadListener(() => {})
        }
        return
      }
      if (probe.kind === "failed") {
        setPhase("error")
        setMessage(probe.message)
        return
      }
      task = getDocument({ url, disableAutoFetch: true, rangeChunkSize: 65536 })
      try {
        const loaded = await task.promise
        if (cancelled) {
          await loaded.cleanup()
          return
        }
        docRef.current = loaded
        setDoc(loaded)
        const next: PageBox[] = []
        for (let index = 1; index <= loaded.numPages; index += 1) {
          const page = await loaded.getPage(index)
          const viewport = page.getViewport({ scale: 1 })
          next.push({ width: viewport.width, height: viewport.height })
        }
        if (cancelled) {
          await loaded.cleanup()
          return
        }
        setBoxes(next)
        setVisible(Array.from({ length: Math.min(3, next.length) }, (_, index) => index + 1))
        setPhase("ready")
      } catch (error) {
        if (cancelled) return
        setPhase("error")
        setMessage(error instanceof Error ? error.message : "无法打开 PDF")
      }
    })()

    return () => {
      cancelled = true
      void task?.destroy()
      const currentDoc = docRef.current
      docRef.current = null
      setDoc(null)
      if (currentDoc) void currentDoc.cleanup()
    }
  }, [url, attachment?.key, reloadToken, demo])

  useEffect(() => {
    if (!initialPage || boxes.length === 0) return
    const page = Math.min(boxes.length, Math.max(1, Math.trunc(initialPage)))
    reveal(page)
    const timer = window.setTimeout(() => {
      scrollRef.current?.querySelector(`[data-pdf-page="${page}"]`)?.scrollIntoView({ block: "start" })
    }, 40)
    return () => window.clearTimeout(timer)
  }, [initialPage, boxes.length, url])

  useEffect(() => {
    const root = scrollRef.current
    const stage = stageRef.current
    if (!root || !stage || boxes.length === 0) return
    const observer = new IntersectionObserver(
      (entries) => {
        setVisible((prev) => {
          const next = new Set(prev)
          let best = 0
          let bestRatio = 0
          for (const entry of entries) {
            const page = Number((entry.target as HTMLElement).dataset.pdfPage)
            if (!page) continue
            if (entry.isIntersecting) next.add(page)
            else next.delete(page)
            if (entry.isIntersecting && entry.intersectionRatio >= bestRatio) {
              bestRatio = entry.intersectionRatio
              best = page
            }
          }
          if (best) setCurrent(best)
          const sorted = [...next].sort((left, right) => left - right)
          if (sorted.length === prev.length && sorted.every((page, index) => page === prev[index])) return prev
          return sorted
        })
      },
      { root, rootMargin: "900px 0px", threshold: [0, 0.25, 0.6, 1] },
    )
    for (const node of stage.querySelectorAll("[data-pdf-page]")) observer.observe(node)
    return () => observer.disconnect()
  }, [boxes, scrollRef, url, phase])

  useEffect(() => {
    const loaded = docRef.current
    const stage = stageRef.current
    if (!loaded || !stage || phase !== "ready") return
    let cancelled = false
    const tasks: RenderTask[] = []
    const layers: TextLayer[] = []
    for (const pageNumber of visible) {
      const host = stage.querySelector<HTMLElement>(`[data-pdf-page="${pageNumber}"] .pdf-sheet`)
      const canvas = host?.querySelector("canvas")
      const textHost = host?.querySelector<HTMLElement>(".textLayer")
      if (!host || !canvas || !textHost) continue
      const box = boxes[pageNumber - 1]
      if (!box) continue
      void loaded.getPage(pageNumber).then((page) => {
        if (cancelled) return
        const viewport = page.getViewport({ scale })
        const output = window.devicePixelRatio || 1
        canvas.width = Math.floor(viewport.width * output)
        canvas.height = Math.floor(viewport.height * output)
        canvas.style.width = `${viewport.width}px`
        canvas.style.height = `${viewport.height}px`
        const renderTask = page.render(output === 1 ? { canvas, viewport } : { canvas, viewport, transform: [output, 0, 0, output, 0, 0] })
        tasks.push(renderTask)
        textHost.replaceChildren()
        const layer = new TextLayer({ textContentSource: page.streamTextContent(), container: textHost, viewport })
        layers.push(layer)
        void layer.render()
      })
    }
    return () => {
      cancelled = true
      for (const task of tasks) task.cancel()
      for (const layer of layers) layer.cancel()
    }
  }, [visible, scale, phase, boxes])

  function reveal(page: number) {
    setCurrent(page)
    setVisible((prev) => {
      const next = new Set(prev)
      next.add(page)
      if (page > 1) next.add(page - 1)
      if (page < boxes.length) next.add(page + 1)
      return [...next].sort((left, right) => left - right)
    })
  }

  function goToPage(target: number) {
    if (boxes.length === 0) return
    const page = Math.min(boxes.length, Math.max(1, target))
    reveal(page)
    window.requestAnimationFrame(() => {
      scrollRef.current?.querySelector<HTMLElement>(`[data-pdf-page="${page}"]`)?.scrollIntoView({ block: "start", behavior: "smooth" })
    })
  }

  async function captureSelection(): Promise<MenuState | null> {
    const loaded = docRef.current
    const selection = window.getSelection()
    if (!loaded || !selection || selection.isCollapsed || selection.rangeCount === 0) return null
    const anchor = selection.anchorNode
    const element = anchor instanceof Element ? anchor : anchor?.parentElement
    const pageNode = element?.closest<HTMLElement>("[data-pdf-page]")
    const sheet = pageNode?.querySelector<HTMLElement>(".pdf-sheet")
    if (!pageNode || !sheet || !stageRef.current?.contains(pageNode)) return null
    const pageNumber = Number(pageNode.dataset.pdfPage)
    const box = boxes[pageNumber - 1]
    if (!pageNumber || !box) return null
    const bounds = sheet.getBoundingClientRect()
    const relative = [...selection.getRangeAt(0).getClientRects()]
      .map((rect) => ({
        left: rect.left - bounds.left,
        top: rect.top - bounds.top,
        right: rect.right - bounds.left,
        bottom: rect.bottom - bounds.top,
      }))
      .filter((rect) => rect.right > rect.left && rect.bottom > rect.top)
    const merged = mergeLineRects(relative)
    if (merged.length === 0) return null
    const page = await loaded.getPage(pageNumber)
    const viewport = page.getViewport({ scale })
    const rects = merged.map((rect) => {
      const [x1, yTop] = viewport.convertToPdfPoint(rect.left, rect.top).map(Number)
      const [x2, yBottom] = viewport.convertToPdfPoint(rect.right, rect.bottom).map(Number)
      return normalizePdfRect(x1, yBottom, x2, yTop)
    })
    const text = selection.toString().replace(/\s+/g, " ").trim()
    if (!text) return null
    const host = selection.getRangeAt(0).getBoundingClientRect()
    return { x: host.left, y: host.bottom + 8, text, rects, pageIndex: pageNumber - 1, pageHeight: box.height }
  }

  async function addHighlight(source: MenuState, comment?: string) {
    if (!attachment) return
    const created = await createAnnotation({
      attachmentKey: attachment.key,
      type: "highlight",
      color: highlightColor.value,
      pageIndex: source.pageIndex,
      rects: source.rects,
      text: source.text,
      comment,
      pageLabel: String(source.pageIndex + 1),
      textOffset: 0,
      pageHeight: source.pageHeight,
    })
    window.getSelection()?.removeAllRanges()
    setMenu(null)
    if (comment !== undefined) setCard({ key: created.key, x: source.x, y: source.y })
  }

  function jump(annotation: PdfAnnotation) {
    const page = Math.min(boxes.length, Math.max(1, annotation.pageIndex + 1))
    reveal(page)
    window.setTimeout(() => {
      const node = scrollRef.current?.querySelector<HTMLElement>(`[data-pdf-page="${page}"]`)
      node?.scrollIntoView({ block: "center" })
      const mark = node?.querySelector<HTMLElement>(`[data-ann="${annotation.key}"]`)
      const rect = mark?.getBoundingClientRect()
      setCard({
        key: annotation.key,
        x: rect ? rect.left : window.innerWidth - 300,
        y: rect ? rect.bottom + 8 : 120,
      })
    }, 180)
  }

  if (!attachment) {
    return (
      <div className="pdf-status">
        <p>这篇文献没有 PDF</p>
      </div>
    )
  }

  if (attachment.linkMode === "linked_url") {
    return (
      <div className="pdf-status">
        <p>{availabilityLabel("link")}</p>
        <p className="muted">{attachment.title}</p>
      </div>
    )
  }

  if (demo === "progress" || demo === "failed") {
    return (
      <div className="pdf-view">
        <DownloadPanel
          title={attachment.title || attachment.filename || "PDF"}
          phase={demo === "failed" ? "failed" : "downloading"}
          completed={7_728_640}
          total={18_400_000}
          message="连接中断"
          onRetry={() => undefined}
        />
      </div>
    )
  }

  if (!url) {
    return (
      <div className="pdf-status">
        <p>开发模式无 PDF</p>
        <p className="muted">设置 QUILLORE_DEV_VAULT 后可在浏览器里打开库内的 PDF。</p>
      </div>
    )
  }

  if (phase === "unavailable") {
    const state = availability(attachment)
    return (
      <div className="pdf-status">
        <p>{availabilityLabel(state === "local" ? "missing" : state)}</p>
        <p className="muted">{attachment.title}</p>
      </div>
    )
  }

  if (phase === "downloading" || phase === "download-failed") {
    return (
      <div className="pdf-view" ref={stageRef}>
        <DownloadPanel
          title={attachment.title || attachment.filename || "PDF"}
          phase={phase === "download-failed" ? "failed" : "downloading"}
          completed={progress.completed}
          total={progress.total}
          message={message}
          onRetry={() => setReloadToken((value) => value + 1)}
        />
      </div>
    )
  }

  const openAnnotation = card ? annotations.value.find((item) => item.key === card.key) : null

  return (
    <div
      className="pdf-view"
      ref={stageRef}
      onMouseUp={(event) => {
        const target = event.target
        if (target instanceof Element && target.closest(".ann-menu, .ann-card, .ann-sidebar, .pdf-tools")) return
        void captureSelection().then((next) => {
          if (!next) {
            setMenu(null)
            return
          }
          if (highlightMode.value) void addHighlight(next)
          else setMenu(next)
        })
      }}
    >
      <div className="pdf-tools">
        <div className="pdf-tool-group" aria-label="翻页">
          <button
            type="button"
            className="pdf-tool-btn"
            aria-label="上一页"
            title="上一页"
            disabled={boxes.length === 0 || current <= 1}
            onClick={() => goToPage(current - 1)}
          >
            ‹
          </button>
          <span className="pdf-page-pill">{boxes.length === 0 ? "—" : `${current} / ${boxes.length}`}</span>
          <button
            type="button"
            className="pdf-tool-btn"
            aria-label="下一页"
            title="下一页"
            disabled={boxes.length === 0 || current >= boxes.length}
            onClick={() => goToPage(current + 1)}
          >
            ›
          </button>
        </div>
        <div className="pdf-tool-group" aria-label="缩放">
          <button
            type="button"
            className="pdf-tool-btn"
            aria-label="缩小"
            title="缩小"
            onClick={() => setMode((value) => clampScale(value === "fit" ? fitScale / 1.15 : value / 1.15))}
          >
            −
          </button>
          <span className="pdf-zoom-pill">{Math.round(scale * 100)}%</span>
          <button
            type="button"
            className="pdf-tool-btn"
            aria-label="放大"
            title="放大"
            onClick={() => setMode((value) => clampScale(value === "fit" ? fitScale * 1.15 : value * 1.15))}
          >
            +
          </button>
        </div>
        <button type="button" className={mode === "fit" ? "tool-btn active" : "tool-btn"} onClick={() => setMode("fit")}>
          适合宽度
        </button>
        <span className="pdf-tools-spacer" />
        <AnnotationTools />
      </div>
      {phase === "loading" ? <p className="pdf-status-inline">正在打开 PDF</p> : null}
      {phase === "error" ? <p className="pdf-status-inline">{message}</p> : null}
      <div className="pdf-body">
        <div className="pdf-pages" ref={pagesRef}>
          {boxes.map((box, index) => {
            const width = box.width * scale
            const height = box.height * scale
            return (
              <div key={index + 1} className="pdf-page" data-pdf-page={index + 1} style={{ height: `${Math.ceil(height) + 16}px` }}>
                <div className={selecting ? "pdf-sheet selecting" : "pdf-sheet"} style={{ width: `${width}px`, height: `${height}px`, "--scale-factor": String(scale) }}>
                  <canvas />
                  <div className="textLayer" />
                  <AnnotationLayer doc={doc} pageNumber={index + 1} scale={scale} selecting={selecting} onOpen={(key, rect) => setCard({ key, x: rect.left, y: rect.bottom + 8 })} />
                </div>
              </div>
            )
          })}
        </div>
        {phase === "ready" ? <AnnotationSidebar attachmentKey={attachment.key} onJump={jump} /> : null}
      </div>
      {menu ? (
        <SelectionMenu
          x={menu.x}
          y={menu.y}
          onHighlight={() => void addHighlight(menu)}
          onComment={() => void addHighlight(menu, "")}
          onCopy={() => {
            void navigator.clipboard.writeText(menu.text)
            window.getSelection()?.removeAllRanges()
            setMenu(null)
          }}
        />
      ) : null}
      {card && openAnnotation && attachment ? (
        <AnnotationCard attachmentKey={attachment.key} annotation={openAnnotation} x={card.x} y={card.y} onClose={() => setCard(null)} />
      ) : null}
    </div>
  )
}

function clampScale(value: number): number {
  return Math.min(3, Math.max(0.4, value))
}

type Probe =
  | { kind: "ready"; total: number }
  | { kind: "missing"; downloadable: boolean; localState: string; total: number }
  | { kind: "failed"; message: string }

async function probePDF(url: string): Promise<Probe> {
  try {
    const response = await fetch(url, { headers: { Range: "bytes=0-15" } })
    if (response.ok) {
      const total = totalBytes(response)
      await response.body?.cancel()
      return { kind: "ready", total }
    }
    const body = await response.json().catch(() => ({} as Record<string, unknown>))
    const record = body as Record<string, unknown>
    if (response.status === 404 && record.category === "missing") {
      return {
        kind: "missing",
        downloadable: record.downloadable === true,
        localState: typeof record.local_state === "string" ? record.local_state : "missing",
        total: 0,
      }
    }
    return { kind: "failed", message: typeof record.message === "string" ? record.message : "无法打开 PDF" }
  } catch (error) {
    return { kind: "failed", message: error instanceof Error ? error.message : "无法打开 PDF" }
  }
}

function totalBytes(response: Response): number {
  const range = response.headers.get("Content-Range")
  const match = range?.match(/\/(\d+)\s*$/)
  if (match) return Number(match[1]) || 0
  return Number(response.headers.get("Content-Length")) || 0
}
