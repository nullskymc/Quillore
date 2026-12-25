import type { ComponentChildren, JSX, RefObject } from "preact"
import { createPortal } from "preact/compat"
import { useRef } from "preact/hooks"
import { useModalFocus } from "./ModalDialog"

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
  children,
}: Omit<SlideOverDrawerProps, "keepMounted">): JSX.Element {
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

  const surface = (
    <div
      ref={backdropRef}
      className={rootClassName}
      hidden={!open}
      onMouseDown={
        asDrawer
          ? (event) => {
              handleRef.current?.handleBackdropMouseDown(event)
            }
          : undefined
      }
    >
      <aside
        ref={activePanelRef}
        className={activePanelClassName}
        style={panelStyle}
        role={asDrawer ? "dialog" : undefined}
        aria-modal={asDrawer ? "true" : undefined}
        aria-label={ariaLabel}
        aria-labelledby={ariaLabelledBy}
        aria-describedby={ariaDescribedBy}
        tabIndex={asDrawer ? -1 : undefined}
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

export function SlideOverDrawer({ open, keepMounted = false, ...rest }: SlideOverDrawerProps): JSX.Element | null {
  const hasOpenedRef = useRef(open)
  if (open) {
    hasOpenedRef.current = true
  }
  if (!open && (!keepMounted || !hasOpenedRef.current)) return null
  return <SlideOverDrawerSurface open={open} {...rest} />
}
