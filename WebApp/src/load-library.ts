import { BridgeCallError, bridgeAvailable, callBridge } from "./bridge"
import { t } from "./i18n"
import { collectionsSignal, itemsSignal, libraryPhase, parseLibrarySnapshot, vaultFolderName, vaultName } from "./library-data"
import { clearAllTabs, pruneTabsForItems } from "./state"

function keepSelection(items: { key: string; attachments: { key: string }[]; notes: { key: string }[] }[]): void {
  pruneTabsForItems(items)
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
      clearAllTabs()
      return
    }
    libraryPhase.value = "unconfigured"
  }
}

async function fetchDevSnapshot(): Promise<unknown> {
  const response = await fetch("/__quillore/snapshot")
  if (!response.ok) throw new Error(t("vaultNotConnected"))
  return response.json()
}
