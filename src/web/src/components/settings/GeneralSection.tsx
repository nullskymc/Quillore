import { languagePref, setLanguagePref, t, type MessageKey } from "../../i18n"
import {
  includeSubcollections,
  setSidebarWidth,
  setSortBy,
  sidebarWidth,
  sortBy,
  sortDir,
  toggleIncludeSubcollections,
  toggleSortDir,
  type SortBy,
} from "../../state"
import type { LanguagePref } from "../../types"
import { RadioGroup } from "../AriaPrimitives"
import { SortArrowIcon } from "../Icons"
import { SettingRow, SettingsGroup, ToggleSwitch } from "./SettingsPrimitives"

const languageChoices: { id: LanguagePref; labelKey: MessageKey }[] = [
  { id: "system", labelKey: "languageSystem" },
  { id: "zh-Hans", labelKey: "languageZh" },
  { id: "en", labelKey: "languageEn" },
]

const sortChoices: { id: SortBy; labelKey: MessageKey }[] = [
  { id: "added", labelKey: "sortAdded" },
  { id: "year", labelKey: "sortYear" },
  { id: "title", labelKey: "sortTitle" },
  { id: "author", labelKey: "sortAuthor" },
]

export function GeneralSection() {
  const currentLang = languagePref.value
  const currentSortBy = sortBy.value
  const currentSortDir = sortDir.value
  const includeSubs = includeSubcollections.value
  const customSidebarW = sidebarWidth.value

  return (
    <div className="settings-stack">
      <SettingsGroup title={t("settingsAppearanceLanguage")}>
        <div className="s-card">
          <SettingRow title={t("uiLanguage")} description={t("languageFooter")}>
            <RadioGroup
              label={t("uiLanguage")}
              value={currentLang}
              className="segmented"
              optionClassName="segment"
              activeOptionClassName="segment active"
              options={languageChoices.map((choice) => ({
                id: choice.id,
                content: t(choice.labelKey),
              }))}
              onChange={(next) => setLanguagePref(next)}
            />
          </SettingRow>
        </div>
      </SettingsGroup>

      <SettingsGroup title={t("settingsListPrefs")}>
        <div className="s-card">
          <SettingRow title={t("settingsDefaultSort")} description={t("settingsDefaultSortDesc")}>
            <RadioGroup
              label={t("sortByAria")}
              value={currentSortBy}
              className="segmented"
              optionClassName="segment"
              activeOptionClassName="segment active"
              options={sortChoices.map((choice) => ({
                id: choice.id,
                content: t(choice.labelKey),
              }))}
              onChange={(next) => setSortBy(next)}
            />
            <button
              type="button"
              className="tool-btn"
              title={currentSortDir === "asc" ? t("sortAscTitle") : t("sortDescTitle")}
              aria-label={currentSortDir === "asc" ? t("sortSwitchDescAria") : t("sortSwitchAscAria")}
              onClick={() => toggleSortDir()}
            >
              <SortArrowIcon size={13} dir={currentSortDir} />
            </button>
          </SettingRow>

          <SettingRow title={t("includeSubcollections")} description={t("settingsIncludeSubcollectionsDesc")}>
            <ToggleSwitch
              checked={includeSubs}
              label={t("includeSubcollections")}
              onChange={() => toggleIncludeSubcollections()}
            />
          </SettingRow>
        </div>
      </SettingsGroup>

      <SettingsGroup title={t("settingsLayoutPrefs")}>
        <div className="s-card">
          <SettingRow
            title={t("settingsPaneWidths")}
            description={
              customSidebarW !== null
                ? t("settingsPaneWidthsCustom", customSidebarW)
                : t("settingsPaneWidthsDefault")
            }
          >
            <button
              type="button"
              className="tool-btn"
              disabled={customSidebarW === null}
              onClick={() => setSidebarWidth(null)}
            >
              {t("settingsResetWidths")}
            </button>
          </SettingRow>
        </div>
      </SettingsGroup>
    </div>
  )
}
