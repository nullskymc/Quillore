import assert from "node:assert/strict"
import test from "node:test"
import type { Collection, Item } from "../src/types.ts"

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
const { lastVaultChange, vaultRevision } = await import("../src/bridge.ts")
const { collectionsSignal, itemsSignal } = await import("../src/library-data.ts")
const { applyLibraryDelta, loadNoteBody, notePreviewFromMarkdown } = await import("../src/load-library.ts")
const { itemsFor } = await import("../src/library.ts")
const {
  addItemTag,
  appendExcerptToNote,
  batchOrganizeItems,
  confirmDialogState,
  createCollection,
  createItem,
  deleteAttachmentItem,
  deleteCollection,
  deleteNote,
  deleteTagGlobal,
  purgeItems,
  renameAttachmentItem,
  renameCollection,
  renameTagGlobal,
  resolveConfirmDialog,
  restoreItems,
  setPrimaryAttachmentItem,
  trashItems,
  updateItem,
  updateItemState,
} = await import("../src/edit-state.ts")

function makeRawItem(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    key: "ITEM0001",
    title: "Incremental Delta Paper",
    authors: ["Ada Lovelace"],
    year: 2025,
    venue: "NeurIPS",
    kind: "conferencePaper",
    doi: null,
    arxiv: null,
    abstract: "Abstract text",
    tags: ["ml"],
    collectionKeys: ["COL00001"],
    attachments: [
      {
        key: "ATT00001",
        title: "paper.pdf",
        filename: "paper.pdf",
        contentType: "application/pdf",
        linkMode: "imported_file",
        localState: "present",
        remoteBackend: null,
        url: null,
        sizeBytes: 1024,
        pageCount: 10,
        annotationCount: 2,
      },
    ],
    notes: [
      {
        key: "NOTE0001",
        title: "Reading Notes",
        preview: "Concise preview snippet about latent variables",
        updatedAt: "2026-01-01T00:00:00Z",
      },
    ],
    recent: false,
    starred: false,
    readStatus: "unread",
    trashedAt: null,
    ...overrides,
  }
}

function makeItem(overrides: Partial<Item> = {}): Item {
  return {
    key: "ITEM0001",
    title: "Incremental Delta Paper",
    authors: ["Ada Lovelace"],
    year: 2025,
    venue: "NeurIPS",
    kind: "conferencePaper",
    doi: null,
    arxiv: null,
    abstract: "Abstract text",
    tags: ["ml"],
    collectionKeys: ["COL00001"],
    attachments: [
      {
        key: "ATT00001",
        title: "paper.pdf",
        filename: "paper.pdf",
        contentType: "application/pdf",
        linkMode: "imported_file",
        localState: "present",
        remoteBackend: null,
        url: null,
        sizeBytes: 1024,
        pageCount: 10,
        annotationCount: 2,
      },
    ],
    notes: [
      {
        key: "NOTE0001",
        title: "Reading Notes",
        preview: "Concise preview snippet about latent variables",
        updatedAt: "2026-01-01T00:00:00Z",
      },
    ],
    recent: false,
    starred: false,
    readStatus: "unread",
    trashedAt: null,
    ...overrides,
  }
}

function setupMockBridge(handler: (method: string, params: unknown) => unknown) {
  const calls: Array<{ method: string; params: unknown }> = []
  const transport = new MockTransport()
  transport.onRequest = (req) => {
    calls.push({ method: req.method, params: req.params })
    try {
      const result = handler(req.method, req.params)
      transport.respond(req.id, result)
    } catch (err) {
      transport.fail(req.id, { message: err instanceof Error ? err.message : String(err) })
    }
  }
  setBridgeTransport(transport)
  return {
    calls,
    transport,
    cleanup() {
      setBridgeTransport(null)
    },
  }
}

test("vaultDidChange ignores local mutation events and increments revision on external events", () => {
  const mock = setupMockBridge(() => ({}))
  try {
    const before = vaultRevision.value

    window.quillore?.onVaultDidChange({ source: "local", mutationToken: "tok-1" })
    assert.equal(vaultRevision.value, before)
    assert.equal(lastVaultChange.value.source, "local")
    assert.equal(lastVaultChange.value.mutationToken, "tok-1")

    mock.transport.emit("vaultDidChange", { mutationToken: "tok-2" })
    assert.equal(vaultRevision.value, before)

    mock.transport.emit("vaultDidChange", { source: "external" })
    assert.equal(vaultRevision.value, before + 1)
    assert.equal(lastVaultChange.value.source, "external")

    window.quillore?.onVaultDidChange(undefined)
    assert.equal(vaultRevision.value, before + 2)
    assert.equal(lastVaultChange.value.source, "external")
  } finally {
    mock.cleanup()
  }
})

