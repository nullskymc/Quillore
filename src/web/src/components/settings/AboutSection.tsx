import { t, type MessageKey } from "../../i18n"
import { BooksIcon } from "../Icons"
import { CopyIconButton, displayText, FactRow, SettingsGroup, StatusPill } from "./SettingsPrimitives"

const navShortcuts: { keys: string[]; labelKey: MessageKey }[] = [
  { keys: ["⌘", "K"], labelKey: "shortcutSearch" },
  { keys: ["↑", "↓"], labelKey: "shortcutSelectPaper" },
  { keys: ["⌘", "N"], labelKey: "shortcutAddItem" },
  { keys: ["⌘", ","], labelKey: "shortcutSettings" },
]

const readerShortcuts: { keys: string[]; labelKey: MessageKey }[] = [
  { keys: ["⌘", "\\"], labelKey: "shortcutFocus" },
  { keys: ["⌘", "1–4"], labelKey: "shortcutTabs" },
  { keys: ["⌘", "W"], labelKey: "shortcutCloseTab" },
  { keys: ["⌘", "⇧", "[ ]"], labelKey: "shortcutSwitchTabs" },
]

export function AboutSection({
  version,
  build,
  commit,
  buildDate,
  inApp,
}: {
  version: string | null
  build?: string | null
  commit?: string | null
  buildDate?: string | null
  inApp: boolean
}) {
  const versionText = inApp ? displayText(version) : "dev"
  const badgeText = inApp && version ? (build ? `v${version} (${build})` : `v${version}`) : versionText
  const buildCommitValue = [build ? `build ${build}` : "", commit ?? ""].filter(Boolean).join(" · ")

  return (
    <div className="settings-stack">
      <div className="s-card s-about-hero">
        <div className="s-about-mark" aria-hidden="true">
          <BooksIcon size={24} />
        </div>
        <div className="s-about-meta">
          <div className="s-about-title-row">
            <h3 className="s-about-title">Quillore</h3>
            <StatusPill tone="accent" dot={false}>
              <span className="mono">{badgeText}</span>
            </StatusPill>
          </div>
          <p className="s-about-tagline">{t("aboutTagline")}</p>
        </div>
      </div>

      {inApp && (buildCommitValue || buildDate) ? (
        <SettingsGroup title={t("version")}>
          <div className="s-card">
            <dl className="s-facts">
              {buildCommitValue ? (
                <FactRow
                  label={t("aboutBuildLabel")}
                  value={buildCommitValue}
                  mono
                  action={<CopyIconButton value={buildCommitValue} />}
                />
              ) : null}
              {buildDate ? (
                <FactRow
                  label={t("aboutBuildDateLabel")}
                  value={buildDate}
                  mono
                  action={<CopyIconButton value={buildDate} />}
                />
              ) : null}
            </dl>
          </div>
        </SettingsGroup>
      ) : null}

      <SettingsGroup title={t("aboutConfigPathsTitle")}>
        <div className="s-card">
          <dl className="s-facts">
            <FactRow
              label={t("aboutConfigFile")}
              value="~/.config/quillore/config.json"
              mono
              action={<CopyIconButton value="~/.config/quillore/config.json" />}
            />
            <FactRow
              label={t("aboutCredentialsFile")}
              value="~/.config/quillore/credentials.json"
              mono
              action={<CopyIconButton value="~/.config/quillore/credentials.json" />}
            />
          </dl>
        </div>
      </SettingsGroup>

      <SettingsGroup title={t("shortcuts")}>
        <div className="s-card s-shortcuts-cols">
          <div>
            <h4 className="s-shortcut-col-title">{t("shortcutsNavGroup")}</h4>
            <ul className="s-shortcut-list">
              {navShortcuts.map((item) => (
                <li key={item.labelKey}>
                  <span>{t(item.labelKey)}</span>
                  <span className="s-shortcut-keys">
                    {item.keys.map((key) => (
                      <kbd key={key}>{key}</kbd>
                    ))}
                  </span>
                </li>
              ))}
            </ul>
          </div>

          <div>
            <h4 className="s-shortcut-col-title">{t("shortcutsReaderGroup")}</h4>
            <ul className="s-shortcut-list">
              {readerShortcuts.map((item) => (
                <li key={item.labelKey}>
                  <span>{t(item.labelKey)}</span>
                  <span className="s-shortcut-keys">
                    {item.keys.map((key) => (
                      <kbd key={key}>{key}</kbd>
                    ))}
                  </span>
                </li>
              ))}
            </ul>
          </div>
        </div>
      </SettingsGroup>
    </div>
  )
}
