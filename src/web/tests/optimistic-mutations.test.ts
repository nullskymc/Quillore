import assert from "node:assert/strict"
import test from "node:test"
import type { Collection, LibraryItem } from "../src/types.ts"

if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
}
if (typeof (globalThis as Record<string, unknown>).document === "undefined") {
  ;(globalThis as Record<string, unknown>).document = {
    documentElement: { lang: "en", style: {} },
    addEventListener: () => {},
    removeEventListener: () => {},
  }
}
if (typeof (globalThis as Record<string, unknown>).window === "undefined") {
  ;(globalThis as Record<string, unknown>).window = {
    location: { search: "" },
    addEventListener: () => {},
    removeEventListener: () => {},
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    confirm: () => true,
    getSelection: () => null,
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
const { collectionsSignal, itemsSignal } = await import("../src/library-data.ts")
const { languagePref } = await import("../src/i18n.ts")
const {
  deskOrderedKeys,
  selectedCollectionKey,
  selectedTags,
  toggleDeskSelection,
  visibleSelectedItemKeys,
} = await import("../src/state.ts")
const {
  activeUndoToast,
  addItemTag,
  addLinkAttachmentToItem,
  appendExcerptToNote,
  attachFileToItem,
  attachPdfToItem,
  batchOrganizeItems,
  confirmDialogState,
  createCollection,
  deleteAttachmentItem,
  deleteCollection,
  deleteNote,
  deleteTagGlobal,
  dismissEditToast,
  dropItemOnCollection,
  editToast,
  isAttachFilePending,
  isAttachPdfPending,
  isPurgePending,
  lastEditError,
  pendingAttachFileItemKeys,
  pendingAttachPdfItemKeys,
  pendingPurgeKeys,
  purgeItems,
  renameAttachmentItem,
  renameCollection,
  renameTagGlobal,
  resolveConfirm,
  restoreItems,
  setPrimaryAttachmentItem,
  trashItems,
  updateItem,
  updateItemState,
} = await import("../src/edit-state.ts")
const {
  autoExportBibRules,
  isAutoExportBibPending,
  pendingAutoExportBibKeys,
  toggleAutoExportBib,
} = await import("../src/components/Collections.tsx")
const { annotations, createAnnotation, loadAnnotations } = await import("../src/annotations-state.ts")
const { executeCreateHighlight } = await import("../src/components/PdfJsStage.tsx")

languagePref.value = "en"

function makeItem(overrides: Partial<LibraryItem> = {}): LibraryItem {
  return {
    key: "ITEM0001",
    title: "Optimistic Paper",
    authors: ["Ada Lovelace"],
    year: 2025,
    venue: "NeurIPS",
    kind: "conferencePaper",
    doi: null,
    arxiv: null,
    abstract: "Abstract text",
    tags: ["ml", "systems"],
    collectionKeys: ["COL00001"],
    primaryAttachmentKey: "ATT00001",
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
        annotationCount: 0,
      },
      {
        key: "ATT00002",
        title: "appendix.pdf",
        filename: "appendix.pdf",
        contentType: "application/pdf",
        linkMode: "imported_file",
        localState: "present",
        remoteBackend: null,
        url: null,
        sizeBytes: 512,
        pageCount: 4,
        annotationCount: 0,
      },
    ],
    notes: [
      {
        key: "NOTE0001",
        title: "Reading Notes",
        markdown: "# Reading Notes\n\nExisting paragraph.",
        preview: "Reading Notes Existing paragraph.",
        updatedAt: "2026-01-01",
      },
    ],
    recent: false,
    starred: false,
    readStatus: "unread",
    trashedAt: null,
    ...overrides,
  }
}

function setupDeferredBridge() {
  const pending: Array<{ id: number; method: string; params: unknown }> = []
  const transport = new MockTransport()
  transport.onRequest = (req) => {
    pending.push({ id: req.id, method: req.method, params: req.params })
  }
  setBridgeTransport(transport)
  return {
    pending,
    transport,
    cleanup() {
      dismissEditToast()
      setBridgeTransport(null)
    },
  }
}

function resetLibraryState() {
  collectionsSignal.value = [
    { key: "COL00001", name: "Reading", parentKey: null } as Collection,
    { key: "COL00002", name: "Subreading", parentKey: "COL00001" } as Collection,
    { key: "COL00003", name: "Archive", parentKey: null } as Collection,
  ]
  itemsSignal.value = [
    makeItem({ key: "ITEM0001", tags: ["ml", "systems"], collectionKeys: ["COL00001"] }),
    makeItem({ key: "ITEM0002", title: "Other Paper", tags: ["ml"], collectionKeys: ["COL00002", "COL00003"] }),
  ]
  selectedCollectionKey.value = "all"
  selectedTags.value = []
  lastEditError.value = null
  dismissEditToast()
}

test("trashItems and restoreItems update itemsSignal immediately, show undo toast immediately, and roll back on rejection", async () => {
  const mock = setupDeferredBridge()
  try {
    resetLibraryState()

    // trashItems: optimistic update + undo toast before IPC resolves
    const trashPromise = trashItems(["ITEM0001"])
    assert.ok(itemsSignal.value.find((i) => i.key === "ITEM0001")?.trashedAt)
    assert.ok(editToast.value?.undo, "Expected undo callback on trash toast immediately")
    assert.equal(mock.pending.length, 1)
    assert.equal(mock.pending[0]!.method, "items.trash")

    // Reject -> restores trashedAt, clears invalid undo toast, and shows error toast
    mock.transport.fail(mock.pending[0]!.id, { message: "Trash failed" })
    await trashPromise
    assert.equal(itemsSignal.value.find((i) => i.key === "ITEM0001")?.trashedAt, null)
    assert.equal(editToast.value?.message, "Trash failed")
    assert.equal(editToast.value?.undo, undefined)
    assert.equal(activeUndoToast.value, null)

    // restoreItems: optimistic update before IPC resolves, rollback on rejection
    itemsSignal.value = itemsSignal.value.map((i) => (i.key === "ITEM0001" ? { ...i, trashedAt: 1700000000000 } : i))
    const restorePromise = restoreItems(["ITEM0001"])
    assert.equal(itemsSignal.value.find((i) => i.key === "ITEM0001")?.trashedAt, null)
    assert.equal(mock.pending.length, 2)
    assert.equal(mock.pending[1]!.method, "items.restore")

    mock.transport.fail(mock.pending[1]!.id, { message: "Restore failed" })
    await restorePromise
    assert.equal(itemsSignal.value.find((i) => i.key === "ITEM0001")?.trashedAt, 1700000000000)
    assert.equal(editToast.value?.message, "Restore failed")
  } finally {
    mock.cleanup()
  }
})

