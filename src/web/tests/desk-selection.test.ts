import assert from "node:assert/strict"
import test from "node:test"
import { effect } from "@preact/signals"
import type { VNode } from "preact"
import type { Item } from "../src/types.ts"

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
    localStorage: (globalThis as Record<string, unknown>).localStorage,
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
  extendDeskSelectionRange,
  hasDeskSelection,
  pruneDeskSelection,
  rangeSelectDesk,
  selectedCollectionKey,
  selectedItemKeys,
  selectedTags,
  setSingleDeskSelection,
  standaloneMode,
  toggleDeskSelection,
  visibleSelectedItemKeys,
} = await import("../src/state.ts")
const { BatchActionBar } = await import("../src/components/BatchActionBar.tsx")

function makeItem(key: string, overrides: Partial<Item> = {}): Item {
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
    collectionKeys: ["COL1"],
    attachments: [],
    notes: [],
    recent: false,
    starred: false,
    readStatus: "unread",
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
    collectionKeys: ["COL1"],
    attachments: [],
    notes: [],
    recent: false,
    starred: false,
    readStatus: "unread",
    trashedAt: null,
    ...overrides,
  }
}

function collectText(node: unknown): string {
  if (node == null || typeof node === "boolean") return ""
  if (typeof node === "string" || typeof node === "number") return String(node)
  if (Array.isArray(node)) return node.map(collectText).join(" ")
  if (typeof node === "object" && "props" in node) {
    const vnode = node as VNode<{ children?: unknown }>
    return collectText(vnode.props?.children)
  }
  return ""
}

function resetState(items: Item[], orderedKeys?: string[]): void {
  standaloneMode.value = false
  libraryPhase.value = "ready"
  selectedCollectionKey.value = "all"
  selectedTags.value = []
  deskFilterText.value = ""
  collectionsSignal.value = [{ key: "COL1", name: "Reading", parentKey: null }]
  itemsSignal.value = items
  deskOrderedKeys.value = orderedKeys ?? items.map((i) => i.key)
  clearDeskSelection()
}

test("visibleSelectedItemKeys intersects selectedItemKeys with deskOrderedKeys and itemsSignal", () => {
  resetState([makeItem("A"), makeItem("B"), makeItem("C")], ["A", "C"])
  selectedItemKeys.value = ["A", "B", "C", "MISSING", "A"]

  assert.deepEqual(visibleSelectedItemKeys.value, ["A", "C"])

  // Removing A from itemsSignal immediately removes it from visibleSelectedItemKeys.
  itemsSignal.value = [makeItem("B"), makeItem("C")]
  assert.deepEqual(visibleSelectedItemKeys.value, ["C"])

  // Narrowing deskOrderedKeys to empty hides all selections.
  deskOrderedKeys.value = []
  assert.deepEqual(visibleSelectedItemKeys.value, [])
})

test("pruneDeskSelection drops hidden keys, preserves reordered keys, and clears pruned range anchor", () => {
  resetState([makeItem("A"), makeItem("B"), makeItem("C"), makeItem("D")], ["A", "B", "C", "D"])

  setSingleDeskSelection("A")
  rangeSelectDesk("C", ["A", "B", "C", "D"])
  assert.deepEqual(selectedItemKeys.value, ["A", "B", "C"])

  // Sort/group change: same set of keys in a different order -> selection stays intact.
  pruneDeskSelection(["D", "C", "B", "A"])
  assert.deepEqual(selectedItemKeys.value, ["A", "B", "C"])

  // Filter removes A (the anchor) and B -> only C stays selected, anchor is cleared.
  pruneDeskSelection(["C", "D"])
  assert.deepEqual(selectedItemKeys.value, ["C"])

  // Because anchor A was cleared, range-selecting D falls back to single selection [D]
  // rather than attempting a stale range from A.
  rangeSelectDesk("D", ["A", "B", "C", "D"])
  assert.deepEqual(selectedItemKeys.value, ["D"])
})

test("applyDeepLink clears prior desk selection on search deep links", () => {
  resetState([makeItem("A"), makeItem("B")], ["A", "B"])
  selectedItemKeys.value = ["A", "B"]

  applyDeepLink({
    action: "search",
    query: "attention",
    collection: "COL1",
    tag: "ml",
  })

  assert.deepEqual(selectedItemKeys.value, [])
  assert.equal(selectedCollectionKey.value, "COL1")
  assert.deepEqual(selectedTags.value, ["ml"])
  assert.equal(deskFilterText.value, "attention")
})

test("applyLibraryDelta prunes removed item keys from selectedItemKeys", () => {
  resetState([makeItem("A"), makeItem("B"), makeItem("C")], ["A", "B", "C"])
  selectedItemKeys.value = ["A", "B"]

  const applied = applyLibraryDelta({ removeItemKeys: ["B"] })
  assert.equal(applied, true)
  assert.deepEqual(selectedItemKeys.value, ["A"])

  applyLibraryDelta({ removeItemKeys: ["A"] })
  assert.deepEqual(selectedItemKeys.value, [])
})

