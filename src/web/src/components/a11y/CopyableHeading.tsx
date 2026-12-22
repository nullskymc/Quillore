import type { JSX } from "preact"
import { t } from "../../i18n"
import { resolveCopyableHeadingAttrs } from "./copyable-heading"

export type CopyableHeadingProps = {
  text: string
  className?: string
  title?: string
  ariaLabel?: string
  onCopy: () => void
}

export function CopyableHeading({
  text,
  className,
  title,
  ariaLabel,
  onCopy,
}: CopyableHeadingProps): JSX.Element {
  const attrs = resolveCopyableHeadingAttrs({
    text,
    className,
    title,
    ariaLabel,
    defaultTitle: t("copy"),
    defaultAriaLabel: t("copyTitleAria", text),
  })

  return (
    <h2 className={attrs.headingClassName}>
      <button
        type="button"
        className={attrs.buttonClassName}
        title={attrs.buttonTitle}
        aria-label={attrs.buttonAriaLabel}
        onClick={onCopy}
      >
        {text}
      </button>
    </h2>
  )
}