test("batchOrganizeItems, updateItemState, changeMembership, and deleteNote update immediately and roll back slices on error", async () => {
  const mock = setupDeferredBridge()
  try {
    resetLibraryState()

    // batchOrganizeItems
    const batchPromise = batchOrganizeItems(["ITEM0001", "ITEM0002"], { addTags: ["urgent"], addCollections: ["COL00003"] }, "Tagged")
    assert.ok(itemsSignal.value[0]!.tags.includes("urgent"))
    assert.ok(itemsSignal.value[1]!.tags.includes("urgent"))
    assert.ok(itemsSignal.value[0]!.collectionKeys.includes("COL00003"))
    assert.equal(editToast.value?.message, "Tagged")

    // Concurrent unrelated edit on ITEM0002 (star it) while batchOrganize is in flight
    itemsSignal.value = itemsSignal.value.map((i) => (i.key === "ITEM0002" ? { ...i, starred: true } : i))

    mock.transport.fail(mock.pending[0]!.id, { message: "Batch organize failed" })
    await batchPromise
    assert.deepEqual(itemsSignal.value[0]!.tags, ["ml", "systems"])
    assert.deepEqual(itemsSignal.value[0]!.collectionKeys, ["COL00001"])
    assert.deepEqual(itemsSignal.value[1]!.tags, ["ml"])
    assert.equal(itemsSignal.value[1]!.starred, true, "Unrelated concurrent edit must not be clobbered on rollback")
    assert.equal(editToast.value?.message, "Batch organize failed")

    // updateItemState
    const statePromise = updateItemState("ITEM0001", { starred: true, readStatus: "reading" })
    assert.equal(itemsSignal.value[0]!.starred, true)
    assert.equal(itemsSignal.value[0]!.readStatus, "reading")
    mock.transport.fail(mock.pending[1]!.id, { message: "State update failed" })
    const stateOk = await statePromise
    assert.equal(stateOk, false)
    assert.equal(itemsSignal.value[0]!.starred, false)
    assert.equal(itemsSignal.value[0]!.readStatus, "unread")
    assert.equal(editToast.value?.message, "State update failed")

    // changeMembership via dropItemOnCollection -> immediate undo toast + rollback
    dropItemOnCollection("ITEM0001", "COL00003", false)
    assert.ok(itemsSignal.value[0]!.collectionKeys.includes("COL00003"))
    assert.ok(editToast.value?.undo, "Expected undo callback immediately after optimistic dropItemOnCollection")
    mock.transport.fail(mock.pending[2]!.id, { message: "Organize failed" })
    await new Promise((r) => setTimeout(r, 5))
    assert.deepEqual(itemsSignal.value[0]!.collectionKeys, ["COL00001"])
    assert.equal(editToast.value?.message, "Organize failed")

    // addItemTag (also routes through changeMembership)
    addItemTag("ITEM0001", "optimistic")
    assert.ok(itemsSignal.value[0]!.tags.includes("optimistic"))
    mock.transport.respond(mock.pending[3]!.id, { ok: true })
    await new Promise((r) => setTimeout(r, 5))
    assert.ok(itemsSignal.value[0]!.tags.includes("optimistic"))

    // deleteNote
    const delNotePromise = deleteNote("ITEM0001", "NOTE0001")
    assert.equal(itemsSignal.value[0]!.notes.length, 0)
    mock.transport.fail(mock.pending[4]!.id, { message: "Delete note failed" })
    await delNotePromise
    assert.equal(itemsSignal.value[0]!.notes.length, 1)
    assert.equal(itemsSignal.value[0]!.notes[0]!.key, "NOTE0001")
    assert.equal(editToast.value?.message, "Delete note failed")
  } finally {
    mock.cleanup()
  }
})

test("renameTagGlobal and deleteTagGlobal update items and selectedTags optimistically, gate delete behind confirm, and roll back on error", async () => {
  const mock = setupDeferredBridge()
  try {
    resetLibraryState()
    selectedTags.value = ["ml", "systems"]

    // renameTagGlobal
    const renamePromise = renameTagGlobal("ml", "machine-learning")
    assert.ok(itemsSignal.value[0]!.tags.includes("machine-learning"))
    assert.ok(!itemsSignal.value[0]!.tags.includes("ml"))
    assert.deepEqual(selectedTags.value, ["machine-learning", "systems"])

    mock.transport.fail(mock.pending[0]!.id, { message: "Rename tag failed" })
    const renameOk = await renamePromise
    assert.equal(renameOk, false)
    assert.deepEqual(itemsSignal.value[0]!.tags, ["ml", "systems"])
    assert.deepEqual(selectedTags.value, ["ml", "systems"])
    assert.equal(lastEditError.value, "Rename tag failed")
    assert.equal(editToast.value?.message, "Rename tag failed")

    // deleteTagGlobal must wait for requestConfirm before applying optimistic update
    const deletePromise = deleteTagGlobal("ml")
    assert.ok(confirmDialogState.value, "Expected confirm dialog before optimistic tag deletion")
    assert.ok(itemsSignal.value[0]!.tags.includes("ml"), "Must not mutate before confirm resolves")
    assert.equal(mock.pending.length, 1)

    resolveConfirm(true)
    await new Promise((r) => setTimeout(r, 5))
    assert.ok(!itemsSignal.value[0]!.tags.includes("ml"))
    assert.deepEqual(selectedTags.value, ["systems"])
    assert.equal(mock.pending.length, 2)
    assert.equal(mock.pending[1]!.method, "tags.delete")

    mock.transport.fail(mock.pending[1]!.id, { message: "Delete tag failed" })
    await deletePromise
    assert.deepEqual(itemsSignal.value[0]!.tags, ["ml", "systems"])
    assert.deepEqual(selectedTags.value, ["ml", "systems"])
    assert.equal(editToast.value?.message, "Delete tag failed")
  } finally {
    mock.cleanup()
  }
})

