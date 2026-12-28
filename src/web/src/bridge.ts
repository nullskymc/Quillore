import { signal } from "@preact/signals"
import { t } from "./i18n"
import {
  getBridgeTransport,
  normalizeInboundMessage,
  onBridgeTransportChange,
} from "./lib/transport"
import type { BridgeTransport } from "./lib/transport"
import type { BridgeMethod, BridgeRequest, BridgeResponse, VaultDidChangePayload } from "./types"

export { detectBridgeTransport, getBridgeTransport, setBridgeTransport } from "./lib/transport"
export type { BridgeTransport, BridgeTransportKind } from "./lib/transport"

/**
 * Native shell contract:
 *   request  { id, method, params? }
 *   response { id, ok, result?, error?: { message, category? } }
 * JS posts to webkit.messageHandlers.quillore.
 * Swift resolves by calling window.quillore.__reply(response).
 * Swift refreshes by calling window.quillore.onVaultDidChange().
 * The settings menu calls window.quillore.openSettings().
 */

type Pending = {
  resolve: (value: unknown) => void
  reject: (error: Error) => void
}

let openSettingsImpl = (): void => {}
let syncStatusImpl = (_payload: unknown): void => {}
let attachmentDownloadImpl = (_payload: unknown): void => {}
let modelProgressImpl = (_payload: unknown): void => {}
let searchIndexProgressImpl = (_payload: unknown): void => {}
let pdfStateImpl = (_payload: unknown): void => {}
let annotationsChangedImpl = (_payload: unknown): void => {}
let pdfShortcutImpl = (_payload: unknown): void => {}
let pdfErrorImpl = (_payload: unknown): void => {}
let pdfExcerptToNoteImpl = (_payload: unknown): void => {}
const MAX_PENDING_DEEP_LINKS = 32
let deepLinkImpl: ((payload: unknown) => void) | null = null
const pendingDeepLinks: unknown[] = []
let ingestProgressImpl = (_payload: unknown): void => {}
let externalFileDragImpl = (_payload: unknown): void => {}
let externalDropErrorImpl = (_payload: unknown): void => {}

function dispatchDeepLink(payload: unknown): void {
  if (deepLinkImpl) {
    deepLinkImpl(payload)
    return
  }
  if (pendingDeepLinks.length >= MAX_PENDING_DEEP_LINKS) {
    pendingDeepLinks.shift()
  }
  pendingDeepLinks.push(payload)
}

export function setPdfStateListener(handler: (payload: unknown) => void): void {
  pdfStateImpl = handler
}

export function setAnnotationsChangedListener(handler: (payload: unknown) => void): void {
  annotationsChangedImpl = handler
}

export function setPdfShortcutListener(handler: (payload: unknown) => void): void {
  pdfShortcutImpl = handler
}

export function setPdfErrorListener(handler: (payload: unknown) => void): void {
  pdfErrorImpl = handler
}

export function setPdfExcerptToNoteListener(handler: (payload: unknown) => void): void {
  pdfExcerptToNoteImpl = handler
}

export function setDeepLinkListener(handler: ((payload: unknown) => void) | null): void {
  deepLinkImpl = handler
  if (!handler || pendingDeepLinks.length === 0) return
  const queued = pendingDeepLinks.splice(0, pendingDeepLinks.length)
  for (const payload of queued) {
    handler(payload)
  }
}

export function setIngestProgressListener(handler: (payload: unknown) => void): void {
  ingestProgressImpl = handler
}

export function setExternalFileDragListener(handler: (payload: unknown) => void): void {
  externalFileDragImpl = handler
}

export function setExternalDropErrorListener(handler: (payload: unknown) => void): void {
  externalDropErrorImpl = handler
}

export function extractExternalDropErrorMessage(payload: unknown): string {
  if (typeof payload === "string" && payload.trim()) return payload.trim()
  if (payload && typeof payload === "object") {
    const record = payload as { message?: unknown }
    if (typeof record.message === "string" && record.message.trim()) {
      return record.message.trim()
    }
  }
  return t("operationFailed")
}

