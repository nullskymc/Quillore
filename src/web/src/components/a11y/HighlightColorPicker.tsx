import {
  HIGHLIGHT_COLORS,
  type HighlightColorHex,
  type HighlightColorOption,
} from "../../annotation-geometry"
import { t } from "../../i18n"

export type HighlightColorPickerProps = {
  label: string
  selectedColor: string | null
  onSelect: (color: HighlightColorHex) => void
  disabled?: boolean
  className?: string
  swatchClassName?: string
  selectedSwatchClassName?: string
  getSwatchLabel?: (colorName: string, option: HighlightColorOption) => string
}

export function HighlightColorPicker({
  label,
  selectedColor,
  onSelect,
  disabled = false,
  className,
  swatchClassName = "pdf-js-swatch",
  selectedSwatchClassName = "is-selected",
  getSwatchLabel,
}: HighlightColorPickerProps) {
  return (
    <div className={className} role="group" aria-label={label}>
      {HIGHLIGHT_COLORS.map((option) => {
        const colorName = t(option.labelKey)
        const swatchLabel = getSwatchLabel ? getSwatchLabel(colorName, option) : t("highlightWithColor", colorName)
        const isSelected = selectedColor === option.hex
        return (
          <button
            key={option.hex}
            type="button"
            className={isSelected ? `${swatchClassName} ${selectedSwatchClassName}` : swatchClassName}
            style={{ "--swatch-color": option.hex } as Record<string, string>}
            aria-label={swatchLabel}
            title={swatchLabel}
            aria-pressed={isSelected}
            disabled={disabled}
            onClick={() => onSelect(option.hex)}
          >
            <span className="pdf-js-swatch-dot" style={{ backgroundColor: option.hex }} aria-hidden="true" />
          </button>
        )
      })}
    </div>
  )
}