test("attachment mutations (rename, setPrimary, delete) update itemsSignal optimistically and roll back on rejection", async () => {
  const mock = setupDeferredBridge()
  try {
    resetLibraryState()

    // renameAttachmentItem
    const renamePromise = renameAttachmentItem("ATT00001", "revised.pdf")
    assert.equal(itemsSignal.value[0]!.attachments[0]!.title, "revised.pdf")
    mock.transport.fail(mock.pending[0]!.id, { message: "Rename attachment failed" })
    const renamed = await renamePromise
    assert.equal(renamed, false)
    assert.equal(itemsSignal.value[0]!.attachments[0]!.title, "paper.pdf")
    assert.equal(editToast.value?.message, "Rename attachment failed")

    // setPrimaryAttachmentItem
    const primaryPromise = setPrimaryAttachmentItem("ITEM0001", "ATT00002")
    assert.equal(itemsSignal.value[0]!.primaryAttachmentKey, "ATT00002")
    mock.transport.fail(mock.pending[1]!.id, { message: "Primary attachment failed" })
    await primaryPromise
    assert.equal(itemsSignal.value[0]!.primaryAttachmentKey, "ATT00001")
    assert.equal(editToast.value?.message, "Primary attachment failed")

    // deleteAttachmentItem
    const deletePromise = deleteAttachmentItem("ATT00001")
    assert.deepEqual(itemsSignal.value[0]!.attachments.map((a) => a.key), ["ATT00002"])
    assert.equal(itemsSignal.value[0]!.primaryAttachmentKey, null)
    mock.transport.fail(mock.pending[2]!.id, { message: "Delete attachment failed" })
    await deletePromise
    assert.deepEqual(itemsSignal.value[0]!.attachments.map((a) => a.key), ["ATT00001", "ATT00002"])
    assert.equal(itemsSignal.value[0]!.primaryAttachmentKey, "ATT00001")
    assert.equal(editToast.value?.message, "Delete attachment failed")
  } finally {
    mock.cleanup()
  }
})

test("renameCollection and deleteCollection update collectionsSignal/selectedCollectionKey optimistically and roll back on error", async () => {
  const mock = setupDeferredBridge()
  try {
    resetLibraryState()
    selectedCollectionKey.value = "COL00002"

    // renameCollection
    const renamePromise = renameCollection("COL00001", "Core Papers")
    assert.equal(collectionsSignal.value.find((c) => c.key === "COL00001")?.name, "Core Papers")
    mock.transport.fail(mock.pending[0]!.id, { message: "Rename collection failed" })
    const renameOk = await renamePromise
    assert.equal(renameOk, false)
    assert.equal(collectionsSignal.value.find((c) => c.key === "COL00001")?.name, "Reading")
    assert.equal(lastEditError.value, "Rename collection failed")
    assert.equal(editToast.value?.message, "Rename collection failed")

    // deleteCollection waits for confirm before optimistic mutation
    const deletePromise = deleteCollection("COL00001")
    assert.ok(confirmDialogState.value)
    assert.equal(collectionsSignal.value.length, 3)

    resolveConfirm(true)
    await new Promise((r) => setTimeout(r, 5))
    assert.deepEqual(collectionsSignal.value.map((c) => c.key), ["COL00003"])
    assert.deepEqual(itemsSignal.value[0]!.collectionKeys, [])
    assert.deepEqual(itemsSignal.value[1]!.collectionKeys, ["COL00003"])
    assert.equal(selectedCollectionKey.value, "all")

    mock.transport.fail(mock.pending[1]!.id, { message: "Delete collection failed" })
    await deletePromise
    assert.deepEqual(collectionsSignal.value.map((c) => c.key), ["COL00001", "COL00002", "COL00003"])
    assert.deepEqual(itemsSignal.value[0]!.collectionKeys, ["COL00001"])
    assert.deepEqual(itemsSignal.value[1]!.collectionKeys, ["COL00002", "COL00003"])
    assert.equal(selectedCollectionKey.value, "COL00002")
    assert.equal(editToast.value?.message, "Delete collection failed")
  } finally {
    mock.cleanup()
  }
})

test("appendExcerptToNote updates itemsSignal optimistically, reconciles server key, and rolls back on failure", async () => {
  const mock = setupDeferredBridge()
  try {
    resetLibraryState()

    // Existing note: updates immediately before notes.save resolves, rolls back on error
    const appendExistingPromise = appendExcerptToNote("ITEM0001", "NOTE0001", "> Quoted theorem")
    assert.ok(itemsSignal.value[0]!.notes[0]!.markdown?.includes("> Quoted theorem"))
    assert.equal(mock.pending.length, 1)
    assert.equal(mock.pending[0]!.method, "notes.save")

    mock.transport.fail(mock.pending[0]!.id, { message: "Save note failed" })
    const failed = await appendExistingPromise
    assert.equal(failed, null)
    assert.equal(itemsSignal.value[0]!.notes[0]!.markdown, "# Reading Notes\n\nExisting paragraph.")
    assert.equal(editToast.value?.message, "Save note failed")

    // New note: inserts temporary note immediately, swaps key on resolve without duplicates
    const appendNewPromise = appendExcerptToNote("ITEM0001", null, "> Brand new excerpt")
    assert.equal(itemsSignal.value[0]!.notes.length, 2)
    const tempKey = itemsSignal.value[0]!.notes[1]!.key
    assert.ok(tempKey)
    assert.equal(mock.pending.length, 2)

    mock.transport.respond(mock.pending[1]!.id, {
      noteKey: "NOTE-SRV-2",
      title: "Brand new excerpt",
      preview: "Brand new excerpt",
      updatedAt: "2026-02-01",
    })
    const created = await appendNewPromise
    assert.equal(created?.key, "NOTE-SRV-2")
    assert.deepEqual(itemsSignal.value[0]!.notes.map((n) => n.key), ["NOTE0001", "NOTE-SRV-2"])
    assert.ok(itemsSignal.value[0]!.notes[1]!.markdown?.includes("> Brand new excerpt"))

    // New note failure: removes temp note on rollback
    const appendNewFailPromise = appendExcerptToNote("ITEM0001", null, "> Will fail")
    assert.equal(itemsSignal.value[0]!.notes.length, 3)
    mock.transport.fail(mock.pending[2]!.id, { message: "Disk full" })
    const failedNew = await appendNewFailPromise
    assert.equal(failedNew, null)
    assert.deepEqual(itemsSignal.value[0]!.notes.map((n) => n.key), ["NOTE0001", "NOTE-SRV-2"])
    assert.equal(editToast.value?.message, "Disk full")
  } finally {
    mock.cleanup()
  }
})

