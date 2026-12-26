import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import test from "node:test"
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
const { languagePref } = await import("../src/i18n.ts")
const {
  clearDeskSelection,
  deskOrderedKeys,
  selectedCollectionKey,
  selectedItemKeySet,
  selectedItemKeys,
  visibleSelectedItemKeys,
} = await import("../src/state.ts")
const {
  activeDragItemKeySet,
  activeDragItemKeys,
  canMoveToCollection,
  collectionDrop,
  dismissEditToast,
  dragCarriesItem,
  dropItemOnCollection,
  dropItemsOnCollection,
  editToast,
  endPaperDrag,
  itemDragType,
  itemsDragType,
  readDraggedItemKeys,
  resolveDraggedItemKeys,
  startPaperDrag,
} = await import("../src/edit-state.ts")
const { HOVER_EXPAND_DELAY_MS } = await import("../src/components/Collections.tsx")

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
    abstract: "Abstract",
    tags: [],
    collectionKeys: ["COL_SRC"],
    attachments: [],
    notes: [],
    recent: false,
    starred: false,
    readStatus: "unread",
    trashedAt: null,
    ...overrides,
  }
}

function makeFakeDataTransfer(initial: Record<string, string> = {}): {
  transfer: DataTransfer
  data: Map<string, string>
  dragImages: Array<{ el: Element; x: number; y: number }>
} {
  const data = new Map<string, string>(Object.entries(initial))
  const dragImages: Array<{ el: Element; x: number; y: number }> = []
  const transfer = {
    effectAllowed: "none",
    dropEffect: "none",
    get types() {
      return [...data.keys()]
    },
    setData(type: string, value: string) {
      data.set(type, value)
    },
    getData(type: string) {
      return data.get(type) ?? ""
    },
    setDragImage(el: Element, x: number, y: number) {
      dragImages.push({ el, x, y })
    },
  } as unknown as DataTransfer
  return { transfer, data, dragImages }
}

function resetState(items: Item[], collectionKey = "COL_SRC"): void {
  setBridgeTransport(null)
  libraryPhase.value = "ready"
  languagePref.value = "en"
  collectionsSignal.value = [
    { key: "COL_SRC", name: "Source", parentKey: null },
    { key: "COL_PARENT", name: "Parent", parentKey: null },
    { key: "COL_CHILD", name: "Child", parentKey: "COL_PARENT" },
  ]
  itemsSignal.value = items
  deskOrderedKeys.value = items.map((i) => i.key)
  selectedCollectionKey.value = collectionKey
  clearDeskSelection()
  endPaperDrag()
  dismissEditToast()
}

test("dragCarriesItem and readDraggedItemKeys handle multi-item and single-item payloads", () => {
  const multi = makeFakeDataTransfer({
    [itemsDragType]: JSON.stringify(["P1", "P2", "P2", ""]),
    [itemDragType]: "P1",
  })
  assert.equal(dragCarriesItem(multi.transfer), true)
  assert.deepEqual(readDraggedItemKeys(multi.transfer), ["P1", "P2"])

  const singleOnly = makeFakeDataTransfer({
    [itemDragType]: "P3",
  })
  assert.equal(dragCarriesItem(singleOnly.transfer), true)
  assert.deepEqual(readDraggedItemKeys(singleOnly.transfer), ["P3"])

  const invalidMultiFallback = makeFakeDataTransfer({
    [itemsDragType]: "{not-json",
    [itemDragType]: "P4",
  })
  assert.equal(dragCarriesItem(invalidMultiFallback.transfer), true)
  assert.deepEqual(readDraggedItemKeys(invalidMultiFallback.transfer), ["P4"])

  const external = makeFakeDataTransfer({ "text/plain": "hello" })
  assert.equal(dragCarriesItem(external.transfer), false)
  assert.deepEqual(readDraggedItemKeys(external.transfer), [])
  assert.equal(dragCarriesItem(null), false)
})

test("resolveDraggedItemKeys drags all visible non-trashed selected items or only the unselected item", () => {
  resetState([
    makeItem("P1"),
    makeItem("P2"),
    makeItem("P3", { trashedAt: 12345 }),
    makeItem("P4"),
  ])
  selectedItemKeys.value = ["P1", "P2", "P3"]

  // Dragging a selected item includes all visible non-trashed selected keys.
  assert.deepEqual(
    resolveDraggedItemKeys("P2", visibleSelectedItemKeys.value, selectedItemKeySet.value),
    ["P1", "P2"],
  )

  // Dragging an unselected item drags only that item without altering selection.
  assert.deepEqual(
    resolveDraggedItemKeys("P4", visibleSelectedItemKeys.value, selectedItemKeySet.value),
    ["P4"],
  )

  // Dragging a trashed item is blocked.
  assert.deepEqual(
    resolveDraggedItemKeys("P3", visibleSelectedItemKeys.value, selectedItemKeySet.value),
    [],
  )
})

