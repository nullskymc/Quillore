import assert from "node:assert/strict"
import test from "node:test"
import type { BridgeRequest } from "../src/types.ts"

if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
}
if (typeof (globalThis as Record<string, unknown>).window === "undefined") {
  ;(globalThis as Record<string, unknown>).window = {
    location: { search: "" },
    addEventListener: () => {},
    removeEventListener: () => {},
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    confirm: () => true,
  }
}
if (typeof (globalThis as Record<string, unknown>).localStorage === "undefined") {
  const store = new Map<string, string>()
  ;(globalThis as Record<string, unknown>).localStorage = {
    getItem: (k: string) => store.get(k) ?? null,
    setItem: (k: string, v: string) => store.set(k, String(v)),
    removeItem: (k: string) => store.delete(k),
    clear: () => store.clear(),
  }
}

const { MockTransport, setBridgeTransport } = await import("../src/lib/transport.ts")
const { annotations, createAnnotation, loadAnnotations } = await import("../src/annotations-state.ts")
const { collectionsSignal, itemsSignal, libraryError, libraryPhase, vaultName } = await import("../src/library-data.ts")
const { applyLibraryDelta, refreshLibrary } = await import("../src/load-library.ts")

function makeRawItem(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    key: "ITEM0001",
    title: "Paper One",
    authors: ["Ada Lovelace"],
    year: 2025,
    venue: "NeurIPS",
    kind: "conferencePaper",
    doi: null,
    arxiv: null,
    abstract: "Abstract text",
    tags: [],
    collectionKeys: [],
    attachments: [],
    notes: [],
    recent: false,
    starred: false,
    readStatus: "inbox",
    trashedAt: null,
    ...overrides,
  }
}

function makeRawAnnotation(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    key: "ANN00001",
    type: "highlight",
    color: "#ffd400",
    pageIndex: 0,
    rects: [[0.1, 0.2, 0.3, 0.25]],
    text: "Sample highlight",
    comment: "",
    pageLabel: "1",
    syncState: "synced",
    updatedAt: 1700000000000,
    sortIndex: "00000|000000|00000",
    ...overrides,
  }
}

function setupDeferredBridge() {
  const pending: BridgeRequest[] = []
  const transport = new MockTransport()
  transport.onRequest = (req) => {
    pending.push(req)
  }
  setBridgeTransport(transport)
  return {
    pending,
    transport,
    cleanup() {
      setBridgeTransport(null)
    },
  }
}

test("loadAnnotations ignores out-of-order responses from earlier attachments", async () => {
  const mock = setupDeferredBridge()
  try {
    annotations.value = []

    const loadA = loadAnnotations("ATT_A")
    const loadB = loadAnnotations("ATT_B")

    assert.equal(mock.pending.length, 2)
    const [reqA, reqB] = mock.pending

    // Resolve B first, then resolve stale A afterwards.
    mock.transport.respond(reqB.id, [makeRawAnnotation({ key: "ANN_B", text: "From PDF B" })])
    await loadB
    assert.deepEqual(
      annotations.value.map((a) => a.key),
      ["ANN_B"],
    )

    mock.transport.respond(reqA.id, [makeRawAnnotation({ key: "ANN_A", text: "From PDF A" })])
    await loadA
    assert.deepEqual(
      annotations.value.map((a) => a.key),
      ["ANN_B"],
      "Stale annotations.list response for ATT_A must not overwrite ATT_B",
    )
  } finally {
    mock.cleanup()
  }
})

test("loadAnnotations with empty key clears annotations and invalidates in-flight loads", async () => {
  const mock = setupDeferredBridge()
  try {
    const loadA = loadAnnotations("ATT_A")
    assert.equal(mock.pending.length, 1)
    const [reqA] = mock.pending

    await loadAnnotations("")
    assert.deepEqual(annotations.value, [])

    mock.transport.respond(reqA.id, [makeRawAnnotation({ key: "ANN_A" })])
    await loadA
    assert.deepEqual(annotations.value, [])
  } finally {
    mock.cleanup()
  }
})

