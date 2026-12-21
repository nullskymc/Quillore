import { useEffect, useRef, useState } from "preact/hooks"
import { callBridge } from "../../bridge"
import { t } from "../../i18n"
import type { BlobSettings, GoogleDriveStatus } from "../../types"
import { BooksIcon, CloudIcon, FolderIcon, StorageIcon } from "../Icons"
import {
  Disclosure,
  FactRow,
  InlineBanner,
  presentError,
  SettingRow,
  SettingsGroup,
  StatusPill,
} from "./SettingsPrimitives"

const DRIVE_PRIVACY_URL = "https://quillore.nullskymc.site/privacy"

async function openTrusted(url: string): Promise<void> {
  await callBridge("system.openExternal", { url })
}

function normalizeBlobSettings(settings: BlobSettings) {
  const backend = settings.activeBlobBackend || "none"
  const policy = settings.cachePolicy === "onDemand" ? "on_demand" : settings.cachePolicy || "full"
  return {
    activeBlobBackend: backend,
    cachePolicy: policy,
    maxCacheGB: policy === "on_demand" ? (settings.maxCacheGB ?? null) : null,
    localBlobPath: backend === "local" ? (settings.localBlobPath ?? "").trim() : "",
    postgresSyncURL: (settings.postgresSyncURL ?? "").trim(),
  }
}