test("startPaperDrag sets both MIME types, tracks active drag state, creates/cleans preview badge, and endPaperDrag resets state", () => {
  resetState([
    makeItem("P1", { title: "Attention Is All You Need" }),
    makeItem("P2", { title: "Deep Residual Learning" }),
  ])
  selectedItemKeys.value = ["P1", "P2"]

  // Stub minimal DOM for preview badge verification.
  const appended: Array<{ className: string; textContent: string; removed: boolean; remove: () => void }> = []
  const origDocument = (globalThis as Record<string, unknown>).document
  const origRaf = globalThis.requestAnimationFrame
  const origCancelRaf = globalThis.cancelAnimationFrame
  let scheduledRaf: (() => void) | null = null

  ;(globalThis as Record<string, unknown>).document = {
    body: {
      appendChild(el: { className: string; textContent: string; removed: boolean; remove: () => void }) {
        appended.push(el)
        return el
      },
    },
    createElement() {
      const node = {
        className: "",
        textContent: "",
        removed: false,
        remove() {
          node.removed = true
        },
      }
      return node
    },
  }
  globalThis.requestAnimationFrame = ((cb: FrameRequestCallback) => {
    scheduledRaf = () => cb(0)
    return 1
  }) as typeof globalThis.requestAnimationFrame
  globalThis.cancelAnimationFrame = () => {
    scheduledRaf = null
  }

  try {
    // Multi-item drag
    const multiTransfer = makeFakeDataTransfer()
    const multiKeys = startPaperDrag(
      { dataTransfer: multiTransfer.transfer } as unknown as DragEvent,
      itemsSignal.value[0]!,
      visibleSelectedItemKeys.value,
      selectedItemKeySet.value,
    )
    assert.deepEqual(multiKeys, ["P1", "P2"])
    assert.equal(multiTransfer.data.get(itemsDragType), JSON.stringify(["P1", "P2"]))
    assert.equal(multiTransfer.data.get(itemDragType), "P1")
    assert.equal(multiTransfer.transfer.effectAllowed, "copyMove")
    assert.deepEqual(activeDragItemKeys.value, ["P1", "P2"])
    assert.equal(activeDragItemKeySet.value.has("P1"), true)
    assert.equal(activeDragItemKeySet.value.has("P2"), true)
    assert.equal(appended.length, 1)
    assert.equal(appended[0]!.className, "drag-preview-badge multi")
    assert.equal(appended[0]!.textContent, "2 papers")
    assert.equal(multiTransfer.dragImages.length, 1)
    assert.equal(appended[0]!.removed, false)

    // Animation frame removes temporary preview node
    assert.ok(scheduledRaf)
    scheduledRaf!()
    assert.equal(appended[0]!.removed, true)

    // Set a drop target and verify endPaperDrag clears both collectionDrop and activeDragItemKeys
    collectionDrop.value = { key: "COL_CHILD", move: false }
    endPaperDrag()
    assert.equal(collectionDrop.value, null)
    assert.deepEqual(activeDragItemKeys.value, [])

    // Single-item drag shows paper title
    clearDeskSelection()
    const singleTransfer = makeFakeDataTransfer()
    startPaperDrag(
      { dataTransfer: singleTransfer.transfer } as unknown as DragEvent,
      itemsSignal.value[0]!,
      visibleSelectedItemKeys.value,
      selectedItemKeySet.value,
    )
    assert.equal(appended.length, 2)
    assert.equal(appended[1]!.className, "drag-preview-badge")
    assert.equal(appended[1]!.textContent, "Attention Is All You Need")

    // Calling endPaperDrag before rAF still removes the badge immediately
    endPaperDrag()
    assert.equal(appended[1]!.removed, true)
  } finally {
    ;(globalThis as Record<string, unknown>).document = origDocument
    globalThis.requestAnimationFrame = origRaf
    globalThis.cancelAnimationFrame = origCancelRaf
  }
})

