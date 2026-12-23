import assert from "node:assert/strict"
import test from "node:test"
import type { LibraryItem } from "../src/types.ts"

if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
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
if (typeof (globalThis as Record<string, unknown>).window === "undefined") {
  ;(globalThis as Record<string, unknown>).window = {
    location: { search: "", pathname: "/" },
    localStorage: globalThis.localStorage,
    addEventListener: () => {},
    removeEventListener: () => {},
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    confirm: () => true,
    open: () => null,
  }
}

const { MockTransport, setBridgeTransport } = await import("../src/lib/transport.ts")
const { collectionsSignal, itemsSignal, libraryPhase } = await import("../src/library-data.ts")
const { applyLibraryDelta, refreshLibrary } = await import("../src/load-library.ts")
const {
  applyDeepLink,
  clearDeskSelection,
  deskFilterText,
  deskOrderedKeys,
  pruneDeskSelection,
  rangeSelectDesk,
  selectedCollectionKey,
  selectedItemKeys,
  selectedTags,
  setSingleDeskSelection,
  toggleDeskSelection,
  visibleSelectedItemKeys,
} = await import("../src/state.ts")
const { BatchActionBar } = await import("../src/components/BatchActionBar.tsx")

function makeItem(key: string, overrides: Partial<LibraryItem> = {}): LibraryItem {
  return {
    key,
    title: `Paper ${key}`,
    authors: ["Ada Lovelace"],
    year: 2025,
    venue: "NeurIPS",
    kind: "conferencePaper",
    doi: null,
    arxiv: null,
    abstract: "Abstract text",
    tags: ["ml"],
    collectionKeys: ["COL00001"],
    attachments: [],
    notes: [],
    recent: false,
    starred: false,
    readStatus: "inbox",
    trashedAt: null,
    ...overrides,
  }
}

function makeRawItem(key: string, overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    key,
    title: `Paper ${key}`,
    authors: ["Ada Lovelace"],
    year: 2025,
    venue: "NeurIPS",
    kind: "conferencePaper",
    doi: null,
    arxiv: null,
    abstract: "Abstract text",
    tags: ["ml"],
    collectionKeys: ["COL00001"],
    attachments: [],
    notes: [],
    recent: false,
    starred: false,
    readStatus: "inbox",
    trashedAt: null,
    ...overrides,
  }
}

function resetDeskState(items: LibraryItem[]): void {
  libraryPhase.value = "ready"
  collectionsSignal.value = [{ key: "COL00001", name: "Reading", parentKey: null }]
  itemsSignal.value = items
  selectedCollectionKey.value = "all"
  selectedTags.value = []
  deskFilterText.value = ""
  deskOrderedKeys.value = items.map((item) => item.key)
  clearDeskSelection()
}

test("visibleSelectedItemKeys intersects selectedItemKeys with deskOrderedKeys and itemsSignal", () => {
  resetDeskState([makeItem("A"), makeItem("B"), makeItem("C")])
  selectedItemKeys.value = ["A", "B", "C", "MISSING"]
  assert.deepEqual(visibleSelectedItemKeys.value, ["A", "B", "C"])

  // Narrowing deskOrderedKeys hides B and C from visibleSelectedItemKeys.
  deskOrderedKeys.value = ["A"]
  assert.deepEqual(visibleSelectedItemKeys.value, ["A"])

  // Removing A from itemsSignal empties visibleSelectedItemKeys even if deskOrderedKeys is stale.
  itemsSignal.value = [makeItem("B"), makeItem("C")]
  assert.deepEqual(visibleSelectedItemKeys.value, [])
})

