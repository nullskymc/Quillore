import assert from "node:assert/strict"
import test from "node:test"
import {
  MockTransport,
  WebKitTransport,
  WebView2Transport,
  detectBridgeTransport,
  getBridgeTransport,
  normalizeInboundMessage,
  setBridgeTransport,
} from "../src/lib/transport.ts"
import { citeUrl, figureUrl, getAssetBase, isCiteUrl, isOpenItemUrl, openItemUrl, setAssetBase, citeKeyFromUrl } from "../src/lib/assetUrl.ts"
import { detectPlatform, formatShortcut, formatShortcutKeys, initPlatformAttributes } from "../src/lib/platform.ts"

const webkitHost = () => {
  const posted: unknown[] = []
  return { posted, host: { webkit: { messageHandlers: { quillore: { postMessage: (m: unknown) => posted.push(m) } } } } }
}

const webview2Host = () => {
  const posted: unknown[] = []
  const listeners = new Set<(event: { data: unknown }) => void>()
  const webview = {
    postMessage: (m: unknown) => posted.push(m),
    addEventListener: (_type: "message", l: (event: { data: unknown }) => void) => listeners.add(l),
    removeEventListener: (_type: "message", l: (event: { data: unknown }) => void) => listeners.delete(l),
  }
  return { posted, listeners, host: { chrome: { webview } } }
}

test("detectBridgeTransport prefers WKWebView, then WebView2, then unavailable", () => {
  const wk = webkitHost()
  const wv = webview2Host()
  assert.equal(detectBridgeTransport(wk.host).kind, "webkit")
  assert.equal(detectBridgeTransport(wv.host).kind, "webview2")
  assert.equal(detectBridgeTransport({ ...wk.host, ...wv.host }).kind, "webkit")
  assert.equal(detectBridgeTransport({}).kind, "none")
  assert.equal(detectBridgeTransport({ webkit: { messageHandlers: {} } }).kind, "none")
  assert.equal(detectBridgeTransport({}).isAvailable(), false)
})

test("WebKitTransport posts the request object unchanged", () => {
  const wk = webkitHost()
  const transport = new WebKitTransport(wk.host)
  const request = { id: "r1", method: "ping" as const }
  transport.post(request)
  assert.equal(wk.posted.length, 1)
  assert.equal(wk.posted[0], request)
  assert.equal(transport.onMessage, undefined)
})

test("WebView2Transport posts requests and forwards inbound messages", () => {
  const wv = webview2Host()
  const transport = new WebView2Transport(wv.host)
  transport.post({ id: "r2", method: "version" })
  assert.deepEqual(wv.posted, [{ id: "r2", method: "version" }])
  const received: unknown[] = []
  const off = transport.onMessage((m) => received.push(m))
  for (const l of wv.listeners) l({ data: { id: "r2", ok: true, result: "0.7.0" } })
  off()
  for (const l of wv.listeners) l({ data: "ignored" })
  assert.deepEqual(received, [{ id: "r2", ok: true, result: "0.7.0" }])
})

test("setBridgeTransport and getBridgeTransport override and reset detection", () => {
  const mock = new MockTransport()
  setBridgeTransport(mock)
  assert.equal(getBridgeTransport(), mock)
  setBridgeTransport(null)
  assert.equal(getBridgeTransport().kind, "none")
})

test("normalizeInboundMessage accepts envelopes, bare responses, and JSON strings", () => {
  assert.deepEqual(normalizeInboundMessage({ kind: "reply", response: { id: "a", ok: true } }), {
    kind: "reply",
    response: { id: "a", ok: true },
  })
  assert.deepEqual(normalizeInboundMessage({ id: "b", ok: false, error: "x" }), {
    kind: "reply",
    response: { id: "b", ok: false, error: "x" },
  })
  assert.deepEqual(normalizeInboundMessage('{"kind":"event","event":"sync.status","payload":{"n":1}}'), {
    kind: "event",
    event: "sync.status",
    payload: { n: 1 },
  })
  assert.equal(normalizeInboundMessage("not json"), null)
  assert.equal(normalizeInboundMessage({ kind: "reply" }), null)
  assert.equal(normalizeInboundMessage(null), null)
})

