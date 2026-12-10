import { BridgeCallError, bridgeAvailable, callBridge } from "./bridge"
import { collectionsSignal, itemsSignal, libraryPhase, parseLibrarySnapshot, vaultFolderName, vaultName } from "./library-data"
import { focusedChildKey, selectedItemKey } from "./state"

function keepSelection(items: { key: string; attachments: { key: string }[]; notes: { key: string }[] }[]): void {
  const itemKey = selectedItemKey.value
  const childKey = focusedChildKey.value
  if (!itemKey) return
  const item = items.find((candidate) => candidate.key === itemKey)
  if (!item) {
    selectedItemKey.value = null
    focusedChildKey.value = null
    return
  }
  if (!childKey) return
  const stillThere = item.attachments.some((attachment) => attachment.key === childKey) || item.notes.some((note) => note.key === childKey)
  if (!stillThere) focusedChildKey.value = null
}

export async function refreshLibrary(): Promise<void> {
  try {
    const raw = bridgeAvailable()
      ? await callBridge("library.snapshot", undefined, 30000)
      : await fetchDevSnapshot()
    const snapshot = parseLibrarySnapshot(raw)
    collectionsSignal.value = snapshot.collections
    itemsSignal.value = snapshot.items
    vaultName.value = vaultFolderName(snapshot.vaultRoot)
    libraryPhase.value = "ready"
    keepSelection(snapshot.items)
  } catch (error) {
    const vaultError = error instanceof BridgeCallError && error.category === "vault"
    if (vaultError || !bridgeAvailable()) {
      collectionsSignal.value = []
      itemsSignal.value = []
      vaultName.value = ""
      libraryPhase.value = "unconfigured"
      selectedItemKey.value = null
      focusedChildKey.value = null
      return
    }
    libraryPhase.value = "unconfigured"
  }
}

async function fetchDevSnapshot(): Promise<unknown> {
  const response = await fetch("/__quillore/snapshot")
  if (!response.ok) throw new Error("尚未连接文献库")
  return response.json()
}