test("createAnnotation inserts temp highlight immediately, preserves it across loadAnnotations, swaps key cleanly, guards PDF switches, and rolls back with EditToast on error", async () => {
  const mock = setupDeferredBridge()
  try {
    annotations.value = []
    dismissEditToast()

    // Establish active attachment ATT-1
    const load1 = loadAnnotations("ATT-1")
    mock.transport.respond(mock.pending[0]!.id, [
      { key: "ANN-EXISTING", pageIndex: 0, text: "Existing", rects: [[1, 2, 3, 4]], sortIndex: "00000|000000|00000" },
    ])
    await load1
    assert.deepEqual(annotations.value.map((a) => a.key), ["ANN-EXISTING"])

    // Create highlight optimistically -> appears immediately before RPC settles
    const createPromise = createAnnotation({
      attachmentKey: "ATT-1",
      parentItemKey: "ITEM0001",
      color: "#ffd400",
      pageIndex: 0,
      text: "Optimistic highlight",
      rects: [[10, 20, 100, 40]],
    })
    assert.equal(annotations.value.length, 2)
    const tempAnn = annotations.value.find((a) => a.key !== "ANN-EXISTING")
    assert.ok(tempAnn, "Expected temporary annotation immediately in annotations.value")
    assert.equal(tempAnn.text, "Optimistic highlight")
    const createReq = mock.pending[1]!
    assert.equal(createReq.method, "annotations.create")

    // Trigger loadAnnotations while create is in flight -> must NOT drop in-flight temp highlight
    const loadDuringCreate = loadAnnotations("ATT-1")
    const listReq = mock.pending[2]!
    assert.equal(listReq.method, "annotations.list")
    mock.transport.respond(listReq.id, [
      { key: "ANN-EXISTING", pageIndex: 0, text: "Existing", rects: [[1, 2, 3, 4]], sortIndex: "00000|000000|00000" },
    ])
    await loadDuringCreate
    assert.ok(
      annotations.value.some((a) => a.key === tempAnn.key),
      "loadAnnotations must keep in-flight temporary highlights",
    )

    // Resolve annotations.create -> swaps temp key to server key without duplicates
    mock.transport.respond(createReq.id, {
      key: "ANN-SERVER-1",
      type: "highlight",
      color: "#ffd400",
      pageIndex: 0,
      rects: [[10, 20, 100, 40]],
      text: "Optimistic highlight",
      comment: "",
      pageLabel: "1",
      syncState: "dirty",
      updatedAt: 999,
      sortIndex: "00000|000000|00001",
    })
    const resolved = await createPromise
    assert.equal(resolved?.key, "ANN-SERVER-1")
    assert.deepEqual(annotations.value.map((a) => a.key), ["ANN-EXISTING", "ANN-SERVER-1"])

    // Rejection removes temp highlight and displays EditToast
    const failPromise = createAnnotation({
      attachmentKey: "ATT-1",
      parentItemKey: "ITEM0001",
      color: "#5fb236",
      pageIndex: 1,
      text: "Will fail",
      rects: [[5, 5, 50, 15]],
    })
    assert.equal(annotations.value.length, 3)
    const failReq = mock.pending[3]!
    mock.transport.fail(failReq.id, { message: "Annotation write failed" })
    const failResult = await failPromise
    assert.equal(failResult, null)
    assert.deepEqual(annotations.value.map((a) => a.key), ["ANN-EXISTING", "ANN-SERVER-1"])
    assert.equal(editToast.value?.message, "Annotation write failed")

    // Attachment switch guard: switching to ATT-2 while ATT-1 create is in flight must not leak onto ATT-2
    const leakTestPromise = createAnnotation({
      attachmentKey: "ATT-1",
      parentItemKey: "ITEM0001",
      color: "#2ea8e5",
      pageIndex: 0,
      text: "Belongs to ATT-1",
      rects: [[1, 1, 20, 10]],
    })
    const leakReq = mock.pending[4]!

    const switchLoad = loadAnnotations("ATT-2")
    const switchListReq = mock.pending[5]!
    mock.transport.respond(switchListReq.id, [
      { key: "ANN-ATT2", pageIndex: 0, text: "From ATT-2", rects: [[2, 2, 12, 12]], sortIndex: "00000|000000|00000" },
    ])
    await switchLoad
    assert.deepEqual(annotations.value.map((a) => a.key), ["ANN-ATT2"])

    // Resolve ATT-1's in-flight create late -> must not appear in ATT-2
    mock.transport.respond(leakReq.id, {
      key: "ANN-ATT1-LATE",
      type: "highlight",
      color: "#2ea8e5",
      pageIndex: 0,
      rects: [[1, 1, 20, 10]],
      text: "Belongs to ATT-1",
      comment: "",
      pageLabel: "1",
      syncState: "dirty",
      updatedAt: 1000,
      sortIndex: "00000|000000|00002",
    })
    await leakTestPromise
    assert.deepEqual(annotations.value.map((a) => a.key), ["ANN-ATT2"])

    // executeCreateHighlight with default createAnnotation: clears pendingSelection immediately and toasts exact error once
    let clearedPending = false
    const execPromise = executeCreateHighlight({
      attachmentKey: "ATT-2",
      parentItemKey: "ITEM0001",
      color: "#ffd400",
      pendingSelection: {
        pageNum: 1,
        text: "Rapid highlight",
        rects: [[10, 10, 80, 25]],
        pageHeight: 792,
      },
      clearSelection: () => {},
      clearPendingSelection: () => {
        clearedPending = true
      },
    })
    assert.equal(clearedPending, true)
    assert.equal(annotations.value.length, 2)
    const execReq = mock.pending[6]!
    mock.transport.fail(execReq.id, { message: "Specific RPC failure" })
    const execResult = await execPromise
    assert.equal(execResult, null)
    assert.deepEqual(annotations.value.map((a) => a.key), ["ANN-ATT2"])
    assert.equal(editToast.value?.message, "Specific RPC failure")
  } finally {
    await loadAnnotations("")
    mock.cleanup()
  }
})