test("asset URLs default to canonical quillore:// strings and allow an origin override", () => {
  setAssetBase(null)
  assert.equal(getAssetBase(), "quillore://")
  assert.equal(figureUrl("ABCD1234"), "quillore://figure/ABCD1234")
  assert.equal(citeUrl("Wang 2021"), "quillore://cite/Wang%202021")
  assert.equal(openItemUrl({ item: "K1" }), "quillore://open?item=K1")
  assert.equal(openItemUrl({ item: "K1", page: "3", annotation: "A1" }), "quillore://open?item=K1&page=3&annotation=A1")
  assert.equal(openItemUrl({ item: "K1", page: 3 }), "quillore://open?item=K1&page=3")
  assert.equal(isOpenItemUrl("quillore://open?item=K1"), true)
  assert.equal(isCiteUrl("quillore://cite/x"), true)
  assert.equal(citeKeyFromUrl("quillore://cite/Wang%202021"), "Wang 2021")

  setAssetBase("https://quillore.local/")
  assert.equal(getAssetBase(), "https://quillore.local")
  assert.equal(figureUrl("ABCD1234"), "https://quillore.local/figure/ABCD1234")
  // Stored note links stay canonical.
  assert.equal(openItemUrl({ item: "K1" }), "quillore://open?item=K1")
  setAssetBase(null)
  assert.equal(figureUrl("ABCD1234"), "quillore://figure/ABCD1234")
})

function fakeRoot(initial: Record<string, string> = {}) {
  return { dataset: { ...initial } } as unknown as HTMLElement
}

test("detectPlatform maps host hints", () => {
  assert.equal(detectPlatform({ platform: "MacIntel" }), "macos")
  assert.equal(detectPlatform({ userAgentDataPlatform: "Windows" }), "windows")
  assert.equal(detectPlatform({ platform: "Win32" }), "windows")
  assert.equal(detectPlatform({ platform: "Linux x86_64" }), "linux")
  assert.equal(detectPlatform({ userAgent: "Mozilla/5.0 (X11; Linux x86_64)" }), "linux")
  assert.equal(detectPlatform({}), "macos")
})

test("initPlatformAttributes sets data-platform and preserves existing attributes", () => {
  const mac = fakeRoot()
  assert.equal(initPlatformAttributes(mac, { platform: "MacIntel" }), "macos")
  assert.equal(mac.dataset.platform, "macos")
  assert.equal(mac.dataset.nativeVibrancy, undefined)

  const win = fakeRoot()
  initPlatformAttributes(win, { platform: "Win32" })
  assert.equal(win.dataset.platform, "windows")
  assert.equal(win.dataset.nativeVibrancy, "false")

  const preset = fakeRoot({ platform: "linux", nativeVibrancy: "true" })
  initPlatformAttributes(preset, { platform: "Win32" })
  assert.equal(preset.dataset.platform, "linux")
  assert.equal(preset.dataset.nativeVibrancy, "true")
})

test("formatShortcut and formatShortcutKeys map modifiers across macOS, Windows, and Linux", () => {
  assert.equal(formatShortcut(["mod", "K"], "macos"), "⌘K")
  assert.equal(formatShortcut(["mod", "K"], "windows"), "Ctrl+K")
  assert.equal(formatShortcut(["mod", "K"], "linux"), "Ctrl+K")

  assert.equal(formatShortcut(["primary", "shift", "A"], "macos"), "⌘⇧A")
  assert.equal(formatShortcut(["primary", "shift", "A"], "windows"), "Ctrl+Shift+A")
  assert.equal(formatShortcut(["primary", "shift", "A"], "linux"), "Ctrl+Shift+A")

  assert.equal(formatShortcut(["option"], "macos"), "⌥")
  assert.equal(formatShortcut(["option"], "windows"), "Alt")
  assert.equal(formatShortcut(["alt"], "linux"), "Alt")

  assert.equal(formatShortcut(["shift", "enter"], "macos"), "⇧↩")
  assert.equal(formatShortcut(["shift", "enter"], "windows"), "Shift+Enter")
  assert.equal(formatShortcut(["shift", "enter"], "linux"), "Shift+Enter")

  assert.deepEqual(formatShortcutKeys(["mod", "shift", "[ ]"], "macos"), ["⌘", "⇧", "[ ]"])
  assert.deepEqual(formatShortcutKeys(["mod", "shift", "[ ]"], "windows"), ["Ctrl", "Shift", "[ ]"])
  assert.deepEqual(formatShortcutKeys(["mod", "shift", "[ ]"], "linux"), ["Ctrl", "Shift", "[ ]"])
  assert.deepEqual(formatShortcutKeys(["↑", "↓"], "windows"), ["↑", "↓"])
})
