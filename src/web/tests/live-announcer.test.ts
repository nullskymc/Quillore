import assert from "node:assert/strict"
import test from "node:test"
import type { VNode } from "preact"

if (typeof (globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ === "undefined") {
  ;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
}

if (typeof globalThis.window === "undefined") {
  Object.defineProperty(globalThis, "window", {
    configurable: true,
    value: {
      location: { search: "" },
      localStorage: {
        getItem: () => null,
        setItem: () => undefined,
      },
      setTimeout: globalThis.setTimeout.bind(globalThis),
      clearTimeout: globalThis.clearTimeout.bind(globalThis),
    },
  })
}

const {
  ANNOUNCE_DEBOUNCE_MS,
  announce,
  announceAssertive,
  announcePolite,
  assertiveAnnouncement,
  clearAnnouncements,
  politeAnnouncement,
} = await import("../src/live-announcer.ts")
const { LiveAnnouncer } = await import("../src/components/a11y/LiveAnnouncer.tsx")
const { EditToast } = await import("../src/components/EditToast.tsx")
const { dismissEditToast, showEditToast } = await import("../src/edit-state.ts")
const { collectIngestAnnouncements } = await import("../src/components/IngestQueuePill.tsx")
const { collectSyncAnnouncements } = await import("../src/components/Collections.tsx")
const { languagePref } = await import("../src/i18n.ts")

type AnyVNode = VNode<Record<string, unknown>>

function isVNode(node: unknown): node is AnyVNode {
  return Boolean(node && typeof node === "object" && "type" in node && "props" in node)
}

function collectVNodes(node: unknown, out: AnyVNode[] = []): AnyVNode[] {
  if (Array.isArray(node)) {
    for (const item of node) collectVNodes(item, out)
    return out
  }
  if (!isVNode(node)) return out
  out.push(node)
  const children = node.props?.children
  if (children !== undefined) collectVNodes(children, out)
  return out
}

function installFakeRaf() {
  const queue = new Map<number, FrameRequestCallback>()
  let nextId = 1
  const prevRaf = globalThis.requestAnimationFrame
  const prevCancel = globalThis.cancelAnimationFrame

  globalThis.requestAnimationFrame = ((cb: FrameRequestCallback) => {
    const id = nextId++
    queue.set(id, cb)
    return id
  }) as typeof globalThis.requestAnimationFrame

  globalThis.cancelAnimationFrame = ((id: number) => {
    queue.delete(id)
  }) as typeof globalThis.cancelAnimationFrame

  return {
    flush() {
      const entries = [...queue.entries()]
      queue.clear()
      for (const [, cb] of entries) cb(16)
    },
    pendingCount() {
      return queue.size
    },
    restore() {
      globalThis.requestAnimationFrame = prevRaf
      globalThis.cancelAnimationFrame = prevCancel
    },
  }
}

test("LiveAnnouncer renders always-mounted polite status and assertive alert regions inside .sr-only", () => {
  clearAnnouncements()
  const tree = LiveAnnouncer() as AnyVNode

  assert.equal(tree.type, "div")
  assert.equal(tree.props.className, "sr-only")

  const regions = collectVNodes(tree.props.children).filter((n) => n.type === "div")
  assert.equal(regions.length, 2)

  assert.equal(regions[0].props.role, "status")
  assert.equal(regions[0].props["aria-live"], "polite")
  assert.equal(regions[0].props["aria-atomic"], "true")
  assert.equal(regions[0].props.children, "")

  assert.equal(regions[1].props.role, "alert")
  assert.equal(regions[1].props["aria-live"], "assertive")
  assert.equal(regions[1].props["aria-atomic"], "true")
  assert.equal(regions[1].props.children, "")

  announcePolite("Copied citation")
  announceAssertive("Unable to save")

  const updated = LiveAnnouncer() as AnyVNode
  const updatedRegions = collectVNodes(updated.props.children).filter((n) => n.type === "div")
  assert.equal(updatedRegions[0].props.children, "Copied citation")
  assert.equal(updatedRegions[1].props.children, "Unable to save")

  clearAnnouncements()
})

test("announce trims messages, ignores blank strings, and re-announces identical messages on next animation frame", () => {
  clearAnnouncements()
  const raf = installFakeRaf()
  try {
    announce("   ")
    assert.equal(politeAnnouncement.value, "")

    announcePolite("  Copied  ")
    assert.equal(politeAnnouncement.value, "Copied")
    assert.equal(raf.pendingCount(), 0)

    // Identical repeat clears immediately and schedules next animation frame
    announcePolite("Copied")
    assert.equal(politeAnnouncement.value, "")
    assert.equal(raf.pendingCount(), 1)

    raf.flush()
    assert.equal(politeAnnouncement.value, "Copied")
    assert.equal(raf.pendingCount(), 0)

    // New distinct message cancels pending repeat rAF
    announcePolite("Copied")
    assert.equal(politeAnnouncement.value, "")
    assert.equal(raf.pendingCount(), 1)

    announcePolite("Deleted")
    assert.equal(politeAnnouncement.value, "Deleted")
    assert.equal(raf.pendingCount(), 0)

    raf.flush()
    assert.equal(politeAnnouncement.value, "Deleted")
  } finally {
    raf.restore()
    clearAnnouncements()
  }
})

test("announce debounces high-frequency updates by ANNOUNCE_DEBOUNCE_MS and cancels on immediate announce", async () => {
  clearAnnouncements()
  assert.equal(ANNOUNCE_DEBOUNCE_MS, 250)

  announcePolite("1 / 12", 40)
  announcePolite("1 / 5", 40)
  announcePolite("1 / 3", 40)
  assert.equal(politeAnnouncement.value, "")

  await new Promise((resolve) => setTimeout(resolve, 65))
  assert.equal(politeAnnouncement.value, "1 / 3")

  // Immediate announcement cancels pending debounced update
  announcePolite("2 / 3", 40)
  announcePolite("Saved immediately")
  assert.equal(politeAnnouncement.value, "Saved immediately")

  await new Promise((resolve) => setTimeout(resolve, 65))
  assert.equal(politeAnnouncement.value, "Saved immediately")

  clearAnnouncements()
})

test("EditToast omits conditional live-region attributes and showEditToast announces repeated toasts", () => {
  clearAnnouncements()
  dismissEditToast()
  const raf = installFakeRaf()
  try {
    assert.equal(EditToast(), null)

    showEditToast("Copied", undefined, 5000)
    assert.equal(politeAnnouncement.value, "Copied")

    const toastVNode = EditToast() as AnyVNode
    assert.ok(toastVNode)
    assert.equal(toastVNode.props.className, "edit-toast")
    assert.equal(toastVNode.props.role, undefined)
    assert.equal(toastVNode.props["aria-live"], undefined)

    // Repeated identical toast clears and re-announces on next animation frame
    showEditToast("Copied", undefined, 5000)
    assert.equal(politeAnnouncement.value, "")
    raf.flush()
    assert.equal(politeAnnouncement.value, "Copied")
  } finally {
    dismissEditToast()
    raf.restore()
    clearAnnouncements()
  }
})

test("collectIngestAnnouncements emits polite and assertive transitions only when job status changes", () => {
  const prevLang = languagePref.value
  languagePref.value = "en"
  try {
    const first = collectIngestAnnouncements(new Map(), [
      {
        jobId: "j1",
        source: "paper.pdf",
        title: "Attention Is All You Need",
        status: "queued",
        itemKey: null,
        duplicate: false,
        error: null,
      },
    ])
    assert.equal(first.announcements.length, 1)
    assert.equal(first.announcements[0].politeness, "polite")
    assert.match(first.announcements[0].message, /Attention Is All You Need/)

    // Unchanged status produces no duplicate announcement
    const unchanged = collectIngestAnnouncements(first.nextStatuses, [
      {
        jobId: "j1",
        source: "paper.pdf",
        title: "Attention Is All You Need",
        status: "queued",
        itemKey: null,
        duplicate: false,
        error: null,
      },
    ])
    assert.equal(unchanged.announcements.length, 0)

    // Transition to done -> polite; new failed job -> assertive
    const transitioned = collectIngestAnnouncements(unchanged.nextStatuses, [
      {
        jobId: "j1",
        source: "paper.pdf",
        title: "Attention Is All You Need",
        status: "done",
        itemKey: "ITEM1",
        duplicate: false,
        error: null,
      },
      {
        jobId: "j2",
        source: "broken.pdf",
        title: "",
        status: "failed",
        itemKey: null,
        duplicate: false,
        error: "Invalid PDF",
      },
    ])
    assert.equal(transitioned.announcements.length, 2)
    assert.equal(transitioned.announcements[0].politeness, "polite")
    assert.equal(transitioned.announcements[1].politeness, "assertive")
    assert.match(transitioned.announcements[1].message, /broken\.pdf/)
    assert.match(transitioned.announcements[1].message, /Invalid PDF/)
  } finally {
    languagePref.value = prevLang
  }
})

test("collectSyncAnnouncements skips initial mount, deduplicates unchanged states, and uses assertive for sync errors", () => {
  const prevLang = languagePref.value
  languagePref.value = "en"
  try {
    const baseIdle = { state: "idle" as const, lastSyncedAt: 1_000, message: null, conflicts: 0, pending: 0 }

    // Initial mount (prev === null) never announces, even if already syncing, errored, or conflicted
    assert.deepEqual(collectSyncAnnouncements(null, baseIdle), [])
    assert.deepEqual(
      collectSyncAnnouncements(null, { state: "syncing", lastSyncedAt: null, message: null, conflicts: 0, pending: 1 }),
      [],
    )
    assert.deepEqual(
      collectSyncAnnouncements(null, { state: "error", lastSyncedAt: null, message: "Network down", conflicts: 2, pending: 0 }),
      [],
    )

    // idle -> syncing announces politely once; repeated syncing stays silent
    const syncing = { ...baseIdle, state: "syncing" as const }
    assert.deepEqual(collectSyncAnnouncements(baseIdle, syncing), [{ message: "Syncing", politeness: "polite" }])
    assert.deepEqual(collectSyncAnnouncements(syncing, { ...syncing, pending: 3 }), [])

    // syncing -> idle announces completion; subsequent idle ticks/updates stay silent
    const syncedIdle = { ...baseIdle, lastSyncedAt: 2_000 }
    assert.deepEqual(collectSyncAnnouncements(syncing, syncedIdle), [{ message: "Synced just now", politeness: "polite" }])
    assert.deepEqual(collectSyncAnnouncements(syncedIdle, { ...syncedIdle, lastSyncedAt: 62_000, pending: 1 }), [])

    // idle -> offline announces politely once; offline -> idle stays silent (only idle after syncing announces)
    const offline = { ...syncedIdle, state: "offline" as const }
    assert.deepEqual(collectSyncAnnouncements(syncedIdle, offline), [{ message: "Offline", politeness: "polite" }])
    assert.deepEqual(collectSyncAnnouncements(offline, { ...offline }), [])
    assert.deepEqual(collectSyncAnnouncements(offline, syncedIdle), [])

    // error transitions announce assertively with message or fallback; identical error deduplicates; new message re-announces
    const errFallback = { ...syncedIdle, state: "error" as const, message: "   " }
    assert.deepEqual(collectSyncAnnouncements(syncedIdle, errFallback), [{ message: "Sync failed", politeness: "assertive" }])
    assert.deepEqual(collectSyncAnnouncements(errFallback, { ...errFallback, message: null }), [])

    const errTimeout = { ...syncedIdle, state: "error" as const, message: "Request timed out" }
    assert.deepEqual(collectSyncAnnouncements(errFallback, errTimeout), [{ message: "Request timed out", politeness: "assertive" }])
    assert.deepEqual(collectSyncAnnouncements(errTimeout, { ...errTimeout }), [])

    // New conflicts announce politely; unchanged or decreased conflicts stay silent
    const withConflicts = { ...syncedIdle, conflicts: 2 }
    assert.deepEqual(collectSyncAnnouncements(syncedIdle, withConflicts), [{ message: "2 conflicts", politeness: "polite" }])
    assert.deepEqual(collectSyncAnnouncements(withConflicts, { ...withConflicts }), [])
    assert.deepEqual(collectSyncAnnouncements(withConflicts, { ...withConflicts, conflicts: 1 }), [])

    // syncing -> idle with newly discovered conflicts emits both polite announcements
    assert.deepEqual(collectSyncAnnouncements(syncing, { ...syncedIdle, conflicts: 3 }), [
      { message: "Synced just now", politeness: "polite" },
      { message: "3 conflicts", politeness: "polite" },
    ])
  } finally {
    languagePref.value = prevLang
  }
})