test("dropItemsOnCollection files multi-item copy and move via items.batchOrganize and single-item via items.organize", async () => {
  resetState([
    makeItem("P1", { collectionKeys: ["COL_SRC"] }),
    makeItem("P2", { collectionKeys: ["COL_SRC"] }),
    makeItem("P3", { collectionKeys: ["COL_SRC"], trashedAt: 99999 }),
  ])

  const calls: Array<{ method: string; params: Record<string, unknown> }> = []
  const transport = new MockTransport()
  transport.onRequest = (req) => {
    calls.push({ method: req.method, params: (req.params ?? {}) as Record<string, unknown> })
    transport.respond(req.id, {})
  }
  setBridgeTransport(transport)

  // Multi-item copy (excluding trashed P3)
  dropItemsOnCollection(["P1", "P2", "P3"], "COL_CHILD", false)
  await Promise.resolve()
  assert.equal(calls.length, 1)
  assert.equal(calls[0]!.method, "items.batchOrganize")
  assert.deepEqual(calls[0]!.params.itemKeys, ["P1", "P2"])
  assert.deepEqual(calls[0]!.params.addCollections, ["COL_CHILD"])
  assert.deepEqual(calls[0]!.params.removeCollections, [])
  assert.equal(itemsSignal.value.find((i) => i.key === "P1")?.collectionKeys.includes("COL_CHILD"), true)
  assert.equal(itemsSignal.value.find((i) => i.key === "P2")?.collectionKeys.includes("COL_CHILD"), true)
  assert.equal(itemsSignal.value.find((i) => i.key === "P3")?.collectionKeys.includes("COL_CHILD"), false)

  // Multi-item move (Alt key from COL_SRC -> COL_PARENT)
  calls.length = 0
  dropItemsOnCollection(["P1", "P2"], "COL_PARENT", true)
  await Promise.resolve()
  assert.equal(calls.length, 1)
  assert.equal(calls[0]!.method, "items.batchOrganize")
  assert.deepEqual(calls[0]!.params.itemKeys, ["P1", "P2"])
  assert.deepEqual(calls[0]!.params.addCollections, ["COL_PARENT"])
  assert.deepEqual(calls[0]!.params.removeCollections, ["COL_SRC"])
  assert.equal(itemsSignal.value.find((i) => i.key === "P1")?.collectionKeys.includes("COL_SRC"), false)
  assert.equal(itemsSignal.value.find((i) => i.key === "P1")?.collectionKeys.includes("COL_PARENT"), true)

  // Single-item drop delegates to items.organize (changeMembership)
  calls.length = 0
  dropItemOnCollection("P1", "COL_SRC", false)
  await Promise.resolve()
  assert.equal(calls.length, 1)
  assert.equal(calls[0]!.method, "items.organize")
  assert.equal(calls[0]!.params.itemKey, "P1")
  assert.deepEqual(calls[0]!.params.addCollections, ["COL_SRC"])

  // Virtual collections reject drops
  calls.length = 0
  for (const virtualKey of ["all", "recent", "unfiled", "trash", "starred"]) {
    dropItemsOnCollection(["P1", "P2"], virtualKey, false)
  }
  await Promise.resolve()
  assert.equal(calls.length, 0)

  // Dropping items already in target (copy) shows toast without bridge call
  dropItemsOnCollection(["P1", "P2"], "COL_PARENT", false)
  await Promise.resolve()
  assert.equal(calls.length, 0)
  assert.equal(editToast.value?.message, "Already in this collection")
})

test("canMoveToCollection allows moving only between distinct real collections when move is true", () => {
  resetState([makeItem("P1", { collectionKeys: ["COL_SRC"] })], "COL_SRC")

  // Distinct real collections with move === true
  assert.equal(canMoveToCollection("COL_PARENT", true), true)
  assert.equal(canMoveToCollection("COL_CHILD", true), true)

  // move === false always disables moving
  assert.equal(canMoveToCollection("COL_PARENT", false), false)
  assert.equal(canMoveToCollection("COL_CHILD", false), false)

  // Same-collection target disables moving
  assert.equal(canMoveToCollection("COL_SRC", true), false)

  // Virtual or unknown target disables moving
  for (const targetKey of ["all", "recent", "starred", "unfiled", "trash", "UNKNOWN_COL"]) {
    assert.equal(canMoveToCollection(targetKey, true), false)
  }

  // Virtual sources disable moving even to a real target with move === true
  for (const virtualSource of ["all", "recent", "starred", "unfiled", "trash"]) {
    selectedCollectionKey.value = virtualSource
    assert.equal(canMoveToCollection("COL_PARENT", true), false)
    assert.equal(canMoveToCollection("COL_SRC", true), false)
  }

  // Deleted/unknown source disables moving
  selectedCollectionKey.value = "DELETED_COL"
  assert.equal(canMoveToCollection("COL_PARENT", true), false)
})

test("editing.css defines grab/grabbing cursors, dragging source feedback, and preview badge styles", () => {
  const css = readFileSync(new URL("../src/components/editing.css", import.meta.url), "utf8")
  assert.match(css, /\.paper-row\[draggable="true"\]/)
  assert.match(css, /\.minimal-card\[draggable="true"\]/)
  assert.match(css, /cursor:\s*grab/)
  assert.match(css, /cursor:\s*grabbing/)
  assert.match(css, /\.paper-row\.dragging/)
  assert.match(css, /\.minimal-card\.dragging/)
  assert.match(css, /\.drag-preview-badge/)
  assert.equal(HOVER_EXPAND_DELAY_MS, 500)
})
