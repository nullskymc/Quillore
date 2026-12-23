import assert from "node:assert/strict"
import test from "node:test"
import {
  createDraftId,
  createNoteSaveQueue,
  isSameNoteTarget,
  type NoteSaveExecutorInput,
  type NoteSaveExecutorOutput,
} from "../src/lib/noteSaveQueue.ts"

function deferred<T>() {
  let resolve!: (value: T) => void
  let reject!: (reason?: unknown) => void
  const promise = new Promise<T>((res, rej) => {
    resolve = res
    reject = rej
  })
  return { promise, resolve, reject }
}

test("serializes rapid saves on a brand-new note into one create followed by one update", async () => {
  const queue = createNoteSaveQueue()
  const draftId = createDraftId()
  const calls: NoteSaveExecutorInput[] = []
  const firstDeferred = deferred<NoteSaveExecutorOutput>()
  const secondDeferred = deferred<NoteSaveExecutorOutput>()

  const p1 = queue.enqueue(
    { itemKey: "PAPER1", noteKey: null, draftId, markdown: "# Draft v1" },
    (req) => {
      calls.push(req)
      return firstDeferred.promise
    },
  )

  const p2 = queue.enqueue(
    { itemKey: "PAPER1", noteKey: null, draftId, markdown: "# Draft v2" },
    (req) => {
      calls.push(req)
      return secondDeferred.promise
    },
  )

  // Only the first create should be in flight; the second waits for the returned noteKey.
  assert.equal(calls.length, 1)
  assert.equal(calls[0]?.noteKey, null)
  assert.equal(calls[0]?.markdown, "# Draft v1")
  assert.equal(queue.hasPending("PAPER1", null, draftId), true)

  firstDeferred.resolve({ noteKey: "NOTE_CREATED_1", title: "Draft v1" })
  const r1 = await p1
  assert.equal(r1.noteKey, "NOTE_CREATED_1")
  assert.equal(r1.previousNoteKey, null)
  assert.equal(r1.committed, true)
  assert.equal(queue.resolveNoteKey("PAPER1", null, draftId), "NOTE_CREATED_1")

  // Follow-up save must now be in flight with the bound server noteKey (update, not create).
  assert.equal(calls.length, 2)
  assert.equal(calls[1]?.noteKey, "NOTE_CREATED_1")
  assert.equal(calls[1]?.markdown, "# Draft v2")

  secondDeferred.resolve({ noteKey: "NOTE_CREATED_1", title: "Draft v2" })
  const r2 = await p2
  assert.equal(r2.noteKey, "NOTE_CREATED_1")
  assert.equal(r2.previousNoteKey, "NOTE_CREATED_1")
  assert.equal(r2.markdown, "# Draft v2")
  assert.equal(r2.committed, true)
  assert.equal(queue.hasPending("PAPER1", null, draftId), false)
})

test("coalesces multiple edits made during an in-flight save into a single follow-up save", async () => {
  const queue = createNoteSaveQueue()
  const calls: NoteSaveExecutorInput[] = []
  const firstDeferred = deferred<NoteSaveExecutorOutput>()
  const followUpDeferred = deferred<NoteSaveExecutorOutput>()

  const p1 = queue.enqueue(
    { itemKey: "PAPER1", noteKey: "NOTE1", draftId: null, markdown: "v1" },
    (req) => {
      calls.push(req)
      return firstDeferred.promise
    },
  )
  const p2 = queue.enqueue(
    { itemKey: "PAPER1", noteKey: "NOTE1", draftId: null, markdown: "v2" },
    (req) => {
      calls.push(req)
      return followUpDeferred.promise
    },
  )
  const p3 = queue.enqueue(
    { itemKey: "PAPER1", noteKey: "NOTE1", draftId: null, markdown: "v3" },
    (req) => {
      calls.push(req)
      return followUpDeferred.promise
    },
  )
  const p4 = queue.enqueue(
    { itemKey: "PAPER1", noteKey: "NOTE1", draftId: null, markdown: "v4" },
    (req) => {
      calls.push(req)
      return followUpDeferred.promise
    },
  )

  assert.equal(calls.length, 1)
  firstDeferred.resolve({ noteKey: "NOTE1" })
  await p1

  // Only one follow-up save with the latest markdown ("v4").
  assert.equal(calls.length, 2)
  assert.equal(calls[1]?.markdown, "v4")

  followUpDeferred.resolve({ noteKey: "NOTE1" })
  const [r2, r3, r4] = await Promise.all([p2, p3, p4])
  assert.equal(r2.committed, false)
  assert.equal(r3.committed, false)
  assert.equal(r4.committed, true)
  assert.equal(r4.markdown, "v4")
  assert.equal(calls.length, 2)
})

