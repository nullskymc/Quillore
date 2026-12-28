import { signal } from "@preact/signals"
import { ZOTERO_COLORS } from "./annotation-geometry"
import { bridgeAvailable, BridgeCallError, callBridge, callCoreRpc } from "./bridge"
import { showEditToast } from "./edit-state"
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

type PendingTempMutation = {
  color?: string
  comment?: string
  deleted?: boolean
}

let loadAnnotationsSeq = 0
let activeAttachmentKey = ""
let tempAnnotationSeq = 0
const pendingAnnotations = new Map<string, { attachmentKey: string; annotation: PdfAnnotation }>()
const pendingCreatePromises = new Map<string, Promise<PdfAnnotation | null>>()
const pendingTempMutations = new Map<string, PendingTempMutation>()
const resolvedTempKeys = new Map<string, string>()

export function resolveAnnotationKey(key: string): string {
  return resolvedTempKeys.get(key) ?? key
}

function nextTempAnnotationKey(): string {
  tempAnnotationSeq += 1
  return `TEMP-ANN-${tempAnnotationSeq}-${Math.random().toString(36).slice(2, 8).toUpperCase()}`
}

function mergePendingAnnotations(attachmentKey: string, list: PdfAnnotation[]): PdfAnnotation[] {
  if (pendingAnnotations.size === 0) return sortAnnotations(list)
  const existingKeys = new Set(list.map((a) => a.key))
  const pendingForAttachment: PdfAnnotation[] = []
  for (const entry of pendingAnnotations.values()) {
    if (entry.attachmentKey === attachmentKey && !existingKeys.has(entry.annotation.key)) {
      pendingForAttachment.push(entry.annotation)
    }
  }
  return sortAnnotations(pendingForAttachment.length > 0 ? [...list, ...pendingForAttachment] : list)
}

function notifyAnnotationError(error: unknown, notifyError?: (message: string) => void): void {
  const message = error instanceof Error && error.message.trim() ? error.message : t("operationFailed")
  if (notifyError) {
    notifyError(message)
  } else {
    showEditToast(message, undefined, 3600)
  }
}

