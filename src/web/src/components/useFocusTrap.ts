import type { RefObject } from "preact"
import { useLayoutEffect, useRef } from "preact/hooks"
import { createFocusTrap } from "./focus-trap"

export type UseFocusTrapOptions = {
  active: boolean
  containerRef: RefObject<HTMLElement>
  initialFocusRef?: RefObject<HTMLElement>
  selectInitialFocus?: boolean
  onEscape?: () => void
  escapeDisabled?: boolean
  restoreFocus?: boolean
}

export function useFocusTrap({
  active,
  containerRef,
  initialFocusRef,
  selectInitialFocus = false,
  onEscape,
  escapeDisabled = false,
  restoreFocus = true,
}: UseFocusTrapOptions): void {
  const onEscapeRef = useRef(onEscape)
  const escapeDisabledRef = useRef(escapeDisabled)
  const initialFocusRefHolder = useRef(initialFocusRef)
  const selectInitialRef = useRef(selectInitialFocus)
  const restoreFocusRef = useRef(restoreFocus)

  onEscapeRef.current = onEscape
  escapeDisabledRef.current = escapeDisabled
  initialFocusRefHolder.current = initialFocusRef
  selectInitialRef.current = selectInitialFocus
  restoreFocusRef.current = restoreFocus

  useLayoutEffect(() => {
    if (!active) return
    const container = containerRef.current
    if (!container) return

    return createFocusTrap({
      container,
      initialFocus: () => initialFocusRefHolder.current?.current ?? null,
      selectInitialFocus: selectInitialRef.current,
      onEscape: () => onEscapeRef.current?.(),
      escapeDisabled: () => escapeDisabledRef.current,
      restoreFocus: restoreFocusRef.current,
    })
  }, [active, containerRef])
}
