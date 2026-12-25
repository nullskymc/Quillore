import assert from "node:assert/strict"
import test from "node:test"

// Set up minimal browser globals before dynamically importing bridge.ts / state.ts.
const storage = new Map<string, string>()
;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
;(globalThis as Record<string, unknown>).localStorage = {
  getItem: (k: string) => storage.get(k) ?? null,
  setItem: (k: string, v: string) => {
    storage.set(k, String(v))
  },
  removeItem: (k: string) => {
    storage.delete(k)
  },
  clear: () => storage.clear(),
}
;(globalThis as Record<string, unknown>).document = {
  documentElement: { lang: "en", style: {}, dataset: {} },
}
;(globalThis as Record<string, unknown>).window = {
  setTimeout: globalThis.setTimeout.bind(globalThis),
  clearTimeout: globalThis.clearTimeout.bind(globalThis),
  confirm: () => true,
  location: { search: "", href: "https://quillore.local/index.html" },
}

const bridge = await import("../src/bridge.ts")
const { WebView2Transport } = await import("../src/lib/transport.ts")
const libraryData = await import("../src/library-data.ts")
const state = await import("../src/state.ts")

test("buffers early app.deepLink events before setDeepLinkListener and flushes in FIFO order", () => {
  bridge.setDeepLinkListener(null)

  const first = { action: "search", query: "transformers" }
  const second = { action: "open", itemKey: "ITEM0001", page: 4 }

  window.quillore.__event("app.deepLink", first)
  window.quillore.__event("app.deepLink", second)

  const received: unknown[] = []
  bridge.setDeepLinkListener((payload) => {
    received.push(payload)
  })

  assert.deepEqual(received, [first, second])

  // Subsequent events deliver immediately without replaying flushed items.
  const third = { action: "search", query: "attention" }
  window.quillore.__event("app.deepLink", third)
  assert.deepEqual(received, [first, second, third])

  // Re-attaching a listener does not replay already-flushed payloads.
  const secondListenerReceived: unknown[] = []
  bridge.setDeepLinkListener((payload) => {
    secondListenerReceived.push(payload)
  })
  assert.deepEqual(secondListenerReceived, [])
})

test("buffers early WebView2 inbound app.deepLink events arriving before Preact mount", () => {
  bridge.setDeepLinkListener(null)

  const listeners = new Set<(event: { data: unknown }) => void>()
  const wvTransport = new WebView2Transport({
    chrome: {
      webview: {
        postMessage: () => {},
        addEventListener: (_type, listener) => listeners.add(listener),
        removeEventListener: (_type, listener) => listeners.delete(listener),
      },
    },
  })

  bridge.setBridgeTransport(wvTransport)
  try {
    const payload = { action: "search", query: "cold start query", mode: "hybrid" }
    for (const listener of listeners) {
      listener({ data: JSON.stringify({ kind: "event", event: "app.deepLink", payload }) })
    }

    const received: unknown[] = []
    bridge.setDeepLinkListener((p) => received.push(p))
    assert.deepEqual(received, [payload])
  } finally {
    bridge.setBridgeTransport(null)
  }
})

test("enforces bounded FIFO capacity for early app.deepLink events", () => {
  bridge.setDeepLinkListener(null)

  for (let i = 0; i < 40; i++) {
    window.quillore.__event("app.deepLink", { action: "search", query: `q-${i}` })
  }

  const received: Array<{ query: string }> = []
  bridge.setDeepLinkListener((payload) => {
    received.push(payload as { query: string })
  })

  assert.equal(received.length, 32)
  assert.equal(received[0].query, "q-8")
  assert.equal(received[received.length - 1].query, "q-39")
})

test("flushed early deep link preserves queuedDeepLink deferral while libraryPhase is loading", () => {
  bridge.setDeepLinkListener(null)
  state.standaloneMode.value = false
  libraryData.libraryPhase.value = "loading"
  state.deskFilterText.value = ""
  state.searchMode.value = "hybrid"

  window.quillore.__event("app.deepLink", {
    action: "search",
    query: "deferred cold start",
    mode: "semantic",
  })

  bridge.setDeepLinkListener((payload) => {
    const parsed = state.parseDeepLinkPayload(payload)
    if (parsed) state.applyDeepLink(parsed)
  })

  // Still loading, so applyDeepLink defers to queuedDeepLink without mutating deskFilterText yet.
  assert.equal(state.deskFilterText.value, "")

  // Once the library finishes loading, flushPendingDeepLink applies the deferred link.
  libraryData.libraryPhase.value = "ready"
  state.flushPendingDeepLink()

  assert.equal(state.deskFilterText.value, "deferred cold start")
  assert.equal(state.searchMode.value, "semantic")
})
