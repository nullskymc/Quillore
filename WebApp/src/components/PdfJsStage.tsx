import { useEffect, useRef, useState } from "preact/hooks"
import pdfWorkerSrc from "pdfjs-dist/legacy/build/pdf.worker.mjs?url"
import { getPdfAssetBase } from "../lib/assetUrl"
import { pdfPointsToUnitRects, unitRectToViewportPx, viewportPxToPdfPointRect } from "../lib/pdfMode"
import type { PdfAnnotation } from "../annotations-state"
import type { PdfFindResult, PdfStateEvent } from "../types"

type PdfJsStageProps = {
  attachmentKey: string
  initialPage: number
  scale: number
  findQuery: string
  annotations: PdfAnnotation[]
  onStateChange: (state: PdfStateEvent) => void
  onFindResult: (result: PdfFindResult) => void
  onSelectRect?: (pageIndex: number, rect: [number, number, number, number], text: string) => void
}

function pdfAssetUrl(attachmentKey: string): string {
  const base = getPdfAssetBase()
  if (base === "quillore://") return "quillore://pdf/" + encodeURIComponent(attachmentKey)
  return base + "/pdf/" + encodeURIComponent(attachmentKey)
}

export function PdfJsStage({
  attachmentKey,
  initialPage,
  scale,
  findQuery,
  annotations,
  onStateChange,
  onFindResult,
  onSelectRect,
}: PdfJsStageProps) {
  const canvasRef = useRef<HTMLCanvasElement | null>(null)
  const containerRef = useRef<HTMLDivElement | null>(null)
  const [pageNum, setPageNum] = useState(Math.max(1, initialPage))
  const [pageCount, setPageCount] = useState(0)
  const [viewportSize, setViewportSize] = useState({ width: 0, height: 0, pdfWidth: 612, pdfHeight: 792 })
  const [pageText, setPageText] = useState("")
  const [status, setStatus] = useState<"loading" | "ready" | "error">("loading")
  const [errorMsg, setErrorMsg] = useState("")
  const docRef = useRef<any>(null)

  useEffect(() => {
    let cancelled = false
    setStatus("loading")
    setErrorMsg("")

    ;(async () => {
      try {
        // Legacy build ships the Map/WeakMap.getOrInsertComputed polyfills that
        // older WebView2 runtimes (e.g. 131) lack.
        const pdfjs = await import("pdfjs-dist/legacy/build/pdf.mjs")
        if (!pdfjs.GlobalWorkerOptions.workerSrc) {
          pdfjs.GlobalWorkerOptions.workerSrc = pdfWorkerSrc
        }
        const loadingTask = pdfjs.getDocument({ url: pdfAssetUrl(attachmentKey) })
        const pdf = await loadingTask.promise
        if (cancelled) {
          await (pdf as unknown as { destroy?: () => Promise<void> }).destroy?.()
          return
        }
        docRef.current = pdf
        setPageCount(pdf.numPages)
        const clamped = Math.min(Math.max(1, initialPage), pdf.numPages)
        setPageNum(clamped)
        setStatus("ready")
      } catch (err) {
        if (!cancelled) {
          setStatus("error")
          setErrorMsg(err instanceof Error ? err.message : String(err))
        }
      }
    })()

    return () => {
      cancelled = true
      if (docRef.current) {
        void docRef.current.destroy()
        docRef.current = null
      }
    }
  }, [attachmentKey])

  useEffect(() => {
    if (status !== "ready" || !docRef.current || !canvasRef.current) return
    let cancelled = false
    ;(async () => {
      const page = await docRef.current.getPage(pageNum)
      if (cancelled) return
      const unscaled = page.getViewport({ scale: 1 })
      const viewport = page.getViewport({ scale: Math.max(0.25, scale) })
      const canvas = canvasRef.current
      if (!canvas) return
      const ctx = canvas.getContext("2d")
      if (!ctx) return
      canvas.width = Math.floor(viewport.width)
      canvas.height = Math.floor(viewport.height)
      await page.render({ canvasContext: ctx, viewport }).promise
      if (cancelled) return
      setViewportSize({
        width: viewport.width,
        height: viewport.height,
        pdfWidth: unscaled.width,
        pdfHeight: unscaled.height,
      })
      const textContent = await page.getTextContent()
      if (!cancelled) {
        const joined = (textContent.items as Array<{ str?: string }>)
          .map((item) => item.str ?? "")
          .join(" ")
        setPageText(joined)
        onStateChange({
          currentPage: pageNum,
          pageCount: docRef.current.numPages,
          scale,
          fitMode: false,
          zoomMode: "manual",
          canGoBack: pageNum > 1,
          canGoForward: pageNum < docRef.current.numPages,
          autoCrop: false,
          paperTone: "warmMatte",
          displayMode: "single",
          areaSelectMode: false,
          rotation: 0,
        })
      }
    })()
    return () => {
      cancelled = true
    }
  }, [status, pageNum, scale])

  useEffect(() => {
    const q = findQuery.trim().toLowerCase()
    if (!q || !pageText) {
      onFindResult({ query: findQuery, current: 0, total: 0, page: null })
      return
    }
    const lower = pageText.toLowerCase()
    let count = 0
    let idx = 0
    while ((idx = lower.indexOf(q, idx)) !== -1) {
      count += 1
      idx += q.length
    }
    onFindResult({ query: findQuery, current: count > 0 ? 1 : 0, total: count, page: count > 0 ? pageNum : null })
  }, [findQuery, pageText])

  const pageAnnotations = annotations.filter((a) => a.pageIndex === pageNum - 1)

  const handleMouseUp = () => {
    if (!onSelectRect || !containerRef.current || viewportSize.width <= 0 || viewportSize.height <= 0) return
    const sel = window.getSelection()
    if (!sel || sel.isCollapsed) return
    const text = sel.toString().trim()
    if (!text) return
    const range = sel.getRangeAt(0)
    const rect = range.getBoundingClientRect()
    const hostRect = containerRef.current.getBoundingClientRect()
    const pdfRect = viewportPxToPdfPointRect(
      {
        left: rect.left - hostRect.left,
        top: rect.top - hostRect.top,
        width: rect.width,
        height: rect.height,
      },
      viewportSize.width,
      viewportSize.height,
      viewportSize.pdfWidth,
      viewportSize.pdfHeight,
    )
    onSelectRect(pageNum - 1, pdfRect, text)
  }

  return (
    <div className="pdf-js-stage" data-renderer="pdfjs">
      <div className="pdf-js-toolbar">
        <button
          type="button"
          disabled={pageNum <= 1}
          onClick={() => setPageNum((p) => Math.max(1, p - 1))}
        >
          Prev
        </button>
        <span>
          {pageNum} / {pageCount || "—"}
        </span>
        <button
          type="button"
          disabled={pageCount === 0 || pageNum >= pageCount}
          onClick={() => setPageNum((p) => Math.min(pageCount, p + 1))}
        >
          Next
        </button>
      </div>
      {status === "error" ? (
        <div className="pdf-status-inline">{errorMsg || "Unable to render PDF"}</div>
      ) : (
        <div
          ref={containerRef}
          className="pdf-js-page-wrap"
          style={{ position: "relative", display: "inline-block" }}
          onMouseUp={handleMouseUp}
        >
          <canvas ref={canvasRef} className="pdf-js-canvas" />
          <div
            className="pdf-js-annotation-layer"
            style={{
              position: "absolute",
              inset: 0,
              pointerEvents: "none",
            }}
          >
            {pageAnnotations.flatMap((ann) =>
              pdfPointsToUnitRects(ann.rects, viewportSize.pdfWidth, viewportSize.pdfHeight).map((unit, idx) => {
                const box = unitRectToViewportPx(unit, viewportSize.width, viewportSize.height)
                return (
                  <div
                    key={ann.key + "-" + idx}
                    className="pdf-js-highlight"
                    style={{
                      position: "absolute",
                      left: box.left + "px",
                      top: box.top + "px",
                      width: box.width + "px",
                      height: box.height + "px",
                      backgroundColor: ann.color || "#ffd400",
                      opacity: 0.32,
                    }}
                  />
                )
              }),
            )}
          </div>
          {pageText ? (
            <div className="pdf-js-text-layer" aria-label="PDF page text" style={{ position: "absolute", inset: 0, color: "transparent", userSelect: "text" }}>
              {pageText}
            </div>
          ) : null}
        </div>
      )}
    </div>
  )
}
