import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"

const TESTS_DIR = path.dirname(fileURLToPath(import.meta.url))
const WEB_SRC_DIR = path.resolve(TESTS_DIR, "../src")

// Set up minimal browser globals before importing modules that touch bridge.ts / library-data.ts
const memoryStorage = new Map<string, string>()
const storageShim = {
  getItem: (key: string) => memoryStorage.get(key) ?? null,
  setItem: (key: string, value: string) => {
    memoryStorage.set(key, String(value))
  },
  removeItem: (key: string) => {
    memoryStorage.delete(key)
  },
  clear: () => {
    memoryStorage.clear()
  },
}

const fakeDataset: Record<string, string | undefined> = { platform: "macos" }

;(globalThis as Record<string, unknown>).__QUILLORE_DEV_PDF__ = false
;(globalThis as Record<string, unknown>).localStorage = storageShim
;(globalThis as Record<string, unknown>).window = {
  localStorage: storageShim,
  setTimeout: globalThis.setTimeout.bind(globalThis),
  clearTimeout: globalThis.clearTimeout.bind(globalThis),
  navigator: { language: "en-US" },
  location: { search: "" },
  addEventListener: () => {},
  removeEventListener: () => {},
}
if (typeof (globalThis as { document?: unknown }).document === "undefined") {
  ;(globalThis as { document?: unknown }).document = {
    documentElement: {
      dataset: fakeDataset,
      lang: "en",
    },
  }
}
if (typeof (globalThis as { HTMLElement?: unknown }).HTMLElement === "undefined") {
  class FakeHTMLElement {
    tagName: string
    isContentEditable: boolean
    constructor(tagName = "DIV", isContentEditable = false) {
      this.tagName = tagName
      this.isContentEditable = isContentEditable
    }
  }
  ;(globalThis as { HTMLElement?: unknown }).HTMLElement = FakeHTMLElement
}

const editState = await import("../src/edit-state")
const i18n = await import("../src/i18n")
const liveAnnouncer = await import("../src/live-announcer")
const { EditToast } = await import("../src/components/EditToast")
const { onKeyDown } = await import("../src/app")
const state = await import("../src/state")

function walkSourceFiles(dir: string, out: string[] = []): string[] {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name)
    if (entry.isDirectory()) {
      walkSourceFiles(full, out)
    } else if (full.endsWith(".ts") || full.endsWith(".tsx")) {
      out.push(full)
    }
  }
  return out
}

