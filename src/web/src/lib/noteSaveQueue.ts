import { bridgeAvailable, callBridge } from "../bridge"
import { showEditToast } from "../edit-state"
import { t } from "../i18n"
import { notePreviewFromMarkdown, patchNoteInItem } from "../load-library"
import { MarkdownNoteDocument } from "../markdown/note-document"
import type { Note } from "../types"

export type NoteSaveRequest = {
  itemKey: string
  logicalId: string
  noteKey: string | null
  markdown: string
}

export type NoteSaveResponse = {
  noteKey?: unknown
  key?: unknown
  title?: unknown
  preview?: unknown
  updatedAt?: unknown
}

export type NoteSaveOutcome =
  | {
      ok: true
      skipped: boolean
      itemKey: string
      logicalId: string
      previousNoteKey: string | null
      savedKey: string | null
      markdown: string
      note: Note | null
    }
  | {
      ok: false
      itemKey: string
      logicalId: string
      error: unknown
    }

export type NoteSaveQueueDeps = {
  isBridgeAvailable: () => boolean
  saveNote: (params: Record<string, unknown>) => Promise<NoteSaveResponse>
  patchNote: (itemKey: string, note: Note, previousKey?: string | null) => void
  reportError: (error: unknown) => void
  fallbackTitle: () => string
  today: () => string
}

type QueuedSave = {
  itemKey: string
  logicalId: string
  noteKey: string | null
  markdown: string
  resolvers: Array<(outcome: NoteSaveOutcome) => void>
}

type Lane = {
  laneId: string
  itemKey: string
  logicalId: string
  resolvedNoteKey: string | null
  inFlight: boolean
  inFlightCanceled: boolean
  inFlightMarkdown: string | null
  inFlightResolvers: Array<(outcome: NoteSaveOutcome) => void>
  pending: QueuedSave | null
  drainPromise: Promise<void> | null
}

let draftCounter = 0

/** Generates a unique temporary logical ID for an unsaved new note. */
export function createDraftTargetId(): string {
  draftCounter += 1
  return `draft:${draftCounter}`
}

function makeLaneId(itemKey: string, logicalId: string): string {
  return `${itemKey}::${logicalId}`
}

const defaultDeps: NoteSaveQueueDeps = {
  isBridgeAvailable: () => bridgeAvailable(),
  saveNote: (params) => callBridge("notes.save", params, 20000) as Promise<NoteSaveResponse>,
  patchNote: (itemKey, note, previousKey) => patchNoteInItem(itemKey, note, previousKey),
  reportError: (error) => {
    showEditToast(error instanceof Error ? error.message : t("operationFailed"), undefined, 3200)
  },
  fallbackTitle: () => t("noteFallback"),
  today: () => new Date().toISOString().slice(0, 10),
}

export type NoteSaveCancelTarget = {
  logicalId?: string | null
  noteKey?: string | null
}

export interface NoteSaveQueue {
  enqueue(request: NoteSaveRequest): Promise<NoteSaveOutcome>
  hasPending(itemKey: string, logicalId: string): boolean
  resolveNoteKey(itemKey: string, logicalId: string): string | null
  cancelAndDrainTarget(itemKey: string, target: NoteSaveCancelTarget): Promise<void>
  waitForIdle(): Promise<void>
  reset(): void
}

