import { useState } from "preact/hooks"
import { callBridge } from "../../bridge"
import { t } from "../../i18n"
import { closeSettings, conflictsOpen, syncStatus } from "../../state"
import type { ZoteroAccountStatus, ZoteroPermissions } from "../../types"
import { SyncIcon } from "../Icons"
import { ZoteroKeyForm } from "../ZoteroKeyForm"
import {
  ConfirmBox,
  displayText,
  FactRow,
  InlineBanner,
  presentError,
  SettingRow,
  SettingsGroup,
  StatusPill,
} from "./SettingsPrimitives"

const permissionRows: { key: keyof ZoteroPermissions; labelKey: "permLibrary" | "permNotes" | "permFiles" | "permWrite" }[] = [
  { key: "library", labelKey: "permLibrary" },
  { key: "notes", labelKey: "permNotes" },
  { key: "files", labelKey: "permFiles" },
  { key: "write", labelKey: "permWrite" },
]

function formatSyncLabel(): { tone: "ok" | "accent" | "warn" | "neutral"; text: string } {
  const status = syncStatus.value
  switch (status.state) {
    case "syncing":
      return { tone: "accent", text: t("syncing") }
    case "error":
      return { tone: "warn", text: status.message?.trim() || t("syncFailed") }
    case "offline":
      return { tone: "warn", text: t("offline") }
    case "idle": {
      if (status.lastSyncedAt) {
        const mins = Math.max(0, Math.floor((Date.now() - status.lastSyncedAt) / 60_000))
        return { tone: "ok", text: mins < 1 ? t("syncedJustNow") : t("minutesAgo", mins) }
      }
      return { tone: "neutral", text: t("notSyncedYet") }
    }
    default:
      return { tone: "neutral", text: t("notSyncedYet") }
  }
}

export function ZoteroSection({
  locked,
  busy,
  account,
  error,
  confirmDisconnect,
  onAccount,
  onVerify,
  onAskDisconnect,
  onCancelDisconnect,
  onDisconnect,
}: {
  locked: boolean
  busy: string | null
  account: ZoteroAccountStatus
  error: string
  confirmDisconnect: boolean
  onAccount: (account: ZoteroAccountStatus) => void
  onVerify: () => void
  onAskDisconnect: () => void
  onCancelDisconnect: () => void
  onDisconnect: () => void
}) {
  const [syncingNow, setSyncingNow] = useState(false)
  const [syncError, setSyncError] = useState("")

  async function runSyncNow() {
    if (locked || syncingNow) return
    setSyncingNow(true)
    setSyncError("")
    try {
      await callBridge("sync.runNow", {}, 30_000)
    } catch (reason) {
      setSyncError(presentError(reason))
    } finally {
      setSyncingNow(false)
    }
  }

  if (!account.connected) {
    return (
      <div className="settings-stack">
        <InlineBanner tone="info">{t("zoteroSyncNotConnectedHint")}</InlineBanner>
        <ZoteroKeyForm account={account} locked={locked || busy !== null} onAccount={onAccount} />
      </div>
    )
  }

  const name = account.displayName?.trim() || account.username?.trim() || t("connected")
  const syncMeta = syncStatus.value
  const syncLabel = formatSyncLabel()
  const showReadOnlyWarning = account.permissions?.write === false

  return (
    <div className="settings-stack">
      <SettingsGroup title={t("zoteroAccountTitle")}>
        <div className="s-card">
          <div className="s-card-head">
            <div className="s-card-head-left">
              <span className="s-card-head-title">{name}</span>
              {account.username && account.displayName ? (
                <span className="s-card-head-sub">{account.username}</span>
              ) : null}
              <StatusPill tone="ok">{t("connected")}</StatusPill>
            </div>
            <button type="button" className="tool-btn" onClick={onVerify} disabled={locked || busy !== null}>
              <SyncIcon size={13} />
              {busy === "verify" ? t("reverifying") : t("reverify")}
            </button>
          </div>

          <dl className="s-facts">
            <FactRow label={t("username")} value={displayText(account.username)} />
            <FactRow label={t("displayName")} value={displayText(account.displayName)} />
            <FactRow label="userID" value={displayText(account.userID)} mono />
            <FactRow label="API Key" value={displayText(account.maskedKey)} mono />
          </dl>

          <div className="s-card-foot">
            {account.permissions ? (
              <div className="s-perms" aria-label={t("permissionsAria")}>
                {permissionRows.map((row) => {
                  const allowed = account.permissions?.[row.key] === true
                  return (
                    <span key={row.key} className={allowed ? "s-perm ok" : "s-perm"}>
                      {allowed ? "✓" : "✗"} {t(row.labelKey)}
                    </span>
                  )
                })}
              </div>
            ) : (
              <span className="s-inline-note">{t("permissionsReverifyHint")}</span>
            )}
          </div>
        </div>

        {showReadOnlyWarning ? (
          <ZoteroKeyForm account={account} locked={locked || busy !== null} onAccount={onAccount} />
        ) : null}

        {account.warnings && account.warnings.length > 0 ? (
          <InlineBanner tone="warn">
            {account.warnings.map((warning, idx) => (
              <div key={warning} style={idx > 0 ? { marginTop: "4px" } : undefined}>
                {warning}
              </div>
            ))}
          </InlineBanner>
        ) : null}

        {error ? <InlineBanner tone="error">{error}</InlineBanner> : null}
      </SettingsGroup>

      <SettingsGroup title={t("zoteroSyncCardTitle")}>
        <div className="s-card">
          <SettingRow
            title={syncLabel.text}
            description={
              [
                syncMeta.pending > 0 ? t("pendingPush", syncMeta.pending) : null,
                syncMeta.conflicts > 0 ? t("conflictCount", syncMeta.conflicts) : null,
              ]
                .filter(Boolean)
                .join(" · ") || undefined
            }
          >
            {syncMeta.conflicts > 0 ? (
              <button
                type="button"
                className="tool-btn"
                onClick={() => {
                  closeSettings()
                  conflictsOpen.value = true
                }}
              >
                {t("zoteroOpenConflicts", syncMeta.conflicts)}
              </button>
            ) : null}
            <button
              type="button"
              className="tool-btn"
              disabled={locked || syncingNow || syncMeta.state === "syncing"}
              onClick={() => void runSyncNow()}
            >
              <SyncIcon size={13} />
              {syncingNow || syncMeta.state === "syncing" ? t("syncing") : t("syncNow")}
            </button>
          </SettingRow>
        </div>
        {syncError ? <InlineBanner tone="error">{syncError}</InlineBanner> : null}
      </SettingsGroup>

      <SettingsGroup title={t("zoteroDangerTitle")}>
        <div className="s-card">
          <SettingRow title={t("disconnect")} description={t("zoteroDisconnectDesc")}>
            {!confirmDisconnect ? (
              <button
                type="button"
                className="tool-btn settings-danger"
                onClick={onAskDisconnect}
                disabled={locked || busy !== null}
              >
                {t("disconnect")}
              </button>
            ) : null}
          </SettingRow>
          {confirmDisconnect ? (
            <div className="s-card-body" style={{ borderTop: "0.5px solid var(--hairline)" }}>
              <ConfirmBox
                message={t("disconnectZoteroConfirm")}
                confirmLabel={t("zoteroConfirmDisconnectBtn")}
                busyLabel={t("disconnecting")}
                busy={busy === "disconnect"}
                danger
                disabled={locked || busy !== null}
                onCancel={onCancelDisconnect}
                onConfirm={onDisconnect}
              />
            </div>
          ) : null}
        </div>
      </SettingsGroup>
    </div>
  )
}
