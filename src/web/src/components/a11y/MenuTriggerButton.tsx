import { Button, type ButtonProps } from "@radix-ui/themes"
import type { JSX } from "preact"
import { forwardRef } from "preact/compat"
import { AccessibleIconButton, type AccessibleIconButtonProps } from "./AccessibleIconButton"
import { resolveLabelInName } from "./label-in-name"

type OmittedMenuTriggerAttrs = "type" | "aria-haspopup" | "aria-expanded" | "aria-controls" | "aria-pressed"

export type MenuTriggerButtonProps = Omit<ButtonProps, OmittedMenuTriggerAttrs> & {
  as?: "radix" | "native"
  expanded: boolean
  controls?: string
  label?: string
  visibleLabel?: string
}

export const MenuTriggerButton = forwardRef<HTMLButtonElement, MenuTriggerButtonProps>(
  function MenuTriggerButton(
    { as = "radix", expanded, controls, label, visibleLabel, "aria-label": ariaLabel, children, ...rest },
    ref,
  ) {
    const ariaControls = expanded ? controls : undefined
    const rawLabel = label ?? (typeof ariaLabel === "string" ? ariaLabel : undefined)
    const computedAriaLabel =
      rawLabel !== undefined ? resolveLabelInName(rawLabel, children, visibleLabel) : ariaLabel

    if (as === "native") {
      return (
        <button
          {...(rest as JSX.HTMLAttributes<HTMLButtonElement>)}
          ref={ref}
          type="button"
          aria-label={computedAriaLabel}
          aria-haspopup="menu"
          aria-expanded={expanded}
          aria-controls={ariaControls}
        >
          {children}
        </button>
      )
    }

    return (
      <Button
        {...rest}
        ref={ref}
        type="button"
        aria-label={computedAriaLabel}
        aria-haspopup="menu"
        aria-expanded={expanded}
        aria-controls={ariaControls}
      >
        {children}
      </Button>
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