export async function loadAnnotations(attachmentKey: string): Promise<void> {
  const seq = ++loadAnnotationsSeq
  if (activeAttachmentKey !== attachmentKey) {
    resolvedTempKeys.clear()
  }
  activeAttachmentKey = attachmentKey
  if (!attachmentKey) {
    annotations.value = []
    return
  }
  const isCurrent = () => loadAnnotationsSeq === seq && activeAttachmentKey === attachmentKey
  if (bridgeAvailable()) {
    const result = (await callBridge("annotations.list", { attachmentKey })) as unknown[] | { annotations?: unknown[] }
    if (!isCurrent()) return
    const rawList = Array.isArray(result) ? result : (result?.annotations ?? [])
    const normalized = rawList.map(normalize).filter((item): item is PdfAnnotation => item !== null)
    annotations.value = mergePendingAnnotations(attachmentKey, normalized)
    return
  }
  let remote: PdfAnnotation[] = []
  if (import.meta.env?.DEV) {
    try {
      const response = await fetch(`/__quillore/annotations?attachmentKey=${encodeURIComponent(attachmentKey)}`)
      if (!isCurrent()) return
      if (response.ok) {
        const body = (await response.json()) as { annotations?: unknown[] }
        if (!isCurrent()) return
        remote = (body.annotations ?? []).map(normalize).filter((item): item is PdfAnnotation => item !== null)
      }
    } catch {
      if (!isCurrent()) return
      remote = []
    }
  }
  if (!isCurrent()) return
  annotations.value = mergePendingAnnotations(attachmentKey, remote)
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

export type CreateAnnotationInput = {
  attachmentKey: string
  parentItemKey: string
  color: string
  pageIndex: number
  pageLabel?: string
  text: string
  comment?: string | null
  rects: [number, number, number, number][]
  pageHeight?: number
}

export async function createAnnotation(
  input: CreateAnnotationInput,
  options?: {
    notifyError?: (message: string) => void
  },
): Promise<PdfAnnotation | null> {
  if (!input.attachmentKey || input.rects.length === 0) return null
  const initialComment = typeof input.comment === "string" ? input.comment : ""
  if (bridgeAvailable()) {
    const tempKey = nextTempAnnotationKey()
    const tempAnnotation: PdfAnnotation = {
      key: tempKey,
      type: "highlight",
      color: input.color,
      pageIndex: input.pageIndex,
      rects: input.rects,
      text: input.text,
      comment: initialComment,
      pageLabel: input.pageLabel ?? String(input.pageIndex + 1),
      syncState: "dirty",
      updatedAt: Date.now(),
      sortIndex: String(input.pageIndex).padStart(5, "0") + "|000000|00000",
    }
    pendingAnnotations.set(tempKey, { attachmentKey: input.attachmentKey, annotation: tempAnnotation })
    if (!activeAttachmentKey || activeAttachmentKey === input.attachmentKey) {
      annotations.value = sortAnnotations([...annotations.value, tempAnnotation])
    }

    const rpcPromise = (async (): Promise<PdfAnnotation | null> => {
      try {
        const created = await callCoreRpc("annotations.create", {
          attachmentKey: input.attachmentKey,
          parentItemKey: input.parentItemKey,
          annotationType: "highlight",
          color: input.color,
          pageIndex: input.pageIndex,
          pageLabel: input.pageLabel ?? String(input.pageIndex + 1),
          text: input.text,
          comment: initialComment ? initialComment : null,
          rects: input.rects,
          textOffset: 0,
          pageHeight: input.pageHeight ?? null,
        })
        pendingAnnotations.delete(tempKey)
        const normalized = normalize(created)
        const pendingMutation = pendingTempMutations.get(tempKey)
        const isSameAttachment = !activeAttachmentKey || activeAttachmentKey === input.attachmentKey
        if (normalized) {
          resolvedTempKeys.set(tempKey, normalized.key)
          if (pendingMutation?.deleted) {
            if (isSameAttachment) {
              annotations.value = annotations.value.filter(
                (a) => a.key !== tempKey && a.key !== normalized.key,
              )
            }
            return normalized
          }
          const reconciled: PdfAnnotation = pendingMutation
            ? {
                ...normalized,
                ...(pendingMutation.color !== undefined ? { color: pendingMutation.color } : {}),
                ...(pendingMutation.comment !== undefined ? { comment: pendingMutation.comment } : {}),
                syncState: "dirty",
              }
            : normalized
          if (isSameAttachment) {
            annotations.value = sortAnnotations([
              ...annotations.value.filter((a) => a.key !== tempKey && a.key !== normalized.key),
              reconciled,
            ])
          }
          return reconciled
        }
        if (isSameAttachment) {
          annotations.value = annotations.value.filter((a) => a.key !== tempKey)
          await loadAnnotations(input.attachmentKey)
        }
        return null
      } catch (error) {
        pendingAnnotations.delete(tempKey)
        if (annotations.value.some((a) => a.key === tempKey)) {
          annotations.value = annotations.value.filter((a) => a.key !== tempKey)
        }
        notifyAnnotationError(error, options?.notifyError)
        return null
      } finally {
        pendingCreatePromises.delete(tempKey)
        pendingTempMutations.delete(tempKey)
      }
    })()

    pendingCreatePromises.set(tempKey, rpcPromise)
    return rpcPromise
  }
  const local: PdfAnnotation = {
    key: "LOCAL-" + Math.random().toString(36).slice(2, 10).toUpperCase(),
    type: "highlight",
    color: input.color,
    pageIndex: input.pageIndex,
    rects: input.rects,
    text: input.text,
    comment: initialComment,
    pageLabel: input.pageLabel ?? String(input.pageIndex + 1),
    syncState: "dirty",
    updatedAt: Date.now(),
    sortIndex: String(input.pageIndex).padStart(5, "0") + "|000000|00000",
  }
  if (!activeAttachmentKey || activeAttachmentKey === input.attachmentKey) {
    annotations.value = sortAnnotations([...annotations.value, local])
  }
  return local
}

export type AnnotationUpdatePatch = {
  color?: string
  comment?: string
}

export async function updateAnnotation(
  key: string,
  patch: AnnotationUpdatePatch,
  options?: {
    notifyError?: (message: string) => void
  },
): Promise<PdfAnnotation | null> {
  if (!key) return null
  if (patch.color === undefined && patch.comment === undefined) return null
  const effectiveKey = resolveAnnotationKey(key)
  const existing = annotations.value.find((a) => a.key === effectiveKey || a.key === key)
  if (!existing) return null

  const targetKey = existing.key
  const updated: PdfAnnotation = {
    ...existing,
    ...(patch.color !== undefined ? { color: patch.color } : {}),
    ...(patch.comment !== undefined ? { comment: patch.comment } : {}),
    syncState: "dirty",
    updatedAt: Date.now(),
  }

  annotations.value = annotations.value.map((a) => (a.key === targetKey ? updated : a))

  const pendingEntry = pendingAnnotations.get(targetKey)
  if (pendingEntry) {
    pendingAnnotations.set(targetKey, { ...pendingEntry, annotation: updated })
  }

  if (!bridgeAvailable()) {
    return updated
  }

  let rpcKey = effectiveKey
  const inFlightCreate = pendingCreatePromises.get(targetKey)
  if (inFlightCreate) {
    const prevPending = pendingTempMutations.get(targetKey) ?? {}
    pendingTempMutations.set(targetKey, {
      ...prevPending,
      ...(patch.color !== undefined ? { color: patch.color } : {}),
      ...(patch.comment !== undefined ? { comment: patch.comment } : {}),
    })
    const created = await inFlightCreate
    if (!created) return null
    rpcKey = created.key
    if (!annotations.value.some((a) => a.key === rpcKey)) {
      // Deleted while create was in flight.
      return null
    }
  } else {
    rpcKey = resolveAnnotationKey(targetKey)
  }

  const rpcParams: Record<string, unknown> = { key: rpcKey }
  if (patch.color !== undefined) rpcParams.color = patch.color
  if (patch.comment !== undefined) rpcParams.comment = patch.comment

  try {
    const result = await callCoreRpc("annotations.update", rpcParams)
    const normalized = normalize(result)
    if (normalized) {
      annotations.value = annotations.value.map((a) => (a.key === rpcKey ? normalized : a))
      return normalized
    }
    const current = annotations.value.find((a) => a.key === rpcKey)
    return current ?? updated
  } catch (error) {
    annotations.value = annotations.value.map((a) => {
      if (a.key !== rpcKey) return a
      return {
        ...a,
        ...(patch.color !== undefined ? { color: existing.color } : {}),
        ...(patch.comment !== undefined ? { comment: existing.comment } : {}),
        syncState: existing.syncState,
        updatedAt: existing.updatedAt,
      }
    })
    notifyAnnotationError(error, options?.notifyError)
    return null
  }
}

export async function deleteAnnotation(
  key: string,
  options?: {
    notifyError?: (message: string) => void
  },
): Promise<PdfAnnotation | null> {
  if (!key) return null
  const effectiveKey = resolveAnnotationKey(key)
  const existing = annotations.value.find((a) => a.key === effectiveKey || a.key === key)
  if (!existing) return null

  const targetKey = existing.key
  annotations.value = annotations.value.filter((a) => a.key !== targetKey)
  pendingAnnotations.delete(targetKey)

  if (!bridgeAvailable()) {
    return existing
  }

  let rpcKey = effectiveKey
  let rollbackAnnotation = existing
  const inFlightCreate = pendingCreatePromises.get(targetKey)
  if (inFlightCreate) {
    const prevPending = pendingTempMutations.get(targetKey) ?? {}
    pendingTempMutations.set(targetKey, { ...prevPending, deleted: true })
    const created = await inFlightCreate
    if (!created) return existing
    rpcKey = created.key
    rollbackAnnotation = created
  } else {
    rpcKey = resolveAnnotationKey(targetKey)
  }

  try {
    await callCoreRpc("annotations.delete", { key: rpcKey })
    return rollbackAnnotation
  } catch (error) {
    if (!annotations.value.some((a) => a.key === rollbackAnnotation.key)) {
      annotations.value = sortAnnotations([...annotations.value, rollbackAnnotation])
    }
    notifyAnnotationError(error, options?.notifyError)
    return null
  }
}

export function deleteAnnotationWithUndo(
  annotation: PdfAnnotation,
  context: {
    attachmentKey: string
    parentItemKey: string
    pageHeight?: number
  },
  options?: {
    notifyError?: (message: string) => void
    onDeleted?: (deleted: PdfAnnotation) => void
    onUndone?: (recreated: PdfAnnotation | null) => void
  },
): Promise<PdfAnnotation | null> {
  const snapshot: PdfAnnotation = {
    ...annotation,
    rects: annotation.rects.map((rect) => [...rect]),
  }
  const deletePromise = deleteAnnotation(annotation.key, options)
  showEditToast(t("highlightDeleted"), () => {
    const rects = snapshot.rects
      .filter((r) => r.length >= 4)
      .map((r) => [r[0], r[1], r[2], r[3]] as [number, number, number, number])
    void createAnnotation(
      {
        attachmentKey: context.attachmentKey,
        parentItemKey: context.parentItemKey,
        color: snapshot.color,
        pageIndex: snapshot.pageIndex,
        pageLabel: snapshot.pageLabel,
        text: snapshot.text,
        comment: snapshot.comment,
        rects,
        pageHeight: context.pageHeight,
      },
      options,
    ).then((recreated) => {
      options?.onUndone?.(recreated)
    })
  })
  return deletePromise.then((deleted) => {
    if (deleted) {
      options?.onDeleted?.(deleted)
    }
    return deleted
  })
}
