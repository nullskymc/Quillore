export type DeskScrollOptions = {
  focus?: boolean
}

export type DeskScrollHandler = (itemKey: string, options?: DeskScrollOptions) => void

let activeDeskScrollHandler: DeskScrollHandler | null = null

export function registerDeskScrollHandler(handler: DeskScrollHandler): () => void {
  activeDeskScrollHandler = handler
  return () => {
    if (activeDeskScrollHandler === handler) {
      activeDeskScrollHandler = null
    }
  }
}

export function scrollDeskToKey(itemKey: string, options?: DeskScrollOptions): boolean {
  if (!activeDeskScrollHandler) return false
  activeDeskScrollHandler(itemKey, options)
  return true
}
