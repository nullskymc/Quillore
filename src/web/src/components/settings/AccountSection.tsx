import { useEffect, useId, useState } from "preact/hooks"
import { callBridge } from "../../bridge"
import { t } from "../../i18n"
import { announcePolite } from "../../live-announcer"
import { SERVICE_DEFAULTS } from "../../service-defaults.generated"
import { accountStatus, syncStatus } from "../../state"
import type { BlobSettings, GoogleDriveStatus } from "../../types"
import { CloudIcon, EyeIcon, EyeSlashIcon, SyncIcon } from "../Icons"
import {
  Disclosure,
  FactRow,
  FormField,
  InlineBanner,
  presentError,
  SettingRow,
  SettingsGroup,
  StatusPill,
} from "./SettingsPrimitives"

const DRIVE_PRIVACY_URL = SERVICE_DEFAULTS.googleDrive.privacyUrl
const DEFAULT_PG_SYNC_URL = SERVICE_DEFAULTS.postgresSync.defaultEndpoint

async function openTrusted(url: string): Promise<void> {
  await callBridge("system.openExternal", { url })
}

function accountInitial(drive: GoogleDriveStatus): string {
  const source = (drive.displayName || drive.email || "G").trim()
  return (source[0] || "G").toUpperCase()
}

export function AccountSection({
  locked,
  drive,
  blob,
  onDriveChange,
  onBlobReload,
  onNavigate,
  onError,
  error,
}: {
  locked: boolean
  drive: GoogleDriveStatus
  blob: BlobSettings
  onDriveChange: (status: GoogleDriveStatus) => void
  onBlobReload: (next: BlobSettings) => void
  onNavigate: (section: "storage" | "library") => void
  onError: (message: string) => void
  error: string
}) {
  const [busy, setBusy] = useState<"login" | "logout" | "sync" | "savePg" | "testPg" | "saveClient" | "clearClient" | "adoptLegacy" | "ignoreLegacy" | null>(null)
  const [waiting, setWaiting] = useState(false)
  const [advancedOpen, setAdvancedOpen] = useState(false)

  // Advanced self-hosted PG & proxy fields
  const [pgURL, setPgURL] = useState(blob.postgresSyncURL ?? "")
  const [pgToken, setPgToken] = useState("")
  const [clearPgToken, setClearPgToken] = useState(false)
  const [proxyURL, setProxyURL] = useState(blob.proxyURL ?? "")
  const [proxyDirty, setProxyDirty] = useState(false)
  const [revealProxy, setRevealProxy] = useState(false)
  const [pgTestMsg, setPgTestMsg] = useState("")

  // Advanced custom OAuth client fields
  const [clientId, setClientId] = useState("")
  const [clientSecret, setClientSecret] = useState("")
  const [errorSource, setErrorSource] = useState<"pg" | "client" | null>(null)
  const errorId = useId()

  useEffect(() => {
    setPgURL(blob.postgresSyncURL ?? "")
  }, [blob.postgresSyncURL])

  useEffect(() => {
    setProxyURL(blob.proxyURL ?? "")
    setProxyDirty(false)
  }, [blob.proxyURL])

  const signedIn = drive.state === "signedIn"
  const customClient = drive.clientMode === "custom"
  const syncing = syncStatus.value.state === "syncing"
  const activeSyncEndpoint = blob.postgresSyncURL?.trim() || ""
  const pendingLegacyEndpoint = blob.pendingLegacyPostgresSyncURL?.trim() || ""
  const displayName = drive.displayName?.trim() || drive.email?.trim() || t("accountConnectedFallback")
  const subtitle = drive.displayName?.trim() && drive.email?.trim() ? drive.email.trim() : t("accountSignedInDesc")

  async function refreshDriveAndBlob() {
    const [nextDrive, nextBlob] = await Promise.all([
      callBridge("settings.googleDriveStatus").catch(() => null),
      callBridge("settings.blobConfig").catch(() => null),
    ])
    if (nextDrive) {
      const typed = nextDrive as GoogleDriveStatus
      onDriveChange(typed)
      accountStatus.value = typed
    }
    if (nextBlob) {
      onBlobReload(nextBlob as BlobSettings)
    }
  }

  async function signIn() {
    if (locked || busy) return
    setBusy("login")
    setWaiting(true)
    setErrorSource(null)
    onError("")
    try {
      const next = (await callBridge("sync.googleDriveLogin", {}, 0)) as GoogleDriveStatus
      onDriveChange(next)
      accountStatus.value = next
      await refreshDriveAndBlob()
      void callBridge("sync.runNow", {}, 0).catch((reason) => {
        const msg = presentError(reason)
        syncStatus.value = { ...syncStatus.value, state: "error", message: msg }
        onError(msg)
      })
    } catch (reason) {
      onError(presentError(reason))
    } finally {
      setWaiting(false)
      setBusy(null)
    }
  }

  async function signOut() {
    if (locked || busy) return
    setBusy("logout")
    setErrorSource(null)
    onError("")
    try {
      const next = (await callBridge("sync.googleDriveLogout")) as GoogleDriveStatus
      onDriveChange(next)
      accountStatus.value = next
      await refreshDriveAndBlob()
    } catch (reason) {
      onError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  async function syncNow() {
    if (locked || busy || syncing) return
    setBusy("sync")
    setErrorSource(null)
    onError("")
    syncStatus.value = { ...syncStatus.value, state: "syncing" }
    try {
      await callBridge("sync.runNow", {}, 0)
    } catch (reason) {
      const msg = presentError(reason)
      syncStatus.value = { ...syncStatus.value, state: "error", message: msg }
      onError(msg)
    } finally {
      setBusy(null)
    }
  }

  async function cancelLogin() {
    if (locked) return
    await callBridge("sync.googleDriveCancel").catch(() => undefined)
    setWaiting(false)
    setBusy(null)
  }

  async function savePg() {
    if (locked || busy) return
    setBusy("savePg")
    setPgTestMsg("")
    setErrorSource(null)
    onError("")
    try {
      const next = (await callBridge("settings.saveBlobConfig", {
        activeBlobBackend: blob.activeBlobBackend || "none",
        cachePolicy: blob.cachePolicy || "on_demand",
        maxCacheGB: blob.maxCacheGB ?? null,
        localBlobPath: blob.localBlobPath ?? "",
        postgresSyncURL: pgURL.trim() || null,
        postgresSyncToken: pgToken.trim() || null,
        clearPostgresToken: clearPgToken,
        ...(blob.proxyURL !== undefined && proxyDirty ? { proxyURL: proxyURL.trim() } : {}),
      })) as BlobSettings
      setPgToken("")
      setClearPgToken(false)
      setProxyDirty(false)
      setRevealProxy(false)
      onBlobReload(next)
      const savedMsg = t("configSynced")
      setPgTestMsg(savedMsg)
      announcePolite(savedMsg)
    } catch (reason) {
      setErrorSource("pg")
      onError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  async function testPg() {
    if (locked || busy) return
    setBusy("testPg")
    setPgTestMsg("")
    setErrorSource(null)
    onError("")
    try {
      const result = (await callBridge("settings.testPostgresSync", {
        postgresSyncURL: pgURL.trim() || DEFAULT_PG_SYNC_URL,
        postgresSyncToken: pgToken.trim() || null,
      })) as { schemaVersion?: number; latestSeq?: number; authMode?: string; userId?: string }
      const who = result.userId ? ` · ${result.userId}` : ""
      const mode = result.authMode ? ` (${result.authMode})` : ""
      const testMsg = `OK · v${result.schemaVersion ?? 2} · seq ${result.latestSeq ?? 0}${who}${mode}`
      setPgTestMsg(testMsg)
      announcePolite(testMsg)
    } catch (reason) {
      setErrorSource("pg")
      onError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  async function adoptLegacyEndpoint() {
    if (locked || busy || !pendingLegacyEndpoint) return
    setBusy("adoptLegacy")
    setPgTestMsg("")
    onError("")
    try {
      const next = (await callBridge("settings.saveBlobConfig", {
        activeBlobBackend: blob.activeBlobBackend || "none",
        cachePolicy: blob.cachePolicy || "on_demand",
        maxCacheGB: blob.maxCacheGB ?? null,
        localBlobPath: blob.localBlobPath ?? "",
        postgresSyncURL: pendingLegacyEndpoint,
      })) as BlobSettings
      onBlobReload(next)
      setPgTestMsg(t("configSynced"))
    } catch (reason) {
      onError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  async function ignoreLegacyEndpoint() {
    if (locked || busy || !pendingLegacyEndpoint) return
    setBusy("ignoreLegacy")
    onError("")
    try {
      const next = (await callBridge("settings.saveBlobConfig", {
        activeBlobBackend: blob.activeBlobBackend || "none",
        cachePolicy: blob.cachePolicy || "on_demand",
        maxCacheGB: blob.maxCacheGB ?? null,
        localBlobPath: blob.localBlobPath ?? "",
        dismissLegacyPostgresSyncURL: true,
      })) as BlobSettings
      onBlobReload(next)
    } catch (reason) {
      onError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  async function saveCustomClient() {
    if (locked || busy || !clientId.trim()) return
    setBusy("saveClient")
    setErrorSource(null)
    onError("")
    try {
      const next = (await callBridge("settings.saveGoogleDriveClient", {
        clientId: clientId.trim(),
        clientSecret: clientSecret.trim(),
      })) as GoogleDriveStatus
      setClientId("")
      setClientSecret("")
      onDriveChange(next)
      accountStatus.value = next
    } catch (reason) {
      setErrorSource("client")
      onError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  async function clearCustomClient() {
    if (locked || busy) return
    setBusy("clearClient")
    onError("")
    try {
      const next = (await callBridge("settings.clearGoogleDriveClient")) as GoogleDriveStatus
      onDriveChange(next)
      accountStatus.value = next
    } catch (reason) {
      onError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  return (
    <div className="settings-stack">
      <div className="s-card s-account-hero">
        <div className={signedIn ? "s-account-avatar signed-in" : "s-account-avatar"}>
          {signedIn ? accountInitial(drive) : <CloudIcon size={22} />}
        </div>
        <div className="s-account-copy">
          <div className="s-account-title-row">
            <span className="s-account-name">{signedIn ? displayName : t("accountSignedOutTitle")}</span>
            <StatusPill tone={signedIn ? (drive.reloginRequired ? "warn" : "ok") : "neutral"} dot>
              {signedIn ? (drive.reloginRequired ? t("reloginShort") : t("signedIn")) : t("signedOut")}
            </StatusPill>
          </div>
          <p className="s-account-sub">{signedIn ? subtitle : t("accountSignedOutDesc")}</p>
        </div>
        <div className="s-account-actions">
          {waiting ? (
            <button type="button" className="tool-btn" onClick={() => void cancelLogin()}>
              {t("cancel")}
            </button>
          ) : signedIn ? (
            <>
              <button
                type="button"
                className="settings-primary"
                disabled={locked || busy !== null || syncing}
                onClick={() => void syncNow()}
              >
                <SyncIcon size={13} />
                {syncing || busy === "sync" ? t("syncing") : t("syncNow")}
              </button>
              <button
                type="button"
                className="tool-btn"
                disabled={locked || busy !== null}
                onClick={() => void signOut()}
              >
                {busy === "logout" ? t("signingOut") : t("signOut")}
              </button>
            </>
          ) : (
            <button
              type="button"
              className="settings-primary"
              disabled={locked || busy !== null}
              onClick={() => void signIn()}
            >
              {busy === "login" ? t("connecting") : t("accountSignInBtn")}
            </button>
          )}
        </div>
      </div>

      {waiting ? <InlineBanner tone="info">{t("driveAuthorizeInBrowser")}</InlineBanner> : null}
      {drive.reloginRequired ? <InlineBanner tone="warn">{t("driveReloginRequired")}</InlineBanner> : null}
      {pendingLegacyEndpoint ? (
        <InlineBanner tone="warn">
          <div>
            <strong>{t("pgSyncLegacyPromptTitle")}</strong>: <code className="mono">{pendingLegacyEndpoint}</code>
            <p className="s-row-desc s-mt-xs s-mb-sm">{t("pgSyncLegacyPromptDesc")}</p>
            <div className="settings-actions">
              <button
                type="button"
                className="tool-btn"
                disabled={locked || busy !== null}
                onClick={() => void adoptLegacyEndpoint()}
              >
                {t("pgSyncLegacyAdoptBtn")}
              </button>
              <button
                type="button"
                className="tool-btn"
                disabled={locked || busy !== null}
                onClick={() => void ignoreLegacyEndpoint()}
              >
                {t("pgSyncLegacyIgnoreBtn")}
              </button>
            </div>
          </div>
        </InlineBanner>
      ) : null}
      {error ? <InlineBanner id={errorId} tone="error">{error}</InlineBanner> : null}

      <SettingsGroup title={t("accountSyncOverviewTitle")}>
        <div className="s-card">
          <SettingRow
            title={t("pgSyncTitle")}
            description={
              activeSyncEndpoint
                ? activeSyncEndpoint
                : signedIn
                  ? t("pgSyncNotConfigured")
                  : t("accountMetaSyncSignedOut")
            }
          >
            <StatusPill tone={activeSyncEndpoint && (signedIn || blob.postgresTokenConfigured) ? "ok" : "neutral"} dot>
              {!activeSyncEndpoint
                ? t("inactive")
                : signedIn
                  ? t("pgSyncUsingGoogleShort")
                  : blob.postgresTokenConfigured
                    ? "Token"
                    : t("inactive")}
            </StatusPill>
          </SettingRow>
          <SettingRow
            title={t("accountDriveAttachmentsTitle")}
            description={
              blob.activeBlobBackend === "gdrive"
                ? `Google Drive · ${SERVICE_DEFAULTS.googleDrive.rootFolderName}`
                : blob.activeBlobBackend === "local"
                  ? blob.localBlobPath || t("storageLocalDir")
                  : t("storageNoneTitle")
            }
          >
            <button type="button" className="tool-btn" onClick={() => onNavigate("storage")}>
              {t("accountManageStorage")}
            </button>
          </SettingRow>
          <dl className="s-facts">
            <FactRow
              label={t("privacyPolicy")}
              value={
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
                  {DRIVE_PRIVACY_URL.replace(/^https?:\/\//, "")}
                </a>
              }
            />
          </dl>
        </div>
      </SettingsGroup>

      <Disclosure summary={t("accountAdvancedSummary")} open={advancedOpen} onToggle={setAdvancedOpen}>
        <p className="s-row-desc s-mt-0 s-mb-lg">
          {t("accountAdvancedDesc")}
        </p>

        <div className="s-form-grid-2">
          <FormField
            label={t("pgSyncEndpoint")}
            invalid={Boolean(error) && errorSource === "pg"}
            describedBy={error && errorSource === "pg" ? errorId : undefined}
          >
            {(controlProps) => (
              <input
                {...controlProps}
                className="s-input mono"
                value={pgURL}
                placeholder={DEFAULT_PG_SYNC_URL}
                disabled={locked || busy !== null}
                spellcheck={false}
                onInput={(event) => {
                  setPgTestMsg("")
                  setPgURL((event.currentTarget as HTMLInputElement).value)
                }}
              />
            )}
          </FormField>
          <FormField
            label={t("pgSyncTokenOptional")}
            invalid={Boolean(error) && errorSource === "pg"}
            describedBy={error && errorSource === "pg" ? errorId : undefined}
          >
            {(controlProps) => (
              <input
                {...controlProps}
                type="password"
                className="s-input mono"
                value={pgToken}
                autoComplete="off"
                spellcheck={false}
                placeholder={blob.postgresTokenConfigured && !clearPgToken ? t("pgSyncTokenSaved") : t("pgSyncTokenOptionalPlaceholder")}
                disabled={locked || busy !== null}
                onInput={(event) => {
                  setClearPgToken(false)
                  setPgTestMsg("")
                  setPgToken((event.currentTarget as HTMLInputElement).value)
                }}
              />
            )}
          </FormField>
        </div>

        {blob.proxyURL !== undefined ? (
          <FormField
            label={t("proxyUrlLabel")}
            className="s-mt-md"
            hint={t("proxyUrlHint")}
            hintClassName="s-row-desc s-mt-xs"
            invalid={Boolean(error) && errorSource === "pg"}
            describedBy={error && errorSource === "pg" ? errorId : undefined}
          >
            {(controlProps) => (
              <div className="s-input-row">
                <input
                  {...controlProps}
                  type={revealProxy ? "text" : "password"}
                  className="s-input mono"
                  value={proxyURL}
                  autoComplete="off"
                  placeholder={t("proxyUrlPlaceholder")}
                  disabled={locked || busy !== null}
                  spellcheck={false}
                  onInput={(event) => {
                    setPgTestMsg("")
                    setProxyDirty(true)
                    setProxyURL((event.currentTarget as HTMLInputElement).value)
                  }}
                />
                <button
                  type="button"
                  className="icon-btn"
                  aria-label={revealProxy ? t("hide") : t("show")}
                  title={revealProxy ? t("hide") : t("show")}
                  disabled={locked || busy !== null}
                  onClick={() => setRevealProxy((prev) => !prev)}
                >
                  {revealProxy ? <EyeSlashIcon size={14} /> : <EyeIcon size={14} />}
                </button>
              </div>
            )}
          </FormField>
        ) : null}

        <div className="settings-actions s-mt-md s-mb-xl">
          <button type="button" className="tool-btn" disabled={locked || busy !== null} onClick={() => void savePg()}>
            {busy === "savePg" ? t("savingClient") : t("saveChangesBtn")}
          </button>
          <button type="button" className="tool-btn" disabled={locked || busy !== null} onClick={() => void testPg()}>
            {busy === "testPg" ? t("pgSyncTesting") : t("pgSyncTestBtn")}
          </button>
          {blob.postgresTokenConfigured && !clearPgToken ? (
            <button
              type="button"
              className="tool-btn"
              disabled={locked || busy !== null}
              onClick={() => {
                setClearPgToken(true)
                setPgToken("")
              }}
            >
              {t("pgSyncClearToken")}
            </button>
          ) : null}
          {pgTestMsg ? <StatusPill tone="ok" dot>{pgTestMsg}</StatusPill> : null}
        </div>

        <div className="s-divider-subtle" />

        <p className="s-row-desc s-mt-xl s-mb-md">
          {t("driveSecretNote")}
        </p>
        <div className="s-form-grid-2">
          <FormField
            label="Client ID"
            invalid={Boolean(error) && errorSource === "client"}
            describedBy={error && errorSource === "client" ? errorId : undefined}
          >
            {(controlProps) => (
              <input
                {...controlProps}
                className="s-input mono"
                value={clientId}
                autoComplete="off"
                spellcheck={false}
                placeholder={drive.maskedClientId || "Desktop OAuth Client ID"}
                disabled={locked || busy !== null}
                onInput={(event) => setClientId((event.currentTarget as HTMLInputElement).value)}
              />
            )}
          </FormField>
          <FormField
            label="Client Secret"
            invalid={Boolean(error) && errorSource === "client"}
            describedBy={error && errorSource === "client" ? errorId : undefined}
          >
            {(controlProps) => (
              <input
                {...controlProps}
                type="password"
                className="s-input mono"
                value={clientSecret}
                autoComplete="off"
                spellcheck={false}
                placeholder={drive.clientSecretSet ? t("clientSecretSetPlaceholder") : "Desktop client secret"}
                disabled={locked || busy !== null}
                onInput={(event) => setClientSecret((event.currentTarget as HTMLInputElement).value)}
              />
            )}
          </FormField>
        </div>
        <div className="settings-actions s-mt-md">
          <button
            type="button"
            className="tool-btn"
            disabled={locked || busy !== null || !clientId.trim()}
            onClick={() => void saveCustomClient()}
          >
            {busy === "saveClient" ? t("savingClient") : t("saveClient")}
          </button>
          {customClient ? (
            <button
              type="button"
              className="tool-btn"
              disabled={locked || busy !== null}
              onClick={() => void clearCustomClient()}
            >
              {busy === "clearClient" ? t("restoring") : t("restoreBuiltInClient")}
            </button>
          ) : null}
        </div>
      </Disclosure>
    </div>
  )
}