export function setModelProgressListener(handler: (payload: unknown) => void): void {
  modelProgressImpl = handler
}

export function setSearchIndexProgressListener(handler: (payload: unknown) => void): void {
  searchIndexProgressImpl = handler
}

export function setAttachmentDownloadListener(handler: (payload: unknown) => void): void {
  attachmentDownloadImpl = handler
}

export function setSyncStatusListener(handler: (payload: unknown) => void): void {
  syncStatusImpl = handler
}

export function setOpenSettingsHandler(handler: () => void): void {
  openSettingsImpl = handler
}

export class BridgeCallError extends Error {
  category?: string

  constructor(message: string, category?: string) {
    super(message)
    this.name = "BridgeCallError"
    this.category = category
  }
}

const pending = new Map<string, Pending>()

export const vaultRevision = signal(0)
export const lastVaultChange = signal<{ source: "external" | "local"; mutationToken: string | null }>({
  source: "external",
  mutationToken: null,
})
export const shellVersion = signal<string | null>(null)

export function isLocalVaultChange(payload: unknown): boolean {
  if (!payload || typeof payload !== "object") return false
  const record = payload as VaultDidChangePayload
  if (record.source === "local") return true
  return typeof record.mutationToken === "string" && record.mutationToken.trim().length > 0
}

function handleVaultDidChange(payload?: unknown): void {
  const record = payload && typeof payload === "object" ? (payload as VaultDidChangePayload) : null
  const token = typeof record?.mutationToken === "string" && record.mutationToken.trim() ? record.mutationToken.trim() : null
  if (isLocalVaultChange(record)) {
    lastVaultChange.value = { source: "local", mutationToken: token }
    return
  }
  lastVaultChange.value = { source: "external", mutationToken: null }
  vaultRevision.value += 1
}

declare global {
  interface Window {
    quillore: {
      __reply(response: BridgeResponse): void
      __event(event: VaultDidChangePayload | string, payload?: unknown): void
      onVaultDidChange(payload?: VaultDidChangePayload): void
      openSettings(): void
    }
  }
}

export function bridgeAvailable(): boolean {
  return getBridgeTransport().isAvailable()
}

let detachInbound: (() => void) | null = null

function bindInbound(transport: BridgeTransport): void {
  detachInbound?.()
  detachInbound = null
  if (!transport.onMessage) return
  detachInbound = transport.onMessage((raw) => {
    const message = normalizeInboundMessage(raw)
    if (!message) return
    if (message.kind === "reply") reply(message.response)
    else window.quillore.__event(message.event, message.payload)
  })
}

function nextId(): string {
  if (typeof crypto !== "undefined" && "randomUUID" in crypto) return crypto.randomUUID()
  return `q-${Date.now()}-${Math.random().toString(16).slice(2)}`
}

function formatVersion(result: unknown): string {
  if (typeof result === "string") return result.trim()
  if (typeof result === "number" && Number.isFinite(result)) return String(result)
  if (result && typeof result === "object") {
    const record = result as Record<string, unknown>
    for (const key of ["version", "appVersion", "value"]) {
      const value = record[key]
      if (typeof value === "string" && value.trim()) return value.trim()
      if (typeof value === "number" && Number.isFinite(value)) return String(value)
    }
  }
  return ""
}

/** Calls an app-server/shell core RPC method not listed in the macOS-only BridgeMethod union. */
export function callCoreRpc(method: string, params?: Record<string, unknown>, timeoutMs = 8000): Promise<unknown> {
  return callBridge(method as BridgeMethod, params, timeoutMs)
}