test("applyLibraryDelta preserves cached note markdown when unchanged and strips deleted collections", () => {
  const colA: Collection = { key: "COL00001", name: "Reading", parentKey: null }
  const colB: Collection = { key: "COL00002", name: "Archive", parentKey: null }
  collectionsSignal.value = [colA, colB]
  itemsSignal.value = [
    makeItem({
      collectionKeys: ["COL00001", "COL00002"],
      notes: [
        {
          key: "NOTE0001",
          title: "Reading Notes",
          markdown: "# Reading Notes\n\nFull cached body.",
          preview: "Reading Notes Full cached body.",
          updatedAt: "2026-01-01T00:00:00Z",
        },
      ],
    }),
  ]

  // Upsert same item with lazy note (no markdown) and matching updatedAt/preview -> cached markdown preserved.
  const applied = applyLibraryDelta({
    upsertItems: [
      makeRawItem({
        title: "Renamed Title",
        collectionKeys: ["COL00001", "COL00002"],
        notes: [
          {
            key: "NOTE0001",
            title: "Reading Notes",
            preview: "Reading Notes Full cached body.",
            updatedAt: "2026-01-01T00:00:00Z",
          },
        ],
      }),
    ],
  })
  assert.equal(applied, true)
  assert.equal(itemsSignal.value[0].title, "Renamed Title")
  assert.equal(itemsSignal.value[0].notes[0].markdown, "# Reading Notes\n\nFull cached body.")

  // Upsert with newer updatedAt -> cached markdown invalidated so next open fetches fresh body.
  applyLibraryDelta({
    upsertItems: [
      makeRawItem({
        title: "Renamed Title",
        notes: [
          {
            key: "NOTE0001",
            title: "Reading Notes",
            preview: "Updated remote preview",
            updatedAt: "2026-02-01T00:00:00Z",
          },
        ],
      }),
    ],
  })
  assert.equal(itemsSignal.value[0].notes[0].markdown, undefined)
  assert.equal(itemsSignal.value[0].notes[0].preview, "Updated remote preview")

  // Remove collection COL00002 -> stripped from collectionsSignal and itemsSignal.
  applyLibraryDelta({ removeCollectionKeys: ["COL00002"] })
  assert.deepEqual(collectionsSignal.value.map((c) => c.key), ["COL00001"])
  assert.deepEqual(itemsSignal.value[0].collectionKeys, ["COL00001"])
})

test("itemsFor searches lazy note preview when note.markdown is omitted", () => {
  itemsSignal.value = [makeItem()]
  assert.equal(itemsSignal.value[0].notes[0].markdown, undefined)
  const matched = itemsFor("all", "latent variables")
  assert.equal(matched.length, 1)
  assert.equal(matched[0].key, "ITEM0001")
})