test("purgeItems removes rows and clears selection immediately after confirm, suppresses duplicate calls, and rolls back without clobbering concurrent edits", async () => {
  const mock = setupDeferredBridge()
  try {
    resetLibraryState()
    itemsSignal.value = [
      makeItem({ key: "ITEM0001", title: "First Trashed", trashedAt: 1700000000000 }),
      makeItem({ key: "ITEM0002", title: "Kept Item", trashedAt: null }),
      makeItem({ key: "ITEM0003", title: "Third Trashed", trashedAt: 1700000000001 }),
    ]
    deskOrderedKeys.value = ["ITEM0001", "ITEM0002", "ITEM0003"]
    toggleDeskSelection("ITEM0001")
    toggleDeskSelection("ITEM0003")
    assert.deepEqual(visibleSelectedItemKeys.value, ["ITEM0001", "ITEM0003"])

    const purgePromise = purgeItems(["ITEM0001", "ITEM0003"])
    assert.ok(confirmDialogState.value, "Expected confirm dialog before optimistic purge")
    assert.equal(itemsSignal.value.length, 3, "Must not purge before confirm resolves")
    assert.equal(mock.pending.length, 0)

    resolveConfirm(true)
    await new Promise((r) => setTimeout(r, 5))

    // Optimistic removal + cleared selection + pending guard active before IPC resolves
    assert.deepEqual(itemsSignal.value.map((i) => i.key), ["ITEM0002"])
    assert.deepEqual(visibleSelectedItemKeys.value, [])
    assert.equal(isPurgePending(["ITEM0001"]), true)
    assert.equal(isPurgePending(["ITEM0003"]), true)
    assert.equal(isPurgePending(["ITEM0002"]), false)
    assert.equal(mock.pending.length, 1)
    assert.equal(mock.pending[0]!.method, "items.purge")

    // Duplicate call for already-pending keys is suppressed (no second IPC call or confirm dialog)
    await purgeItems(["ITEM0001", "ITEM0003"], true)
    assert.equal(mock.pending.length, 1, "Duplicate purge must not fire a second IPC call")

    // Concurrent edit on remaining item while purge is in flight
    itemsSignal.value = itemsSignal.value.map((i) => (i.key === "ITEM0002" ? { ...i, starred: true, title: "Edited Concurrently" } : i))

    // Reject -> restores purged items at snapshot positions while preserving concurrent edit on ITEM0002
    mock.transport.fail(mock.pending[0]!.id, { message: "Purge disk failure" })
    await purgePromise
    assert.deepEqual(itemsSignal.value.map((i) => i.key), ["ITEM0001", "ITEM0002", "ITEM0003"])
    assert.equal(itemsSignal.value[1]!.starred, true, "Concurrent edit on remaining item must survive rollback")
    assert.equal(itemsSignal.value[1]!.title, "Edited Concurrently")
    assert.equal(editToast.value?.message, "Purge disk failure")
    assert.equal(pendingPurgeKeys.value.size, 0, "Pending purge keys must clear in finally")
  } finally {
    mock.cleanup()
  }
})

test("updateItem applies metadata optimistically and rolls back metadata slice without clobbering concurrent edits", async () => {
  const mock = setupDeferredBridge()
  try {
    resetLibraryState()

    const updatePromise = updateItem("ITEM0001", {
      title: "Revised Title",
      venue: "ICML",
      year: 2026,
      authors: ["Grace Hopper"],
    })

    // Immediate optimistic update before IPC resolves
    assert.equal(itemsSignal.value[0]!.title, "Revised Title")
    assert.equal(itemsSignal.value[0]!.venue, "ICML")
    assert.equal(itemsSignal.value[0]!.year, 2026)
    assert.deepEqual(itemsSignal.value[0]!.authors, ["Grace Hopper"])
    assert.equal(mock.pending.length, 1)
    assert.equal(mock.pending[0]!.method, "items.update")

    // Concurrent unrelated edit on same item (star + tag)
    itemsSignal.value = itemsSignal.value.map((i) =>
      i.key === "ITEM0001" ? { ...i, starred: true, tags: [...i.tags, "concurrent"] } : i,
    )

    // Reject -> rolls back metadata fields only, preserves concurrent starred & tags
    mock.transport.fail(mock.pending[0]!.id, { message: "Update failed" })
    const ok = await updatePromise
    assert.equal(ok, false)
    assert.equal(itemsSignal.value[0]!.title, "Optimistic Paper")
    assert.equal(itemsSignal.value[0]!.venue, "NeurIPS")
    assert.equal(itemsSignal.value[0]!.year, 2025)
    assert.deepEqual(itemsSignal.value[0]!.authors, ["Ada Lovelace"])
    assert.equal(itemsSignal.value[0]!.starred, true, "Concurrent starred edit must survive rollback")
    assert.ok(itemsSignal.value[0]!.tags.includes("concurrent"), "Concurrent tag edit must survive rollback")
    assert.equal(lastEditError.value, "Update failed")
    assert.equal(editToast.value?.message, "Update failed")
  } finally {
    mock.cleanup()
  }
})