export function callBridge(method: BridgeMethod, params?: Record<string, unknown>, timeoutMs = 8000): Promise<unknown> {
  const transport = getBridgeTransport()
  if (!transport.isAvailable()) return Promise.reject(new BridgeCallError("quillore bridge is not available"))

  const id = nextId()
  const request: BridgeRequest = params ? { id, method, params } : { id, method }
  const limited = timeoutMs > 0 && Number.isFinite(timeoutMs)

  return new Promise((resolve, reject) => {
    const timer = limited
      ? window.setTimeout(() => {
          if (!pending.delete(id)) return
          reject(new BridgeCallError(t("requestTimeout")))
        }, timeoutMs)
      : 0

    const clear = () => {
      if (limited) window.clearTimeout(timer)
    }

    pending.set(id, {
      resolve: (value) => {
        clear()
        resolve(value)
      },
      reject: (error) => {
        clear()
        reject(error)
      },
    })

    try {
      transport.post(request)
    } catch (error) {
      clear()
      pending.delete(id)
      reject(error instanceof Error ? error : new BridgeCallError(String(error)))
    }
  })
}

function errorFrom(error: unknown): Error {
  if (typeof error === "string" && error.trim()) return new BridgeCallError(error)
  if (error && typeof error === "object") {
    const record = error as { message?: unknown; category?: unknown }
    const message = typeof record.message === "string" && record.message.trim() ? record.message : t("operationFailed")
    const category = typeof record.category === "string" ? record.category : undefined
    return new BridgeCallError(message, category)
  }
  return new BridgeCallError(t("operationFailed"))
}

function reply(response: BridgeResponse): void {
  if (!response || typeof response.id !== "string") return
  const waiter = pending.get(response.id)
  if (!waiter) return
  pending.delete(response.id)
  if (response.ok) waiter.resolve(response.result)
  else waiter.reject(errorFrom(response.error))
}

window.quillore = {
  __reply: reply,
  __event(event, payload) {
    if (typeof event === "string") {
      if (event === "vaultDidChange") {
        handleVaultDidChange(payload)
        return
      }
      if (event === "sync.status") syncStatusImpl(payload)
      if (event === "attachment.download") attachmentDownloadImpl(payload)
      if (event === "model.progress") modelProgressImpl(payload)
      if (event === "search.indexProgress") searchIndexProgressImpl(payload)
      if (event === "pdf.state") pdfStateImpl(payload)
      if (event === "annotations.changed") annotationsChangedImpl(payload)
      if (event === "pdf.shortcut") pdfShortcutImpl(payload)
      if (event === "pdf.error") pdfErrorImpl(payload)
      if (event === "pdf.excerptToNote") pdfExcerptToNoteImpl(payload)
      if (event === "app.deepLink") dispatchDeepLink(payload)
      if (event === "ingest.progress") ingestProgressImpl(payload)
      if (event === "window.externalFileDrag") externalFileDragImpl(payload)
      if (event === "window.externalDropError") externalDropErrorImpl(payload)
      if (event === "window.state" && payload && typeof payload === "object") {
        const state = payload as { nativeVibrancy?: unknown; focused?: unknown; fullscreen?: unknown }
        const root = document.documentElement
        if (typeof state.nativeVibrancy === "boolean") {
          root.dataset.nativeVibrancy = state.nativeVibrancy ? "true" : "false"
        }
        if (typeof state.focused === "boolean") {
          root.dataset.windowFocused = state.focused ? "true" : "false"
        }
        if (typeof state.fullscreen === "boolean") {
          root.dataset.fullscreen = state.fullscreen ? "true" : "false"
        }
      }
      return
    }
    if (event?.type === "vaultDidChange") handleVaultDidChange(event)
  },
  onVaultDidChange(payload?: VaultDidChangePayload) {
    handleVaultDidChange(payload)
  },
  openSettings() {
    openSettingsImpl()
  },
}

// Bind inbound listener AFTER window.quillore is initialized to prevent synchronous event races.
onBridgeTransportChange(bindInbound)
bindInbound(getBridgeTransport())

export async function loadShellVersion(): Promise<void> {
  if (!bridgeAvailable()) return
  try {
    const result = await callBridge("version")
    const text = formatVersion(result)
    shellVersion.value = text || null
  } catch {
    shellVersion.value = null
  }
}
