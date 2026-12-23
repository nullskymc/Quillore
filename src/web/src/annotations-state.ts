import { signal } from "@preact/signals"
import { ZOTERO_COLORS } from "./annotation-geometry"
import { bridgeAvailable, BridgeCallError, callBridge, callCoreRpc } from "./bridge"
import { t } from "./i18n"
import type { AttachmentDownloadEvent } from "./types"

export type PdfAnnotation = {
  key: string
  type: string
  color: string
  pageIndex: number
  rects: number[][]
  text: string
  comment: string
  pageLabel: string
  syncState: string
  updatedAt: number
  sortIndex: string
}

export const highlightMode = signal(false)
export const highlightColor = signal<(typeof ZOTERO_COLORS)[number] | string>(ZOTERO_COLORS[0])
export const annotations = signal<PdfAnnotation[]>([])

function textValue(value: unknown): string {
  return typeof value === "string" ? value : ""
}

function normalize(raw: unknown): PdfAnnotation | null {
  if (!raw || typeof raw !== "object") return null
  const record = raw as Record<string, unknown>
  const key = textValue(record.key)
  if (!key) return null
  const rects = Array.isArray(record.rects)
    ? record.rects
        .map((row) => (Array.isArray(row) ? row.map((value) => Number(value)).slice(0, 4) : []))
        .filter((row) => row.length === 4 && row.every((value) => Number.isFinite(value)))
    : []
  const pageIndex = Number(record.pageIndex) || 0
  return {
    key,
    type: textValue(record.type) || textValue(record.annotationType) || "highlight",
    color: textValue(record.color) || ZOTERO_COLORS[0],
    pageIndex,
    rects,
    text: textValue(record.text),
    comment: textValue(record.comment),
    pageLabel: textValue(record.pageLabel) || String(pageIndex + 1),
    syncState: textValue(record.syncState) || "dirty",
    updatedAt: Number(record.updatedAt) || 0,
    sortIndex: textValue(record.sortIndex),
  }
}

function sortAnnotations(list: PdfAnnotation[]): PdfAnnotation[] {
  return [...list].sort((left, right) => {
    if (left.sortIndex !== right.sortIndex) return left.sortIndex < right.sortIndex ? -1 : 1
    if (left.pageIndex !== right.pageIndex) return left.pageIndex - right.pageIndex
    return left.key < right.key ? -1 : 1
  })
}

let loadAnnotationsSeq = 0
let activeAnnotationsAttachmentKey = ""

export async function loadAnnotations(attachmentKey: string): Promise<void> {
  const seq = ++loadAnnotationsSeq
  activeAnnotationsAttachmentKey = attachmentKey
  if (!attachmentKey) {
    annotations.value = []
    return
  }
  if (bridgeAvailable()) {
    const result = (await callBridge("annotations.list", { attachmentKey })) as unknown[] | { annotations?: unknown[] }
    if (seq !== loadAnnotationsSeq || activeAnnotationsAttachmentKey !== attachmentKey) return
    const rawList = Array.isArray(result) ? result : (result?.annotations ?? [])
    annotations.value = sortAnnotations(rawList.map(normalize).filter((item): item is PdfAnnotation => item !== null))
    return
  }
  let remote: PdfAnnotation[] = []
  if (import.meta.env?.DEV) {
    try {
      const response = await fetch(`/__quillore/annotations?attachmentKey=${encodeURIComponent(attachmentKey)}`)
      if (seq !== loadAnnotationsSeq || activeAnnotationsAttachmentKey !== attachmentKey) return
      if (response.ok) {
        const body = (await response.json()) as { annotations?: unknown[] }
        if (seq !== loadAnnotationsSeq || activeAnnotationsAttachmentKey !== attachmentKey) return
        remote = (body.annotations ?? []).map(normalize).filter((item): item is PdfAnnotation => item !== null)
      }
    } catch {
      if (seq !== loadAnnotationsSeq || activeAnnotationsAttachmentKey !== attachmentKey) return
      remote = []
    }
  }
  if (seq !== loadAnnotationsSeq || activeAnnotationsAttachmentKey !== attachmentKey) return
  annotations.value = sortAnnotations(remote)
}

export function parseDownloadEvent(payload: unknown): AttachmentDownloadEvent | null {
  if (!payload || typeof payload !== "object") return null
  const record = payload as Record<string, unknown>
  const state = record.state
  if (state !== "downloading" && state !== "done" && state !== "failed") return null
  const attachmentKey = textValue(record.attachmentKey)
  if (!attachmentKey) return null
  return {
    attachmentKey,
    state,
    bytesCompleted: Number(record.bytesCompleted) || 0,
    totalBytes: Number(record.totalBytes) || 0,
    message: textValue(record.message) || null,
  }
}

/** Dev mode has no blob store. Progress events still drive the same UI, then the call fails. */
export async function materializeAttachment(attachmentKey: string): Promise<{ attachmentKey: string; localState: string }> {
  if (bridgeAvailable()) {
    const result = (await callBridge("attachments.materialize", { attachmentKey }, 0)) as {
      attachmentKey?: string
      localState?: string
    }
    return { attachmentKey: result.attachmentKey || attachmentKey, localState: result.localState || "present" }
  }
  const total = 18_400_000
  for (const done of [1_800_000, 7_700_000, 12_400_000]) {
    window.quillore.__event("attachment.download", {
      attachmentKey,
      state: "downloading",
      bytesCompleted: done,
      totalBytes: total,
    })
    await new Promise((resolve) => window.setTimeout(resolve, 240))
  }
  throw new BridgeCallError(t("devCannotDownload"))
}

export async function createAnnotation(input: {
  attachmentKey: string
  parentItemKey: string
  color: string
  pageIndex: number
  pageLabel?: string
  text: string
  rects: [number, number, number, number][]
  pageHeight?: number
}): Promise<PdfAnnotation | null> {
  if (!input.attachmentKey || input.rects.length === 0) return null
  if (bridgeAvailable()) {
    const created = await callCoreRpc("annotations.create", {
      attachmentKey: input.attachmentKey,
      parentItemKey: input.parentItemKey,
      annotationType: "highlight",
      color: input.color,
      pageIndex: input.pageIndex,
      pageLabel: input.pageLabel ?? String(input.pageIndex + 1),
      text: input.text,
      comment: null,
      rects: input.rects,
      textOffset: 0,
      pageHeight: input.pageHeight ?? null,
    })
    const normalized = normalize(created)
    if (normalized) {
      if (!activeAnnotationsAttachmentKey || activeAnnotationsAttachmentKey === input.attachmentKey) {
        annotations.value = sortAnnotations([
          ...annotations.value.filter((a) => a.key !== normalized.key),
          normalized,
        ])
      }
      return normalized
    }
    if (!activeAnnotationsAttachmentKey || activeAnnotationsAttachmentKey === input.attachmentKey) {
      await loadAnnotations(input.attachmentKey)
    }
    return null
  }
  const local: PdfAnnotation = {
    key: "LOCAL-" + Math.random().toString(36).slice(2, 10).toUpperCase(),
    type: "highlight",
    color: input.color,
    pageIndex: input.pageIndex,
    rects: input.rects,
    text: input.text,
    comment: "",
    pageLabel: input.pageLabel ?? String(input.pageIndex + 1),
    syncState: "dirty",
    updatedAt: Date.now(),
    sortIndex: String(input.pageIndex).padStart(5, "0") + "|000000|00000",
  }
  annotations.value = sortAnnotations([...annotations.value, local])
  return local
}
