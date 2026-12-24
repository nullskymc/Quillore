import { Button, type ButtonProps } from "@radix-ui/themes"
import type { JSX } from "preact"
import { forwardRef } from "preact/compat"
import { AccessibleIconButton, type AccessibleIconButtonProps } from "./AccessibleIconButton"

type OmittedMenuTriggerAttrs = "type" | "aria-haspopup" | "aria-expanded" | "aria-controls" | "aria-pressed"

export type MenuTriggerButtonProps = Omit<ButtonProps, OmittedMenuTriggerAttrs> & {
  as?: "radix" | "native"
  expanded: boolean
  controls?: string
}

export const MenuTriggerButton = forwardRef<HTMLButtonElement, MenuTriggerButtonProps>(
  function MenuTriggerButton({ as = "radix", expanded, controls, ...rest }, ref) {
    const ariaControls = expanded ? controls : undefined
    if (as === "native") {
      return (
        <button
          {...(rest as JSX.HTMLAttributes<HTMLButtonElement>)}
          ref={ref}
          type="button"
          aria-haspopup="menu"
          aria-expanded={expanded}
          aria-controls={ariaControls}
        />
      )
    }

    return (
      <Button
        {...rest}
        ref={ref}
        type="button"
        aria-haspopup="menu"
        aria-expanded={expanded}
        aria-controls={ariaControls}
      />
    )
  },
)

export type MenuTriggerIconButtonProps = Omit<AccessibleIconButtonProps, OmittedMenuTriggerAttrs> & {
  expanded: boolean
  controls?: string
}

export const MenuTriggerIconButton = forwardRef<HTMLButtonElement, MenuTriggerIconButtonProps>(
  function MenuTriggerIconButton({ expanded, controls, ...rest }, ref) {
    return (
      <AccessibleIconButton
        ref={ref}
        aria-haspopup="menu"
        aria-expanded={expanded}
        aria-controls={expanded ? controls : undefined}
        {...rest}
      />
    )
  },
)