test("appendExcerptToNote fetches full note markdown via notes.get before appending and aborts on failure", async () => {
  const fullBody = "# Reading Notes\n\nParagraph one with important equations.\n\nParagraph two."
  let savedMarkdown: string | null = null
  let shouldFailGet = false

  const mock = setupMockBridge((method, params) => {
    if (method === "notes.get") {
      if (shouldFailGet) throw new Error("disk read failed")
      return {
        key: "NOTE0001",
        itemKey: "ITEM0001",
        title: "Reading Notes",
        markdown: fullBody,
        preview: notePreviewFromMarkdown(fullBody),
        updatedAt: "2026-01-01T00:00:00Z",
      }
    }
    if (method === "notes.save") {
      const p = params as { markdown: string }
      savedMarkdown = p.markdown
      return {
        noteKey: "NOTE0001",
        itemKey: "ITEM0001",
        title: "Reading Notes",
        preview: notePreviewFromMarkdown(p.markdown),
        updatedAt: "2026-01-02T00:00:00Z",
        delta: {
          upsertItems: [
            makeRawItem({
              notes: [
                {
                  key: "NOTE0001",
                  title: "Reading Notes",
                  preview: notePreviewFromMarkdown(p.markdown),
                  updatedAt: "2026-01-02T00:00:00Z",
                },
              ],
            }),
          ],
        },
      }
    }
    throw new Error(`Unexpected method: ${method}`)
  })

  try {
    itemsSignal.value = [makeItem()]
    assert.equal(itemsSignal.value[0].notes[0].markdown, undefined)

    // First verify failure aborts without calling notes.save.
    shouldFailGet = true
    const failed = await appendExcerptToNote("ITEM0001", "NOTE0001", "> Excerpt A")
    assert.equal(failed, null)
    assert.equal(savedMarkdown, null)
    assert.equal(mock.calls.filter((c) => c.method === "notes.save").length, 0)

    // Now succeed: notes.get fetches full body, excerpt is appended without losing original paragraphs.
    shouldFailGet = false
    const result = await appendExcerptToNote("ITEM0001", "NOTE0001", "> Excerpt B")
    assert.ok(result)
    assert.ok(savedMarkdown)
    assert.ok(savedMarkdown.includes("Paragraph one with important equations."))
    assert.ok(savedMarkdown.includes("Paragraph two."))
    assert.ok(savedMarkdown.includes("> Excerpt B"))
    assert.equal(itemsSignal.value[0].notes[0].markdown, savedMarkdown)
    assert.equal(mock.calls.filter((c) => c.method === "library.snapshot").length, 0)
  } finally {
    mock.cleanup()
  }
})

test("loadNoteBody caches fetched markdown on itemsSignal", async () => {
  const mock = setupMockBridge((method) => {
    if (method === "notes.get") {
      return {
        key: "NOTE0001",
        itemKey: "ITEM0001",
        title: "Reading Notes",
        markdown: "# Full Body\n\nLoaded lazily.",
        preview: "Full Body Loaded lazily.",
        updatedAt: "2026-01-01T00:00:00Z",
      }
    }
    throw new Error(`Unexpected method: ${method}`)
  })

  try {
    itemsSignal.value = [makeItem()]
    const detail = await loadNoteBody("ITEM0001", "NOTE0001")
    assert.ok(detail)
    assert.equal(detail.markdown, "# Full Body\n\nLoaded lazily.")
    assert.equal(itemsSignal.value[0].notes[0].markdown, "# Full Body\n\nLoaded lazily.")
    assert.equal(mock.calls.filter((c) => c.method === "library.snapshot").length, 0)
  } finally {
    mock.cleanup()
  }
})

