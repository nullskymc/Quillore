import type { ComponentType } from "preact"
import type { NotionNoteEditor as NotionNoteEditorComponent } from "../components/NotionNoteEditor"

export interface PrefetchableLoader<T> {
  /** Returns the deduplicated module promise; resets on failure so retries succeed. */
  load: () => Promise<T>
  /** Starts loading in the background without triggering unhandled rejections. */
  prefetch: () => Promise<T | undefined>
}

export function createPrefetchableLoader<T>(importer: () => Promise<T>): PrefetchableLoader<T> {
  let pending: Promise<T> | null = null

  const load = (): Promise<T> => {
    if (!pending) {
      pending = importer().catch((error: unknown) => {
        pending = null
        throw error
      })
    }
    return pending
  }

  const prefetch = (): Promise<T | undefined> => load().catch(() => undefined)

  return { load, prefetch }
}

const settingsPanelLoader = createPrefetchableLoader<ComponentType<Record<string, never>>>(() =>
  import("../components/Settings").then((m) => m.SettingsPanel),
)
const addItemModalLoader = createPrefetchableLoader<ComponentType<Record<string, never>>>(() =>
  import("../components/ItemModals").then((m) => m.AddItemModal),
)
const editItemModalLoader = createPrefetchableLoader<ComponentType<Record<string, never>>>(() =>
  import("../components/ItemModals").then((m) => m.EditItemModal),
)
const collectionModalLoader = createPrefetchableLoader<ComponentType<Record<string, never>>>(() =>
  import("../components/ItemModals").then((m) => m.CollectionModal),
)
const tagModalLoader = createPrefetchableLoader<ComponentType<Record<string, never>>>(() =>
  import("../components/ItemModals").then((m) => m.TagModal),
)
const batchTagModalLoader = createPrefetchableLoader<ComponentType<Record<string, never>>>(() =>
  import("../components/BatchTagModal").then((m) => m.BatchTagModal),
)
const conflictsModalLoader = createPrefetchableLoader<ComponentType<Record<string, never>>>(() =>
  import("../components/ConflictsModal").then((m) => m.ConflictsModal),
)
const commandPaletteLoader = createPrefetchableLoader<ComponentType<Record<string, never>>>(() =>
  import("../components/CommandPalette").then((m) => m.CommandPalette),
)
const onboardingLoader = createPrefetchableLoader<ComponentType<{ preview?: string | null; onDone: () => void }>>(() =>
  import("../components/Onboarding").then((m) => m.Onboarding),
)
const notionNoteEditorLoader = createPrefetchableLoader<typeof NotionNoteEditorComponent>(() =>
  import("../components/NotionNoteEditor").then((m) => m.NotionNoteEditor),
)

export const loadSettingsPanel = settingsPanelLoader.load
export const prefetchSettingsPanel = () => {
  void settingsPanelLoader.prefetch()
}

export const loadAddItemModal = addItemModalLoader.load
export const prefetchAddItemModal = () => {
  void addItemModalLoader.prefetch()
}

export const loadEditItemModal = editItemModalLoader.load
export const prefetchEditItemModal = () => {
  void editItemModalLoader.prefetch()
}

export const loadCollectionModal = collectionModalLoader.load
export const loadTagModal = tagModalLoader.load
export const loadBatchTagModal = batchTagModalLoader.load
export const loadConflictsModal = conflictsModalLoader.load

export const loadCommandPalette = commandPaletteLoader.load
export const prefetchCommandPalette = () => {
  void commandPaletteLoader.prefetch()
}

export const loadOnboarding = onboardingLoader.load

export const loadNotionNoteEditor = notionNoteEditorLoader.load
export const prefetchNotionNoteEditor = () => {
  void notionNoteEditorLoader.prefetch()
}
