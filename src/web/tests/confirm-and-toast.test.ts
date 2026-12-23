import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"

const TESTS_DIR = path.dirname(fileURLToPath(import.meta.url))
const WEB_SRC_DIR = path.resolve(TESTS_DIR, "../src")

function walkTsFiles(dir: string, out: string[] = []): string[] {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name)
    if (entry.isDirectory()) {
      walkTsFiles(full, out)
    } else if (full.endsWith(".ts") || full.endsWith(".tsx")) {
      out.push(full)
    }
  }
  return out.sort()
}

function installBrowserGlobals(): void {
  const storage = new Map<string, string>()
  const fakeStorage = {
    getItem: (key: string) => storage.get(key) ?? null,
    setItem: (key: string, value: string) => {
      storage.set(key, String(value))
    },
    removeItem: (key: string) => {
      storage.delete(key)
    },
    clear: () => {
      storage.clear()
    },
    key: (index: number) => [...storage.keys()][index] ?? null,
    get length() {
      return storage.size
    },
  }
  const g = globalThis as Record<string, unknown>
  g.__QUILLORE_DEV_PDF__ = false
  if (!g.localStorage) {
    g.localStorage = fakeStorage
  }
  if (!g.window) {
    g.window = {
      localStorage: fakeStorage,
      setTimeout: globalThis.setTimeout.bind(globalThis),
      clearTimeout: globalThis.clearTimeout.bind(globalThis),
      addEventListener: () => {},
      removeEventListener: () => {},
      location: { search: "", href: "http://localhost/" },
      navigator: { language: "en-US" },
    }
  }
  if (!g.navigator) {
    g.navigator = { language: "en-US" }
  }
}

test("src/web/src contains zero window.confirm or window.prompt calls", () => {
  const files = walkTsFiles(WEB_SRC_DIR)
  const violations: string[] = []
  for (const file of files) {
    const source = fs.readFileSync(file, "utf8")
    if (/\bwindow\.(confirm|prompt)\b/.test(source)) {
      violations.push(path.relative(WEB_SRC_DIR, file))
    }
  }
  assert.deepEqual(violations, [], `Found native confirm/prompt calls in: ${violations.join(", ")}`)
})

test("requestConfirm and batchTagModal integrate with editModalOpen and resolve cleanly", async () => {
  installBrowserGlobals()
  const editState = await import("../src/edit-state")

  assert.equal(editState.editModalOpen.value, false)

  // Confirm resolution = true
  const firstPromise = editState.requestConfirm({
    title: "Delete Tag",
    message: "Delete tag?",
    confirmLabel: "Delete",
    danger: true,
  })
  assert.equal(editState.confirmDialogState.value?.title, "Delete Tag")
  assert.equal(editState.editModalOpen.value, true)
  editState.resolveConfirmDialog(true)
  assert.equal(await firstPromise, true)
  assert.equal(editState.confirmDialogState.value, null)
  assert.equal(editState.editModalOpen.value, false)

  // Replacing an open confirmation resolves the prior promise as false
  const replacedPromise = editState.requestConfirm({
    title: "First",
    message: "First message",
  })
  const secondPromise = editState.requestConfirm({
    title: "Second",
    message: "Second message",
  })
  assert.equal(await replacedPromise, false)
  assert.equal(editState.confirmDialogState.value?.title, "Second")
  editState.resolveConfirmDialog(false)
  assert.equal(await secondPromise, false)
  assert.equal(editState.editModalOpen.value, false)

  // BatchTagModal toggles editModalOpen
  editState.openBatchTagModal(["ITEM1", "ITEM2"])
  assert.deepEqual(editState.batchTagModalItemKeys.value, ["ITEM1", "ITEM2"])
  assert.equal(editState.editModalOpen.value, true)
  editState.closeBatchTagModal()
  assert.equal(editState.batchTagModalItemKeys.value, null)
  assert.equal(editState.editModalOpen.value, false)
})

test("showEditToast defaults to 2000ms standard / 6000ms undoable and supports pause/resume", async () => {
  installBrowserGlobals()
  const editState = await import("../src/edit-state")

  const origSetTimeout = globalThis.setTimeout
  const origClearTimeout = globalThis.clearTimeout
  const origDateNow = Date.now

  let now = 10_000
  let nextTimerId = 1
  const timers = new Map<number, { delay: number; callback: () => void }>()

  Date.now = () => now
  globalThis.setTimeout = ((cb: () => void, delay?: number) => {
    const id = nextTimerId++
    timers.set(id, { delay: delay ?? 0, callback: cb })
    return id as unknown as ReturnType<typeof setTimeout>
  }) as typeof setTimeout
  globalThis.clearTimeout = ((id?: ReturnType<typeof setTimeout>) => {
    if (id !== undefined) timers.delete(id as unknown as number)
  }) as typeof clearTimeout

  try {
    // Standard toast defaults to 2000ms
    editState.showEditToast("Saved")
    assert.equal(editState.editToast.value?.message, "Saved")
    assert.equal(timers.size, 1)
    assert.equal([...timers.values()][0].delay, editState.DEFAULT_TOAST_DURATION_MS)
    assert.equal(editState.DEFAULT_TOAST_DURATION_MS, 2000)

    // Undoable toast defaults to 6000ms
    let undone = false
    editState.showEditToast("Moved 2 items to Trash", () => {
      undone = true
    })
    assert.equal(timers.size, 1)
    assert.equal([...timers.values()][0].delay, editState.UNDO_TOAST_DURATION_MS)
    assert.equal(editState.UNDO_TOAST_DURATION_MS, 6000)

    // Advance 2500ms and pause
    now += 2500
    editState.pauseEditToast()
    assert.equal(timers.size, 0, "Timer should be cleared while paused")
    assert.ok(editState.editToast.value, "Toast should stay visible while paused")

    // Wait 10 seconds while paused, then resume -> should schedule remaining 3500ms
    now += 10_000
    editState.resumeEditToast()
    assert.equal(timers.size, 1)
    assert.equal([...timers.values()][0].delay, 3500)

    // Firing the resumed timer dismisses the toast
    const [entry] = [...timers.values()]
    entry.callback()
    assert.equal(editState.editToast.value, null)
    assert.equal(undone, false)
  } finally {
    editState.dismissEditToast()
    globalThis.setTimeout = origSetTimeout
    globalThis.clearTimeout = origClearTimeout
    Date.now = origDateNow
  }
})

test("batch toast i18n keys are distinct and localized in Chinese and English", async () => {
  installBrowserGlobals()
  const i18n = await import("../src/i18n")
  const prevLang = i18n.languagePref.value

  try {
    i18n.languagePref.value = "en"
    assert.equal(i18n.t("removedFromCollection", "LLM"), "Removed from “LLM”")
    assert.equal(i18n.t("batchTagAdded", "survey"), "Added tag “survey”")
    assert.equal(i18n.t("batchTagRemoved", "survey"), "Removed tag “survey”")

    i18n.languagePref.value = "zh-Hans"
    assert.equal(i18n.t("removedFromCollection", "LLM"), "已移出「LLM」")
    assert.equal(i18n.t("batchTagAdded", "survey"), "已添加标签「survey」")
    assert.equal(i18n.t("batchTagRemoved", "survey"), "已移除标签「survey」")
  } finally {
    i18n.languagePref.value = prevLang
  }
})
