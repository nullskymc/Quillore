export interface EditorComboboxProps {
  expanded: boolean
  controls?: string
  activeDescendant?: string
  autocomplete?: "list" | "both" | "inline" | "none"
}

export function buildEditorContentAttributes(
  ariaLabel: string,
  combobox?: EditorComboboxProps | null,
): Record<string, string> {
  const attrs: Record<string, string> = { "aria-label": ariaLabel }
  if (combobox?.expanded) {
    attrs.role = "combobox"
    attrs["aria-expanded"] = "true"
    attrs["aria-autocomplete"] = combobox.autocomplete ?? "list"
    if (combobox.controls) {
      attrs["aria-controls"] = combobox.controls
    }
    if (combobox.activeDescendant) {
      attrs["aria-activedescendant"] = combobox.activeDescendant
    }
  }
  return attrs
}
