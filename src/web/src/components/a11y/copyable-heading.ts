export type CopyableHeadingInput = {
  text: string
  className?: string
  title?: string
  ariaLabel?: string
  defaultTitle: string
  defaultAriaLabel: string
}

export type CopyableHeadingAttrs = {
  headingClassName: string
  buttonClassName: string
  buttonTitle: string
  buttonAriaLabel: string
}

export function resolveCopyableHeadingAttrs(input: CopyableHeadingInput): CopyableHeadingAttrs {
  return {
    headingClassName: input.className ? `copyable-heading ${input.className}` : "copyable-heading",
    buttonClassName: "copyable-heading-btn",
    buttonTitle: input.title ?? input.defaultTitle,
    buttonAriaLabel: input.ariaLabel ?? input.defaultAriaLabel,
  }
}
