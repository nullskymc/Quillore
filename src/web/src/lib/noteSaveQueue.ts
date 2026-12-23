export type NoteTarget = {
  itemKey: string
  noteKey: string | null
  draftId: string | null
}

export type NoteSavePayload = {
  itemKey: string
  noteKey: string | null
  draftId: string | null
  markdown: string
}

export type NoteSaveExecutorInput = {
  itemKey: string
  noteKey: string | null
  markdown: string
}

export type NoteSaveExecutorOutput = {
  noteKey: string | null
  title?: string | null
  preview?: string | null
  updatedAt?: string | null
}

export type NoteSaveResult = {
  itemKey: string
  noteKey: string | null
  previousNoteKey: string | null
  draftId: string | null
  markdown: string
  title: string | null
  preview: string | null
  updatedAt: string | null
  /** True for the request that actually ran (or the latest coalesced request); false if superseded. */
  committed: boolean
}

export type NoteSaveExecutor = (input: NoteSaveExecutorInput) => Promise<NoteSaveExecutorOutput>

type Waiter = {
  resolve: (result: NoteSaveResult) => void
  reject: (error: unknown) => void
}

type PendingEntry = {
  markdown: string
  executor: NoteSaveExecutor
  waiters: Waiter[]
}

type Lane = {
  itemKey: string
  draftId: string | null
  resolvedNoteKey: string | null
  lastSavedMarkdown: string | null
  inFlight: boolean
  pending: PendingEntry | null
}

let draftCounter = 0

export function createDraftId(): string {
  draftCounter += 1
  return `draft-${draftCounter}`
}

export function isSameNoteTarget(current: NoteTarget, target: NoteTarget): boolean {
  if (current.itemKey !== target.itemKey) return false
  if (target.noteKey && current.noteKey === target.noteKey) return true
  if (target.draftId && current.draftId === target.draftId) return true
  return false
}

function noteLaneKey(itemKey: string, noteKey: string): string {
  return `${itemKey}::note:${noteKey}`
}

function draftLaneKey(itemKey: string, draftId: string): string {
  return `${itemKey}::draft:${draftId}`
}

export interface NoteSaveQueue {
  enqueue(payload: NoteSavePayload, executor: NoteSaveExecutor): Promise<NoteSaveResult>
  resolveNoteKey(itemKey: string, noteKey: string | null, draftId: string | null): string | null
  hasPending(itemKey: string, noteKey: string | null, draftId: string | null): boolean
  reset(): void
}

export function createNoteSaveQueue(): NoteSaveQueue {
  const lanes = new Map<string, Lane>()
  const draftToNoteKey = new Map<string, string>()

  function resolveNoteKey(itemKey: string, noteKey: string | null, draftId: string | null): string | null {
    if (noteKey) return noteKey
    if (draftId) {
      return draftToNoteKey.get(draftLaneKey(itemKey, draftId)) ?? null
    }
    return null
  }

  function getOrCreateLane(itemKey: string, noteKey: string | null, draftId: string | null): Lane {
    const resolvedKey = resolveNoteKey(itemKey, noteKey, draftId)
    const dKey = draftId ? draftLaneKey(itemKey, draftId) : null
    const nKey = resolvedKey ? noteLaneKey(itemKey, resolvedKey) : null

    const existing = (nKey ? lanes.get(nKey) : undefined) ?? (dKey ? lanes.get(dKey) : undefined)
    if (existing) {
      if (resolvedKey && !existing.resolvedNoteKey) {
        existing.resolvedNoteKey = resolvedKey
      }
      if (draftId && !existing.draftId) {
        existing.draftId = draftId
      }
      if (nKey) lanes.set(nKey, existing)
      if (dKey) lanes.set(dKey, existing)
      return existing
    }

    const lane: Lane = {
      itemKey,
      draftId,
      resolvedNoteKey: resolvedKey,
      lastSavedMarkdown: null,
      inFlight: false,
      pending: null,
    }
    if (nKey) lanes.set(nKey, lane)
    if (dKey) lanes.set(dKey, lane)
    return lane
  }

  function drain(lane: Lane): void {
    if (lane.inFlight || !lane.pending) return
    const next = lane.pending
    lane.pending = null

    if (lane.resolvedNoteKey && lane.lastSavedMarkdown === next.markdown) {
      const skippedResult: NoteSaveResult = {
        itemKey: lane.itemKey,
        noteKey: lane.resolvedNoteKey,
        previousNoteKey: lane.resolvedNoteKey,
        draftId: lane.draftId,
        markdown: next.markdown,
        title: null,
        preview: null,
        updatedAt: null,
        committed: false,
      }
      for (const waiter of next.waiters) waiter.resolve(skippedResult)
      drain(lane)
      return
    }

    lane.inFlight = true
    const previousNoteKey = lane.resolvedNoteKey

    void next
      .executor({
        itemKey: lane.itemKey,
        noteKey: previousNoteKey,
        markdown: next.markdown,
      })
      .then(
        (output) => {
          const savedKey = output.noteKey ?? previousNoteKey
          if (savedKey) {
            lane.resolvedNoteKey = savedKey
            lanes.set(noteLaneKey(lane.itemKey, savedKey), lane)
            if (lane.draftId) {
              draftToNoteKey.set(draftLaneKey(lane.itemKey, lane.draftId), savedKey)
            }
          }
          lane.lastSavedMarkdown = next.markdown
          lane.inFlight = false
          drain(lane)
          const baseResult: NoteSaveResult = {
            itemKey: lane.itemKey,
            noteKey: savedKey,
            previousNoteKey,
            draftId: lane.draftId,
            markdown: next.markdown,
            title: output.title ?? null,
            preview: output.preview ?? null,
            updatedAt: output.updatedAt ?? null,
            committed: true,
          }
          next.waiters.forEach((waiter, idx) => {
            waiter.resolve(idx === next.waiters.length - 1 ? baseResult : { ...baseResult, committed: false })
          })
        },
        (error: unknown) => {
          lane.inFlight = false
          drain(lane)
          for (const waiter of next.waiters) {
            waiter.reject(error)
          }
        },
      )
  }

  function enqueue(payload: NoteSavePayload, executor: NoteSaveExecutor): Promise<NoteSaveResult> {
    const lane = getOrCreateLane(payload.itemKey, payload.noteKey, payload.draftId)
    return new Promise<NoteSaveResult>((resolve, reject) => {
      const waiter: Waiter = { resolve, reject }
      if (lane.pending) {
        lane.pending.markdown = payload.markdown
        lane.pending.executor = executor
        lane.pending.waiters.push(waiter)
      } else {
        lane.pending = {
          markdown: payload.markdown,
          executor,
          waiters: [waiter],
        }
      }
      drain(lane)
    })
  }

  function hasPending(itemKey: string, noteKey: string | null, draftId: string | null): boolean {
    const resolvedKey = resolveNoteKey(itemKey, noteKey, draftId)
    const lane =
      (resolvedKey ? lanes.get(noteLaneKey(itemKey, resolvedKey)) : undefined) ??
      (draftId ? lanes.get(draftLaneKey(itemKey, draftId)) : undefined)
    return Boolean(lane && (lane.inFlight || lane.pending))
  }

  function reset(): void {
    lanes.clear()
    draftToNoteKey.clear()
  }

  return {
    enqueue,
    resolveNoteKey,
    hasPending,
    reset,
  }
}

export const sharedNoteSaveQueue = createNoteSaveQueue()