test("src/web/src contains zero window.confirm or window.prompt calls", () => {
  const files = walkSourceFiles(WEB_SRC_DIR)
  const violations: string[] = []
  for (const file of files) {
    const content = fs.readFileSync(file, "utf8")
    if (/\bwindow\.(confirm|prompt)\s*\(/.test(content)) {
      violations.push(path.relative(WEB_SRC_DIR, file))
    }
  }
  assert.deepEqual(violations, [], `Found native dialog calls in: ${violations.join(", ")}`)
})

test("requestConfirm resolves true on confirm, false on cancel, and updates editModalOpen", async () => {
  assert.equal(editState.confirmDialogState.value, null)
  assert.equal(editState.editModalOpen.value, false)

  const first = editState.requestConfirm({
    title: "Delete Tag",
    message: "Remove tag?",
    confirmLabel: "Delete Tag",
    danger: true,
  })
  assert.notEqual(editState.confirmDialogState.value, null)
  assert.equal(editState.confirmDialogState.value?.title, "Delete Tag")
  assert.equal(editState.editModalOpen.value, true)

  editState.resolveConfirm(true)
  assert.equal(await first, true)
  assert.equal(editState.confirmDialogState.value, null)
  assert.equal(editState.editModalOpen.value, false)

  const second = editState.requestConfirm({
    title: "Delete Collection",
    message: "Delete collection?",
    danger: true,
  })
  assert.equal(editState.editModalOpen.value, true)
  editState.resolveConfirm(false)
  assert.equal(await second, false)
  assert.equal(editState.confirmDialogState.value, null)
  assert.equal(editState.editModalOpen.value, false)
})

test("requestConfirm cleanly resolves prior pending confirmation as false when replaced", async () => {
  const first = editState.requestConfirm({
    title: "First",
    message: "First message",
  })
  const firstId = editState.confirmDialogState.value?.id

  const second = editState.requestConfirm({
    title: "Second",
    message: "Second message",
  })
  assert.equal(await first, false)
  assert.notEqual(editState.confirmDialogState.value?.id, firstId)
  assert.equal(editState.confirmDialogState.value?.title, "Second")

  editState.resolveConfirm(true)
  assert.equal(await second, true)
  assert.equal(editState.confirmDialogState.value, null)
})

test("openBatchTagModal and closeBatchTagModal toggle editModalOpen", () => {
  assert.equal(editState.batchTagModalKeys.value, null)
  assert.equal(editState.editModalOpen.value, false)

  editState.openBatchTagModal(["KEY1", "KEY2", "KEY1"])
  assert.deepEqual(editState.batchTagModalKeys.value, ["KEY1", "KEY2"])
  assert.equal(editState.editModalOpen.value, true)

  editState.closeBatchTagModal()
  assert.equal(editState.batchTagModalKeys.value, null)
  assert.equal(editState.editModalOpen.value, false)
})

test("showEditToast persists undoable toasts, runs triggerEditToastUndo once, and keeps timed informational toasts with pause/resume", () => {
  const scheduled: Array<{ fn: () => void; delay: number; cleared: boolean }> = []
  const origSetTimeout = globalThis.setTimeout
  const origClearTimeout = globalThis.clearTimeout
  const origDateNow = Date.now
  const prevLang = i18n.languagePref.value
  const prevPlatform = document.documentElement.dataset.platform

  let now = 1000
  Date.now = () => now
  globalThis.setTimeout = ((fn: () => void, delay?: number) => {
    const entry = { fn, delay: delay ?? 0, cleared: false }
    scheduled.push(entry)
    return entry as unknown as ReturnType<typeof setTimeout>
  }) as typeof setTimeout
  globalThis.clearTimeout = ((handle: unknown) => {
    const entry = handle as { cleared?: boolean } | undefined
    if (entry) entry.cleared = true
  }) as typeof clearTimeout

  try {
    i18n.languagePref.value = "en"
    document.documentElement.dataset.platform = "macos"
    liveAnnouncer.clearAnnouncements()

    // Standard informational toast defaults to 2000ms and supports pause/resume
    editState.showEditToast("Saved")
    assert.equal(editState.editToast.value?.message, "Saved")
    assert.equal(liveAnnouncer.politeAnnouncement.value, "Saved")
    assert.equal(scheduled.length, 1)
    assert.equal(scheduled[0].delay, editState.DEFAULT_TOAST_DURATION_MS)

    // Advance 600ms and pause
    now += 600
    editState.pauseEditToast()
    assert.equal(scheduled[0].cleared, true)
    assert.notEqual(editState.editToast.value, null)

    // Wait 5000ms while paused — toast remains visible
    now += 5000
    assert.notEqual(editState.editToast.value, null)

    // Resume schedules remaining 1400ms
    editState.resumeEditToast()
    assert.equal(scheduled.length, 2)
    assert.equal(scheduled[1].delay, 1400)
    assert.equal(scheduled[1].cleared, false)

    // Adding an undoable toast stacks alongside existing timed toast without scheduling a timer for the undo toast
    let undoCalls = 0
    let undoToastWasClearedBeforeUndo = false
    editState.showEditToast("Moved 2 items to Trash", () => {
      undoCalls += 1
      undoToastWasClearedBeforeUndo = editState.activeUndoToast.value === null
    })
    assert.equal(scheduled[1].cleared, false)
    assert.equal(scheduled.length, 2, "undoable toast must not schedule an auto-dismiss timer")
    assert.equal(editState.editToasts.value.length, 2)
    assert.equal(editState.editToast.value?.message, "Moved 2 items to Trash")
    assert.equal(liveAnnouncer.politeAnnouncement.value, "Moved 2 items to Trash — Undo (⌘Z)")

    // Pause/resume on persistent undo toast does not dismiss or schedule timers
    editState.pauseEditToast()
    editState.resumeEditToast()
    assert.equal(scheduled.length, 2)
    assert.notEqual(editState.editToast.value, null)

    // triggerEditToastUndo clears only the undo toast before invoking undo and only runs once
    assert.equal(editState.triggerEditToastUndo(), true)
    assert.equal(undoCalls, 1)
    assert.equal(undoToastWasClearedBeforeUndo, true)
    assert.equal(editState.activeUndoToast.value, null)
    assert.equal(editState.editToasts.value.length, 1)
    assert.equal(editState.editToast.value?.message, "Saved")
    assert.equal(editState.triggerEditToastUndo(), false)
    assert.equal(undoCalls, 1)

    // Dismiss remaining timed toast to test undo preservation cleanly
    editState.dismissEditToast()
    assert.equal(editState.editToast.value, null)

    // A timed informational toast preserves an active persistent undo toast in the stack
    editState.showEditToast("Persistent undo", () => {
      undoCalls += 1
    })
    assert.equal(scheduled.length, 2)
    editState.showEditToast("Copied")
    assert.equal(editState.editToasts.value.length, 2)
    assert.equal(editState.editToast.value?.message, "Copied")
    assert.equal(editState.editToast.value?.undo, undefined)
    assert.equal(editState.activeUndoToast.value?.message, "Persistent undo")
    assert.equal(scheduled.length, 3)
    assert.equal(scheduled[2].delay, 2000)

    // Fire timer -> dismisses informational toast while keeping persistent undo toast visible
    scheduled[2].fn()
    assert.equal(editState.editToasts.value.length, 1)
    assert.equal(editState.editToast.value?.message, "Persistent undo")
    assert.equal(undoCalls, 1)

    // triggerEditToastUndo still works on the preserved undo toast
    assert.equal(editState.triggerEditToastUndo(), true)
    assert.equal(undoCalls, 2)
    assert.equal(editState.editToast.value, null)

    // triggerEditToastUndo is a no-op when only non-undo toasts exist
    editState.showEditToast("Only info")
    assert.equal(editState.triggerEditToastUndo(), false)
    assert.equal(editState.editToast.value?.message, "Only info")
    scheduled[3].fn()
    assert.equal(editState.editToast.value, null)
  } finally {
    globalThis.setTimeout = origSetTimeout
    globalThis.clearTimeout = origClearTimeout
    Date.now = origDateNow
    i18n.languagePref.value = prevLang
    if (prevPlatform === undefined) delete document.documentElement.dataset.platform
    else document.documentElement.dataset.platform = prevPlatform
    editState.dismissEditToast()
    liveAnnouncer.clearAnnouncements()
  }
})

test("EditToast renders platform shortcut label, aria-keyshortcuts, and invokes triggerEditToastUndo once", () => {
  type AnyVNode = { type: unknown; props: Record<string, unknown> }
  const collect = (node: unknown, out: AnyVNode[] = []): AnyVNode[] => {
    if (Array.isArray(node)) {
      for (const item of node) collect(item, out)
      return out
    }
    if (!node || typeof node !== "object" || !("type" in node) || !("props" in node)) return out
    const vnode = node as AnyVNode
    out.push(vnode)
    if (vnode.props?.children !== undefined) collect(vnode.props.children, out)
    return out
  }

  const prevPlatform = document.documentElement.dataset.platform
  const prevLang = i18n.languagePref.value
  try {
    i18n.languagePref.value = "en"
    document.documentElement.dataset.platform = "windows"

    let undoCount = 0
    editState.showEditToast("Removed from collection", () => {
      undoCount += 1
    })

    const tree = EditToast() as unknown as AnyVNode
    assert.equal(tree.props.className, "edit-toast")
    assert.equal(tree.props.role, undefined)
    assert.equal(tree.props["aria-live"], undefined)

    const nodes = collect(tree)
    const undoBtn = nodes.find((n) => n.type === "button" && n.props["aria-keyshortcuts"] === "Control+Z Meta+Z")
    assert.ok(undoBtn, "expected Undo button with aria-keyshortcuts")
    const kbd = nodes.find((n) => n.type === "kbd")
    assert.ok(kbd, "expected shortcut <kbd> element")
    assert.equal(kbd.props.children, "Ctrl+Z")

    ;(undoBtn.props.onClick as () => void)()
    ;(undoBtn.props.onClick as () => void)()
    assert.equal(undoCount, 1)
    assert.equal(editState.editToast.value, null)
  } finally {
    i18n.languagePref.value = prevLang
    if (prevPlatform === undefined) delete document.documentElement.dataset.platform
    else document.documentElement.dataset.platform = prevPlatform
    editState.dismissEditToast()
  }
})

test("onKeyDown handles Mod+Z for active undo toast and Escape for toast dismissal with proper guards", () => {
  const makeEvent = (overrides: Record<string, unknown>) => {
    let prevented = false
    const ev = {
      defaultPrevented: false,
      metaKey: false,
      ctrlKey: false,
      altKey: false,
      shiftKey: false,
      isComposing: false,
      key: "",
      code: "",
      target: null,
      preventDefault() {
        prevented = true
        ev.defaultPrevented = true
      },
      ...overrides,
    }
    return { ev: ev as unknown as KeyboardEvent, wasPrevented: () => prevented }
  }

  try {
    state.settingsOpen.value = false
    state.commandPaletteOpen.value = false
    state.conflictsModalOpen.value = false
    state.standaloneMode.value = false
    state.deskDrawerMode.value = false
    state.deskDrawerOpen.value = false
    state.clearDeskSelection()

    let undoCount = 0
    editState.showEditToast("Moved to Trash", () => {
      undoCount += 1
    })

    // Ignored when typing in an input, textarea, or contentEditable (CodeMirror)
    const FakeEl = globalThis.HTMLElement as unknown as new (tag: string, editable?: boolean) => HTMLElement
    for (const target of [new FakeEl("INPUT"), new FakeEl("TEXTAREA"), new FakeEl("DIV", true)]) {
      const { ev, wasPrevented } = makeEvent({ metaKey: true, key: "z", target })
      onKeyDown(ev)
      assert.equal(wasPrevented(), false)
      assert.equal(undoCount, 0)
    }

    // Ignored when command palette or modal is open
    state.commandPaletteOpen.value = true
    {
      const { ev, wasPrevented } = makeEvent({ ctrlKey: true, key: "z" })
      onKeyDown(ev)
      assert.equal(wasPrevented(), false)
      assert.equal(undoCount, 0)
    }
    state.commandPaletteOpen.value = false

    // Triggers undo once on Mod+Z when unblocked
    {
      const { ev, wasPrevented } = makeEvent({ metaKey: true, key: "z" })
      onKeyDown(ev)
      assert.equal(wasPrevented(), true)
      assert.equal(undoCount, 1)
      assert.equal(editState.editToast.value, null)
    }

    // Escape already consumed by SlideOverDrawer/modalStack in capture phase does not dismiss toast
    editState.showEditToast("Still visible", () => {})
    {
      const { ev } = makeEvent({ key: "Escape", defaultPrevented: true })
      onKeyDown(ev)
      assert.notEqual(editState.editToast.value, null)
    }

    // Escape is ignored for toast dismissal while command palette or conflicts modal is open
    state.commandPaletteOpen.value = true
    {
      const { ev, wasPrevented } = makeEvent({ key: "Escape" })
      onKeyDown(ev)
      assert.equal(wasPrevented(), false)
      assert.notEqual(editState.editToast.value, null)
    }
    state.commandPaletteOpen.value = false

    // Escape dismisses active toast when nothing else consumes it
    {
      const { ev, wasPrevented } = makeEvent({ key: "Escape" })
      onKeyDown(ev)
      assert.equal(wasPrevented(), true)
      assert.equal(editState.editToast.value, null)
    }

    // Stacked undo + informational toast: Mod+Z triggers undo beneath info toast; Escape dismisses only topmost toast
    let stackedUndoCount = 0
    editState.showEditToast("Trashed 3 items", () => {
      stackedUndoCount += 1
    })
    editState.showEditToast("Copied citation")
    assert.equal(editState.editToasts.value.length, 2)
    {
      const { ev, wasPrevented } = makeEvent({ key: "Escape" })
      onKeyDown(ev)
      assert.equal(wasPrevented(), true)
      assert.equal(editState.editToasts.value.length, 1)
      assert.equal(editState.editToast.value?.message, "Trashed 3 items")
    }
    editState.showEditToast("Copied bibtex")
    assert.equal(editState.editToasts.value.length, 2)
    {
      const { ev, wasPrevented } = makeEvent({ metaKey: true, key: "z" })
      onKeyDown(ev)
      assert.equal(wasPrevented(), true)
      assert.equal(stackedUndoCount, 1)
      assert.equal(editState.activeUndoToast.value, null)
      assert.equal(editState.editToasts.value.length, 1)
      assert.equal(editState.editToast.value?.message, "Copied bibtex")
    }
  } finally {
    state.settingsOpen.value = false
    state.commandPaletteOpen.value = false
    state.conflictsModalOpen.value = false
    state.deskDrawerMode.value = false
    state.deskDrawerOpen.value = false
    state.clearDeskSelection()
    editState.dismissEditToast()
  }
})

test("IngestQueuePill removes 8000ms auto-clear timer and exposes accessible dismiss button when collapsed", () => {
  const source = fs.readFileSync(path.join(WEB_SRC_DIR, "components/IngestQueuePill.tsx"), "utf8")
  assert.equal(/\bsetTimeout\s*\(/.test(source), false, "IngestQueuePill must not auto-clear jobs via setTimeout")
  assert.ok(source.includes("ingest-pill-dismiss"), "IngestQueuePill must render collapsed pill dismiss button")
  assert.ok(source.includes('aria-label={t("dismissIngestQueue")}'), "Dismiss button must have localized aria-label")
  // Ensure dismiss button is a sibling of DisclosureButton, never nested inside it
  const disclosureCloseIdx = source.indexOf("</DisclosureButton>")
  const dismissBtnIdx = source.indexOf("ingest-pill-dismiss")
  assert.ok(disclosureCloseIdx > 0 && dismissBtnIdx > disclosureCloseIdx, "Dismiss button must not be nested inside DisclosureButton")
})

test("PdfView inline alert persists without auto-dismiss timer and exposes accessible close button", () => {
  const source = fs.readFileSync(path.join(WEB_SRC_DIR, "components/PdfView.tsx"), "utf8")
  const styles = fs.readFileSync(path.join(WEB_SRC_DIR, "styles.css"), "utf8")

  assert.equal(
    /setTimeout\s*\([^)]*setNotice\s*\(\s*""\s*\)/.test(source),
    false,
    "PdfView must not auto-clear notice via setTimeout",
  )

  const noticeBlockStart = source.indexOf('className="pdf-inline-notice"')
  assert.ok(noticeBlockStart > 0, "PdfView must render .pdf-inline-notice")
  const noticeBlockEnd = source.indexOf("{findOpen ?", noticeBlockStart)
  assert.ok(noticeBlockEnd > noticeBlockStart, "Expected .pdf-inline-notice block before find bar")
  const noticeBlock = source.slice(noticeBlockStart, noticeBlockEnd)

  assert.ok(noticeBlock.includes("AccessibleIconButton"), ".pdf-inline-notice must render AccessibleIconButton")
  assert.ok(noticeBlock.includes('label={t("close")}'), ".pdf-inline-notice close button must use localized t(\"close\") label")
  assert.ok(noticeBlock.includes('className="pdf-inline-notice-close"'), ".pdf-inline-notice close button must have .pdf-inline-notice-close class")
  assert.ok(noticeBlock.includes('onClick={() => setNotice("")}'), ".pdf-inline-notice close button must clear notice on click")
  assert.ok(noticeBlock.includes('event.key === "Escape"'), ".pdf-inline-notice must support Escape key dismissal")

  const closeRuleMatch = styles.match(/\.pdf-inline-notice-close\s*\{[^}]*\}/)
  assert.ok(closeRuleMatch, "styles.css must define .pdf-inline-notice-close rule")
  assert.ok(closeRuleMatch[0].includes("--target-min"), ".pdf-inline-notice-close must enforce --target-min target size")
})

test("batch toast and confirmation i18n keys are distinct and accurate in English and Chinese", () => {
  const prevLang = i18n.languagePref.value
  try {
    i18n.languagePref.value = "en"
    assert.equal(i18n.t("removedFromCollection", "ML"), "Removed from “ML”")
    assert.equal(i18n.t("batchTagAdded", "llm"), "Added tag #llm")
    assert.equal(i18n.t("batchTagRemoved", "llm"), "Removed tag #llm")
    assert.notEqual(i18n.t("removedFromCollection", "ML"), i18n.t("collectionFallback"))
    assert.notEqual(i18n.t("batchTagAdded", "llm"), i18n.t("tagRenamed"))
    assert.notEqual(i18n.t("batchTagRemoved", "llm"), i18n.t("tagDeleted"))

    i18n.languagePref.value = "zh-Hans"
    assert.equal(i18n.t("removedFromCollection", "机器学习"), "已从「机器学习」移除")
    assert.equal(i18n.t("batchTagAdded", "大模型"), "已添加标签 #大模型")
    assert.equal(i18n.t("batchTagRemoved", "大模型"), "已移除标签 #大模型")
    assert.notEqual(i18n.t("removedFromCollection", "机器学习"), i18n.t("collectionFallback"))
    assert.notEqual(i18n.t("batchTagAdded", "大模型"), i18n.t("tagRenamed"))
    assert.notEqual(i18n.t("batchTagRemoved", "大模型"), i18n.t("tagDeleted"))
  } finally {
    i18n.languagePref.value = prevLang
  }
})

test("editToasts enforces 3-item cap, evicts oldest non-undo toast, replaces older undo only on newer undo, and isolates per-toast pause/resume", () => {
  const scheduled: Array<{ fn: () => void; delay: number; cleared: boolean }> = []
  const origSetTimeout = globalThis.setTimeout
  const origClearTimeout = globalThis.clearTimeout
  const origDateNow = Date.now

  let now = 5000
  Date.now = () => now
  globalThis.setTimeout = ((fn: () => void, delay?: number) => {
    const entry = { fn, delay: delay ?? 0, cleared: false }
    scheduled.push(entry)
    return entry as unknown as ReturnType<typeof setTimeout>
  }) as typeof setTimeout
  globalThis.clearTimeout = ((handle: unknown) => {
    const entry = handle as { cleared?: boolean } | undefined
    if (entry) entry.cleared = true
  }) as typeof clearTimeout

  try {
    editState.dismissEditToast()
    let undo1Calls = 0
    let undo2Calls = 0

    editState.showEditToast("Moved 1 item to Trash", () => {
      undo1Calls += 1
    })
    editState.showEditToast("Copied 1")
    editState.showEditToast("Copied 2")
    assert.equal(editState.editToasts.value.length, 3)
    const idsBeforeEvict = editState.editToasts.value.map((item) => item.id)
    assert.equal(new Set(idsBeforeEvict).size, 3, "each toast must have a unique monotonic id")
    assert.ok(idsBeforeEvict[0]! < idsBeforeEvict[1]! && idsBeforeEvict[1]! < idsBeforeEvict[2]!)

    // Enqueueing a 4th toast evicts the oldest non-undo toast ("Copied 1") and keeps the undo toast
    editState.showEditToast("Copied 3")
    assert.equal(editState.editToasts.value.length, editState.MAX_VISIBLE_TOASTS)
    assert.deepEqual(
      editState.editToasts.value.map((item) => item.message),
      ["Moved 1 item to Trash", "Copied 2", "Copied 3"],
    )
    assert.equal(scheduled[0]!.cleared, true, "evicted toast timer must be cleared")

    // Pausing "Copied 2" does not pause "Copied 3"
    const copied2 = editState.editToasts.value[1]!
    const copied3 = editState.editToasts.value[2]!
    now += 500
    editState.pauseEditToast(copied2.id)
    assert.equal(scheduled[1]!.cleared, true)
    assert.equal(scheduled[2]!.cleared, false)

    // Firing "Copied 3" timer dismisses only "Copied 3"
    scheduled[2]!.fn()
    assert.deepEqual(
      editState.editToasts.value.map((item) => item.message),
      ["Moved 1 item to Trash", "Copied 2"],
    )

    // Resuming "Copied 2" schedules its remaining 1500ms
    now += 3000
    editState.resumeEditToast(copied2.id)
    assert.equal(scheduled.length, 4)
    assert.equal(scheduled[3]!.delay, 1500)

    // A newer undo toast replaces the older undo toast without dropping sibling non-undo toasts
    editState.showEditToast("Removed from collection", () => {
      undo2Calls += 1
    })
    assert.deepEqual(
      editState.editToasts.value.map((item) => item.message),
      ["Copied 2", "Removed from collection"],
    )
    assert.equal(editState.triggerEditToastUndo(), true)
    assert.equal(undo1Calls, 0)
    assert.equal(undo2Calls, 1)
    assert.deepEqual(
      editState.editToasts.value.map((item) => item.message),
      ["Copied 2"],
    )
    assert.equal(copied3.id > copied2.id, true)
  } finally {
    globalThis.setTimeout = origSetTimeout
    globalThis.clearTimeout = origClearTimeout
    Date.now = origDateNow
    editState.dismissEditToast()
  }
})
