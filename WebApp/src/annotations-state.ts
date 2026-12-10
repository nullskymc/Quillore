import { signal } from "@preact/signals"
import { annotationSortIndex, ZOTERO_COLORS } from "./annotation-geometry"
import { bridgeAvailable, BridgeCallError, callBridge } from "./bridge"
import { t } from "./i18n"
import { persistedBoolSignal } from "./storage"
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

export type AnnotationDraft = {
  attachmentKey: string
  type: string
  color: string
  pageIndex: number
  rects: number[][]
  text?: string
  comment?: string
  pageLabel?: string
  textOffset?: number
  pageHeight?: number
}

export const highlightMode = signal(false)
export const highlightColor = signal<(typeof ZOTERO_COLORS)[number] | string>(ZOTERO_COLORS[0])
export const annotationSidebarOpen = persistedBoolSignal("quillore.annotationSidebarOpen", false)
export const annotations = signal<PdfAnnotation[]>([])

const memory = new Map<string, PdfAnnotation[]>()
const alphabet = "23456789ABCDEFGHIJKLMNPQRSTUVWXZ"

function localKey(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(8))
  return [...bytes].map((byte) => alphabet[byte % alphabet.length]).join("")
}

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
    type: textValue(record.type) || "highlight",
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

function remember(attachmentKey: string, list: PdfAnnotation[]) {
  memory.set(attachmentKey, list)
  annotations.value = sortAnnotations(list)
}

export async function loadAnnotations(attachmentKey: string): Promise<void> {
  if (!attachmentKey) {
    annotations.value = []
    return
  }
  if (bridgeAvailable()) {
    const result = (await callBridge("annotations.list", { attachmentKey })) as { annotations?: unknown[] }
    annotations.value = sortAnnotations((result.annotations ?? []).map(normalize).filter((item): item is PdfAnnotation => item !== null))
    return
  }
  let remote: PdfAnnotation[] = []
  if (import.meta.env.DEV) {
    try {
      const response = await fetch(`/__quillore/annotations?attachmentKey=${encodeURIComponent(attachmentKey)}`)
      if (response.ok) {
        const body = (await response.json()) as { annotations?: unknown[] }
        remote = (body.annotations ?? []).map(normalize).filter((item): item is PdfAnnotation => item !== null)
      }
    } catch {
      remote = []
    }
  }
  const local = memory.get(attachmentKey) ?? []
  const byKey = new Map<string, PdfAnnotation>()
  for (const item of remote) byKey.set(item.key, item)
  for (const item of local) byKey.set(item.key, item)
  annotations.value = sortAnnotations([...byKey.values()])
}

export async function createAnnotation(draft: AnnotationDraft): Promise<PdfAnnotation> {
  const pageHeight = draft.pageHeight ?? 0
  const sortIndex = annotationSortIndex(draft.pageIndex, draft.textOffset ?? 0, pageHeight, draft.rects)
  if (bridgeAvailable()) {
    const result = normalize(await callBridge("annotations.create", { ...draft, textOffset: draft.textOffset ?? 0, pageHeight }))
    if (!result) throw new BridgeCallError(t("annotationNotSaved"))
    await loadAnnotations(draft.attachmentKey)
    return annotations.value.find((item) => item.key === result.key) ?? result
  }
  const created: PdfAnnotation = {
    key: localKey(),
    type: draft.type,
    color: draft.color,
    pageIndex: draft.pageIndex,
    rects: draft.rects,
    text: draft.text ?? "",
    comment: draft.comment ?? "",
    pageLabel: draft.pageLabel || String(draft.pageIndex + 1),
    syncState: "dirty",
    updatedAt: Math.floor(Date.now() / 1000),
    sortIndex,
  }
  const next = [...(memory.get(draft.attachmentKey) ?? annotations.value), created]
  remember(draft.attachmentKey, next)
  return created
}

export async function updateAnnotation(attachmentKey: string, key: string, patch: { color?: string; comment?: string }): Promise<void> {
  if (bridgeAvailable()) {
    await callBridge("annotations.update", { key, ...patch })
    await loadAnnotations(attachmentKey)
    return
  }
  const next = (memory.get(attachmentKey) ?? annotations.value).map((item) =>
    item.key === key ? { ...item, ...patch, comment: patch.comment ?? item.comment, color: patch.color ?? item.color, syncState: "dirty" } : item,
  )
  remember(attachmentKey, next)
}

export async function deleteAnnotation(attachmentKey: string, key: string): Promise<void> {
  if (bridgeAvailable()) {
    await callBridge("annotations.delete", { key })
    await loadAnnotations(attachmentKey)
    return
  }
  remember(
    attachmentKey,
    (memory.get(attachmentKey) ?? annotations.value).filter((item) => item.key !== key),
  )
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