test("aliases bound draft lane so subsequent saves by noteKey serialize on the same lane", async () => {
  const queue = createNoteSaveQueue()
  const draftId = createDraftId()
  const calls: NoteSaveExecutorInput[] = []
  const d1 = deferred<NoteSaveExecutorOutput>()
  const d2 = deferred<NoteSaveExecutorOutput>()
  const d3 = deferred<NoteSaveExecutorOutput>()

  const p1 = queue.enqueue(
    { itemKey: "PAPER1", noteKey: null, draftId, markdown: "create" },
    (req) => {
      calls.push(req)
      return d1.promise
    },
  )
  const p2 = queue.enqueue(
    { itemKey: "PAPER1", noteKey: null, draftId, markdown: "draft-edit-2" },
    (req) => {
      calls.push(req)
      return d2.promise
    },
  )

  d1.resolve({ noteKey: "NOTE99" })
  await p1
  assert.equal(calls.length, 2)
  assert.equal(calls[1]?.noteKey, "NOTE99")

  // While draft-edit-2 is in flight, a save referencing noteKey "NOTE99" directly must wait.
  const p3 = queue.enqueue(
    { itemKey: "PAPER1", noteKey: "NOTE99", draftId: null, markdown: "by-key-edit-3" },
    (req) => {
      calls.push(req)
      return d3.promise
    },
  )
  assert.equal(calls.length, 2)

  d2.resolve({ noteKey: "NOTE99" })
  await p2
  assert.equal(calls.length, 3)
  assert.equal(calls[2]?.markdown, "by-key-edit-3")

  d3.resolve({ noteKey: "NOTE99" })
  await p3
})

test("keeps different note targets independent so one slow save does not block another note", async () => {
  const queue = createNoteSaveQueue()
  const slow = deferred<NoteSaveExecutorOutput>()
  const fast = deferred<NoteSaveExecutorOutput>()
  const started: string[] = []

  const pSlow = queue.enqueue(
    { itemKey: "PAPER1", noteKey: "NOTE_A", draftId: null, markdown: "slow" },
    () => {
      started.push("NOTE_A")
      return slow.promise
    },
  )
  const pFast = queue.enqueue(
    { itemKey: "PAPER1", noteKey: "NOTE_B", draftId: null, markdown: "fast" },
    () => {
      started.push("NOTE_B")
      return fast.promise
    },
  )

  assert.deepEqual(started, ["NOTE_A", "NOTE_B"])
  fast.resolve({ noteKey: "NOTE_B" })
  const fastResult = await pFast
  assert.equal(fastResult.noteKey, "NOTE_B")
  assert.equal(queue.hasPending("PAPER1", "NOTE_A", null), true)
  assert.equal(queue.hasPending("PAPER1", "NOTE_B", null), false)

  slow.resolve({ noteKey: "NOTE_A" })
  await pSlow
})

test("does not bind draftId on failed create and allows retry to succeed", async () => {
  const queue = createNoteSaveQueue()
  const draftId = createDraftId()
  const calls: NoteSaveExecutorInput[] = []

  await assert.rejects(
    queue.enqueue(
      { itemKey: "PAPER1", noteKey: null, draftId, markdown: "first try" },
      (req) => {
        calls.push(req)
        return Promise.reject(new Error("disk full"))
      },
    ),
    /disk full/,
  )

  assert.equal(queue.resolveNoteKey("PAPER1", null, draftId), null)

  const retry = await queue.enqueue(
    { itemKey: "PAPER1", noteKey: null, draftId, markdown: "second try" },
    async (req) => {
      calls.push(req)
      return { noteKey: "NOTE_RETRY" }
    },
  )

  assert.equal(calls.length, 2)
  assert.equal(calls[1]?.noteKey, null)
  assert.equal(retry.noteKey, "NOTE_RETRY")
  assert.equal(queue.resolveNoteKey("PAPER1", null, draftId), "NOTE_RETRY")
})

test("isSameNoteTarget matches by itemKey + noteKey or draftId", () => {
  assert.equal(
    isSameNoteTarget(
      { itemKey: "P1", noteKey: "N1", draftId: null },
      { itemKey: "P1", noteKey: "N1", draftId: null },
    ),
    true,
  )
  assert.equal(
    isSameNoteTarget(
      { itemKey: "P1", noteKey: "N1", draftId: "draft-1" },
      { itemKey: "P1", noteKey: null, draftId: "draft-1" },
    ),
    true,
  )
  assert.equal(
    isSameNoteTarget(
      { itemKey: "P1", noteKey: "N2", draftId: null },
      { itemKey: "P1", noteKey: "N1", draftId: null },
    ),
    false,
  )
  assert.equal(
    isSameNoteTarget(
      { itemKey: "P2", noteKey: "N1", draftId: null },
      { itemKey: "P1", noteKey: "N1", draftId: null },
    ),
    false,
  )
})
