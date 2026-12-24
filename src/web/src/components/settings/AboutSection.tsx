import { t, type MessageKey } from "../../i18n"
import {
  formatShortcutKeys,
  resolveCurrentPlatform,
  type PlatformName,
  type ShortcutToken,
} from "../../lib/platform"
import { BooksIcon } from "../Icons"
import { CopyIconButton, displayText, FactRow, SettingsGroup, StatusPill } from "./SettingsPrimitives"

export type AboutConfigPaths = {
  configPath: string
  credentialsPath: string
}

export function getAboutConfigPaths(platform?: PlatformName): AboutConfigPaths {
  if (resolveCurrentPlatform(platform) === "windows") {
    return {
      configPath: "%LOCALAPPDATA%\\Quillore\\config.json",
      credentialsPath: "%LOCALAPPDATA%\\Quillore\\credentials.dpapi.json",
    }
  }
  return {
    configPath: "~/.config/quillore/config.json",
    credentialsPath: "~/.config/quillore/credentials.json",
  }
}

const navShortcuts: { tokens: ShortcutToken[]; labelKey: MessageKey }[] = [
  { tokens: ["mod", "K"], labelKey: "shortcutSearch" },
  { tokens: ["↑", "↓"], labelKey: "shortcutSelectPaper" },
  { tokens: ["mod", "N"], labelKey: "shortcutAddItem" },
  { tokens: ["mod", ","], labelKey: "shortcutSettings" },
]

const readerShortcuts: { tokens: ShortcutToken[]; labelKey: MessageKey }[] = [
  { tokens: ["mod", "\\"], labelKey: "shortcutFocus" },
  { tokens: ["mod", "1–4"], labelKey: "shortcutTabs" },
  { tokens: ["mod", "W"], labelKey: "shortcutCloseTab" },
  { tokens: ["mod", "shift", "[ ]"], labelKey: "shortcutSwitchTabs" },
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
  const { configPath, credentialsPath } = getAboutConfigPaths()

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
              value={configPath}
              mono
              action={<CopyIconButton value={configPath} />}
            />
            <FactRow
              label={t("aboutCredentialsFile")}
              value={credentialsPath}
              mono
              action={<CopyIconButton value={credentialsPath} />}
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
                    {formatShortcutKeys(item.tokens).map((key) => (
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
                    {formatShortcutKeys(item.tokens).map((key) => (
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
