import assert from "node:assert/strict"
import test from "node:test"

// Minimal browser globals so bridge.ts and i18n.ts can load under node.
const g = globalThis as Record<string, unknown>
g.window = globalThis
if (typeof g.localStorage === "undefined") {
  const store = new Map<string, string>()
  g.localStorage = {
    getItem: (k: string) => store.get(k) ?? null,
    setItem: (k: string, v: string) => void store.set(k, v),
  }
}
const rootDataset: Record<string, string> = {}
g.document = { documentElement: { dataset: rootDataset, lang: "" } }

const { bridgeAvailable, callBridge, vaultRevision } = await import("../src/bridge.ts")
const { MockTransport, setBridgeTransport } = await import("../src/lib/transport.ts")

test("bridge is unavailable without a host transport", () => {
  setBridgeTransport(null)
  assert.equal(bridgeAvailable(), false)
  return assert.rejects(callBridge("ping"), /quillore bridge is not available/)
})

test("MockTransport round trip resolves, rejects, and dispatches events", async () => {
  const mock = new MockTransport()
  setBridgeTransport(mock)
  assert.equal(bridgeAvailable(), true)

  mock.onRequest = (request, transport) => {
    if (request.method === "ping") transport.respond(request.id, "pong")
    else transport.fail(request.id, { message: "nope", category: "missing" })
  }

  const result = await callBridge("ping", { a: 1 })
  assert.equal(result, "pong")
  assert.equal(mock.requests.length, 1)
  assert.deepEqual(mock.requests[0].method, "ping")
  assert.deepEqual(mock.requests[0].params, { a: 1 })
  assert.equal(typeof mock.requests[0].id, "string")
  assert.equal("params" in mock.requests[0], true)

  await assert.rejects(callBridge("version"), (error: Error & { category?: string }) => {
    assert.equal(error.message, "nope")
    assert.equal(error.category, "missing")
    return true
  })

  const before = vaultRevision.value
  mock.emit({ type: "vaultDidChange" })
  assert.equal(vaultRevision.value, before + 1)

  mock.emit("window.state", { nativeVibrancy: true, fullscreen: false })
  assert.equal(rootDataset.nativeVibrancy, "true")
  assert.equal(rootDataset.fullscreen, "false")

  // Bare response envelope from a host also resolves.
  mock.onRequest = (request, transport) => transport.deliver({ id: request.id, ok: true, result: 42 })
  assert.equal(await callBridge("ping"), 42)

  // Requests omit params when none are given, matching the macOS wire shape.
  mock.onRequest = (request, transport) => transport.respond(request.id, null)
  await callBridge("ping")
  assert.equal("params" in mock.requests[mock.requests.length - 1], false)

  setBridgeTransport(null)
})

test("switching away from a transport detaches its inbound listener", async () => {
  const first = new MockTransport()
  setBridgeTransport(first)
  const second = new MockTransport()
  setBridgeTransport(second)
  const before = vaultRevision.value
  first.emit({ type: "vaultDidChange" })
  assert.equal(vaultRevision.value, before)
  second.emit({ type: "vaultDidChange" })
  assert.equal(vaultRevision.value, before + 1)
  setBridgeTransport(null)
})
