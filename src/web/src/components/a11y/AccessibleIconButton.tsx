import { IconButton, type IconButtonProps } from "@radix-ui/themes"
import { forwardRef } from "preact/compat"

export type AccessibleIconButtonProps = Omit<IconButtonProps, "aria-label"> & {
  label: string
  title?: string
}

export const AccessibleIconButton = forwardRef<HTMLButtonElement, AccessibleIconButtonProps>(
  function AccessibleIconButton({ label, title, type = "button", ...rest }, ref) {
    return (
      <IconButton
        ref={ref}
        type={type}
        aria-label={label}
        title={title ?? label}
        {...rest}
      />
    )
  },
)