test("createCollection inserts and selects immediately, reconciles temp key with backend key, preserves user navigation, and rolls back on failure", async () => {
  const mock = setupDeferredBridge()
  try {
    resetLibraryState()
    selectedCollectionKey.value = "COL00001"

    // 1. Synchronous validation for blank name
    const blankRes = await createCollection("   ", null)
    assert.equal(blankRes, null)
    assert.equal(mock.pending.length, 0)
    assert.ok(lastEditError.value)

    // 2. Optimistic create + delta reconciliation while still selected on temp key
    const createPromise = createCollection("Transformers", null)
    assert.equal(collectionsSignal.value.length, 4)
    const tempCol = collectionsSignal.value.find((c) => c.name === "Transformers")
    assert.ok(tempCol, "Expected optimistic collection immediately")
    assert.equal(selectedCollectionKey.value, tempCol.key)
    assert.equal(mock.pending.length, 1)
    assert.equal(mock.pending[0]!.method, "collections.create")

    mock.transport.respond(mock.pending[0]!.id, {
      key: "COL-SRV-10",
      delta: {
        upsertCollections: [{ key: "COL-SRV-10", name: "Transformers", parentKey: null }],
      },
    })
    const createdKey = await createPromise
    assert.equal(createdKey, "COL-SRV-10")
    assert.equal(collectionsSignal.value.filter((c) => c.name === "Transformers").length, 1, "No duplicate collection after reconciliation")
    assert.equal(collectionsSignal.value.some((c) => c.key === tempCol.key), false, "Temporary key must be removed")
    assert.equal(collectionsSignal.value.some((c) => c.key === "COL-SRV-10"), true)
    assert.equal(selectedCollectionKey.value, "COL-SRV-10", "Selection must reconcile from temp key to backend key")

    // 3. Key reconciliation without delta AND user navigated away before resolve
    const createPromise2 = createCollection("Vision", null)
    const tempCol2 = collectionsSignal.value.find((c) => c.name === "Vision")!
    assert.equal(selectedCollectionKey.value, tempCol2.key)
    // User navigates to Archive while IPC is in flight
    selectedCollectionKey.value = "COL00003"
    mock.transport.respond(mock.pending[1]!.id, { key: "COL-SRV-11" })
    const createdKey2 = await createPromise2
    assert.equal(createdKey2, "COL-SRV-11")
    assert.equal(collectionsSignal.value.some((c) => c.key === "COL-SRV-11"), true)
    assert.equal(collectionsSignal.value.some((c) => c.key === tempCol2.key), false)
    assert.equal(selectedCollectionKey.value, "COL00003", "Must not hijack selection if user navigated away")

    // 4. Failure rollback removes temp collection, restores selection, and preserves concurrent collection edits
    selectedCollectionKey.value = "COL00001"
    const failPromise = createCollection("Will Fail", null)
    const failTemp = collectionsSignal.value.find((c) => c.name === "Will Fail")!
    assert.equal(selectedCollectionKey.value, failTemp.key)
    // Concurrent edit to Archive while create is in flight
    collectionsSignal.value = collectionsSignal.value.map((c) =>
      c.key === "COL00003" ? { ...c, name: "Archive Renamed" } : c,
    )
    mock.transport.fail(mock.pending[2]!.id, { message: "Collection create failed" })
    const failKey = await failPromise
    assert.equal(failKey, null)
    assert.equal(collectionsSignal.value.some((c) => c.key === failTemp.key), false)
    assert.equal(selectedCollectionKey.value, "COL00001")
    assert.equal(
      collectionsSignal.value.find((c) => c.key === "COL00003")?.name,
      "Archive Renamed",
      "Concurrent collection edit must survive rollback",
    )
    assert.equal(lastEditError.value, "Collection create failed")
    assert.equal(editToast.value?.message, "Collection create failed")
  } finally {
    mock.cleanup()
  }
})

test("addLinkAttachmentToItem adds link optimistically, reconciles backend key/delta, and rolls back without clobbering concurrent edits", async () => {
  const mock = setupDeferredBridge()
  try {
    resetLibraryState()

    // 1. Synchronous validation for blank URL
    const blankOk = await addLinkAttachmentToItem("ITEM0001", "   ", "Ignored")
    assert.equal(blankOk, false)
    assert.equal(mock.pending.length, 0)

    // 2. Optimistic add + key reconciliation via attachmentKey response (without delta)
    const addPromise = addLinkAttachmentToItem("ITEM0001", "https://example.org/paper", "Project Page")
    assert.equal(itemsSignal.value[0]!.attachments.length, 3)
    const tempLink = itemsSignal.value[0]!.attachments[2]!
    assert.equal(tempLink.linkMode, "linked_url")
    assert.equal(tempLink.url, "https://example.org/paper")
    assert.equal(tempLink.title, "Project Page")
    assert.equal(mock.pending.length, 1)
    assert.equal(mock.pending[0]!.method, "attachments.addLink")

    mock.transport.respond(mock.pending[0]!.id, { attachmentKey: "ATT-LINK-1" })
    const ok1 = await addPromise
    assert.equal(ok1, true)
    assert.equal(itemsSignal.value[0]!.attachments.length, 3)
    assert.equal(itemsSignal.value[0]!.attachments[2]!.key, "ATT-LINK-1")

    // 3. Failure rollback removes temp link while preserving concurrent edit on the same item
    const failPromise = addLinkAttachmentToItem("ITEM0001", "https://bad.example/link", "Broken")
    assert.equal(itemsSignal.value[0]!.attachments.length, 4)
    const failTempKey = itemsSignal.value[0]!.attachments[3]!.key
    // Concurrent edit on ITEM0001
    itemsSignal.value = itemsSignal.value.map((i) => (i.key === "ITEM0001" ? { ...i, starred: true } : i))

    mock.transport.fail(mock.pending[1]!.id, { message: "Invalid link protocol" })
    const failOk = await failPromise
    assert.equal(failOk, false)
    assert.equal(itemsSignal.value[0]!.attachments.some((a) => a.key === failTempKey), false)
    assert.equal(itemsSignal.value[0]!.attachments.length, 3)
    assert.equal(itemsSignal.value[0]!.starred, true, "Concurrent item edit must survive link rollback")
    assert.equal(editToast.value?.message, "Invalid link protocol")
  } finally {
    mock.cleanup()
  }
})

