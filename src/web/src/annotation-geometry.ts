export const ZOTERO_COLORS = ["#ffd400", "#ff6666", "#5fb236", "#2ea8e5", "#a28ae5"] as const

export type HighlightColorId = "yellow" | "red" | "green" | "blue" | "purple"
export type HighlightColorHex = (typeof ZOTERO_COLORS)[number]
export const DEFAULT_HIGHLIGHT_COLOR: HighlightColorHex = ZOTERO_COLORS[0]
export type HighlightColorLabelKey =
  | "highlightColorYellow"
  | "highlightColorRed"
  | "highlightColorGreen"
  | "highlightColorBlue"
  | "highlightColorPurple"

export type HighlightColorOption = {
  readonly id: HighlightColorId
  readonly hex: HighlightColorHex
  readonly labelKey: HighlightColorLabelKey
}

export const HIGHLIGHT_COLORS: readonly HighlightColorOption[] = [
  { id: "yellow", hex: "#ffd400", labelKey: "highlightColorYellow" },
  { id: "red", hex: "#ff6666", labelKey: "highlightColorRed" },
  { id: "green", hex: "#5fb236", labelKey: "highlightColorGreen" },
  { id: "blue", hex: "#2ea8e5", labelKey: "highlightColorBlue" },
  { id: "purple", hex: "#a28ae5", labelKey: "highlightColorPurple" },
] as const

export function highlightColorOptionByHex(hex: string): HighlightColorOption | undefined {
  const normalized = hex.trim().toLowerCase()
  return HIGHLIGHT_COLORS.find((entry) => entry.hex === normalized)
}

