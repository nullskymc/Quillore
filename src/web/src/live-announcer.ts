import { signal } from "@preact/signals"

export type AnnouncePoliteness = "polite" | "assertive"

export interface AnnounceOptions {
  politeness?: AnnouncePoliteness
  debounceMs?: number
}

export const ANNOUNCE_DEBOUNCE_MS = 250

export const politeAnnouncement = signal("")
export const assertiveAnnouncement = signal("")

type TimerHandle = ReturnType<typeof globalThis.setTimeout>

interface ChannelState {
  debounceTimer: TimerHandle | null
  rafId: number | null
  fallbackTimer: TimerHandle | null
}

const channels: Record<AnnouncePoliteness, ChannelState> = {
  polite: { debounceTimer: null, rafId: null, fallbackTimer: null },
  assertive: { debounceTimer: null, rafId: null, fallbackTimer: null },
}

function channelSignal(politeness: AnnouncePoliteness) {
  return politeness === "assertive" ? assertiveAnnouncement : politeAnnouncement
}

function cancelPendingFrame(state: ChannelState): void {
  if (state.rafId !== null) {
    if (typeof globalThis.cancelAnimationFrame === "function") {
      globalThis.cancelAnimationFrame(state.rafId)
    }
    state.rafId = null
  }
  if (state.fallbackTimer !== null) {
    globalThis.clearTimeout(state.fallbackTimer)
    state.fallbackTimer = null
  }
}

function cancelChannelTimers(politeness: AnnouncePoliteness): void {
  const state = channels[politeness]
  if (state.debounceTimer !== null) {
    globalThis.clearTimeout(state.debounceTimer)
    state.debounceTimer = null
  }
  cancelPendingFrame(state)
}

function commitAnnouncement(politeness: AnnouncePoliteness, text: string): void {
  const sig = channelSignal(politeness)
  const state = channels[politeness]
  cancelPendingFrame(state)

  if (sig.value === text) {
    sig.value = ""
    if (typeof globalThis.requestAnimationFrame === "function") {
      state.rafId = globalThis.requestAnimationFrame(() => {
        state.rafId = null
        sig.value = text
      })
    } else {
      state.fallbackTimer = globalThis.setTimeout(() => {
        state.fallbackTimer = null
        sig.value = text
      }, 0)
    }
    return
  }

  sig.value = text
}

export function announce(message: string, options?: AnnounceOptions | AnnouncePoliteness): void {
  const politeness: AnnouncePoliteness =
    typeof options === "string" ? options : (options?.politeness ?? "polite")
  const debounceMs = typeof options === "string" ? 0 : Math.max(0, options?.debounceMs ?? 0)
  const trimmed = message.trim()
  if (!trimmed) return

  cancelChannelTimers(politeness)

  if (debounceMs > 0) {
    const state = channels[politeness]
    state.debounceTimer = globalThis.setTimeout(() => {
      state.debounceTimer = null
      commitAnnouncement(politeness, trimmed)
    }, debounceMs)
    return
  }

  commitAnnouncement(politeness, trimmed)
}

export function announcePolite(message: string, debounceMs = 0): void {
  announce(message, { politeness: "polite", debounceMs })
}

export function announceAssertive(message: string, debounceMs = 0): void {
  announce(message, { politeness: "assertive", debounceMs })
}

export function clearAnnouncements(): void {
  cancelChannelTimers("polite")
  cancelChannelTimers("assertive")
  politeAnnouncement.value = ""
  assertiveAnnouncement.value = ""
}
