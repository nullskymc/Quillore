import { computed, signal } from "@preact/signals"
import { useCallback, useLayoutEffect, useRef, useState } from "preact/hooks"

export type PresenceState = "open" | "closing"

export interface UseAnimatedPresenceOptions {
  /** Bounded fallback timeout (ms) in case animationend does not fire. Defaults to 300ms. */
  timeoutMs?: number
  /**
   * When true, tracks this overlay's closing phase in `hasClosingOccludingOverlay`
   * so native macOS PdfView stays occluded until exit choreography finishes.
   */
  trackOcclusion?: boolean
}

export interface AnimatedPresenceResult {
  mounted: boolean
  state: PresenceState
  onAnimationEnd: (event: AnimationEvent) => void
  onTransitionEnd: (event: TransitionEvent) => void
}

const DEFAULT_EXIT_TIMEOUT_MS = 300

const closingOccludingOverlayCount = signal(0)

/** True while any modal, drawer, or context menu is playing its exit animation. */
export const hasClosingOccludingOverlay = computed(() => closingOccludingOverlayCount.value > 0)

export function prefersReducedMotion(): boolean {
  if (typeof window === "undefined" || typeof window.matchMedia !== "function") {
    return false
  }
  return window.matchMedia("(prefers-reduced-motion: reduce)").matches
}

function noopAnimationEnd(_event: AnimationEvent): void {}
function noopTransitionEnd(_event: TransitionEvent): void {}

function isInsidePreactRender(): boolean {
  try {
    useRef<null>(null)
    return true
  } catch {
    return false
  }
}

export function useAnimatedPresence(
  open: boolean,
  options?: UseAnimatedPresenceOptions,
): AnimatedPresenceResult {
  if (!isInsidePreactRender()) {
    return {
      mounted: open,
      state: open ? "open" : "closing",
      onAnimationEnd: noopAnimationEnd,
      onTransitionEnd: noopTransitionEnd,
    }
  }

  const timeoutMs = options?.timeoutMs ?? DEFAULT_EXIT_TIMEOUT_MS
  const trackOcclusion = options?.trackOcclusion ?? false

  const [stayMounted, setStayMounted] = useState(open)
  const openRef = useRef(open)
  openRef.current = open
  const timerRef = useRef<ReturnType<typeof setTimeout> | null>(null)

  const reducedMotion = prefersReducedMotion()
  const mounted = open ? true : !reducedMotion && stayMounted
  const state: PresenceState = open ? "open" : "closing"

  const clearFallbackTimer = useCallback(() => {
    if (timerRef.current !== null) {
      clearTimeout(timerRef.current)
      timerRef.current = null
    }
  }, [])

  useLayoutEffect(() => {
    clearFallbackTimer()
    if (open) {
      setStayMounted(true)
      return
    }
    if (reducedMotion) {
      setStayMounted(false)
      return
    }
    if (!stayMounted) {
      return
    }
    timerRef.current = setTimeout(() => {
      timerRef.current = null
      if (!openRef.current) {
        setStayMounted(false)
      }
    }, timeoutMs)
    return clearFallbackTimer
  }, [open, reducedMotion, stayMounted, timeoutMs, clearFallbackTimer])

  const isClosingOccluding = trackOcclusion && mounted && state === "closing"
  useLayoutEffect(() => {
    if (!isClosingOccluding) return
    closingOccludingOverlayCount.value += 1
    return () => {
      closingOccludingOverlayCount.value = Math.max(0, closingOccludingOverlayCount.value - 1)
    }
  }, [isClosingOccluding])

  const onAnimationEnd = useCallback(
    (event: AnimationEvent) => {
      if (openRef.current) return
      if (event.target !== event.currentTarget) return
      clearFallbackTimer()
      setStayMounted(false)
    },
    [clearFallbackTimer],
  )

  const onTransitionEnd = useCallback(
    (event: TransitionEvent) => {
      if (openRef.current) return
      if (event.target !== event.currentTarget) return
      clearFallbackTimer()
      setStayMounted(false)
    },
    [clearFallbackTimer],
  )

  return { mounted, state, onAnimationEnd, onTransitionEnd }
}

/**
 * Retains the last non-nullish value while `retain` is true so nullable-signal
 * overlays keep rendering their visible content during the `"closing"` phase.
 */
export function usePresenceSnapshot<T>(value: T | null | undefined, retain = true): T | null {
  if (!isInsidePreactRender()) {
    return value ?? null
  }
  const snapshotRef = useRef<T | null>(value ?? null)
  if (value !== null && value !== undefined) {
    snapshotRef.current = value
  } else if (!retain) {
    snapshotRef.current = null
  }
  return value ?? (retain ? snapshotRef.current : null)
}
