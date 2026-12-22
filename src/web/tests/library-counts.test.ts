import assert from "node:assert/strict"
import test from "node:test"
import type { Attachment, Collection, LibraryItem } from "../src/types.ts"

const g = globalThis as Record<string, unknown>
g.__QUILLORE_DEV_PDF__ = false
if (typeof g.window === "undefined") {
  g.window = {
    localStorage: {
      getItem: () => null,
      setItem: () => {},
    },
  }
}

const { collectionsSignal, itemsSignal } = await import("../src/library-data.ts")
const {
  childCollections,
  collectionCount,
  includeSubcollections,
  itemsFor,
  trashedCount,
} = await import("../src/library.ts")

function makeAttachment(overrides: Partial<Attachment> = {}): Attachment {
  return {
    key: "att-1",
    title: "paper.pdf",
    filename: "paper.pdf",
    contentType: "application/pdf",
    linkMode: "imported_file",
    localState: "present",
    remoteBackend: null,
    url: null,
    sizeBytes: 1024,
    pageCount: 10,
    annotationCount: 0,
    lastReadPage: null,
    ...overrides,
  }
}

function makeItem(key: string, overrides: Partial<LibraryItem> = {}): LibraryItem {
  return {
    key,
    title: `Paper ${key}`,
    authors: ["Author A"],
    year: 2025,
    venue: "ICML",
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
    trashedAt: null,
    ...overrides,
  }
}

function setLibrary(collections: Collection[], items: LibraryItem[], recursive = true): void {
  collectionsSignal.value = collections
  itemsSignal.value = items
  includeSubcollections.value = recursive
}

test("virtual collection counts and trashedCount match active/trashed semantics", () => {
  setLibrary(
    [{ key: "c1", name: "ML", parentKey: null }],
    [
      makeItem("i1", { collectionKeys: ["c1"], starred: true, recent: true }),
      makeItem("i2", {
        collectionKeys: [],
        attachments: [makeAttachment({ lastReadPage: 3 })],
      }),
      makeItem("i3", { collectionKeys: [] }),
      makeItem("i4", {
        collectionKeys: ["c1"],
        starred: true,
        recent: true,
        trashedAt: 1700000000000,
      }),
    ],
  )

  assert.equal(collectionCount("all"), 3)
  assert.equal(collectionCount("recent"), 2)
  assert.equal(collectionCount("starred"), 1)
  assert.equal(collectionCount("unfiled"), 2)
  assert.equal(collectionCount("trash"), 1)
  assert.equal(trashedCount(), 1)
  assert.equal(collectionCount("c1"), 1)

  for (const key of ["all", "recent", "starred", "unfiled", "trash", "c1"]) {
    assert.equal(collectionCount(key), itemsFor(key, "").length)
  }
})

test("nested collections, shared items across subcollections, and includeSubcollections toggle", () => {
  const collections: Collection[] = [
    { key: "root", name: "Root", parentKey: null },
    { key: "child-a", name: "Child A", parentKey: "root" },
    { key: "child-b", name: "Child B", parentKey: "root" },
    { key: "grand-a", name: "Grand A", parentKey: "child-a" },
    { key: "empty", name: "Empty", parentKey: null },
  ]
  const items: LibraryItem[] = [
    makeItem("i-root", { collectionKeys: ["root"] }),
    makeItem("i-shared", { collectionKeys: ["child-a", "child-b"] }),
    makeItem("i-grand", { collectionKeys: ["grand-a", "child-a"] }),
    makeItem("i-trashed", { collectionKeys: ["grand-a"], trashedAt: 12345 }),
  ]

  setLibrary(collections, items, true)

  // Shared items must be counted once per ancestor
  assert.equal(collectionCount("root"), 3)
  assert.equal(collectionCount("child-a"), 2)
  assert.equal(collectionCount("child-b"), 1)
  assert.equal(collectionCount("grand-a"), 1)
  assert.equal(collectionCount("empty"), 0)

  for (const c of collections) {
    assert.equal(collectionCount(c.key), itemsFor(c.key, "").length)
  }

  // Toggle includeSubcollections off -> direct counts only
  includeSubcollections.value = false
  assert.equal(collectionCount("root"), 1)
  assert.equal(collectionCount("child-a"), 2)
  assert.equal(collectionCount("child-b"), 1)
  assert.equal(collectionCount("grand-a"), 1)
  assert.equal(collectionCount("empty"), 0)

  for (const c of collections) {
    assert.equal(collectionCount(c.key), itemsFor(c.key, "").length)
  }

  // Toggle back on -> recursive counts restored
  includeSubcollections.value = true
  assert.equal(collectionCount("root"), 3)
})

