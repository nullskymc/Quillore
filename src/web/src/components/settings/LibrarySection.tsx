import { t } from "../../i18n"
import type {
  BlobSettings,
  VaultStatus,
} from "../../types"
import { ChevronRightIcon, FolderIcon } from "../Icons"
import {
  CopyField,
  FactRow,
  InlineBanner,
  SettingRow,
  SettingsGroup,
  StatusPill,
  type PillTone,
} from "./SettingsPrimitives"

type SettingsNavigateSection = "account" | "general" | "library" | "storage" | "search" | "cli" | "about"

function formatStorageSummary(blob: BlobSettings, vault: VaultStatus): { title: string; detail?: string } {
  const rawBackend = blob.activeBlobBackend || vault.activeBlobBackend || "none"
  const rawPolicy = blob.cachePolicy || vault.cachePolicy || "full"
  const policy = rawPolicy === "onDemand" ? "on_demand" : rawPolicy

  if (rawBackend === "none" || !rawBackend) {
    return { title: t("vaultLocalOnlySummary") }
  }

  const backendTitle =
    rawBackend === "gdrive"
      ? "Google Drive"
      : rawBackend === "local"
        ? blob.localBlobPath?.trim()
          ? `${t("storageLocalDir")} · ${blob.localBlobPath.trim()}`
          : t("storageLocalDir")
        : rawBackend

  const cacheText =
    policy === "on_demand"
      ? typeof blob.maxCacheGB === "number" && blob.maxCacheGB > 0
        ? t("vaultCacheOnDemandMax", blob.maxCacheGB)
        : t("cacheOnDemand")
      : t("cacheFull")

  return {
    title: backendTitle,
    detail: `${t("cachePolicy")}: ${cacheText}`,
  }
}

export function LibrarySection({
  locked,
  busy,
  vault,
  blob,
  error,
  onChoose,
  onNavigate,
}: {
  locked: boolean
  busy: string | null
  vault: VaultStatus
  blob: BlobSettings
  error: string
  onChoose: () => void
  onNavigate: (section: SettingsNavigateSection) => void
}) {
  const vaultReady = Boolean(vault.path && vault.exists && vault.isVault)

  let pillTone: PillTone = "neutral"
  let pillText = t("vaultStatusNotChosen")
  if (vault.path) {
    if (!vault.exists) {
      pillTone = "warn"
      pillText = t("vaultStatusMissing")
    } else if (!vault.isVault) {
      pillTone = "warn"
      pillText = t("vaultStatusInvalid")
    } else {
      pillTone = "ok"
      pillText = t("vaultStatusReady")
    }
  }

  const storageSummary = formatStorageSummary(blob, vault)

  return (
    <div className="settings-stack">
      <SettingsGroup title={t("vaultLocationTitle")}>
        <div className="s-card">
          <div className="s-card-head">
            <div className="s-card-head-left">
              <StatusPill tone={pillTone}>{pillText}</StatusPill>
            </div>
            <button
              type="button"
              className={vaultReady ? "tool-btn" : "settings-primary"}
              onClick={onChoose}
              disabled={locked || busy !== null}
            >
              <FolderIcon size={13} />
              {busy === "vault" ? t("choosing") : vaultReady ? t("changeFolderDots") : t("chooseFolderDots")}
            </button>
          </div>

          {vault.path ? (
            <div className="s-card-body" style={{ paddingBottom: "10px" }}>
              <CopyField value={vault.path} />
            </div>
          ) : null}

          <dl className="s-facts" style={vault.path ? { borderTop: "0.5px solid var(--hairline)" } : undefined}>
            <FactRow
              label={t("folderLabel")}
              value={vault.path ? (vault.exists ? t("folderExists") : t("folderMissing")) : "—"}
              muted={!vault.path}
            />
            <FactRow
              label={t("library")}
              value={vault.path ? (vault.isVault ? t("isQuilloreVault") : t("notQuilloreVault")) : "—"}
              muted={!vault.path}
            />
          </dl>

          <div className="s-card-foot">
            <span className="s-inline-note">{vault.path ? t("vaultPathStoredNote") : t("vaultNotChosenNote")}</span>
          </div>
        </div>
        {error ? <InlineBanner tone="error">{error}</InlineBanner> : null}
      </SettingsGroup>

      <SettingsGroup title={t("vaultStorageOverview")}>
        <div className="s-card">
          <SettingRow
            title={storageSummary.title}
            description={storageSummary.detail ?? t("vaultStorageOverviewDesc")}
          >
            <button type="button" className="tool-btn" onClick={() => onNavigate("storage")}>
              <span>{t("configureStorageLink")}</span>
              <ChevronRightIcon size={13} />
            </button>
          </SettingRow>
        </div>
      </SettingsGroup>
    </div>
  )
}
