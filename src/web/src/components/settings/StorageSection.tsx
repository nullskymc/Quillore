import { useEffect, useRef, useState } from "preact/hooks"
import { callBridge } from "../../bridge"
import { t } from "../../i18n"
import type { BlobSettings, GoogleDriveStatus } from "../../types"
import { BooksIcon, CloudIcon, FolderIcon, StorageIcon } from "../Icons"
import {
  InlineBanner,
  presentError,
  SettingRow,
  SettingsGroup,
  StatusPill,
} from "./SettingsPrimitives"

function normalizeBlobSettings(settings: BlobSettings) {
  const backend = settings.activeBlobBackend || "none"
  const policy = settings.cachePolicy === "onDemand" ? "on_demand" : settings.cachePolicy || "full"
  return {
    activeBlobBackend: backend,
    cachePolicy: policy,
    maxCacheGB: policy === "on_demand" ? (settings.maxCacheGB ?? null) : null,
    localBlobPath: backend === "local" ? (settings.localBlobPath ?? "").trim() : "",
  }
}

export function StorageSection({
  locked,
  settings,
  saved,
  drive,
  onChange,
  onSaved,
  onNavigate,
  onError,
  error,
}: {
  locked: boolean
  settings: BlobSettings
  saved: BlobSettings
  drive: GoogleDriveStatus
  onChange: (settings: BlobSettings) => void
  onSaved: (settings: BlobSettings) => void
  onDriveChange?: (status: GoogleDriveStatus) => void
  onNavigate: (section: "account") => void
  onError: (message: string) => void
  error: string
}) {
  const normCurrent = normalizeBlobSettings(settings)
  const normSaved = normalizeBlobSettings(saved)
  const backend = normCurrent.activeBlobBackend
  const policy = normCurrent.cachePolicy

  const [busy, setBusy] = useState<"save" | "pick" | null>(null)
  const [savedNotice, setSavedNotice] = useState(false)
  const savedTimerRef = useRef<number | null>(null)

  const dirty =
    normCurrent.activeBlobBackend !== normSaved.activeBlobBackend ||
    normCurrent.cachePolicy !== normSaved.cachePolicy ||
    normCurrent.maxCacheGB !== normSaved.maxCacheGB ||
    normCurrent.localBlobPath !== normSaved.localBlobPath

  useEffect(() => {
    return () => {
      if (savedTimerRef.current !== null) window.clearTimeout(savedTimerRef.current)
    }
  }, [])

  function patch(next: Partial<BlobSettings>) {
    setSavedNotice(false)
    onChange({ ...settings, ...next })
  }

  async function pickDirectory() {
    if (locked || busy) return
    setBusy("pick")
    onError("")
    try {
      const result = (await callBridge("settings.chooseBlobDirectory", {}, 0)) as {
        cancelled?: boolean
        path?: string | null
      }
      if (!result.cancelled && result.path) patch({ localBlobPath: result.path, activeBlobBackend: "local" })
    } catch (reason) {
      onError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  async function save() {
    if (locked || busy || !dirty) return
    setBusy("save")
    onError("")
    try {
      const result = (await callBridge("settings.saveBlobConfig", {
        activeBlobBackend: backend,
        cachePolicy: policy,
        maxCacheGB: policy === "on_demand" ? settings.maxCacheGB ?? null : null,
        localBlobPath: backend === "local" ? settings.localBlobPath ?? "" : "",
        postgresSyncURL: settings.postgresSyncURL ?? null,
      })) as BlobSettings
      onSaved(result)
      setSavedNotice(true)
      if (savedTimerRef.current !== null) window.clearTimeout(savedTimerRef.current)
      savedTimerRef.current = window.setTimeout(() => setSavedNotice(false), 2500)
    } catch (reason) {
      onError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  function discard() {
    onError("")
    onChange(saved)
  }

  const driveSignedIn = drive.state === "signedIn"
  const driveReady = driveSignedIn && !drive.reloginRequired && drive.rootFolderReady

  return (
    <div className="settings-stack">
      <SettingsGroup title={t("storageBackendTitle")}>
        <div className="s-option-grid cols-3" role="radiogroup" aria-label={t("storageBackend")}>
          <button
            type="button"
            role="radio"
            aria-checked={backend === "none"}
            className={backend === "none" ? "s-option-card active" : "s-option-card"}
            disabled={locked}
            onClick={() => patch({ activeBlobBackend: "none" })}
          >
            <div className="s-option-top">
              <span className="s-option-title-wrap">
                <BooksIcon size={15} />
                <span className="s-option-title">{t("storageNoneTitle")}</span>
              </span>
            </div>
            <span className="s-option-desc">{t("storageNoneDesc")}</span>
          </button>

          <button
            type="button"
            role="radio"
            aria-checked={backend === "gdrive"}
            className={backend === "gdrive" ? "s-option-card active" : "s-option-card"}
            disabled={locked}
            onClick={() => patch({ activeBlobBackend: "gdrive" })}
          >
            <div className="s-option-top">
              <span className="s-option-title-wrap">
                <CloudIcon size={15} />
                <span className="s-option-title">Google Drive</span>
              </span>
            </div>
            <span className="s-option-desc">{t("storageGdriveDesc")}</span>
            <div className="s-option-foot">
              <StatusPill tone={driveReady ? "ok" : driveSignedIn ? "warn" : "neutral"} dot>
                {driveReady ? t("signedIn") : driveSignedIn ? t("notReady") : t("signedOut")}
              </StatusPill>
            </div>
          </button>

          <button
            type="button"
            role="radio"
            aria-checked={backend === "local"}
            className={backend === "local" ? "s-option-card active" : "s-option-card"}
            disabled={locked}
            onClick={() => patch({ activeBlobBackend: "local" })}
          >
            <div className="s-option-top">
              <span className="s-option-title-wrap">
                <StorageIcon size={15} />
                <span className="s-option-title">{t("storageLocalDir")}</span>
              </span>
            </div>
            <span className="s-option-desc">{t("storageLocalDesc")}</span>
          </button>
        </div>
      </SettingsGroup>

      {backend === "gdrive" ? (
        <div className="s-card">
          <SettingRow
            title={driveSignedIn ? (drive.email || drive.displayName || "Google Drive") : t("accountSignedOutTitle")}
            description={driveSignedIn ? "Google Drive · QuilloreLibrary" : t("storageManageAccountHint")}
          >
            <button type="button" className="tool-btn" onClick={() => onNavigate("account")}>
              {t("accountManageAccount")}
            </button>
          </SettingRow>
        </div>
      ) : null}

      {backend === "local" ? (
        <SettingsGroup title={t("storageLocalDir")}>
          <div className="s-card s-card-pad">
            <label className="s-field">
              <span className="s-field-label">{t("storageLocalDirDesc")}</span>
              <div className="s-input-row">
                <input
                  className="s-input mono"
                  value={settings.localBlobPath ?? ""}
                  placeholder="/Volumes/NAS/QuilloreBlobs"
                  disabled={locked}
                  spellcheck={false}
                  onInput={(event) => patch({ localBlobPath: (event.currentTarget as HTMLInputElement).value })}
                />
                <button
                  type="button"
                  className="tool-btn"
                  disabled={locked || busy !== null}
                  onClick={() => void pickDirectory()}
                >
                  <FolderIcon size={13} />
                  {busy === "pick" ? t("choosing") : t("chooseFolderDots")}
                </button>
              </div>
            </label>
          </div>
        </SettingsGroup>
      ) : null}

      {backend !== "none" ? (
        <SettingsGroup title={t("storageCacheTitle")}>
          <div className="s-option-grid cols-2" role="radiogroup" aria-label={t("cachePolicy")}>
            <button
              type="button"
              role="radio"
              aria-checked={policy === "full"}
              className={policy === "full" ? "s-option-card active" : "s-option-card"}
              disabled={locked}
              onClick={() => patch({ cachePolicy: "full" })}
            >
              <div className="s-option-top">
                <span className="s-option-title">{t("cacheFull")}</span>
              </div>
              <span className="s-option-desc">{t("storageCacheFullDesc")}</span>
            </button>

            <button
              type="button"
              role="radio"
              aria-checked={policy === "on_demand"}
              className={policy === "on_demand" ? "s-option-card active" : "s-option-card"}
              disabled={locked}
              onClick={() => patch({ cachePolicy: "on_demand" })}
            >
              <div className="s-option-top">
                <span className="s-option-title">{t("cacheOnDemand")}</span>
              </div>
              <span className="s-option-desc">{t("storageCacheOnDemandDesc")}</span>
            </button>
          </div>

          {policy === "on_demand" ? (
            <div className="s-card">
              <SettingRow title={t("maxCacheGb")} description={t("storageMaxCacheHint")} htmlFor="storage-max-cache-gb">
                <div className="s-input-unit-wrap" style={{ width: "128px" }}>
                  <input
                    id="storage-max-cache-gb"
                    type="number"
                    min="0"
                    step="0.5"
                    className="s-input mono"
                    placeholder="∞"
                    value={settings.maxCacheGB ?? ""}
                    disabled={locked}
                    onInput={(event) => {
                      const raw = (event.currentTarget as HTMLInputElement).value
                      patch({ maxCacheGB: raw === "" ? null : Number(raw) })
                    }}
                  />
                  <span className="s-input-unit">GB</span>
                </div>
              </SettingRow>
            </div>
          ) : null}
        </SettingsGroup>
      ) : null}

      {error ? <InlineBanner tone="error">{error}</InlineBanner> : null}

      <div className="s-savebar">
        <span className={`s-savebar-status ${dirty ? "dirty" : savedNotice ? "saved" : ""}`}>
          {dirty ? t("unsavedChanges") : t("configSynced")}
        </span>
        <div className="s-savebar-actions">
          {dirty ? (
            <button type="button" className="tool-btn" disabled={locked || busy !== null} onClick={discard}>
              {t("discardChanges")}
            </button>
          ) : null}
          <button
            type="button"
            className="settings-primary"
            disabled={locked || busy !== null || !dirty}
            onClick={() => void save()}
          >
            {busy === "save" ? t("saving") : t("saveChangesBtn")}
          </button>
        </div>
      </div>
    </div>
  )
}
