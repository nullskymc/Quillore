import type { ComponentChildren, JSX, RefObject } from "preact"
import { createPortal } from "preact/compat"
import { useRef } from "preact/hooks"
import { useModalFocus } from "./ModalDialog"

export interface SlideOverDrawerProps {
  open: boolean
  onClose: () => void
  dismissDisabled?: boolean
  backdropClassName?: string
  panelClassName: string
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
  onClose,
  dismissDisabled = false,
  backdropClassName,
  panelClassName,
  panelStyle,
  ariaLabel,
  ariaLabelledBy,
  ariaDescribedBy,
  initialFocusRef,
  panelRef,
  onPanelKeyDown,
  children,
}: Omit<SlideOverDrawerProps, "open">): JSX.Element {
  const backdropRef = useRef<HTMLDivElement>(null)
  const internalPanelRef = useRef<HTMLElement>(null)
  const activePanelRef = panelRef ?? internalPanelRef

  const handleRef = useModalFocus({
    open: true,
    kind: "drawer",
    rootRef: backdropRef,
    dialogRef: activePanelRef,
    initialFocusRef,
    onClose,
    dismissDisabled,
  })

  const rootClassName = backdropClassName ? `drawer-backdrop ${backdropClassName}` : "drawer-backdrop"

  const surface = (
    <div
      ref={backdropRef}
      className={rootClassName}
      onMouseDown={(event) => {
        handleRef.current?.handleBackdropMouseDown(event)
      }}
    >
      <aside
        ref={activePanelRef}
        className={panelClassName}
        style={panelStyle}
        role="dialog"
        aria-modal="true"
        aria-label={ariaLabel}
        aria-labelledby={ariaLabelledBy}
        aria-describedby={ariaDescribedBy}
        tabIndex={-1}
        onKeyDown={onPanelKeyDown}
      >
        {children}
      </aside>
    </div>
  )

  const portalTarget =
    typeof document !== "undefined"
      ? (typeof document.querySelector === "function" ? document.querySelector(".radix-themes") : null) ?? document.body
      : null

  if (portalTarget) {
    return createPortal(surface, portalTarget)
  }

  return surface
}

export function SlideOverDrawer({ open, ...rest }: SlideOverDrawerProps): JSX.Element | null {
  if (!open) return null
  return <SlideOverDrawerSurface {...rest} />
}