test("refreshLibrary prunes keys absent from the incoming snapshot", async () => {
  resetState([makeItem("A"), makeItem("B")], ["A", "B"])
  selectedItemKeys.value = ["A", "B"]

  const transport = new MockTransport()
  transport.onRequest = (req) => {
    if (req.method === "library.snapshot") {
      transport.respond(req.id, {
        vaultRoot: "/tmp/vault",
        collections: [{ key: "COL1", name: "Reading", parentKey: null }],
        items: [makeRawItem("A")],
      })
      return
    }
    transport.fail(req.id, { message: `Unexpected ${req.method}` })
  }
  setBridgeTransport(transport)

  try {
    await refreshLibrary()
    assert.deepEqual(selectedItemKeys.value, ["A"])
  } finally {
    setBridgeTransport(null)
  }
})

test("BatchActionBar unmounts when no selected items remain and never shows Trash controls for zero items", () => {
  resetState([makeItem("A"), makeItem("B")], ["A", "B"])
  selectedItemKeys.value = ["A", "B"]

  // Visible non-trashed items -> renders normal bar (Move to Trash, not Restore/Purge).
  const normalBar = BatchActionBar()
  assert.ok(normalBar)
  const normalText = collectText(normalBar)
  assert.match(normalText, /2/)
  assert.doesNotMatch(normalText, /Restore from Trash|Purge Forever/)

  // Sync removes all selected items from itemsSignal -> BatchActionBar returns null.
  itemsSignal.value = []
  assert.equal(BatchActionBar(), null)

  // Filter hides all selected items from deskOrderedKeys -> BatchActionBar returns null.
  itemsSignal.value = [makeItem("A"), makeItem("B")]
  deskOrderedKeys.value = []
  assert.equal(BatchActionBar(), null)

  // Trashed visible items -> renders Trash controls.
  itemsSignal.value = [makeItem("A", { trashedAt: 1700000000000 })]
  deskOrderedKeys.value = ["A"]
  selectedItemKeys.value = ["A"]
  const trashBar = BatchActionBar()
  assert.ok(trashBar)
  const trashText = collectText(trashBar)
  assert.match(trashText, /1/)
})

test("hasDeskSelection fires only on zero-to-nonzero transitions while visibleSelectedItemKeys stays reactive", () => {
  resetState([makeItem("A"), makeItem("B"), makeItem("C")], ["A", "B", "C"])

  let hasSelectionFires = 0
  const observed: boolean[] = []
  const dispose = effect(() => {
    hasSelectionFires += 1
    observed.push(hasDeskSelection.value)
  })

  try {
    assert.equal(hasSelectionFires, 1)
    assert.deepEqual(observed, [false])

    // 0 -> 1 triggers transition
    toggleDeskSelection("A")
    assert.equal(hasSelectionFires, 2)
    assert.deepEqual(observed, [false, true])

    // 1 -> 2 -> 3 -> 2 -> 1 must NOT re-fire hasDeskSelection
    toggleDeskSelection("B")
    toggleDeskSelection("C")
    toggleDeskSelection("B")
    toggleDeskSelection("C")
    assert.equal(hasSelectionFires, 2)
    assert.deepEqual(visibleSelectedItemKeys.value, ["A"])

    // 1 -> 0 triggers transition
    toggleDeskSelection("A")
    assert.equal(hasSelectionFires, 3)
    assert.deepEqual(observed, [false, true, false])
  } finally {
    dispose()
  }
})

test("BatchActionBar reacts to trashedAt and item updates resolved via findItem", () => {
  resetState([makeItem("A", { tags: ["ml"] }), makeItem("B", { tags: ["nlp"] })], ["A", "B"])
  selectedItemKeys.value = ["A", "B"]

  const activeBar = BatchActionBar()
  assert.ok(activeBar)
  assert.doesNotMatch(collectText(activeBar), /Restore from Trash|Purge Forever/)

  // Updating trashedAt on itemsSignal recomputes itemsByKey so findItem returns trashed items.
  itemsSignal.value = [
    makeItem("A", { trashedAt: 1700000000000 }),
    makeItem("B", { trashedAt: 1700000000001 }),
  ]
  const trashedBar = BatchActionBar()
  assert.ok(trashedBar)
  assert.match(collectText(trashedBar), /Restore from Trash|Purge Forever/)
})

test("extendDeskSelectionRange seeds anchor from focused paper and adjusts contiguous range", () => {
  const ordered = ["A", "B", "C", "D", "E"]
  resetState(ordered.map((k) => makeItem(k)), ordered)

  // Keyboard-only start: lastClickedItemKey is null, seeds anchor from fromKey ("B")
  extendDeskSelectionRange("B", "C", ordered)
  assert.deepEqual(selectedItemKeys.value, ["B", "C"])

  // Extend further forward to "D"
  extendDeskSelectionRange("C", "D", ordered)
  assert.deepEqual(selectedItemKeys.value, ["B", "C", "D"])

  // Shrink back toward anchor "B"
  extendDeskSelectionRange("D", "C", ordered)
  assert.deepEqual(selectedItemKeys.value, ["B", "C"])

  // Cross anchor backwards to "A"
  extendDeskSelectionRange("C", "A", ordered)
  assert.deepEqual(selectedItemKeys.value, ["A", "B"])

  // Clear selection resets anchor so next Shift+Arrow seeds from new starting paper "D"
  clearDeskSelection()
  extendDeskSelectionRange("D", "E", ordered)
  assert.deepEqual(selectedItemKeys.value, ["D", "E"])
})
