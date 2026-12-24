import { forwardRef } from "preact/compat"
import { AccessibleIconButton, type AccessibleIconButtonProps } from "./AccessibleIconButton"

export type DisclosureIconButtonProps = Omit<
  AccessibleIconButtonProps,
  "type" | "aria-expanded" | "aria-controls" | "aria-pressed"
> & {
  expanded: boolean
  controls?: string
}

export const DisclosureIconButton = forwardRef<HTMLButtonElement, DisclosureIconButtonProps>(
  function DisclosureIconButton({ expanded, controls, ...rest }, ref) {
    return (
      <AccessibleIconButton
        ref={ref}
        aria-expanded={expanded}
        aria-controls={controls}
        {...rest}
      />
    )
  },
)