export function StorageSection({
  locked,
  settings,
  saved,
  drive,
  onChange,
  onSaved,
  onDriveChange,
  onError,
  error,
}: {
  locked: boolean
  settings: BlobSettings
  saved: BlobSettings
  drive: GoogleDriveStatus
  onChange: (settings: BlobSettings) => void
  onSaved: (settings: BlobSettings) => void
  onDriveChange: (status: GoogleDriveStatus) => void
  onError: (message: string) => void
  error: string
}) {
  const normCurrent = normalizeBlobSettings(settings)
  const normSaved = normalizeBlobSettings(saved)
  const backend = normCurrent.activeBlobBackend
  const policy = normCurrent.cachePolicy

  const [busy, setBusy] = useState<"save" | "pick" | "pgTest" | null>(null)
  const [pgToken, setPgToken] = useState("")
  const [clearPgToken, setClearPgToken] = useState(false)
  const [pgStatus, setPgStatus] = useState<string>("")
  const [savedNotice, setSavedNotice] = useState(false)

  const dirty =
    normCurrent.activeBlobBackend !== normSaved.activeBlobBackend ||
    normCurrent.cachePolicy !== normSaved.cachePolicy ||
    normCurrent.maxCacheGB !== normSaved.maxCacheGB ||
    normCurrent.localBlobPath !== normSaved.localBlobPath ||
    normCurrent.postgresSyncURL !== normSaved.postgresSyncURL ||
    pgToken.trim().length > 0 ||
    clearPgToken
  const savedTimerRef = useRef<number | null>(null)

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
        postgresSyncURL: normCurrent.postgresSyncURL || null,
        postgresSyncToken: pgToken.trim() || null,
        clearPostgresToken: clearPgToken,
      })) as BlobSettings
      setPgToken("")
      setClearPgToken(false)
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
    setPgToken("")
    setClearPgToken(false)
    setPgStatus("")
    onChange(saved)
  }

  async function testPostgres() {
    if (locked || busy) return
    setBusy("pgTest")
    setPgStatus("")
    onError("")
    try {
      const result = (await callBridge("settings.testPostgresSync", {
        postgresSyncURL: normCurrent.postgresSyncURL || null,
        postgresSyncToken: pgToken.trim() || null,
      })) as { ok?: boolean; latestSeq?: number; schemaVersion?: number; authMode?: string; userId?: string }
      const who = result.userId ? ` · ${result.userId}` : ""
      const mode = result.authMode ? ` (${result.authMode})` : ""
      setPgStatus(`OK · v${result.schemaVersion ?? 1} · seq ${result.latestSeq ?? 0}${who}${mode}`)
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

      {backend === "none" ? (
        <InlineBanner
          tone="info"
          action={
            driveSignedIn ? (
              <button type="button" className="tool-btn" onClick={() => patch({ activeBlobBackend: "gdrive" })}>
                Google Drive
              </button>
            ) : undefined
          }
        >
          {driveSignedIn ? t("storageGdriveSignedInNote") : t("storageNoneNote")}
        </InlineBanner>
      ) : null}

      {backend === "gdrive" ? (
        <DriveAccountSection
          locked={locked}
          status={drive}
          onChange={onDriveChange}
          onError={onError}
        />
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
              <SettingRow title={t("maxCacheGb")} description={t("storageMaxCacheHint")}>
                <div className="s-input-unit-wrap" style={{ width: "128px" }}>
                  <input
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

      <SettingsGroup title={t("pgSyncTitle")}>
        <div className="s-card s-card-pad">
          <p className="s-row-desc" style={{ marginTop: 0, marginBottom: "12px" }}>
            {t("pgSyncDesc")}
          </p>
          <div className="s-form-grid-2">
            <label className="s-field">
              <span className="s-field-label">{t("pgSyncEndpoint")}</span>
              <input
                className="s-input mono"
                value={settings.postgresSyncURL ?? ""}
                placeholder="https://quillore-sync.nullskymc.site"
                disabled={locked || busy !== null}
                spellcheck={false}
                onInput={(event) => {
                  setPgStatus("")
                  patch({ postgresSyncURL: (event.currentTarget as HTMLInputElement).value })
                }}
              />
            </label>
            <label className="s-field">
              <span className="s-field-label">{t("pgSyncToken")}</span>
              <input
                type="password"
                className="s-input mono"
                value={pgToken}
                autoComplete="off"
                spellcheck={false}
                placeholder={settings.postgresTokenConfigured && !clearPgToken ? t("pgSyncTokenSaved") : "eyJ..."}
                disabled={locked || busy !== null}
                onInput={(event) => {
                  setClearPgToken(false)
                  setPgStatus("")
                  setPgToken((event.currentTarget as HTMLInputElement).value)
                }}
              />
            </label>
          </div>
          <div className="settings-actions" style={{ marginTop: "12px" }}>
            {settings.postgresAuthMode === "google" ? (
              <StatusPill tone="ok" dot>{t("pgSyncUsingGoogle")}</StatusPill>
            ) : null}
            <button
              type="button"
              className="tool-btn"
              disabled={locked || busy !== null || !normCurrent.postgresSyncURL}
              onClick={() => void testPostgres()}
            >
              {busy === "pgTest" ? t("pgSyncTesting") : t("pgSyncTestBtn")}
            </button>
            {settings.postgresTokenConfigured && !clearPgToken ? (
              <button
                type="button"
                className="tool-btn"
                disabled={locked || busy !== null}
                onClick={() => {
                  setClearPgToken(true)
                  setPgToken("")
                  setPgStatus("")
                }}
              >
                {t("pgSyncClearToken")}
              </button>
            ) : null}
            {pgStatus ? <StatusPill tone="ok" dot>{pgStatus}</StatusPill> : null}
          </div>
        </div>
      </SettingsGroup>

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
            className={dirty ? "settings-primary" : "tool-btn"}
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

function DriveAccountSection({
  locked,
  status,
  onChange,
  onError,
}: {
  locked: boolean
  status: GoogleDriveStatus
  onChange: (status: GoogleDriveStatus) => void
  onError: (message: string) => void
}) {
  const custom = status.clientMode === "custom"
  const [clientId, setClientId] = useState("")
  const [clientSecret, setClientSecret] = useState("")
  const [busy, setBusy] = useState<"save" | "login" | "logout" | "clear" | null>(null)
  const [waiting, setWaiting] = useState(false)
  const [advancedOpen, setAdvancedOpen] = useState(custom)

  const signedIn = status.state === "signedIn"
  const needsLogin = !signedIn || Boolean(status.reloginRequired) || !status.rootFolderReady
  const stateLabel = signedIn ? t("signedIn") : t("signedOut")
  const modeLabel = custom ? t("customClient") : t("builtInClient")

  useEffect(() => {
    if (custom) setAdvancedOpen(true)
  }, [custom])

  async function saveClient() {
    if (locked || busy) return
    setBusy("save")
    onError("")
    try {
      const result = (await callBridge("settings.saveGoogleDriveClient", {
        clientId,
        clientSecret,
      })) as GoogleDriveStatus
      setClientId("")
      setClientSecret("")
      onChange(result)
    } catch (reason) {
      onError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  async function clearClient() {
    if (locked || busy) return
    setBusy("clear")
    onError("")
    try {
      setClientId("")
      setClientSecret("")
      onChange((await callBridge("settings.clearGoogleDriveClient")) as GoogleDriveStatus)
    } catch (reason) {
      onError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  async function login() {
    if (locked || busy || waiting) return
    setWaiting(true)
    setBusy("login")
    onError("")
    try {
      const result = (await callBridge("sync.googleDriveLogin", {}, 0)) as GoogleDriveStatus
      onChange(result)
    } catch (reason) {
      onError(presentError(reason))
    } finally {
      setWaiting(false)
      setBusy(null)
    }
  }

  async function cancelLogin() {
    try {
      await callBridge("sync.googleDriveCancel")
    } catch (reason) {
      onError(presentError(reason))
    }
  }

  async function logout() {
    if (locked || busy) return
    setBusy("logout")
    onError("")
    try {
      onChange((await callBridge("sync.googleDriveLogout")) as GoogleDriveStatus)
    } catch (reason) {
      onError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  return (
    <>
      <SettingsGroup title={t("driveAccountTitle")}>
        <div className="s-card">
          <div className="s-card-head">
            <div className="s-card-head-left">
              <StatusPill tone={signedIn && !status.reloginRequired ? "ok" : status.reloginRequired ? "warn" : "neutral"}>
                {stateLabel}
              </StatusPill>
            </div>
            <div className="s-row-control">
              {waiting ? (
                <button type="button" className="tool-btn" onClick={() => void cancelLogin()}>
                  {t("cancel")}
                </button>
              ) : (
                <button
                  type="button"
                  className={needsLogin ? "settings-primary" : "tool-btn"}
                  disabled={locked || busy !== null}
                  onClick={() => void login()}
                >
                  {busy === "login" ? t("waiting") : signedIn ? t("relogin") : t("loginGoogleDrive")}
                </button>
              )}
              {signedIn ? (
                <button
                  type="button"
                  className="tool-btn"
                  disabled={locked || busy !== null}
                  onClick={() => void logout()}
                >
                  {busy === "logout" ? t("loggingOut") : t("logout")}
                </button>
              ) : null}
            </div>
          </div>

          <dl className="s-facts">
            <FactRow label={t("clientLabel")} value={modeLabel} />
            <FactRow
              label={t("rootFolder")}
              value={signedIn ? (status.rootFolderReady ? t("ready") : t("notReady")) : "—"}
              muted={!signedIn}
            />
          </dl>

          <div className="s-card-foot">
            <span className="s-inline-note">
              {t("driveNote")}{" "}
              <a
                className="text-btn"
                href={DRIVE_PRIVACY_URL}
                target="_blank"
                rel="noreferrer"
                onClick={(event) => {
                  if (locked) return
                  event.preventDefault()
                  void openTrusted(DRIVE_PRIVACY_URL)
                }}
              >
                {t("privacyPolicy")}
              </a>
            </span>
          </div>
        </div>

        {status.reloginRequired ? <InlineBanner tone="warn">{t("driveReloginRequired")}</InlineBanner> : null}
        {waiting ? <InlineBanner tone="info">{t("driveAuthorizeInBrowser")}</InlineBanner> : null}
      </SettingsGroup>

      <Disclosure summary={t("driveAdvancedSummary")} open={advancedOpen} onToggle={setAdvancedOpen}>
        <p className="s-row-desc" style={{ marginTop: 0, marginBottom: "12px" }}>
          {t("driveSecretNote")}
        </p>
        <div className="s-form-grid-2">
          <label className="s-field">
            <span className="s-field-label">Client ID</span>
            <input
              className="s-input mono"
              value={clientId}
              autoComplete="off"
              spellcheck={false}
              placeholder={status.maskedClientId || "Desktop OAuth Client ID"}
              disabled={locked || busy !== null}
              onInput={(event) => setClientId((event.currentTarget as HTMLInputElement).value)}
            />
          </label>
          <label className="s-field">
            <span className="s-field-label">Client Secret</span>
            <input
              type="password"
              className="s-input mono"
              value={clientSecret}
              autoComplete="off"
              spellcheck={false}
              placeholder={status.clientSecretSet ? t("clientSecretSetPlaceholder") : "Desktop client secret"}
              disabled={locked || busy !== null}
              onInput={(event) => setClientSecret((event.currentTarget as HTMLInputElement).value)}
            />
          </label>
        </div>
        <div className="settings-actions">
          <button
            type="button"
            className="tool-btn"
            disabled={locked || busy !== null || !clientId.trim()}
            onClick={() => void saveClient()}
          >
            {busy === "save" ? t("savingClient") : t("saveClient")}
          </button>
          {custom ? (
            <button
              type="button"
              className="tool-btn"
              disabled={locked || busy !== null}
              onClick={() => void clearClient()}
            >
              {busy === "clear" ? t("restoring") : t("restoreBuiltInClient")}
            </button>
          ) : null}
        </div>
      </Disclosure>
    </>
  )
}