test("childCollections preserves order, reacts to updates, and shares empty array for missing parents", () => {
  setLibrary(
    [
      { key: "r1", name: "First", parentKey: null },
      { key: "c2", name: "Child 2", parentKey: "r1" },
      { key: "r2", name: "Second", parentKey: null },
      { key: "c1", name: "Child 1", parentKey: "r1" },
    ],
    [],
  )

  assert.deepEqual(
    childCollections(null).map((c) => c.key),
    ["r1", "r2"],
  )
  assert.deepEqual(
    childCollections("r1").map((c) => c.key),
    ["c2", "c1"],
  )

  const missing1 = childCollections("non-existent-1")
  const missing2 = childCollections("non-existent-2")
  assert.deepEqual(missing1, [])
  assert.equal(missing1, missing2)
  assert.equal(collectionCount("non-existent-1"), 0)

  // Reactive update
  collectionsSignal.value = [
    ...collectionsSignal.value,
    { key: "c3", name: "Child 3", parentKey: "r1" },
  ]
  assert.deepEqual(
    childCollections("r1").map((c) => c.key),
    ["c2", "c1", "c3"],
  )
})

test("orphaned collections receive accurate direct and subtree counts", () => {
  setLibrary(
    [
      { key: "orphan", name: "Orphan", parentKey: "missing-parent" },
      { key: "orphan-child", name: "Orphan Child", parentKey: "orphan" },
    ],
    [
      makeItem("i1", { collectionKeys: ["orphan"] }),
      makeItem("i2", { collectionKeys: ["orphan-child"] }),
      makeItem("i3", { collectionKeys: ["orphan", "orphan-child"] }),
    ],
    true,
  )

  assert.equal(collectionCount("orphan"), 3)
  assert.equal(collectionCount("orphan-child"), 2)
  assert.equal(collectionCount("missing-parent"), 0)
  assert.equal(collectionCount("orphan"), itemsFor("orphan", "").length)
  assert.equal(collectionCount("orphan-child"), itemsFor("orphan-child", "").length)

  includeSubcollections.value = false
  assert.equal(collectionCount("orphan"), 2)
  assert.equal(collectionCount("orphan-child"), 2)
})

test("parentKey cycles do not overflow stack and return accurate deduplicated counts", () => {
  setLibrary(
    [
      { key: "self", name: "Self Cycle", parentKey: "self" },
      { key: "cyc-a", name: "Cycle A", parentKey: "cyc-b" },
      { key: "cyc-b", name: "Cycle B", parentKey: "cyc-a" },
      { key: "above", name: "Above Cycle", parentKey: null },
      { key: "entry", name: "Entry Into Cycle", parentKey: "above" },
      { key: "loop-1", name: "Loop 1", parentKey: "entry" },
      { key: "loop-2", name: "Loop 2", parentKey: "loop-1" },
      { key: "loop-back", name: "Loop Back", parentKey: "loop-2" },
    ].map((c) => (c.key === "loop-1" ? { ...c, parentKey: "loop-back" } : c)),
    [
      makeItem("i-self", { collectionKeys: ["self"] }),
      makeItem("i-a", { collectionKeys: ["cyc-a"] }),
      makeItem("i-b", { collectionKeys: ["cyc-b"] }),
      makeItem("i-ab", { collectionKeys: ["cyc-a", "cyc-b"] }),
      makeItem("i-above", { collectionKeys: ["above"] }),
      makeItem("i-l1", { collectionKeys: ["loop-1"] }),
      makeItem("i-l2", { collectionKeys: ["loop-2"] }),
    ],
    true,
  )

  assert.equal(collectionCount("self"), 1)
  assert.equal(collectionCount("cyc-a"), 3)
  assert.equal(collectionCount("cyc-b"), 3)
  assert.equal(collectionCount("above"), 1)
  assert.equal(collectionCount("loop-1"), 2)
  assert.equal(collectionCount("loop-2"), 2)
  assert.equal(collectionCount("loop-back"), 2)

  for (const key of ["self", "cyc-a", "cyc-b", "above", "entry", "loop-1", "loop-2", "loop-back"]) {
    assert.equal(collectionCount(key), itemsFor(key, "").length)
  }
})
