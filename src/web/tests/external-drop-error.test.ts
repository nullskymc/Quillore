import assert from "node:assert/strict"
import test from "node:test"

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
const { dismissEditToast, editToast, showEditToast } = await import("../src/edit-state.ts")
const { languagePref, t } = await import("../src/i18n.ts")

test("window.quillore.__event dispatches window.externalDropError to registered listener", () => {
  const received: unknown[] = []
  bridge.setExternalDropErrorListener((payload) => {
    received.push(payload)
  })

  try {
    const payload = { message: "Failed to import corrupt.pdf" }
    window.quillore.__event("window.externalDropError", payload)
    assert.deepEqual(received, [payload])
  } finally {
    bridge.setExternalDropErrorListener(() => {})
  }
})

test("WebView2 inbound window.externalDropError event delivers payload to listener", () => {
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

  const received: unknown[] = []
  bridge.setExternalDropErrorListener((payload) => {
    received.push(payload)
  })
  bridge.setBridgeTransport(wvTransport)
  try {
    const payload = { message: "Could not read dropped file" }
    for (const listener of listeners) {
      listener({ data: JSON.stringify({ kind: "event", event: "window.externalDropError", payload }) })
    }
    assert.deepEqual(received, [payload])
  } finally {
    bridge.setBridgeTransport(null)
    bridge.setExternalDropErrorListener(() => {})
  }
})

test("extractExternalDropErrorMessage handles macOS/Windows payloads and surfaces via showEditToast", () => {
  languagePref.value = "en"
  dismissEditToast()

  assert.equal(
    bridge.extractExternalDropErrorMessage({ message: "  Unable to attach file.txt  " }),
    "Unable to attach file.txt",
  )
  assert.equal(bridge.extractExternalDropErrorMessage("Direct error string"), "Direct error string")
  assert.equal(bridge.extractExternalDropErrorMessage({ message: "   " }), t("operationFailed"))
  assert.equal(bridge.extractExternalDropErrorMessage(null), t("operationFailed"))

  bridge.setExternalDropErrorListener((payload) => {
    showEditToast(bridge.extractExternalDropErrorMessage(payload))
  })
  try {
    window.quillore.__event("window.externalDropError", { message: "File not found: paper.pdf" })
    assert.equal(editToast.value?.message, "File not found: paper.pdf")
  } finally {
    bridge.setExternalDropErrorListener(() => {})
    dismissEditToast()
  }
})
