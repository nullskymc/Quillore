import type { ComponentChildren, ComponentType } from "preact"
import { useEffect, useRef, useState } from "preact/hooks"
import { PaneErrorBoundary, PaneErrorFallback, type PaneErrorBoundaryVariant } from "./PaneErrorBoundary"

export type LazyOverlayProps<P extends object = Record<string, never>> = {
  /** Whether the overlay is currently active/open. Dynamic import starts on first true. */
  active: boolean
  /** Dynamic loader returning the component to mount once resolved. */
  load: () => Promise<ComponentType<P>>
  /** Name reported to PaneErrorBoundary / PaneErrorFallback diagnostics. */
  paneName: string
  /** Fallback visual variant when chunk loading or rendering fails. */
  variant?: PaneErrorBoundaryVariant
  /** Optional dismiss handler wired to error fallback / boundary. */
  onDismiss?: () => void
  /** Optional fallback rendered while the chunk is loading for the first time. */
  loadingFallback?: ComponentChildren
  /** Optional props forwarded to the loaded component. */
  componentProps?: P
}

/**
 * Dynamically imports an overlay component on first activation and keeps it
 * mounted after loading so `usePresenceSnapshot` and `ModalDialog` exit
 * animations and focus restoration run identically to eager mounts.
 */
export function LazyOverlay<P extends object = Record<string, never>>({
  active,
  load,
  paneName,
  variant = "modal",
  onDismiss,
  loadingFallback = null,
  componentProps,
}: LazyOverlayProps<P>) {
  const [LoadedComponent, setLoadedComponent] = useState<ComponentType<P> | null>(null)
  const [loadError, setLoadError] = useState<unknown | null>(null)
  const [attempt, setAttempt] = useState(0)
  const loadRef = useRef(load)
  loadRef.current = load

  useEffect(() => {
    if (!active && loadError !== null) {
      setLoadError(null)
    }
  }, [active, loadError])

  useEffect(() => {
    if (!active || LoadedComponent || loadError !== null) return
    let cancelled = false
    void loadRef
      .current()
      .then((Component) => {
        if (!cancelled) {
          setLoadError(null)
          setLoadedComponent(() => Component)
        }
      })
      .catch((error: unknown) => {
        if (cancelled) return
        console.error(`[Quillore ErrorBoundary:${paneName}] Failed to load ${paneName}`, error)
        setLoadError(error)
      })
    return () => {
      cancelled = true
    }
  }, [active, LoadedComponent, loadError, attempt, paneName])

  if (LoadedComponent) {
    const props = (componentProps ?? {}) as P
    return (
      <PaneErrorBoundary paneName={paneName} variant={variant} onDismiss={onDismiss}>
        <LoadedComponent {...props} />
      </PaneErrorBoundary>
    )
  }

  if (!active) {
    return null
  }

  if (loadError !== null) {
    return (
      <PaneErrorFallback
        paneName={paneName}
        error={loadError}
        variant={variant}
        onRetry={() => {
          setLoadError(null)
          setAttempt((n) => n + 1)
        }}
        onDismiss={
          onDismiss
            ? () => {
                setLoadError(null)
                onDismiss()
              }
            : undefined
        }
      />
    )
  }

  return <>{loadingFallback}</>
}