export function createNoteSaveQueue(overrides?: Partial<NoteSaveQueueDeps>): NoteSaveQueue {
  const deps: NoteSaveQueueDeps = { ...defaultDeps, ...overrides }
  const activeLanes = new Map<string, Lane>()
  const boundNoteKeys = new Map<string, string>()

  function findActiveLane(itemKey: string, logicalId: string, noteKey: string | null): Lane | undefined {
    const direct = activeLanes.get(makeLaneId(itemKey, logicalId))
    if (direct) return direct
    if (noteKey) {
      for (const lane of activeLanes.values()) {
        if (lane.itemKey === itemKey && lane.resolvedNoteKey === noteKey) {
          return lane
        }
      }
    }
    return undefined
  }

  function makeSkippedOutcome(
    itemKey: string,
    logicalId: string,
    previousNoteKey: string | null,
    markdown: string,
  ): NoteSaveOutcome {
    return {
      ok: true,
      skipped: true,
      itemKey,
      logicalId,
      previousNoteKey,
      savedKey: null,
      markdown,
      note: null,
    }
  }

  async function drainLane(lane: Lane): Promise<void> {
    lane.inFlight = true
    try {
      while (lane.pending !== null) {
        const current = lane.pending
        lane.pending = null
        const effectiveNoteKey = lane.resolvedNoteKey ?? current.noteKey ?? null
        lane.inFlightCanceled = false
        lane.inFlightMarkdown = current.markdown
        lane.inFlightResolvers = current.resolvers

        if (!effectiveNoteKey && !current.markdown.trim()) {
          const skippedOutcome = makeSkippedOutcome(current.itemKey, current.logicalId, null, current.markdown)
          const resolvers = lane.inFlightResolvers
          lane.inFlightResolvers = []
          lane.inFlightMarkdown = null
          for (const resolve of resolvers) resolve(skippedOutcome)
          continue
        }

        let outcome: NoteSaveOutcome
        try {
          if (deps.isBridgeAvailable()) {
            const params: Record<string, unknown> = {
              itemKey: current.itemKey,
              markdown: current.markdown,
            }
            if (effectiveNoteKey) params.noteKey = effectiveNoteKey
            const res = await deps.saveNote(params)
            if (lane.inFlightCanceled) {
              outcome = makeSkippedOutcome(current.itemKey, current.logicalId, effectiveNoteKey, current.markdown)
            } else {
              const savedKey =
                typeof res?.noteKey === "string" && res.noteKey
                  ? res.noteKey
                  : typeof res?.key === "string" && res.key
                    ? res.key
                    : effectiveNoteKey
              let patchedNote: Note | null = null
              if (savedKey) {
                lane.resolvedNoteKey = savedKey
                boundNoteKeys.set(lane.laneId, savedKey)
                const parsedDoc = MarkdownNoteDocument.parse(current.markdown)
                const resolvedTitle =
                  typeof res?.title === "string" && res.title.trim()
                    ? res.title.trim()
                    : parsedDoc.title.trim() || deps.fallbackTitle()
                const resolvedPreview =
                  typeof res?.preview === "string" ? res.preview : notePreviewFromMarkdown(current.markdown)
                const resolvedUpdatedAt =
                  typeof res?.updatedAt === "string" && res.updatedAt ? res.updatedAt : deps.today()
                patchedNote = {
                  key: savedKey,
                  title: resolvedTitle,
                  markdown: current.markdown,
                  preview: resolvedPreview,
                  updatedAt: resolvedUpdatedAt,
                }
                deps.patchNote(current.itemKey, patchedNote, effectiveNoteKey)
              }
              outcome = {
                ok: true,
                skipped: false,
                itemKey: current.itemKey,
                logicalId: current.logicalId,
                previousNoteKey: effectiveNoteKey,
                savedKey,
                markdown: current.markdown,
                note: patchedNote,
              }
            }
          } else {
            outcome = lane.inFlightCanceled
              ? makeSkippedOutcome(current.itemKey, current.logicalId, effectiveNoteKey, current.markdown)
              : {
                  ok: true,
                  skipped: false,
                  itemKey: current.itemKey,
                  logicalId: current.logicalId,
                  previousNoteKey: effectiveNoteKey,
                  savedKey: effectiveNoteKey,
                  markdown: current.markdown,
                  note: null,
                }
          }
        } catch (error) {
          if (lane.inFlightCanceled) {
            outcome = makeSkippedOutcome(current.itemKey, current.logicalId, effectiveNoteKey, current.markdown)
          } else {
            deps.reportError(error)
            outcome = {
              ok: false,
              itemKey: current.itemKey,
              logicalId: current.logicalId,
              error,
            }
          }
        }

        lane.inFlightCanceled = false
        const resolvers = lane.inFlightResolvers
        lane.inFlightResolvers = []
        lane.inFlightMarkdown = null
        for (const resolve of resolvers) resolve(outcome)
      }
    } finally {
      lane.inFlight = false
      lane.inFlightCanceled = false
      lane.drainPromise = null
      if (lane.pending === null && activeLanes.get(lane.laneId) === lane) {
        activeLanes.delete(lane.laneId)
      }
    }
  }

  function enqueue(request: NoteSaveRequest): Promise<NoteSaveOutcome> {
    const laneId = makeLaneId(request.itemKey, request.logicalId)
    let lane = findActiveLane(request.itemKey, request.logicalId, request.noteKey)
    if (!lane) {
      const boundKey = request.noteKey ?? boundNoteKeys.get(laneId) ?? null
      lane = {
        laneId,
        itemKey: request.itemKey,
        logicalId: request.logicalId,
        resolvedNoteKey: boundKey,
        inFlight: false,
        inFlightCanceled: false,
        inFlightMarkdown: null,
        inFlightResolvers: [],
        pending: null,
        drainPromise: null,
      }
      activeLanes.set(laneId, lane)
    } else if (request.noteKey && !lane.resolvedNoteKey) {
      lane.resolvedNoteKey = request.noteKey
      boundNoteKeys.set(lane.laneId, request.noteKey)
    }

    return new Promise<NoteSaveOutcome>((resolve) => {
      // If the exact same markdown is already in flight with nothing queued behind it, attach to it.
      if (
        lane.inFlight &&
        !lane.inFlightCanceled &&
        lane.pending === null &&
        lane.inFlightMarkdown === request.markdown
      ) {
        lane.inFlightResolvers.push(resolve)
        return
      }
      if (lane.pending) {
        lane.pending.markdown = request.markdown
        if (request.noteKey && !lane.pending.noteKey) {
          lane.pending.noteKey = request.noteKey
        }
        lane.pending.resolvers.push(resolve)
      } else {
        lane.pending = {
          itemKey: request.itemKey,
          logicalId: request.logicalId,
          noteKey: request.noteKey,
          markdown: request.markdown,
          resolvers: [resolve],
        }
      }
      if (!lane.inFlight) {
        lane.drainPromise = drainLane(lane)
      }
    })
  }

  function hasPending(itemKey: string, logicalId: string): boolean {
    const lane = activeLanes.get(makeLaneId(itemKey, logicalId))
    return Boolean(lane && (lane.inFlight || lane.pending !== null))
  }

  function resolveNoteKey(itemKey: string, logicalId: string): string | null {
    const laneId = makeLaneId(itemKey, logicalId)
    return activeLanes.get(laneId)?.resolvedNoteKey ?? boundNoteKeys.get(laneId) ?? null
  }

  async function cancelAndDrainTarget(itemKey: string, target: NoteSaveCancelTarget): Promise<void> {
    const targetLogicalId = target.logicalId ?? null
    const targetNoteKey = target.noteKey ?? null
    if (!targetLogicalId && !targetNoteKey) return

    const itemPrefix = `${itemKey}::`
    for (const [laneKey, boundKey] of [...boundNoteKeys.entries()]) {
      if (!laneKey.startsWith(itemPrefix)) continue
      const matchesLogical = targetLogicalId !== null && laneKey === makeLaneId(itemKey, targetLogicalId)
      const matchesNote = targetNoteKey !== null && (boundKey === targetNoteKey || laneKey === makeLaneId(itemKey, targetNoteKey))
      if (matchesLogical || matchesNote) {
        boundNoteKeys.delete(laneKey)
      }
    }

    const matchedLanes: Lane[] = []
    for (const lane of activeLanes.values()) {
      if (lane.itemKey !== itemKey) continue
      const matchesLogical = targetLogicalId !== null && lane.logicalId === targetLogicalId
      const matchesNote =
        targetNoteKey !== null &&
        (lane.resolvedNoteKey === targetNoteKey ||
          lane.logicalId === targetNoteKey ||
          lane.pending?.noteKey === targetNoteKey)
      if (!matchesLogical && !matchesNote) continue

      if (lane.pending !== null) {
        const dropped = lane.pending
        lane.pending = null
        const outcome = makeSkippedOutcome(
          dropped.itemKey,
          dropped.logicalId,
          lane.resolvedNoteKey ?? dropped.noteKey,
          dropped.markdown,
        )
        for (const resolve of dropped.resolvers) resolve(outcome)
      }
      if (lane.inFlight) {
        lane.inFlightCanceled = true
      }
      matchedLanes.push(lane)
    }

    const drainPromises = matchedLanes
      .map((lane) => lane.drainPromise)
      .filter((p): p is Promise<void> => p !== null)
    if (drainPromises.length > 0) {
      await Promise.all(drainPromises)
    }
  }

  async function waitForIdle(): Promise<void> {
    while (activeLanes.size > 0) {
      const promises = [...activeLanes.values()]
        .map((lane) => lane.drainPromise)
        .filter((p): p is Promise<void> => p !== null)
      if (promises.length === 0) break
      await Promise.all(promises)
    }
  }

  function reset(): void {
    activeLanes.clear()
    boundNoteKeys.clear()
  }

  return {
    enqueue,
    hasPending,
    resolveNoteKey,
    cancelAndDrainTarget,
    waitForIdle,
    reset,
  }
}

export const noteSaveQueue = createNoteSaveQueue()