test("attachFileToItem and attachPdfToItem track pending state, suppress duplicate triggers, and clear guards on resolve, cancel, and error", async () => {
  const mock = setupDeferredBridge()
  try {
    resetLibraryState()

    // attachFileToItem: sets pending, suppresses duplicate click, clears on cancel
    const fileP1 = attachFileToItem("ITEM0001")
    assert.equal(isAttachFilePending("ITEM0001"), true)
    assert.equal(isAttachFilePending("ITEM0002"), false)
    assert.equal(mock.pending.length, 1)
    assert.equal(mock.pending[0]!.method, "attachments.addFile")

    await attachFileToItem("ITEM0001")
    assert.equal(mock.pending.length, 1, "Duplicate attachFileToItem must be ignored while in flight")

    mock.transport.respond(mock.pending[0]!.id, { cancelled: true })
    await fileP1
    assert.equal(isAttachFilePending("ITEM0001"), false)
    assert.equal(pendingAttachFileItemKeys.value.size, 0)

    // attachFileToItem: clears pending on error
    const fileP2 = attachFileToItem("ITEM0001")
    assert.equal(isAttachFilePending("ITEM0001"), true)
    mock.transport.fail(mock.pending[1]!.id, { message: "File copy failed" })
    await fileP2
    assert.equal(isAttachFilePending("ITEM0001"), false)
    assert.equal(editToast.value?.message, "File copy failed")

    // attachPdfToItem: sets pending, suppresses duplicate click, clears on resolve and error
    const pdfP1 = attachPdfToItem("ITEM0001")
    assert.equal(isAttachPdfPending("ITEM0001"), true)
    assert.equal(mock.pending.length, 3)
    assert.equal(mock.pending[2]!.method, "attachments.attachPDF")

    await attachPdfToItem("ITEM0001")
    assert.equal(mock.pending.length, 3, "Duplicate attachPdfToItem must be ignored while in flight")

    mock.transport.respond(mock.pending[2]!.id, { cancelled: false, attachmentKey: "ATT-PDF-NEW" })
    await pdfP1
    assert.equal(isAttachPdfPending("ITEM0001"), false)
    assert.equal(pendingAttachPdfItemKeys.value.size, 0)

    const pdfP2 = attachPdfToItem("ITEM0001")
    assert.equal(isAttachPdfPending("ITEM0001"), true)
    mock.transport.fail(mock.pending[3]!.id, { message: "PDF attach failed" })
    await pdfP2
    assert.equal(isAttachPdfPending("ITEM0001"), false)
    assert.equal(editToast.value?.message, "PDF attach failed")
  } finally {
    mock.cleanup()
  }
})

test("toggleAutoExportBib optimistically unbinds, blocks duplicate triggers per collection, and rolls back without clobbering concurrent rules", async () => {
  const mock = setupDeferredBridge()
  try {
    resetLibraryState()
    autoExportBibRules.value = [
      { collectionKey: "COL00001", outputPath: "/tmp/col1.bib", enabled: true },
      { collectionKey: "COL00002", outputPath: "/tmp/col2.bib", enabled: true },
    ]

    // 1. Unbind removes rule optimistically before IPC resolves and blocks duplicate trigger
    const unbindPromise = toggleAutoExportBib("COL00001", true)
    assert.deepEqual(
      autoExportBibRules.value.map((r) => r.collectionKey),
      ["COL00002"],
      "Unbind must remove rule optimistically",
    )
    assert.equal(isAutoExportBibPending("COL00001"), true)
    assert.equal(mock.pending.length, 1)
    assert.equal(mock.pending[0]!.method, "collections.setAutoExportBib")

    await toggleAutoExportBib("COL00001", true)
    assert.equal(mock.pending.length, 1, "Duplicate toggle for same collection must be ignored while pending")

    // Concurrent change to another collection rule while COL00001 unbind is in flight
    autoExportBibRules.value = [
      ...autoExportBibRules.value,
      { collectionKey: "COL00003", outputPath: "/tmp/col3.bib", enabled: true },
    ]

    // Reject -> restores COL00001 at snapshot position while keeping COL00003
    mock.transport.fail(mock.pending[0]!.id, { message: "Unbind failed" })
    await unbindPromise
    assert.deepEqual(
      autoExportBibRules.value.map((r) => r.collectionKey),
      ["COL00001", "COL00002", "COL00003"],
    )
    assert.equal(isAutoExportBibPending("COL00001"), false)
    assert.equal(editToast.value?.message, "Unbind failed")

    // 2. Bind does not mutate before file picker resolves, blocks duplicate triggers, and clears pending on cancel
    const bindPromise = toggleAutoExportBib("all", false)
    assert.equal(isAutoExportBibPending("all"), true)
    assert.equal(autoExportBibRules.value.some((r) => r.collectionKey === "all"), false)
    assert.equal(mock.pending.length, 2)

    await toggleAutoExportBib("all", false)
    assert.equal(mock.pending.length, 2, "Duplicate bind for same collection must be ignored while pending")

    mock.transport.respond(mock.pending[1]!.id, { cancelled: true })
    await bindPromise
    assert.equal(isAutoExportBibPending("all"), false)
    assert.equal(pendingAutoExportBibKeys.value.size, 0)
    assert.equal(autoExportBibRules.value.some((r) => r.collectionKey === "all"), false)
  } finally {
    autoExportBibRules.value = []
    mock.cleanup()
  }
})