test("createAnnotation returns null when payload cannot be normalized and does not pollute switched attachment", async () => {
  const mock = setupDeferredBridge()
  try {
    // Load ATT_A first so active key is ATT_A.
    const loadA = loadAnnotations("ATT_A")
    mock.transport.respond(mock.pending[0].id, [])
    await loadA

    // Start creating an annotation on ATT_A, then switch to ATT_B before it resolves.
    const createPromise = createAnnotation({
      attachmentKey: "ATT_A",
      parentItemKey: "ITEM0001",
      color: "#ffd400",
      pageIndex: 0,
      text: "Stale highlight",
      rects: [[0.1, 0.2, 0.3, 0.25]],
    })
    const createReq = mock.pending[1]

    const loadB = loadAnnotations("ATT_B")
    mock.transport.respond(mock.pending[2].id, [makeRawAnnotation({ key: "ANN_B" })])
    await loadB

    mock.transport.respond(createReq.id, makeRawAnnotation({ key: "ANN_A_NEW" }))
    const created = await createPromise
    assert.equal(created?.key, "ANN_A_NEW")
    assert.deepEqual(
      annotations.value.map((a) => a.key),
      ["ANN_B"],
      "Highlight created for ATT_A must not be appended to ATT_B",
    )

    // Creating with an un-normalizable response returns null.
    const nullCreatePromise = createAnnotation({
      attachmentKey: "ATT_B",
      parentItemKey: "ITEM0001",
      color: "#ffd400",
      pageIndex: 0,
      text: "Bad highlight",
      rects: [[0.1, 0.2, 0.3, 0.25]],
    })
    const nullCreateReq = mock.pending[3]
    mock.transport.respond(nullCreateReq.id, { invalid: true })
    // Fallback loadAnnotations("ATT_B") will be triggered; resolve it.
    await Promise.resolve()
    await Promise.resolve()
    const reloadReq = mock.pending[4]
    assert.equal(reloadReq?.method, "annotations.list")
    mock.transport.respond(reloadReq.id, [makeRawAnnotation({ key: "ANN_B" })])
    const nullResult = await nullCreatePromise
    assert.equal(nullResult, null)
  } finally {
    mock.cleanup()
  }
})

test("refreshLibrary ignores out-of-order older snapshots", async () => {
  const mock = setupDeferredBridge()
  try {
    const req1Promise = refreshLibrary()
    const req2Promise = refreshLibrary()
    assert.equal(mock.pending.length, 2)
    const [req1, req2] = mock.pending

    // Newer snapshot resolves first.
    mock.transport.respond(req2.id, {
      vaultRoot: "/vaults/NewVault",
      collections: [{ key: "COL2", name: "New", parentKey: null }],
      items: [makeRawItem({ key: "ITEM_NEW", title: "Newer Paper" })],
    })
    await req2Promise
    assert.equal(itemsSignal.value[0]?.key, "ITEM_NEW")
    assert.equal(vaultName.value, "NewVault")
    assert.equal(libraryPhase.value, "ready")

    // Older snapshot resolves later and must be ignored.
    mock.transport.respond(req1.id, {
      vaultRoot: "/vaults/OldVault",
      collections: [{ key: "COL1", name: "Old", parentKey: null }],
      items: [makeRawItem({ key: "ITEM_OLD", title: "Older Paper" })],
    })
    await req1Promise
    assert.equal(itemsSignal.value[0]?.key, "ITEM_NEW")
    assert.equal(vaultName.value, "NewVault")
    assert.equal(collectionsSignal.value[0]?.key, "COL2")
  } finally {
    mock.cleanup()
  }
})

