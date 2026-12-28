import type { ComponentChildren, JSX, RefObject } from "preact"
import { createPortal } from "preact/compat"
import { useRef } from "preact/hooks"
import { useModalFocus } from "./ModalDialog"
import { useAnimatedPresence, type PresenceState } from "./useAnimatedPresence"

export interface SlideOverDrawerProps {
  open: boolean
  onClose: () => void
  asDrawer?: boolean
  keepMounted?: boolean
  dismissDisabled?: boolean
  backdropClassName?: string
  panelClassName: string
  inlinePanelClassName?: string
  panelStyle?: JSX.CSSProperties
  ariaLabel?: string
  ariaLabelledBy?: string
  ariaDescribedBy?: string
  initialFocusRef?: RefObject<HTMLElement>
  panelRef?: RefObject<HTMLElement>
  onPanelKeyDown?: (event: KeyboardEvent) => void
  children: ComponentChildren
}

interface SlideOverDrawerSurfaceProps extends Omit<SlideOverDrawerProps, "keepMounted"> {
  hidden: boolean
  presenceState?: PresenceState
  onAnimationEnd?: (event: AnimationEvent) => void
}

function SlideOverDrawerSurface({
  open,
  onClose,
  asDrawer = true,
  dismissDisabled = false,
  backdropClassName,
  panelClassName,
  inlinePanelClassName,
  panelStyle,
  ariaLabel,
  ariaLabelledBy,
  ariaDescribedBy,
  initialFocusRef,
  panelRef,
  onPanelKeyDown,
  hidden,
  presenceState,
  onAnimationEnd,
  children,
}: SlideOverDrawerSurfaceProps): JSX.Element {
  const backdropRef = useRef<HTMLDivElement>(null)
  const internalPanelRef = useRef<HTMLElement>(null)
  const activePanelRef = panelRef ?? internalPanelRef

  const handleRef = useModalFocus({
    open: open && asDrawer,
    kind: "drawer",
    rootRef: backdropRef,
    dialogRef: activePanelRef,
    initialFocusRef,
    onClose,
    dismissDisabled,
  })

  const rootClassName = asDrawer
    ? backdropClassName
      ? `drawer-backdrop ${backdropClassName}`
      : "drawer-backdrop"
    : "drawer-inline-host"
  const activePanelClassName = asDrawer ? panelClassName : (inlinePanelClassName ?? panelClassName)
  const isClosing = !hidden && presenceState === "closing"
  const activePanelStyle: JSX.CSSProperties | undefined = isClosing
    ? { ...panelStyle, pointerEvents: "none" }
    : panelStyle

  const surface = (
    <div
      ref={backdropRef}
      className={rootClassName}
      style={asDrawer && isClosing ? { pointerEvents: "none" } : undefined}
      hidden={hidden}
      data-state={asDrawer && !hidden ? presenceState : undefined}
      aria-hidden={isClosing ? "true" : undefined}
      onAnimationEnd={asDrawer ? onAnimationEnd : undefined}
      onMouseDown={
        asDrawer
          ? (event) => {
              if (isClosing) return
              handleRef.current?.handleBackdropMouseDown(event)
            }
          : undefined
      }
    >
      <aside
        ref={activePanelRef}
        className={activePanelClassName}
        style={activePanelStyle}
        data-state={!hidden ? presenceState : undefined}
        aria-hidden={!asDrawer && isClosing ? "true" : undefined}
        role={asDrawer ? "dialog" : undefined}
        aria-modal={asDrawer ? "true" : undefined}
        aria-label={ariaLabel}
        aria-labelledby={ariaLabelledBy}
        aria-describedby={ariaDescribedBy}
        tabIndex={asDrawer ? -1 : undefined}
        onAnimationEnd={!asDrawer ? onAnimationEnd : undefined}
        onKeyDown={onPanelKeyDown}
      >
        {children}
      </aside>
    </div>
  )

  const portalTarget =
    asDrawer && typeof document !== "undefined"
      ? (typeof document.querySelector === "function" ? document.querySelector(".radix-themes") : null) ?? document.body
      : null

  if (portalTarget) {
    return createPortal(surface, portalTarget)
  }

  return surface
}

export function SlideOverDrawer({
  open,
  asDrawer = true,
  keepMounted = false,
  ...rest
}: SlideOverDrawerProps): JSX.Element | null {
  const hasOpenedRef = useRef(open)
  if (open) {
    hasOpenedRef.current = true
  }
  const { mounted, state, onAnimationEnd } = useAnimatedPresence(open, {
    trackOcclusion: asDrawer,
  })
  const isVisible = mounted
  if (!isVisible && (!keepMounted || !hasOpenedRef.current)) return null
  return (
    <SlideOverDrawerSurface
      open={open}
      asDrawer={asDrawer}
      hidden={!isVisible}
      presenceState={state}
      onAnimationEnd={onAnimationEnd}
      {...rest}
    />
  )
}