test("all edit-state mutations apply deltas directly with zero library.snapshot calls", async () => {
  const mock = setupMockBridge((method, params) => {
    const p = (params ?? {}) as Record<string, unknown>
    switch (method) {
      case "items.create":
        return {
          itemKey: "ITEM0002",
          delta: { upsertItems: [makeRawItem({ key: "ITEM0002", title: String(p.title ?? "New") })] },
        }
      case "items.update":
        return {
          ok: true,
          delta: { upsertItems: [makeRawItem({ key: String(p.itemKey), title: String(p.title ?? "Updated") })] },
        }
      case "items.updateState":
        return {
          ok: true,
          delta: { upsertItems: [makeRawItem({ key: String(p.itemKey), starred: Boolean(p.starred) })] },
        }
      case "items.trash":
        return {
          ok: true,
          delta: { upsertItems: [makeRawItem({ key: "ITEM0001", trashedAt: 1700000000000 })] },
        }
      case "items.restore":
        return {
          ok: true,
          delta: { upsertItems: [makeRawItem({ key: "ITEM0001", trashedAt: null })] },
        }
      case "items.purge":
        return {
          ok: true,
          delta: { removeItemKeys: ["ITEM0002"] },
        }
      case "items.batchOrganize":
        return {
          ok: true,
          delta: { upsertItems: [makeRawItem({ key: "ITEM0001", tags: ["ml", "batch"] })] },
        }
      case "items.organize":
        return {
          ok: true,
          delta: { upsertItems: [makeRawItem({ key: "ITEM0001", tags: ["ml", "batch", "newtag"] })] },
        }
      case "tags.rename":
        return {
          ok: true,
          delta: { upsertItems: [makeRawItem({ key: "ITEM0001", tags: ["ml-v2", "batch", "newtag"] })] },
        }
      case "tags.delete":
        return {
          ok: true,
          delta: { upsertItems: [makeRawItem({ key: "ITEM0001", tags: ["batch", "newtag"] })] },
        }
      case "attachments.rename":
        return {
          ok: true,
          delta: {
            upsertItems: [
              makeRawItem({
                key: "ITEM0001",
                attachments: [{ ...makeRawItem().attachments![0], title: "Renamed.pdf" }],
              }),
            ],
          },
        }
      case "attachments.setPrimary":
        return {
          ok: true,
          delta: { upsertItems: [makeRawItem({ key: "ITEM0001", primaryAttachmentKey: "ATT00001" })] },
        }
      case "attachments.delete":
        return {
          ok: true,
          delta: { upsertItems: [makeRawItem({ key: "ITEM0001", attachments: [] })] },
        }
      case "collections.create":
        return {
          collectionKey: "COL00002",
          delta: { upsertCollections: [{ key: "COL00002", name: "Created", parentKey: null }] },
        }
      case "collections.rename":
        return {
          ok: true,
          delta: { upsertCollections: [{ key: "COL00002", name: "Renamed", parentKey: null }] },
        }
      case "collections.delete":
        return {
          ok: true,
          delta: { removeCollectionKeys: ["COL00002"] },
        }
      case "notes.delete":
        return {
          ok: true,
          delta: { upsertItems: [makeRawItem({ key: "ITEM0001", notes: [] })] },
        }
      default:
        throw new Error(`Unexpected bridge method: ${method}`)
    }
  })

  const stopAutoConfirm = confirmDialogState.subscribe((pending) => {
    if (pending) resolveConfirmDialog(true)
  })

  try {
    collectionsSignal.value = [{ key: "COL00001", name: "Reading", parentKey: null }]
    itemsSignal.value = [makeItem()]

    await createItem({ title: "Second Paper", kind: "preprint" })
    assert.equal(itemsSignal.value.some((i) => i.key === "ITEM0002"), true)

    await updateItem("ITEM0001", { title: "Updated Title" })
    assert.equal(itemsSignal.value.find((i) => i.key === "ITEM0001")?.title, "Updated Title")

    await updateItemState("ITEM0001", { starred: true })
    assert.equal(itemsSignal.value.find((i) => i.key === "ITEM0001")?.starred, true)

    await trashItems(["ITEM0001"])
    assert.ok(itemsSignal.value.find((i) => i.key === "ITEM0001")?.trashedAt)

    await restoreItems(["ITEM0001"])
    assert.equal(itemsSignal.value.find((i) => i.key === "ITEM0001")?.trashedAt, null)

    await purgeItems(["ITEM0002"])
    assert.equal(itemsSignal.value.some((i) => i.key === "ITEM0002"), false)

    await batchOrganizeItems(["ITEM0001"], { addTag: "batch" })
    assert.equal(itemsSignal.value[0].tags.includes("batch"), true)

    await addItemTag("ITEM0001", "newtag")
    assert.equal(itemsSignal.value[0].tags.includes("newtag"), true)

    await renameTagGlobal("ml", "ml-v2")
    assert.equal(itemsSignal.value[0].tags.includes("ml-v2"), true)

    await deleteTagGlobal("ml-v2")
    assert.equal(itemsSignal.value[0].tags.includes("ml-v2"), false)

    await renameAttachmentItem("ITEM0001", "ATT00001", "Renamed.pdf")
    assert.equal(itemsSignal.value[0].attachments[0].title, "Renamed.pdf")

    await setPrimaryAttachmentItem("ITEM0001", "ATT00001")
    assert.equal(itemsSignal.value[0].primaryAttachmentKey, "ATT00001")

    await deleteAttachmentItem("ITEM0001", "ATT00001")
    assert.equal(itemsSignal.value[0].attachments.length, 0)

    await createCollection("Created", null)
    assert.equal(collectionsSignal.value.some((c) => c.key === "COL00002"), true)

    await renameCollection("COL00002", "Renamed")
    assert.equal(collectionsSignal.value.find((c) => c.key === "COL00002")?.name, "Renamed")

    await deleteCollection("COL00002")
    assert.equal(collectionsSignal.value.some((c) => c.key === "COL00002"), false)

    await deleteNote("ITEM0001", "NOTE0001")
    assert.equal(itemsSignal.value[0].notes.length, 0)

    const snapshotCalls = mock.calls.filter((c) => c.method === "library.snapshot")
    assert.equal(snapshotCalls.length, 0, "Mutations must never trigger library.snapshot")
  } finally {
    stopAutoConfirm()
    mock.cleanup()
  }
})
