import { useEffect, useState } from "preact/hooks"

export const NARROW_VIEWPORT_MEDIA_QUERY = "(max-width: 640px)"

function matchesNarrowViewport(): boolean {
  if (typeof window === "undefined" || typeof window.matchMedia !== "function") {
    return false
  }
  return window.matchMedia(NARROW_VIEWPORT_MEDIA_QUERY).matches
}

export function useNarrowViewport(): boolean {
  const [narrow, setNarrow] = useState<boolean>(matchesNarrowViewport)

  useEffect(() => {
    if (typeof window === "undefined" || typeof window.matchMedia !== "function") {
      return
    }
    const media = window.matchMedia(NARROW_VIEWPORT_MEDIA_QUERY)
    const update = () => setNarrow(media.matches)
    update()
    if (typeof media.addEventListener === "function") {
      media.addEventListener("change", update)
      return () => media.removeEventListener("change", update)
    }
    media.addListener(update)
    return () => media.removeListener(update)
  }, [])

  return narrow
}
