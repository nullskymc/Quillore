import type { ComponentChildren, JSX, RefObject } from "preact"
import { useLayoutEffect, useRef } from "preact/hooks"
import { modalStack, type ModalElementLike, type ModalHandle, type OverlayKind } from "./modal-focus"
import { useAnimatedPresence, type PresenceState } from "./useAnimatedPresence"

export interface UseModalFocusOptions {
  open: boolean
  kind?: OverlayKind
  rootRef: RefObject<HTMLElement>
  dialogRef: RefObject<HTMLElement>
  initialFocusRef?: RefObject<HTMLElement>
  onClose: () => void
  dismissDisabled?: boolean
}

export function useModalFocus({
  open,
  kind = "modal",
  rootRef,
  dialogRef,
  initialFocusRef,
  onClose,
  dismissDisabled = false,
}: UseModalFocusOptions): RefObject<ModalHandle | null> {
  const handleRef = useRef<ModalHandle | null>(null)
  const onCloseRef = useRef(onClose)
  onCloseRef.current = onClose

  useLayoutEffect(() => {
    if (!open) return
    const rootEl = rootRef.current
    const dialogEl = dialogRef.current
    if (!rootEl || !dialogEl) return

    const handle = modalStack.register({
      kind,
      rootEl: rootEl as unknown as ModalElementLike,
      dialogEl: dialogEl as unknown as ModalElementLike,
      initialFocusEl: (initialFocusRef?.current as unknown as ModalElementLike | null) ?? null,
      onClose: () => onCloseRef.current(),
      dismissDisabled,
    })
    handleRef.current = handle

    return () => {
      handle.unregister()
      if (handleRef.current === handle) {
        handleRef.current = null
      }
    }
  }, [open])

  useLayoutEffect(() => {
    handleRef.current?.update({
      dismissDisabled,
      initialFocusEl: (initialFocusRef?.current as unknown as ModalElementLike | null) ?? null,
    })
  }, [dismissDisabled, initialFocusRef])

  return handleRef
}

export interface ModalDialogProps {
  open: boolean
  onClose: () => void
  dismissDisabled?: boolean
  backdropClassName: string
  backdropRole?: JSX.AriaRole
  dialogClassName: string
  ariaLabel?: string
  ariaLabelledBy?: string
  ariaDescribedBy?: string
  initialFocusRef?: RefObject<HTMLElement>
  dialogRef?: RefObject<HTMLDivElement>
  onDialogKeyDown?: (event: KeyboardEvent) => void
  children: ComponentChildren
}

interface ModalDialogSurfaceProps extends ModalDialogProps {
  presenceState: PresenceState
  onAnimationEnd: (event: AnimationEvent) => void
}

function ModalDialogSurface({
  open,
  onClose,
  dismissDisabled = false,
  backdropClassName,
  backdropRole,
  dialogClassName,
  ariaLabel,
  ariaLabelledBy,
  ariaDescribedBy,
  initialFocusRef,
  dialogRef,
  onDialogKeyDown,
  presenceState,
  onAnimationEnd,
  children,
}: ModalDialogSurfaceProps): JSX.Element {
  const backdropRef = useRef<HTMLDivElement>(null)
  const internalDialogRef = useRef<HTMLDivElement>(null)
  const activeDialogRef = dialogRef ?? internalDialogRef

  const handleRef = useModalFocus({
    open,
    rootRef: backdropRef,
    dialogRef: activeDialogRef,
    initialFocusRef,
    onClose,
    dismissDisabled,
  })

  const isClosing = presenceState === "closing"

  return (
    <div
      ref={backdropRef}
      className={backdropClassName}
      role={backdropRole}
      data-state={presenceState}
      aria-hidden={isClosing ? "true" : undefined}
      onAnimationEnd={onAnimationEnd}
      onMouseDown={(event) => {
        if (isClosing) return
        handleRef.current?.handleBackdropMouseDown(event)
      }}
    >
      <div
        ref={activeDialogRef}
        className={dialogClassName}
        data-state={presenceState}
        role="dialog"
        aria-modal="true"
        aria-label={ariaLabel}
        aria-labelledby={ariaLabelledBy}
        aria-describedby={ariaDescribedBy}
        tabIndex={-1}
        onKeyDown={onDialogKeyDown}
      >
        {children}
      </div>
    </div>
  )
}

export function ModalDialog({ open, ...rest }: ModalDialogProps): JSX.Element | null {
  const { mounted, state, onAnimationEnd } = useAnimatedPresence(open, { trackOcclusion: true })
  if (!mounted) return null
  return <ModalDialogSurface open={open} presenceState={state} onAnimationEnd={onAnimationEnd} {...rest} />
}

export function ModalAlert({
  id,
  as = "div",
  className = "modal-error",
  children,
}: {
  id?: string
  as?: "div" | "p"
  className?: string
  children: ComponentChildren
}): JSX.Element | null {
  if (!children) return null
  if (as === "p") {
    return (
      <p id={id} className={className} role="alert">
        {children}
      </p>
    )
  }
  return (
    <div id={id} className={className} role="alert">
      {children}
    </div>
  )
}
