import { useEffect, useId, useRef, useState } from "preact/hooks"
import { callBridge } from "../../bridge"
import { t } from "../../i18n"
import type { BlobSettings, GoogleDriveStatus } from "../../types"
import { RadioGroup } from "../AriaPrimitives"
import { BooksIcon, CloudIcon, FolderIcon, StorageIcon } from "../Icons"
import {
  FormField,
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

  const [busy, setBusy] = useState<"save" | "pick" | "adoptLegacy" | "ignoreLegacy" | null>(null)
  const [savedNotice, setSavedNotice] = useState(false)
  const savedTimerRef = useRef<number | null>(null)
  const errorId = useId()
  const pendingLegacyLocalPath = saved.pendingLegacyLocalBlobPath?.trim() || ""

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

  async function adoptLegacyLocalPath() {
    if (locked || busy || !pendingLegacyLocalPath) return
    setBusy("adoptLegacy")
    onError("")
    try {
      const result = (await callBridge("settings.saveBlobConfig", {
        activeBlobBackend: "local",
        cachePolicy: policy,
        maxCacheGB: policy === "on_demand" ? settings.maxCacheGB ?? null : null,
        localBlobPath: pendingLegacyLocalPath,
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

  async function ignoreLegacyLocalPath() {
    if (locked || busy || !pendingLegacyLocalPath) return
    setBusy("ignoreLegacy")
    onError("")
    try {
      const result = (await callBridge("settings.saveBlobConfig", {
        activeBlobBackend: normSaved.activeBlobBackend,
        cachePolicy: normSaved.cachePolicy,
        maxCacheGB: normSaved.cachePolicy === "on_demand" ? saved.maxCacheGB ?? null : null,
        dismissLegacyLocalBlobPath: true,
      })) as BlobSettings
      onSaved(result)
    } catch (reason) {
      onError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  const driveSignedIn = drive.state === "signedIn"
  const driveReady = driveSignedIn && !drive.reloginRequired && drive.rootFolderReady

  return (
    <div className="settings-stack">
      <SettingsGroup title={t("storageBackendTitle")}>
        <RadioGroup
          label={t("storageBackend")}
          value={backend}
          disabled={locked}
          className="s-option-grid cols-3"
          optionClassName="s-option-card"
          activeOptionClassName="s-option-card active"
          options={[
            {
              id: "none",
              content: (
                <>
                  <div className="s-option-top">
                    <span className="s-option-title-wrap">
                      <BooksIcon size={15} />
                      <span className="s-option-title">{t("storageNoneTitle")}</span>
                    </span>
                  </div>
                  <span className="s-option-desc">{t("storageNoneDesc")}</span>
                </>
              ),
            },
            {
              id: "gdrive",
              content: (
                <>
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
                </>
              ),
            },
            {
              id: "local",
              content: (
                <>
                  <div className="s-option-top">
                    <span className="s-option-title-wrap">
                      <StorageIcon size={15} />
                      <span className="s-option-title">{t("storageLocalDir")}</span>
                    </span>
                  </div>
                  <span className="s-option-desc">{t("storageLocalDesc")}</span>
                </>
              ),
            },
          ]}
          onChange={(next) => patch({ activeBlobBackend: next })}
        />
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

      {pendingLegacyLocalPath ? (
        <InlineBanner tone="warn">
          <div>
            <strong>{t("localBlobLegacyPromptTitle")}</strong>: <code className="mono">{pendingLegacyLocalPath}</code>
            <p className="s-row-desc s-mt-xs s-mb-sm">{t("localBlobLegacyPromptDesc")}</p>
            <div className="settings-actions">
              <button
                type="button"
                className="tool-btn"
                disabled={locked || busy !== null}
                onClick={() => void adoptLegacyLocalPath()}
              >
                {t("localBlobLegacyAdoptBtn")}
              </button>
              <button
                type="button"
                className="tool-btn"
                disabled={locked || busy !== null}
                onClick={() => void ignoreLegacyLocalPath()}
              >
                {t("localBlobLegacyIgnoreBtn")}
              </button>
            </div>
          </div>
        </InlineBanner>
      ) : null}

      {backend === "local" ? (
        <SettingsGroup title={t("storageLocalDir")}>
          <div className="s-card s-card-pad">
            <FormField
              label={t("storageLocalDirDesc")}
              invalid={Boolean(error)}
              describedBy={error ? errorId : undefined}
            >
              {(controlProps) => (
                <div className="s-input-row">
                  <input
                    {...controlProps}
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
              )}
            </FormField>
          </div>
        </SettingsGroup>
      ) : null}

      {backend !== "none" ? (
        <SettingsGroup title={t("storageCacheTitle")}>
          <RadioGroup
            label={t("cachePolicy")}
            value={policy}
            disabled={locked}
            className="s-option-grid cols-2"
            optionClassName="s-option-card"
            activeOptionClassName="s-option-card active"
            options={[
              {
                id: "full",
                content: (
                  <>
                    <div className="s-option-top">
                      <span className="s-option-title">{t("cacheFull")}</span>
                    </div>
                    <span className="s-option-desc">{t("storageCacheFullDesc")}</span>
                  </>
                ),
              },
              {
                id: "on_demand",
                content: (
                  <>
                    <div className="s-option-top">
                      <span className="s-option-title">{t("cacheOnDemand")}</span>
                    </div>
                    <span className="s-option-desc">{t("storageCacheOnDemandDesc")}</span>
                  </>
                ),
              },
            ]}
            onChange={(next) => patch({ cachePolicy: next })}
          />

          {policy === "on_demand" ? (
            <div className="s-card">
              <SettingRow title={t("maxCacheGb")} description={t("storageMaxCacheHint")} htmlFor="storage-max-cache-gb">
                <div className="s-input-unit-wrap s-input-unit-wrap--compact">
                  <input
                    id="storage-max-cache-gb"
                    type="number"
                    min="0"
                    step="0.5"
                    className="s-input mono"
                    placeholder="∞"
                    value={settings.maxCacheGB ?? ""}
                    disabled={locked}
                    aria-invalid={error ? "true" : undefined}
                    aria-describedby={error ? errorId : undefined}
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

      {error ? <InlineBanner id={errorId} tone="error">{error}</InlineBanner> : null}

      <div className="s-savebar">
        <span
          role="status"
          aria-live="polite"
          className={`s-savebar-status ${dirty ? "dirty" : savedNotice ? "saved" : ""}`}
        >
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
