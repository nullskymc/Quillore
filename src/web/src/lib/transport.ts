import type { BridgeRequest, BridgeResponse } from "../types"

/**
 * Host transport for the bridge wire protocol.
 *
 * Request  { id, method, params? }  page -> host
 * Response { id, ok, result?, error? }  host -> page, via window.quillore.__reply
 * Events   window.quillore.__event(name, payload) or __event({ type })
 *
 * macOS WKWebView posts requests to webkit.messageHandlers.quillore and the
 * Swift shell answers by evaluating window.quillore.__reply(...). Other hosts
 * may deliver replies and events as inbound messages instead; those reach
 * onMessage listeners and are routed by bridge.ts.
 */

export type BridgeTransportKind = "webkit" | "webview2" | "mock" | "none"

/** Message the host sends back through an inbound channel. */
export type BridgeInboundMessage =
  | { kind: "reply"; response: BridgeResponse }
  | { kind: "event"; event: { type?: string } | string; payload?: unknown }

export type BridgeInboundListener = (message: unknown) => void

export interface BridgeTransport {
  readonly kind: BridgeTransportKind
  isAvailable(): boolean
  post(request: BridgeRequest): void
  /** Subscribe to inbound replies/events. Returns an unsubscribe function. */
  onMessage?(listener: BridgeInboundListener): () => void
}

type PostMessageHandler = { postMessage(message: unknown): void }

export type WebKitHost = {
  webkit?: { messageHandlers?: { quillore?: PostMessageHandler } }
}

export type WebView2Host = {
  chrome?: {
    webview?: {
      postMessage(message: unknown): void
      addEventListener?(type: "message", listener: (event: { data: unknown }) => void): void
      removeEventListener?(type: "message", listener: (event: { data: unknown }) => void): void
    }
  }
}

export type DetectableHost = WebKitHost & WebView2Host

export class WebKitTransport implements BridgeTransport {
  readonly kind = "webkit" as const
  private readonly host: WebKitHost

  constructor(host: WebKitHost = globalThis as unknown as WebKitHost) {
    this.host = host
  }

  private handler(): PostMessageHandler | undefined {
    return this.host.webkit?.messageHandlers?.quillore
  }

  isAvailable(): boolean {
    return typeof this.handler()?.postMessage === "function"
  }

  post(request: BridgeRequest): void {
    const handler = this.handler()
    if (!handler) throw new Error("quillore bridge is not available")
    handler.postMessage(request)
  }
}

export class WebView2Transport implements BridgeTransport {
  readonly kind = "webview2" as const
  private readonly host: WebView2Host

  constructor(host: WebView2Host = globalThis as unknown as WebView2Host) {
    this.host = host
  }

  private webview() {
    return this.host.chrome?.webview
  }

  isAvailable(): boolean {
    return typeof this.webview()?.postMessage === "function"
  }

  post(request: BridgeRequest): void {
    const webview = this.webview()
    if (!webview) throw new Error("quillore bridge is not available")
    webview.postMessage(request)
  }

  onMessage(listener: BridgeInboundListener): () => void {
    const webview = this.webview()
    if (!webview?.addEventListener) return () => {}
    const handler = (event: { data: unknown }) => listener(event.data)
    webview.addEventListener("message", handler)
    return () => webview.removeEventListener?.("message", handler)
  }
}

/** In-memory transport for unit tests and protocol simulators. */
export class MockTransport implements BridgeTransport {
  readonly kind = "mock" as const
  readonly requests: BridgeRequest[] = []
  private listeners = new Set<BridgeInboundListener>()
  private available: boolean
  /** Optional handler invoked for every posted request. */
  onRequest: ((request: BridgeRequest, transport: MockTransport) => void) | null = null

  constructor(options: { available?: boolean } = {}) {
    this.available = options.available ?? true
  }

  isAvailable(): boolean {
    return this.available
  }

  setAvailable(available: boolean): void {
    this.available = available
  }

  post(request: BridgeRequest): void {
    if (!this.available) throw new Error("quillore bridge is not available")
    this.requests.push(request)
    this.onRequest?.(request, this)
  }

  onMessage(listener: BridgeInboundListener): () => void {
    this.listeners.add(listener)
    return () => {
      this.listeners.delete(listener)
    }
  }

  /** Deliver a raw inbound message to subscribers. */
  deliver(message: unknown): void {
    for (const listener of [...this.listeners]) listener(message)
  }

  respond(id: string, result?: unknown): void {
    this.deliver({ kind: "reply", response: { id, ok: true, result } } satisfies BridgeInboundMessage)
  }

  fail(id: string, error: BridgeResponse["error"]): void {
    this.deliver({ kind: "reply", response: { id, ok: false, error } } satisfies BridgeInboundMessage)
  }

  emit(event: { type?: string } | string, payload?: unknown): void {
    this.deliver({ kind: "event", event, payload } satisfies BridgeInboundMessage)
  }
}

/** Transport used when no host bridge exists (plain browser, dev server). */
export class UnavailableTransport implements BridgeTransport {
  readonly kind = "none" as const

  isAvailable(): boolean {
    return false
  }

  post(): void {
    throw new Error("quillore bridge is not available")
  }
}

/** Picks the host transport: WKWebView first, then WebView2, else unavailable. */
export function detectBridgeTransport(
  host: DetectableHost = globalThis as unknown as DetectableHost,
): BridgeTransport {
  const webkit = new WebKitTransport(host)
  if (webkit.isAvailable()) return webkit
  const webview2 = new WebView2Transport(host)
  if (webview2.isAvailable()) return webview2
  return new UnavailableTransport()
}

let activeTransport: BridgeTransport | null = null
const transportListeners = new Set<(transport: BridgeTransport) => void>()

export function getBridgeTransport(): BridgeTransport {
  if (!activeTransport) activeTransport = detectBridgeTransport()
  return activeTransport
}

/** Overrides the active transport. Pass null to fall back to auto-detection. */
export function setBridgeTransport(transport: BridgeTransport | null): void {
  activeTransport = transport
  const current = getBridgeTransport()
  for (const listener of [...transportListeners]) listener(current)
}

/** Notified whenever the active transport is replaced. */
export function onBridgeTransportChange(listener: (transport: BridgeTransport) => void): () => void {
  transportListeners.add(listener)
  return () => {
    transportListeners.delete(listener)
  }
}

function parseInbound(message: unknown): unknown {
  if (typeof message !== "string") return message
  try {
    return JSON.parse(message)
  } catch {
    return null
  }
}

/**
 * Normalizes an inbound host message into a reply or event.
 * Accepts { kind: "reply", response }, { kind: "event", event, payload },
 * or a bare { id, ok, ... } response. Returns null for anything else.
 */
export function normalizeInboundMessage(raw: unknown): BridgeInboundMessage | null {
  const message = parseInbound(raw)
  if (!message || typeof message !== "object") return null
  const record = message as Record<string, unknown>
  if (record.kind === "reply") {
    const response = record.response
    if (response && typeof response === "object") {
      return { kind: "reply", response: response as BridgeResponse }
    }
    if (typeof record.id === "string" && typeof record.ok === "boolean") {
      return { kind: "reply", response: record as unknown as BridgeResponse }
    }
    return null
  }
  if (record.kind === "event") {
    const event = record.event
    if (typeof event === "string" || (event && typeof event === "object")) {
      return { kind: "event", event: event as { type?: string } | string, payload: record.payload }
    }
    return null
  }
  if (typeof record.id === "string" && typeof record.ok === "boolean") {
    return { kind: "reply", response: record as unknown as BridgeResponse }
  }
  return null
}
