import { effect, signal, type Signal } from "@preact/signals"

/** Create a signal whose stringified value persists to localStorage. */
export function persistedSignal<T>(
  key: string,
  fallback: T,
  deserialize: (raw: string | null) => T,
  serialize: (value: T) => string = String,
): Signal<T> {
  let initial = fallback
  try {
    initial = deserialize(window.localStorage.getItem(key))
  } catch {
    initial = fallback
  }
  const state = signal<T>(initial)
  effect(() => {
    try {
      window.localStorage.setItem(key, serialize(state.value))
    } catch {
      // Ignore storage access failures.
    }
  })
  return state
}

export function persistedBoolSignal(key: string, fallback = false): Signal<boolean> {
  return persistedSignal(key, fallback, (raw) => (raw === null ? fallback : raw === "true"))
}
