import { modalStack } from "../components/modal-focus"
import { anyEditModalOpen } from "../edit-state"
import { commandPaletteOpen, conflictsModalOpen, settingsOpen } from "../state"

/**
 * Returns true whenever a blocking modal dialog or slide-over drawer is active.
 * Combines `modalStack.hasBlockingLayer()` with synchronous overlay state signals
 * to cover the brief window before layout effects register an overlay.
 */
export function hasBlockingOverlay(): boolean {
  return (
    modalStack.hasBlockingLayer() ||
    settingsOpen.value ||
    anyEditModalOpen() ||
    conflictsModalOpen.value ||
    commandPaletteOpen.value
  )
}

/**
 * Returns true when Cmd/Ctrl+K is allowed to toggle the Command Palette:
 * - Opening: no blocking overlay is active.
 * - Closing: Command Palette is open and is the sole blocking overlay.
 */
export function canToggleCommandPalette(): boolean {
  if (!commandPaletteOpen.value) {
    return !hasBlockingOverlay()
  }
  if (settingsOpen.value || anyEditModalOpen() || conflictsModalOpen.value) {
    return false
  }
  const blockingCount = modalStack.getBlockingLayerCount()
  if (blockingCount > 1) return false
  if (blockingCount === 1 && modalStack.getTopBlockingKind() !== "modal") return false
  return true
}