test("refreshLibrary snapshots superseded by applyLibraryDelta are ignored", async () => {
  const mock = setupDeferredBridge()
  try {
    itemsSignal.value = [
      {
        key: "ITEM0001",
        title: "Original Title",
        authors: ["Ada Lovelace"],
        year: 2025,
        venue: "NeurIPS",
        kind: "conferencePaper",
        doi: null,
        arxiv: null,
        abstract: "",
        tags: [],
        collectionKeys: [],
        attachments: [],
        notes: [],
        recent: false,
        starred: false,
        readStatus: "inbox",
        trashedAt: null,
      },
    ]
    libraryPhase.value = "ready"
    libraryError.value = null

    const staleRefresh = refreshLibrary()
    assert.equal(mock.pending.length, 1)
    const [req] = mock.pending

    // Local mutation applies a delta while snapshot is in flight.
    const applied = applyLibraryDelta({
      upsertItems: [makeRawItem({ key: "ITEM0001", title: "Upgraded Title" })],
    })
    assert.equal(applied, true)
    assert.equal(itemsSignal.value[0]?.title, "Upgraded Title")

    // In-flight snapshot resolves later with stale title -> must be ignored.
    mock.transport.respond(req.id, {
      vaultRoot: "/vaults/MyVault",
      collections: [],
      items: [makeRawItem({ key: "ITEM0001", title: "Stale Snapshot Title" })],
    })
    await staleRefresh
    assert.equal(itemsSignal.value[0]?.title, "Upgraded Title")
  } finally {
    mock.cleanup()
  }
})

test("non-vault BridgeCallError sets libraryPhase to error and preserves loaded items, while vault error sets unconfigured", async () => {
  const mock = setupDeferredBridge()
  try {
    // 1. Load a valid library snapshot first.
    const initial = refreshLibrary()
    mock.transport.respond(mock.pending[0].id, {
      vaultRoot: "/vaults/Research",
      collections: [{ key: "COL1", name: "ML", parentKey: null }],
      items: [makeRawItem({ key: "ITEM0001", title: "Loaded Paper" })],
    })
    await initial
    assert.equal(libraryPhase.value, "ready")
    assert.equal(libraryError.value, null)
    assert.equal(itemsSignal.value.length, 1)
    assert.equal(collectionsSignal.value.length, 1)
    assert.equal(vaultName.value, "Research")

    // 2. Background refresh fails with a transient non-vault BridgeCallError (e.g. timeout).
    const transientFail = refreshLibrary()
    mock.transport.fail(mock.pending[1].id, { message: "Request timed out", category: "timeout" })
    await transientFail
    assert.equal(libraryPhase.value, "error")
    assert.equal(libraryError.value, "Request timed out")
    assert.equal(itemsSignal.value.length, 1, "Loaded items must remain intact on transient error")
    assert.equal(collectionsSignal.value.length, 1, "Loaded collections must remain intact on transient error")
    assert.equal(vaultName.value, "Research")

    // 3. Subsequent successful refresh clears libraryError and restores ready.
    const recovery = refreshLibrary()
    mock.transport.respond(mock.pending[2].id, {
      vaultRoot: "/vaults/Research",
      collections: [{ key: "COL1", name: "ML", parentKey: null }],
      items: [makeRawItem({ key: "ITEM0001", title: "Loaded Paper" })],
    })
    await recovery
    assert.equal(libraryPhase.value, "ready")
    assert.equal(libraryError.value, null)

    // 4. Vault category error clears state and transitions to unconfigured.
    const vaultFail = refreshLibrary()
    mock.transport.fail(mock.pending[3].id, { message: "Vault not configured", category: "vault" })
    await vaultFail
    assert.equal(libraryPhase.value, "unconfigured")
    assert.equal(libraryError.value, null)
    assert.deepEqual(itemsSignal.value, [])
    assert.deepEqual(collectionsSignal.value, [])
    assert.equal(vaultName.value, "")
  } finally {
    mock.cleanup()
  }
})