test("pruneDeskSelection removes hidden keys and clears range anchor when anchor is pruned", () => {
  resetDeskState([makeItem("A"), makeItem("B"), makeItem("C"), makeItem("D")])

  // Set anchor to A, toggle C so [A, C] selected with anchor C.
  setSingleDeskSelection("A")
  toggleDeskSelection("C")
  assert.deepEqual(selectedItemKeys.value, ["A", "C"])

  // Reordering/grouping (same set of keys) preserves selection and anchor.
  pruneDeskSelection(["D", "C", "B", "A"])
  assert.deepEqual(selectedItemKeys.value, ["A", "C"])

  // Narrowing removes C (the anchor) and D, keeping only A and B.
  pruneDeskSelection(["A", "B"])
  assert.deepEqual(selectedItemKeys.value, ["A"])

  // Because anchor C was cleared, Shift-clicking B selects only B (not a stale range from C).
  rangeSelectDesk("B", ["A", "B", "C", "D"])
  assert.deepEqual(selectedItemKeys.value, ["B"])
})

test("applyDeepLink search clears prior desk selection", () => {
  resetDeskState([makeItem("A"), makeItem("B")])
  selectedItemKeys.value = ["A", "B"]

  applyDeepLink({
    action: "search",
    query: "transformers",
    collection: "COL00001",
    tag: "ml",
  })

  assert.equal(deskFilterText.value, "transformers")
  assert.equal(selectedCollectionKey.value, "COL00001")
  assert.deepEqual(selectedTags.value, ["ml"])
  assert.deepEqual(selectedItemKeys.value, [])
})

test("applyLibraryDelta prunes removed item keys from selectedItemKeys", () => {
  resetDeskState([makeItem("A"), makeItem("B"), makeItem("C")])
  setSingleDeskSelection("A")
  toggleDeskSelection("B")
  assert.deepEqual(selectedItemKeys.value, ["A", "B"])

  const applied = applyLibraryDelta({ removeItemKeys: ["B"] })
  assert.equal(applied, true)
  assert.deepEqual(selectedItemKeys.value, ["A"])
  assert.deepEqual(visibleSelectedItemKeys.value, ["A"])

  // Removing the last selected item empties selection completely.
  applyLibraryDelta({ removeItemKeys: ["A"] })
  assert.deepEqual(selectedItemKeys.value, [])
  assert.deepEqual(visibleSelectedItemKeys.value, [])
})

test("refreshLibrary prunes keys missing from refreshed snapshot", async () => {
  resetDeskState([makeItem("A"), makeItem("B")])
  setSingleDeskSelection("A")
  toggleDeskSelection("B")

  const transport = new MockTransport()
  transport.onRequest = (req) => {
    if (req.method === "library.snapshot") {
      transport.respond(req.id, {
        vaultRoot: "/tmp/vault",
        collections: [{ key: "COL00001", name: "Reading", parentKey: null }],
        items: [makeRawItem("A")],
      })
      return
    }
    transport.fail(req.id, { message: `Unexpected method: ${req.method}` })
  }
  setBridgeTransport(transport)
  try {
    await refreshLibrary()
    assert.deepEqual(selectedItemKeys.value, ["A"])
    assert.deepEqual(itemsSignal.value.map((i) => i.key), ["A"])
  } finally {
    setBridgeTransport(null)
  }
})

test("BatchActionBar returns null when no existing visible items remain and does not enter Trash mode", () => {
  resetDeskState([makeItem("A"), makeItem("B")])
  selectedItemKeys.value = ["A"]

  // With a valid visible item selected, BatchActionBar renders a VNode (non-trash mode).
  const activeBar = BatchActionBar()
  assert.ok(activeBar !== null, "BatchActionBar should render when visible items are selected")

  // If all selected items disappear from itemsSignal, BatchActionBar must return null.
  itemsSignal.value = [makeItem("B")]
  assert.equal(BatchActionBar(), null)

  // If selected items are hidden from deskOrderedKeys, BatchActionBar must return null.
  itemsSignal.value = [makeItem("A"), makeItem("B")]
  deskOrderedKeys.value = ["B"]
  assert.equal(BatchActionBar(), null)

  // If in trash collection with zero resolved items, BatchActionBar must still return null.
  selectedCollectionKey.value = "trash"
  assert.equal(BatchActionBar(), null)
})
