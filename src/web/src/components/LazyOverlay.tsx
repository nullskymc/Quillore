import type { ComponentChildren, ComponentType } from "preact"
import { useEffect, useRef, useState } from "preact/hooks"
import { t } from "../i18n"
import { StatusRegion } from "./a11y/StatusRegion"
import { ModalOverlaySkeleton } from "./LoadingSkeletons"
import { PaneErrorBoundary, PaneErrorFallback, type PaneErrorBoundaryVariant } from "./PaneErrorBoundary"

export const DEFAULT_LAZY_OVERLAY_LOADING_DELAY_MS = 150
export const DEFAULT_LOADING_SHELL_DELAY_MS = 120

export type LazyOverlayProps<P extends object = Record<string, never>> = {
  /** Whether the overlay is currently active/open. Dynamic import starts on first true. */
  active: boolean
  /** Dynamic loader returning the component to mount once resolved. */
  load: () => Promise<ComponentType<P>>
  /** Name reported to PaneErrorBoundary / PaneErrorFallback diagnostics. */
  paneName: string
  /** Fallback visual variant when chunk loading or rendering fails. */
  variant?: PaneErrorBoundaryVariant
  /** Optional dismiss handler wired to error fallback / boundary and pending modal shell. */
  onDismiss?: () => void
  /** Optional fallback rendered while the chunk is loading for the first time. */
  loadingFallback?: ComponentChildren
  /** Delay before showing the default modal loading shell or announcing the default non-modal loading status. */
  loadingDelayMs?: number
  /** Optional screen-reader status label for the default loading shell/status region. */
  loadingLabel?: string
  /** Optional props forwarded to the loaded component. */
  componentProps?: P
}

function PendingModalShell({
  paneName,
  onDismiss,
  delayMs,
  label,
}: {
  paneName: string
  onDismiss?: () => void
  delayMs: number
  label: string
}) {
  const [visible, setVisible] = useState(delayMs <= 0)
  const onDismissRef = useRef(onDismiss)
  onDismissRef.current = onDismiss
  const dismissedRef = useRef(false)
  const pointerDownOnBackdropRef = useRef<boolean | null>(null)

  useEffect(() => {
    dismissedRef.current = false
    if (delayMs <= 0) {
      setVisible(true)
      return
    }
    setVisible(false)
    const timer = setTimeout(() => {
      setVisible(true)
    }, delayMs)
    return () => {
      clearTimeout(timer)
    }
  }, [delayMs])

  useEffect(() => {
    if (typeof window === "undefined" || typeof window.addEventListener !== "function") return
    const handleKeyDown = (event: KeyboardEvent) => {
      if (event.defaultPrevented || event.isComposing) return
      if (event.key !== "Escape") return
      if (!onDismissRef.current || dismissedRef.current) return
      event.preventDefault()
      event.stopPropagation()
      dismissedRef.current = true
      onDismissRef.current()
    }
    window.addEventListener("keydown", handleKeyDown, true)
    return () => {
      window.removeEventListener("keydown", handleKeyDown, true)
    }
  }, [])

  const triggerDismiss = () => {
    if (!onDismissRef.current || dismissedRef.current) return
    dismissedRef.current = true
    onDismissRef.current()
  }

  return (
    <div
      className={visible ? "palette-backdrop lazy-shell-backdrop" : "lazy-shell-backdrop"}
      data-lazy-overlay={paneName}
      data-pending-state={visible ? "visible" : "waiting"}
      onMouseDown={(event) => {
        const isBackdrop = event.target === event.currentTarget
        pointerDownOnBackdropRef.current = isBackdrop
        if (isBackdrop) {
          triggerDismiss()
        }
      }}
      onClick={(event) => {
        const isBackdrop = event.target === event.currentTarget
        const startedOnBackdrop = pointerDownOnBackdropRef.current !== false
        pointerDownOnBackdropRef.current = null
        if (isBackdrop && startedOnBackdrop) {
          triggerDismiss()
        }
      }}
    >
      {visible ? <ModalOverlaySkeleton label={label} /> : null}
    </div>
  )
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
  loadingFallback,
  loadingDelayMs,
  loadingLabel,
  componentProps,
}: LazyOverlayProps<P>) {
  const [LoadedComponent, setLoadedComponent] = useState<ComponentType<P> | null>(null)
  const [loadError, setLoadError] = useState<unknown | null>(null)
  const [attempt, setAttempt] = useState(0)
  const [showDefaultLoadingStatus, setShowDefaultLoadingStatus] = useState(false)
  const loadRef = useRef(load)
  loadRef.current = load

  const useDefaultLoadingStatus = loadingFallback === undefined
  const statusDelayMs = loadingDelayMs ?? DEFAULT_LAZY_OVERLAY_LOADING_DELAY_MS
  const isWaitingForDefaultLoadingStatus =
    useDefaultLoadingStatus && variant !== "modal" && active && !LoadedComponent && loadError === null

  useEffect(() => {
    if (!active && loadError !== null) {
      setLoadError(null)
    }
  }, [active, loadError])

  useEffect(() => {
    if (!isWaitingForDefaultLoadingStatus) {
      setShowDefaultLoadingStatus(false)
      return
    }
    setShowDefaultLoadingStatus(false)
    const timer = globalThis.setTimeout(() => {
      setShowDefaultLoadingStatus(true)
    }, Math.max(0, statusDelayMs))
    return () => {
      globalThis.clearTimeout(timer)
    }
  }, [isWaitingForDefaultLoadingStatus, statusDelayMs, attempt])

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

  if (loadingFallback !== undefined) {
    return <>{loadingFallback}</>
  }

  const effectiveDelayMs =
    loadingDelayMs ??
    (variant === "modal" ? DEFAULT_LOADING_SHELL_DELAY_MS : DEFAULT_LAZY_OVERLAY_LOADING_DELAY_MS)

  if (variant === "modal") {
    return (
      <PendingModalShell
        paneName={paneName}
        onDismiss={onDismiss}
        delayMs={effectiveDelayMs}
        label={loadingLabel ?? t("loadingStatus")}
      />
    )
  }

  if (useDefaultLoadingStatus) {
    return (
      <StatusRegion visuallyHidden>
        {showDefaultLoadingStatus ? (loadingLabel ?? t("loadingStatus")) : ""}
      </StatusRegion>
    )
  }

  return null
}