test("bulk item helpers deduplicate keys, filter empty/already-trashed entries, forward unknown trash keys, and handle offline and fallback purge paths", async () => {
  const mock = setupDeferredBridge()
  try {
    resetLibraryState()
    itemsSignal.value = [
      makeItem({ key: "ITEM0001", tags: ["ml"], collectionKeys: ["COL00001"], trashedAt: null }),
      makeItem({ key: "ITEM0002", tags: ["ml"], collectionKeys: ["COL00002"], trashedAt: 1700000000000 }),
      makeItem({ key: "ITEM0003", tags: ["systems"], collectionKeys: ["COL00003"], trashedAt: null }),
    ]

    // Empty / already-trashed inputs return early without confirm dialogs, toasts, or bridge requests
    await trashItems(["", "ITEM0002", ""])
    await restoreItems(["", ""])
    await purgeItems(["", ""])
    await batchOrganizeItems(["", ""], { addTags: ["noop"] }, "Should not show")
    assert.equal(confirmDialogState.value, null)
    assert.equal(editToast.value, null)
    assert.equal(mock.pending.length, 0)

    // trashItems: deduplicates, skips already-trashed ITEM0002, preserves unknown key ITEM9999 and order
    const trashPromise = trashItems(["", "ITEM0001", "ITEM0002", "ITEM0001", "ITEM9999", "ITEM9999"])
    assert.ok(itemsSignal.value.find((i) => i.key === "ITEM0001")?.trashedAt)
    assert.equal(itemsSignal.value.find((i) => i.key === "ITEM0002")?.trashedAt, 1700000000000)
    assert.equal(itemsSignal.value.find((i) => i.key === "ITEM0003")?.trashedAt, null)
    assert.equal(mock.pending.length, 1)
    assert.equal(mock.pending[0]!.method, "items.trash")
    assert.deepEqual(mock.pending[0]!.params, { itemKeys: ["ITEM0001", "ITEM9999"] })
    mock.transport.respond(mock.pending[0]!.id, {})
    await trashPromise

    // restoreItems: deduplicates and filters empty strings while preserving order
    const restorePromise = restoreItems(["", "ITEM0002", "ITEM0001", "ITEM0002"])
    assert.equal(itemsSignal.value.find((i) => i.key === "ITEM0001")?.trashedAt, null)
    assert.equal(itemsSignal.value.find((i) => i.key === "ITEM0002")?.trashedAt, null)
    assert.equal(mock.pending.length, 2)
    assert.equal(mock.pending[1]!.method, "items.restore")
    assert.deepEqual(mock.pending[1]!.params, { itemKeys: ["ITEM0002", "ITEM0001"] })
    mock.transport.respond(mock.pending[1]!.id, {})
    await restorePromise

    // batchOrganizeItems: deduplicates and filters empty strings while preserving order
    const organizePromise = batchOrganizeItems(
      ["", "ITEM0003", "ITEM0001", "ITEM0003"],
      { addTags: ["batch"], addCollections: ["COL00003"] },
      "Organized",
    )
    assert.ok(itemsSignal.value.find((i) => i.key === "ITEM0001")?.tags.includes("batch"))
    assert.ok(!itemsSignal.value.find((i) => i.key === "ITEM0002")?.tags.includes("batch"))
    assert.ok(itemsSignal.value.find((i) => i.key === "ITEM0003")?.tags.includes("batch"))
    assert.equal(mock.pending.length, 3)
    assert.equal(mock.pending[2]!.method, "items.batchOrganize")
    assert.deepEqual(mock.pending[2]!.params, {
      itemKeys: ["ITEM0003", "ITEM0001"],
      addCollections: ["COL00003"],
      removeCollections: [],
      addTags: ["batch"],
      removeTags: [],
    })
    mock.transport.respond(mock.pending[2]!.id, {})
    await organizePromise

    // purgeItems (online delta-fallback path): waits for confirm, deduplicates payload, removes items when no delta returned
    const purgeOnlinePromise = purgeItems(["", "ITEM0002", "ITEM0002"])
    assert.ok(confirmDialogState.value, "Expected confirm dialog before purging")
    assert.equal(mock.pending.length, 3)
    resolveConfirm(true)
    await new Promise((r) => setTimeout(r, 5))
    assert.equal(mock.pending.length, 4)
    assert.equal(mock.pending[3]!.method, "items.purge")
    assert.deepEqual(mock.pending[3]!.params, { itemKeys: ["ITEM0002"] })
    mock.transport.respond(mock.pending[3]!.id, {})
    await purgeOnlinePromise
    assert.deepEqual(
      itemsSignal.value.map((i) => i.key),
      ["ITEM0001", "ITEM0003"],
    )

    // purgeItems (offline path): removes matching keys in place without bridge
    setBridgeTransport(null)
    await purgeItems(["", "ITEM0001", "ITEM0001"], true)
    assert.deepEqual(
      itemsSignal.value.map((i) => i.key),
      ["ITEM0003"],
    )
  } finally {
    mock.cleanup()
  }
})

test("bulk item helpers scale linearly across 10,000 items without O(N*K) main-thread stalls", async () => {
  const count = 10_000
  const items: LibraryItem[] = Array.from({ length: count }, (_, idx) =>
    makeItem({
      key: `BULK${String(idx).padStart(5, "0")}`,
      tags: ["ml"],
      collectionKeys: ["COL00001"],
      trashedAt: null,
    }),
  )
  const targetKeys = items.map((item) => item.key)

  setBridgeTransport(null)
  try {
    resetLibraryState()
    itemsSignal.value = items

    const trashStart = performance.now()
    await trashItems(targetKeys)
    const trashMs = performance.now() - trashStart
    assert.equal(itemsSignal.value.filter((item) => item.trashedAt != null).length, count)
    assert.ok(trashMs < 250, `Expected trashItems(10k) to run in linear time (<250ms), took ${trashMs.toFixed(1)}ms`)

    const restoreStart = performance.now()
    await restoreItems(targetKeys)
    const restoreMs = performance.now() - restoreStart
    assert.equal(itemsSignal.value.filter((item) => item.trashedAt == null).length, count)
    assert.ok(restoreMs < 250, `Expected restoreItems(10k) to run in linear time (<250ms), took ${restoreMs.toFixed(1)}ms`)

    const organizeStart = performance.now()
    await batchOrganizeItems(targetKeys, { addTags: ["scaled"] })
    const organizeMs = performance.now() - organizeStart
    assert.equal(itemsSignal.value.filter((item) => item.tags.includes("scaled")).length, count)
    assert.ok(
      organizeMs < 250,
      `Expected batchOrganizeItems(10k) to run in linear time (<250ms), took ${organizeMs.toFixed(1)}ms`,
    )

    const halfKeys = targetKeys.slice(0, count / 2)
    const purgeStart = performance.now()
    await purgeItems(halfKeys, true)
    const purgeMs = performance.now() - purgeStart
    assert.equal(itemsSignal.value.length, count / 2)
    assert.ok(purgeMs < 250, `Expected purgeItems(5k/10k) to run in linear time (<250ms), took ${purgeMs.toFixed(1)}ms`)
  } finally {
    dismissEditToast()
    setBridgeTransport(null)
  }
})
