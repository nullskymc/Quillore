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

const editState = await import("../src/edit-state")
const i18n = await import("../src/i18n")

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

test("showEditToast uses 6000ms for undoable toasts, 2000ms for standard toasts, and supports pause/resume", () => {
  const scheduled: Array<{ fn: () => void; delay: number; cleared: boolean }> = []
  const origSetTimeout = globalThis.setTimeout
  const origClearTimeout = globalThis.clearTimeout
  const origDateNow = Date.now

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
    // Standard toast defaults to 2000ms
    editState.showEditToast("Saved")
    assert.equal(editState.editToast.value?.message, "Saved")
    assert.equal(scheduled.at(-1)?.delay, 2000)

    // Undoable toast defaults to 6000ms
    let undone = false
    editState.showEditToast("Moved 2 items to Trash", () => {
      undone = true
    })
    assert.equal(editState.editToast.value?.message, "Moved 2 items to Trash")
    assert.equal(scheduled.at(-1)?.delay, 6000)

    // Advance 1500ms and pause
    now += 1500
    editState.pauseEditToast()
    assert.equal(scheduled.at(-1)?.cleared, true)
    assert.notEqual(editState.editToast.value, null)

    // Wait 5000ms while paused — toast remains visible
    now += 5000
    assert.notEqual(editState.editToast.value, null)

    // Resume schedules remaining 4500ms
    editState.resumeEditToast()
    assert.equal(scheduled.at(-1)?.delay, 4500)
    assert.equal(scheduled.at(-1)?.cleared, false)

    // Fire timer -> dismisses toast
    scheduled.at(-1)?.fn()
    assert.equal(editState.editToast.value, null)
    assert.equal(undone, false)

    // Explicit dismiss clears active timer and toast
    editState.showEditToast("Another", () => {})
    const active = scheduled.at(-1)
    editState.dismissEditToast()
    assert.equal(active?.cleared, true)
    assert.equal(editState.editToast.value, null)
  } finally {
    globalThis.setTimeout = origSetTimeout
    globalThis.clearTimeout = origClearTimeout
    Date.now = origDateNow
    editState.dismissEditToast()
  }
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
