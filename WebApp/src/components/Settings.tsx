import { useEffect, useRef, useState } from "preact/hooks"
import { BridgeCallError, bridgeAvailable, callBridge, setModelProgressListener } from "../bridge"
import { languagePref, setLanguagePref, t, type MessageKey } from "../i18n"
import { closeSettings, noteZoteroStatus } from "../state"
import type {
  BlobSettings,
  CLIStatus,
  GoogleDriveStatus,
  LanguagePref,
  LinkedAttachmentBacklog,
  LinkedAttachmentImportReport,
  ModelDownloadProgress,
  ModelStatus,
  SettingsSnapshot,
  VaultChoiceResult,
  VaultStatus,
  ZoteroAccountStatus,
  ZoteroPermissions,
} from "../types"
import { explainMissing } from "./missingFiles"
import {
  BooksIcon,
  CheckIcon,
  CloseIcon,
  CloudIcon,
  CopyIcon,
  FolderIcon,
  InfoIcon,
  PersonCircleIcon,
  SlidersIcon,
  SparklesIcon,
  StorageIcon,
  SyncIcon,
  TerminalIcon,
} from "./Icons"
import { ZoteroKeyForm } from "./ZoteroKeyForm"
import "./settings-cli.css"
import "./settings-gdrive.css"

const sections: { id: SectionId; labelKey: MessageKey; icon: () => preact.JSX.Element }[] = [
  { id: "general", labelKey: "settingsGeneral", icon: () => <SlidersIcon size={15} /> },
  { id: "zotero", labelKey: "settingsZotero", icon: () => <PersonCircleIcon size={15} /> },
  { id: "library", labelKey: "settingsLibrary", icon: () => <BooksIcon size={15} /> },
  { id: "drive", labelKey: "settingsDrive", icon: () => <CloudIcon size={15} /> },
  { id: "storage", labelKey: "settingsStorage", icon: () => <StorageIcon size={15} /> },
  { id: "search", labelKey: "settingsSearch", icon: () => <SparklesIcon size={15} /> },
  { id: "cli", labelKey: "settingsCli", icon: () => <TerminalIcon size={15} /> },
  { id: "about", labelKey: "settingsAbout", icon: () => <InfoIcon size={15} /> },
]

type SectionId = "general" | "zotero" | "library" | "drive" | "storage" | "search" | "cli" | "about"

const permissionRows: { key: keyof ZoteroPermissions; labelKey: MessageKey }[] = [
  { key: "library", labelKey: "permLibrary" },
  { key: "notes", labelKey: "permNotes" },
  { key: "files", labelKey: "permFiles" },
  { key: "write", labelKey: "permWrite" },
]

const shortcuts: { keys: string[]; labelKey: MessageKey }[] = [
  { keys: ["⌘", "K"], labelKey: "shortcutSearch" },
  { keys: ["↑", "↓"], labelKey: "shortcutSelectPaper" },
  { keys: ["⌘", "\\"], labelKey: "shortcutFocus" },
  { keys: ["⌘", "1–4"], labelKey: "shortcutTabs" },
  { keys: ["⌘", ","], labelKey: "shortcutSettings" },
]

const emptyVault: VaultStatus = {
  path: null,
  exists: false,
  isVault: false,
  cachePolicy: null,
  activeBlobBackend: null,
}

function present(error: unknown): string {
  if (error instanceof Error && error.message.trim()) return error.message
  return t("operationFailed")
}

function vaultFromChoice(result: VaultChoiceResult): VaultStatus {
  return {
    path: result.path ?? null,
    exists: Boolean(result.exists),
    isVault: Boolean(result.isVault),
    cachePolicy: result.cachePolicy ?? null,
    activeBlobBackend: result.activeBlobBackend ?? null,
  }
}

function display(value: string | null | undefined): string {
  const text = value?.trim()
  return text ? text : "—"
}

export function SettingsPanel() {
  const inApp = bridgeAvailable()
  const dialog = useRef<HTMLDivElement>(null)
  const [section, setSection] = useState<SectionId>("general")
  const [appVersion, setAppVersion] = useState<string | null>(null)
  const [vault, setVault] = useState<VaultStatus>(emptyVault)
  const [zotero, setZotero] = useState<ZoteroAccountStatus>({ connected: false })
  const [loaded, setLoaded] = useState(!inApp)
  const [busy, setBusy] = useState<"verify" | "disconnect" | "vault" | null>(null)
  const [formError, setFormError] = useState("")
  const [confirmDisconnect, setConfirmDisconnect] = useState(false)
  const [drive, setDrive] = useState<GoogleDriveStatus>({
    state: "signedOut",
    rootFolderReady: false,
    clientMode: "builtIn",
    relayHost: "quillore.nullskymc.site",
    clientSecretSet: false,
  })
  const [blob, setBlob] = useState<BlobSettings>({ activeBlobBackend: "none", cachePolicy: "full" })
  const [savedBlob, setSavedBlob] = useState<BlobSettings>({ activeBlobBackend: "none", cachePolicy: "full" })

  useEffect(() => {
    const previous = document.activeElement instanceof HTMLElement ? document.activeElement : null
    dialog.current?.focus()
    function onKey(event: KeyboardEvent) {
      if (event.key !== "Escape") return
      event.preventDefault()
      event.stopPropagation()
      closeSettings()
    }
    window.addEventListener("keydown", onKey)
    return () => {
      window.removeEventListener("keydown", onKey)
      if (previous?.isConnected) previous.focus()
    }
  }, [])

  useEffect(() => {
    if (!inApp) return
    let cancelled = false
    void callBridge("settings.get")
      .then((result) => {
        if (cancelled) return
        const snapshot = result as SettingsSnapshot
        setAppVersion(snapshot.appVersion)
        setVault(snapshot.vault)
        setZotero(snapshot.zotero)
        noteZoteroStatus(snapshot.zotero)
        setLoaded(true)
      })
      .catch((error) => {
        if (cancelled) return
        setFormError(present(error))
        setLoaded(true)
      })
    void callBridge("settings.googleDriveStatus")
      .then((result) => {
        if (!cancelled) setDrive(result as GoogleDriveStatus)
      })
      .catch(() => undefined)
    void callBridge("settings.blobConfig")
      .then((result) => {
        if (cancelled) return
        const next = result as BlobSettings
        setBlob(next)
        setSavedBlob(next)
      })
      .catch(() => undefined)
    return () => {
      cancelled = true
    }
  }, [inApp])

  function selectSection(next: SectionId) {
    setSection(next)
    setFormError("")
    setConfirmDisconnect(false)
  }

  function acceptZotero(next: ZoteroAccountStatus) {
    setZotero(next)
    noteZoteroStatus(next)
    setFormError("")
    setConfirmDisconnect(false)
  }

  async function reverify() {
    if (!inApp || busy) return
    setBusy("verify")
    setFormError("")
    try {
      const result = (await callBridge("sync.zoteroStatus", { verify: true }, 25_000)) as ZoteroAccountStatus
      setZotero(result)
      noteZoteroStatus(result)
    } catch (error) {
      setFormError(present(error))
    } finally {
      setBusy(null)
    }
  }

  async function disconnect() {
    if (!inApp || busy) return
    setBusy("disconnect")
    setFormError("")
    try {
      const result = (await callBridge("sync.disconnectZotero")) as ZoteroAccountStatus
      setZotero(result)
      setConfirmDisconnect(false)
      noteZoteroStatus(result)
    } catch (error) {
      setFormError(present(error))
    } finally {
      setBusy(null)
    }
  }

  async function chooseVault() {
    if (!inApp || busy) return
    setBusy("vault")
    setFormError("")
    try {
      const result = (await callBridge("settings.chooseVault", {}, 0)) as VaultChoiceResult
      if (!result.cancelled) {
        setVault(vaultFromChoice(result))
      }
    } catch (error) {
      setFormError(present(error))
    } finally {
      setBusy(null)
    }
  }

  const currentSection = sections.find((item) => item.id === section)
  const title = currentSection ? t(currentSection.labelKey) : t("settings")
  const locked = !inApp

  return (
    <div
      className="settings-backdrop"
      onMouseDown={(event) => {
        if (event.target === event.currentTarget) closeSettings()
      }}
    >
      <div
        className="settings-window"
        role="dialog"
        aria-modal="true"
        aria-labelledby="settings-title"
        tabIndex={-1}
        ref={dialog}
      >
        <nav className="settings-nav" aria-label={t("settingsSectionsAria")}>
          <p className="settings-nav-caption">{t("preferences")}</p>
          {sections.map((item) => (
            <button
              key={item.id}
              type="button"
              className={section === item.id ? "settings-nav-btn active" : "settings-nav-btn"}
              aria-current={section === item.id ? "page" : undefined}
              onClick={() => selectSection(item.id)}
            >
              {item.icon()}
              <span>{t(item.labelKey)}</span>
            </button>
          ))}
          <span className="settings-nav-version mono">{appVersion ? `v${appVersion}` : "Quillore"}</span>
        </nav>
        <section className="settings-main">
          <header className="settings-head">
            <h2 id="settings-title">{title}</h2>
            <button
              type="button"
              className="icon-btn"
              aria-label={t("done")}
              title={`${t("done")} (Esc)`}
              onClick={() => closeSettings()}
            >
              <CloseIcon size={14} />
            </button>
          </header>
          <div className="settings-content">
            {locked && section !== "general" ? <p className="settings-note">{t("runInApp")}</p> : null}
            {!loaded && section !== "general" ? <p className="settings-copy">{t("loadingSettings")}</p> : null}
            {section === "general" ? <GeneralSection /> : null}
            {loaded && section === "zotero" ? (
              <ZoteroSection
                locked={locked}
                busy={busy}
                account={zotero}
                error={formError}
                confirmDisconnect={confirmDisconnect}
                onAccount={acceptZotero}
                onVerify={() => void reverify()}
                onAskDisconnect={() => {
                  setFormError("")
                  setConfirmDisconnect(true)
                }}
                onCancelDisconnect={() => setConfirmDisconnect(false)}
                onDisconnect={() => void disconnect()}
              />
            ) : null}
            {loaded && section === "library" ? (
              <LibrarySection locked={locked} busy={busy} vault={vault} error={formError} onChoose={() => void chooseVault()} />
            ) : null}
            {loaded && section === "drive" ? (
              <DriveSection locked={locked} status={drive} onChange={setDrive} onError={setFormError} error={formError} />
            ) : null}
            {loaded && section === "storage" ? (
              <StorageSection
                locked={locked}
                settings={blob}
                saved={savedBlob}
                onChange={setBlob}
                onSaved={(next) => {
                  setBlob(next)
                  setSavedBlob(next)
                }}
                onError={setFormError}
                error={formError}
              />
            ) : null}
            {loaded && section === "search" ? <ModelSection locked={locked} /> : null}
            {loaded && section === "cli" ? <CLISection locked={locked} /> : null}
            {loaded && section === "about" ? <AboutSection version={appVersion} inApp={inApp} /> : null}
          </div>
        </section>
      </div>
    </div>
  )
}

function GeneralSection() {
  const current = languagePref.value
  const choices: { id: LanguagePref; labelKey: MessageKey }[] = [
    { id: "system", labelKey: "languageSystem" },
    { id: "zh-Hans", labelKey: "languageZh" },
    { id: "en", labelKey: "languageEn" },
  ]
  return (
    <div>
      <div className="settings-card">
        <p className="settings-label" style={{ marginTop: 0 }}>{t("uiLanguage")}</p>
        <div className="segmented settings-segment" role="radiogroup" aria-label={t("uiLanguage")}>
          {choices.map((choice) => (
            <button
              key={choice.id}
              type="button"
              role="radio"
              aria-checked={current === choice.id}
              className={current === choice.id ? "segment active" : "segment"}
              onClick={() => setLanguagePref(choice.id)}
            >
              {t(choice.labelKey)}
            </button>
          ))}
        </div>
        <p className="settings-copy" style={{ marginTop: "10px" }}>{t("languageFooter")}</p>
      </div>
    </div>
  )
}

function ZoteroSection({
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
  if (account.connected) {
    const name = account.displayName?.trim() || account.username?.trim() || t("connected")
    return (
      <div>
        <div className="settings-card">
          <div className="settings-card-head">
            <span className="sync-dot live" aria-hidden="true" />
            <p className="settings-copy">
              <strong>{name}</strong>
              {account.username && account.displayName ? ` · ${account.username}` : ""}
            </p>
          </div>
          <dl className="settings-facts">
            <div>
              <dt>{t("username")}</dt>
              <dd>{display(account.username)}</dd>
            </div>
            <div>
              <dt>{t("displayName")}</dt>
              <dd>{display(account.displayName)}</dd>
            </div>
            <div>
              <dt>userID</dt>
              <dd className="mono">{display(account.userID)}</dd>
            </div>
            <div>
              <dt>API Key</dt>
              <dd className="mono">{display(account.maskedKey)}</dd>
            </div>
          </dl>
          {account.permissions ? (
            <div className="settings-perms" aria-label={t("permissionsAria")}>
              {permissionRows.map((row) => {
                const allowed = account.permissions?.[row.key] === true
                return (
                  <span key={row.key} className={allowed ? "chip settings-perm ok" : "chip settings-perm"}>
                    {allowed ? "✓" : "✗"} {t(row.labelKey)}
                  </span>
                )
              })}
            </div>
          ) : (
            <p className="settings-copy">{t("permissionsReverifyHint")}</p>
          )}
        </div>
        <ZoteroKeyForm account={account} locked={locked || busy !== null} onAccount={onAccount} />
        {account.warnings && account.warnings.length > 0 ? (
          <ul className="settings-warnings">
            {account.warnings.map((warning) => (
              <li key={warning}>{warning}</li>
            ))}
          </ul>
        ) : null}
        {error ? <p className="settings-error">{error}</p> : null}
        <div className="settings-card">
          {confirmDisconnect ? (
            <div className="settings-confirm" style={{ marginTop: 0 }}>
              <p>{t("disconnectZoteroConfirm")}</p>
              <div className="settings-actions">
                <button type="button" className="tool-btn" onClick={onCancelDisconnect} disabled={busy !== null}>
                  {t("cancel")}
                </button>
                <button type="button" className="settings-primary" onClick={onDisconnect} disabled={locked || busy !== null}>
                  {busy === "disconnect" ? t("disconnecting") : t("disconnect")}
                </button>
              </div>
            </div>
          ) : (
            <div className="settings-actions" style={{ marginTop: 0 }}>
              <button type="button" className="tool-btn" onClick={onVerify} disabled={locked || busy !== null}>
                <SyncIcon size={13} />
                {busy === "verify" ? t("reverifying") : t("reverify")}
              </button>
              <button type="button" className="tool-btn settings-danger" onClick={onAskDisconnect} disabled={locked || busy !== null}>
                {t("disconnect")}
              </button>
            </div>
          )}
        </div>
      </div>
    )
  }

  return <ZoteroKeyForm account={account} locked={locked || busy !== null} onAccount={onAccount} />
}

function LibrarySection({
  locked,
  busy,
  vault,
  error,
  onChoose,
}: {
  locked: boolean
  busy: string | null
  vault: VaultStatus
  error: string
  onChoose: () => void
}) {
  const vaultReady = Boolean(vault.path && vault.exists && vault.isVault)
  return (
    <div>
      <div className="settings-card">
        {vault.path ? (
          <p className="settings-copy">{t("vaultPathStoredNote")}</p>
        ) : (
          <p className="settings-copy">{t("vaultNotChosenNote")}</p>
        )}
        <dl className="settings-facts">
          <div>
            <dt>{t("pathLabel")}</dt>
            <dd className="settings-path">{display(vault.path)}</dd>
          </div>
          <div>
            <dt>{t("folderLabel")}</dt>
            <dd>{vault.path ? (vault.exists ? t("folderExists") : t("folderMissing")) : "—"}</dd>
          </div>
          <div>
            <dt>{t("library")}</dt>
            <dd>{vault.path ? (vault.isVault ? t("isQuilloreVault") : t("notQuilloreVault")) : "—"}</dd>
          </div>
          <div>
            <dt>{t("cachePolicy")}</dt>
            <dd className="mono">{display(vault.cachePolicy)}</dd>
          </div>
          <div>
            <dt>{t("storageBackend")}</dt>
            <dd className="mono">{display(vault.activeBlobBackend)}</dd>
          </div>
        </dl>
        {error ? <p className="settings-error">{error}</p> : null}
        <div className="settings-actions">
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
      </div>
      {vault.isVault ? <LinkedPDFCard locked={locked} /> : null}
    </div>
  )
}

/** Zotero linked files have no bytes in Zotero's cloud; this copies them in from a local folder. */
function LinkedPDFCard({ locked }: { locked: boolean }) {
  const [backlog, setBacklog] = useState<LinkedAttachmentBacklog | null>(null)
  const [result, setResult] = useState<LinkedAttachmentImportReport | null>(null)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState("")

  useEffect(() => {
    if (!bridgeAvailable()) return
    void callBridge("onboarding.linkedBacklog", {})
      .then((value) => setBacklog(value as LinkedAttachmentBacklog))
      .catch(() => setBacklog(null))
  }, [])

  async function pick() {
    if (busy || locked) return
    setBusy(true)
    setError("")
    try {
      const report = (await callBridge(
        "onboarding.importLinked",
        { pick: true, start: backlog?.suggestedFolder ?? undefined },
        0
      )) as LinkedAttachmentImportReport
      if (report.cancelled) return
      setResult(report)
      setBacklog((await callBridge("onboarding.linkedBacklog", {})) as LinkedAttachmentBacklog)
    } catch (reason) {
      setError(reason instanceof Error && reason.message ? reason.message : t("operationFailed"))
    } finally {
      setBusy(false)
    }
  }

  if (!backlog || (backlog.missing === 0 && !result)) return null
  return (
    <div className="settings-card">
      <h3 className="settings-subhead" style={{ marginTop: 0 }}>
        {backlog.missing > 0 ? t("missingPdfsCountTitle", backlog.missing) : t("missingPdfsTitle")}
      </h3>
      <p className="settings-copy">{backlog.missing > 0 ? explainMissing(backlog) : t("missingPdfsResolved")}</p>
      {backlog.missing > 0 && backlog.suggestedFolder ? (
        <dl className="settings-facts">
          <div>
            <dt>{t("originalLocation")}</dt>
            <dd className="settings-path">{backlog.suggestedFolder}</dd>
          </div>
        </dl>
      ) : null}
      {result ? (
        <p className="settings-copy">
          {t("copiedLinkedSummary", result.copied)}
          {result.remaining > 0 ? t("copiedLinkedRemaining", result.remaining) : ""}
          {t("sentenceEnd")}
        </p>
      ) : null}
      {error ? <p className="settings-error">{error}</p> : null}
      {backlog.missing > 0 ? (
        <div className="settings-actions">
          <button type="button" className="settings-primary" onClick={() => void pick()} disabled={locked || busy}>
            <FolderIcon size={13} />
            {busy ? t("copying") : t("chooseFolderDots")}
          </button>
        </div>
      ) : null}
    </div>
  )
}

async function openTrusted(url: string): Promise<void> {
  await callBridge("system.openExternal", { url })
}

const DRIVE_PRIVACY_URL = "https://quillore.nullskymc.site/privacy"

function DriveSection({
  locked,
  status,
  onChange,
  onError,
  error,
}: {
  locked: boolean
  status: GoogleDriveStatus
  onChange: (status: GoogleDriveStatus) => void
  onError: (message: string) => void
  error: string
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
      const result = (await callBridge("settings.saveGoogleDriveClient", { clientId, clientSecret })) as GoogleDriveStatus
      setClientId("")
      setClientSecret("")
      onChange(result)
    } catch (reason) {
      onError(present(reason))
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
      onError(present(reason))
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
      onError(present(reason))
    } finally {
      setWaiting(false)
      setBusy(null)
    }
  }

  async function cancelLogin() {
    try {
      await callBridge("sync.googleDriveCancel")
    } catch (reason) {
      onError(present(reason))
    }
  }

  async function logout() {
    if (locked || busy) return
    setBusy("logout")
    onError("")
    try {
      onChange((await callBridge("sync.googleDriveLogout")) as GoogleDriveStatus)
    } catch (reason) {
      onError(present(reason))
    } finally {
      setBusy(null)
    }
  }

  return (
    <div>
      <div className="settings-card">
        <dl className="settings-facts">
          <div>
            <dt>{t("stateLabel")}</dt>
            <dd>{stateLabel}</dd>
          </div>
          <div>
            <dt>{t("clientLabel")}</dt>
            <dd>{modeLabel}</dd>
          </div>
          <div>
            <dt>{t("rootFolder")}</dt>
            <dd>{status.state === "signedIn" ? (status.rootFolderReady ? t("ready") : t("notReady")) : "—"}</dd>
          </div>
        </dl>
        <p className="settings-gdrive-note">
          {t("driveNote")}
          {" "}
          <a className="text-btn" href={DRIVE_PRIVACY_URL} target="_blank" rel="noreferrer" onClick={(event) => {
            if (locked) return
            event.preventDefault()
            void openTrusted(DRIVE_PRIVACY_URL)
          }}>
            {t("privacyPolicy")}
          </a>
        </p>
        {status.reloginRequired ? <p className="settings-alert-inline">{t("driveReloginRequired")}</p> : null}
        {waiting ? <p className="settings-alert-inline">{t("driveAuthorizeInBrowser")}</p> : null}
        {error ? <p className="settings-error">{error}</p> : null}
        <div className="settings-actions">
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
          <button type="button" className="tool-btn" disabled={locked || busy !== null || !signedIn} onClick={() => void logout()}>
            {busy === "logout" ? t("loggingOut") : t("logout")}
          </button>
        </div>
      </div>
      <div className="settings-card">
        <details
          className="settings-gdrive-advanced"
          open={advancedOpen}
          onToggle={(event) => setAdvancedOpen((event.currentTarget as HTMLDetailsElement).open)}
        >
          <summary>{t("driveAdvancedSummary")}</summary>
          <p className="settings-copy">{t("driveSecretNote")}</p>
          <label className="settings-field">
            <span>Client ID</span>
            <span className="settings-keyline">
              <input
                value={clientId}
                autoComplete="off"
                spellcheck={false}
                placeholder={status.maskedClientId || "Desktop OAuth Client ID"}
                disabled={locked || busy !== null}
                onInput={(event) => setClientId((event.currentTarget as HTMLInputElement).value)}
              />
            </span>
          </label>
          <label className="settings-field">
            <span>Client Secret</span>
            <span className="settings-keyline">
              <input
                type="password"
                value={clientSecret}
                autoComplete="off"
                spellcheck={false}
                placeholder={status.clientSecretSet ? t("clientSecretSetPlaceholder") : "Desktop client secret"}
                disabled={locked || busy !== null}
                onInput={(event) => setClientSecret((event.currentTarget as HTMLInputElement).value)}
              />
            </span>
          </label>
          <div className="settings-actions">
            <button type="button" className="tool-btn" disabled={locked || busy !== null || !clientId.trim()} onClick={() => void saveClient()}>
              {busy === "save" ? t("savingClient") : t("saveClient")}
            </button>
            {custom ? (
              <button type="button" className="tool-btn" disabled={locked || busy !== null} onClick={() => void clearClient()}>
                {busy === "clear" ? t("restoring") : t("restoreBuiltInClient")}
              </button>
            ) : null}
          </div>
        </details>
      </div>
    </div>
  )
}

function normalizeBlobSettings(settings: BlobSettings) {
  const backend = settings.activeBlobBackend || "none"
  const policy = settings.cachePolicy === "onDemand" ? "on_demand" : settings.cachePolicy || "full"
  return {
    activeBlobBackend: backend,
    cachePolicy: policy,
    maxCacheGB: policy === "on_demand" ? settings.maxCacheGB ?? null : null,
    localBlobPath: backend === "local" ? (settings.localBlobPath ?? "").trim() : "",
  }
}

function StorageSection({
  locked,
  settings,
  saved,
  onChange,
  onSaved,
  onError,
  error,
}: {
  locked: boolean
  settings: BlobSettings
  saved: BlobSettings
  onChange: (settings: BlobSettings) => void
  onSaved: (settings: BlobSettings) => void
  onError: (message: string) => void
  error: string
}) {
  const backend = settings.activeBlobBackend || "none"
  const policy = settings.cachePolicy || "full"
  const [busy, setBusy] = useState<"save" | "pick" | null>(null)
  const currentNorm = normalizeBlobSettings(settings)
  const savedNorm = normalizeBlobSettings(saved)
  const dirty =
    currentNorm.activeBlobBackend !== savedNorm.activeBlobBackend ||
    currentNorm.cachePolicy !== savedNorm.cachePolicy ||
    currentNorm.maxCacheGB !== savedNorm.maxCacheGB ||
    currentNorm.localBlobPath !== savedNorm.localBlobPath

  function patch(next: Partial<BlobSettings>) {
    onChange({ ...settings, ...next })
  }

  async function pickDirectory() {
    if (locked || busy) return
    setBusy("pick")
    onError("")
    try {
      const result = (await callBridge("settings.chooseBlobDirectory", {}, 0)) as { cancelled?: boolean; path?: string | null }
      if (!result.cancelled && result.path) patch({ localBlobPath: result.path, activeBlobBackend: "local" })
    } catch (reason) {
      onError(present(reason))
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
      })) as BlobSettings
      onSaved(result)
    } catch (reason) {
      onError(present(reason))
    } finally {
      setBusy(null)
    }
  }

  return (
    <div>
      <div className="settings-card">
        <p className="settings-copy">{t("storageIntro")}</p>
        <p className="settings-label">{t("storageBackend")}</p>
        <div className="segmented settings-segment" role="radiogroup" aria-label={t("storageBackend")}>
          {(
            [
              ["none", t("storageNone")],
              ["gdrive", "Google Drive"],
              ["local", t("storageLocalDir")],
            ] as const
          ).map(([id, label]) => (
            <button
              key={id}
              type="button"
              role="radio"
              aria-checked={backend === id}
              className={backend === id ? "segment active" : "segment"}
              disabled={locked}
              onClick={() => patch({ activeBlobBackend: id })}
            >
              {label}
            </button>
          ))}
        </div>
        <p className="settings-label">{t("cachePolicy")}</p>
        <div className="segmented settings-segment" role="radiogroup" aria-label={t("cachePolicy")}>
          {(
            [
              ["full", t("cacheFull")],
              ["on_demand", t("cacheOnDemand")],
            ] as const
          ).map(([id, label]) => (
            <button
              key={id}
              type="button"
              role="radio"
              aria-checked={policy === id}
              className={policy === id ? "segment active" : "segment"}
              disabled={locked}
              onClick={() => patch({ cachePolicy: id })}
            >
              {label}
            </button>
          ))}
        </div>
        {policy === "on_demand" ? (
          <label className="settings-field">
            <span>{t("maxCacheGb")}</span>
            <span className="settings-keyline">
              <input
                type="number"
                min="0"
                step="0.5"
                value={settings.maxCacheGB ?? ""}
                disabled={locked}
                onInput={(event) => {
                  const raw = (event.currentTarget as HTMLInputElement).value
                  patch({ maxCacheGB: raw === "" ? null : Number(raw) })
                }}
              />
            </span>
          </label>
        ) : null}
        {backend === "local" ? (
          <label className="settings-field">
            <span>{t("storageLocalDir")}</span>
            <span className="settings-keyline">
              <input value={settings.localBlobPath ?? ""} disabled={locked} spellcheck={false} onInput={(event) => patch({ localBlobPath: (event.currentTarget as HTMLInputElement).value })} />
              <button type="button" className="tool-btn" disabled={locked || busy !== null} onClick={() => void pickDirectory()}>
                <FolderIcon size={13} />
                {busy === "pick" ? t("choosing") : t("chooseFolderDots")}
              </button>
            </span>
          </label>
        ) : null}
        {error ? <p className="settings-error">{error}</p> : null}
        <div className="settings-actions">
          <button
            type="button"
            className={dirty ? "settings-primary" : "tool-btn"}
            disabled={locked || busy !== null || !dirty}
            onClick={() => void save()}
          >
            {busy === "save" ? t("saving") : t("save")}
          </button>
        </div>
      </div>
    </div>
  )
}

const PATH_HINT = 'export PATH="$HOME/.local/bin:$PATH"'

const previewCLI: CLIStatus = {
  bundled: false,
  bundledPath: "",
  linkPath: "~/.local/bin/quillore",
  installed: "none",
  pathContainsBin: false,
}

function cliStateLabel(status: CLIStatus): string {
  if (!status.bundled && status.bundledPath) return t("cliNotBundled")
  switch (status.installed) {
    case "linked":
      return t("cliLinked")
    case "otherLink":
      return t("cliOtherLink")
    case "file":
      return t("cliOrdinaryFile")
    case "none":
      return t("cliNotInstalled")
  }
}

function formatMiB(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes <= 0) return "0 MB"
  return `${(bytes / 1_048_576).toFixed(1)} MiB`
}

const previewModelStatus: ModelStatus = {
  embedderID: "qwen3-embedding-0.6b-s128-int8",
  installed: false,
  isManagedInstall: false,
  neuralEngineAvailable: true,
  path: "~/Library/Application Support/Quillore/models/qwen3_ane",
  installDirectory: "~/Library/Application Support/Quillore/models/qwen3_ane",
  diskBytes: 0,
  downloadURL: "https://modelscope.cn/models/nullskymc/quillore-qwen3-embedding-0.6b-ane/resolve/master/qwen3-embedding-0.6b-s128-int8.tar.gz",
  expectedDownloadBytes: 537_152_077,
  expectedSHA256: "",
}

function modelProgressText(progress: ModelDownloadProgress): string {
  switch (progress.phase) {
    case "downloading": {
      if (progress.totalBytes > 0) {
        const pct = Math.min(100, Math.round((progress.bytesCompleted / progress.totalBytes) * 100))
        return t("readingProgressDownloadingPct", pct, formatMiB(progress.bytesCompleted), formatMiB(progress.totalBytes))
      }
      return t("readingProgressDownloadingBytes", formatMiB(progress.bytesCompleted))
    }
    case "verifying":
      return t("readingProgressVerifying")
    case "extracting":
      return t("readingProgressExtracting")
    case "done":
      return t("readingProgressDone")
    default:
      return t("readingProgressPreparing")
  }
}

function ModelSection({ locked }: { locked: boolean }) {
  const inApp = !locked
  const [status, setStatus] = useState<ModelStatus | null>(inApp ? null : previewModelStatus)
  const [busy, setBusy] = useState<"install" | "uninstall" | null>(null)
  const [progress, setProgress] = useState<ModelDownloadProgress | null>(null)
  const [showCustomURL, setShowCustomURL] = useState(false)
  const [customURL, setCustomURL] = useState("")
  const [skipVerify, setSkipVerify] = useState(false)
  const [error, setError] = useState("")

  useEffect(() => {
    setModelProgressListener((payload) => {
      if (!payload || typeof payload !== "object") return
      const row = payload as Partial<ModelDownloadProgress>
      setProgress({
        phase: typeof row.phase === "string" ? row.phase : "downloading",
        bytesCompleted: typeof row.bytesCompleted === "number" ? row.bytesCompleted : 0,
        totalBytes: typeof row.totalBytes === "number" ? row.totalBytes : 0,
      })
    })
    return () => setModelProgressListener(() => undefined)
  }, [])

  useEffect(() => {
    if (!inApp) return
    let cancelled = false
    void callBridge("model.status", {}, 20_000)
      .then((result) => {
        if (!cancelled) setStatus(result as ModelStatus)
      })
      .catch((reason) => {
        if (!cancelled) setError(present(reason))
      })
    return () => {
      cancelled = true
    }
  }, [inApp])

  const view = status ?? previewModelStatus

  async function install() {
    if (!inApp || busy) return
    setBusy("install")
    setError("")
    setProgress({ phase: "downloading", bytesCompleted: 0, totalBytes: view.expectedDownloadBytes })
    try {
      const params: Record<string, unknown> = {}
      const trimmed = customURL.trim()
      if (trimmed) params.url = trimmed
      if (skipVerify) params.skipVerify = true
      const next = (await callBridge("model.install", params, 0)) as ModelStatus
      setStatus(next)
      setProgress(null)
    } catch (reason) {
      if (!(reason instanceof BridgeCallError && reason.category === "cancelled")) {
        setError(present(reason))
      }
      setProgress(null)
    } finally {
      setBusy(null)
    }
  }

  async function cancelInstall() {
    if (!inApp || busy !== "install") return
    try {
      await callBridge("model.cancel")
    } catch {
      // Ignore cancellation errors if the download just finished.
    }
  }

  async function uninstall() {
    if (!inApp || busy) return
    setBusy("uninstall")
    setError("")
    try {
      const next = (await callBridge("model.uninstall", {}, 20_000)) as ModelStatus
      setStatus(next)
    } catch (reason) {
      setError(present(reason))
    } finally {
      setBusy(null)
    }
  }

  const ratio =
    progress && progress.phase === "downloading" && progress.totalBytes > 0
      ? Math.max(0, Math.min(1, progress.bytesCompleted / progress.totalBytes))
      : progress && progress.phase !== "downloading"
        ? 1
        : 0

  const stateLabel = !inApp || status
    ? view.installed
      ? view.isManagedInstall
        ? t("modelInstalledManaged")
        : t("modelInstalledExternal")
      : t("modelNotInstalled")
    : t("loadingStatus")

  return (
    <div>
      <div className="settings-card">
        <p className="settings-copy">
          {t("modelIntro")}
        </p>
        <dl className="settings-facts">
          <div>
            <dt>{t("stateLabel")}</dt>
            <dd>{stateLabel}</dd>
          </div>
          <div>
            <dt>{t("modelLabel")}</dt>
            <dd className="mono">{view.embedderID}</dd>
          </div>
          <div>
            <dt>{t("neuralEngineLabel")}</dt>
            <dd>{view.neuralEngineAvailable ? t("available") : t("unavailable")}</dd>
          </div>
          <div>
            <dt>{t("directoryLabel")}</dt>
            <dd className="settings-path">{view.path}</dd>
          </div>
          <div>
            <dt>{view.installed ? t("diskUsedLabel") : t("packageSizeLabel")}</dt>
            <dd className="mono">{formatMiB(view.installed ? view.diskBytes : view.expectedDownloadBytes)}</dd>
          </div>
        </dl>

        {busy === "install" && progress ? (
          <div className="settings-model-progress" role="status">
            <div className="settings-progress-track">
              <div className="settings-progress-fill" style={{ width: `${Math.round(ratio * 100)}%` }} />
            </div>
            <p className="settings-copy">{modelProgressText(progress)}</p>
          </div>
        ) : null}

        {showCustomURL ? (
          <div className="settings-model-custom">
            <label className="settings-field">
              <span>{t("mirrorInputLabel")}</span>
              <input
                type="text"
                className="settings-input mono"
                value={customURL}
                placeholder={view.downloadURL}
                onInput={(e) => setCustomURL((e.target as HTMLInputElement).value)}
                disabled={busy !== null}
              />
            </label>
            <label className="settings-check">
              <input
                type="checkbox"
                checked={skipVerify}
                onChange={(e) => setSkipVerify((e.target as HTMLInputElement).checked)}
                disabled={busy !== null}
              />
              <span>{t("skipShaVerify")}</span>
            </label>
          </div>
        ) : null}

        {error ? <p className="settings-error">{error}</p> : null}

        <div className="settings-actions">
          {busy === "install" ? (
            <button type="button" className="tool-btn" onClick={() => void cancelInstall()}>
              {t("cancelDownload")}
            </button>
          ) : (
            <button
              type="button"
              className={!view.installed || (showCustomURL && customURL.trim() !== "") ? "settings-primary" : "tool-btn"}
              onClick={() => void install()}
              disabled={locked || busy !== null || (view.installed && !view.isManagedInstall && !showCustomURL)}
            >
              {view.installed ? t("redownloadInstall") : t("downloadAndInstall")}
            </button>
          )}
          {view.isManagedInstall ? (
            <button type="button" className="tool-btn" onClick={() => void uninstall()} disabled={locked || busy !== null}>
              {busy === "uninstall" ? t("uninstalling") : t("uninstallModel")}
            </button>
          ) : null}
          <button
            type="button"
            className="tool-btn"
            onClick={() => setShowCustomURL((prev) => !prev)}
            disabled={busy !== null}
          >
            {showCustomURL ? t("hideMirrorSettings") : t("mirrorOrLocalPackage")}
          </button>
        </div>
      </div>
    </div>
  )
}

function CLISection({ locked }: { locked: boolean }) {
  const inApp = !locked
  const [status, setStatus] = useState<CLIStatus | null>(inApp ? null : previewCLI)
  const [busy, setBusy] = useState<"install" | "uninstall" | null>(null)
  const [error, setError] = useState("")
  const [confirmReplace, setConfirmReplace] = useState(false)
  const [copied, setCopied] = useState(false)

  useEffect(() => {
    if (!inApp) return
    let cancelled = false
    void callBridge("cli.status", {}, 20_000)
      .then((result) => {
        if (!cancelled) setStatus(result as CLIStatus)
      })
      .catch((reason) => {
        if (!cancelled) setError(present(reason))
      })
    return () => {
      cancelled = true
    }
  }, [inApp])

  const view = status ?? previewCLI
  const alreadyLinked = view.installed === "linked"

  async function install(force: boolean) {
    if (!inApp || busy) return
    setBusy("install")
    setError("")
    try {
      const result = (await callBridge("cli.install", force ? { force: true } : {}, 20_000)) as CLIStatus
      setStatus(result)
      setConfirmReplace(false)
    } catch (reason) {
      if (reason instanceof BridgeCallError && reason.category === "needsConfirmation") {
        setConfirmReplace(true)
      } else {
        setError(present(reason))
      }
    } finally {
      setBusy(null)
    }
  }

  async function uninstall() {
    if (!inApp || busy) return
    setBusy("uninstall")
    setError("")
    try {
      setStatus((await callBridge("cli.uninstall", {}, 20_000)) as CLIStatus)
    } catch (reason) {
      setError(present(reason))
    } finally {
      setBusy(null)
    }
  }

  async function copyPath() {
    try {
      await navigator.clipboard.writeText(PATH_HINT)
      setCopied(true)
    } catch {
      setCopied(false)
      setError(t("clipboardFailed"))
    }
  }

  return (
    <div>
      <div className="settings-card">
        <p className="settings-copy">
          {t("cliIntro")}
        </p>
        <dl className="settings-facts">
          <div>
            <dt>{t("stateLabel")}</dt>
            <dd>{inApp && !status ? t("loadingStatus") : cliStateLabel(view)}</dd>
          </div>
          <div>
            <dt>{t("linkLabel")}</dt>
            <dd className="settings-path">{view.linkPath}</dd>
          </div>
          {view.target ? (
            <div>
              <dt>{t("targetLabel")}</dt>
              <dd className="settings-path">{view.target}</dd>
            </div>
          ) : null}
        </dl>
        {!view.pathContainsBin ? (
          <div className="settings-alert" role="status">
            <p>{t("cliPathMissing")}</p>
            <div className="settings-cli-command">
              <code>{PATH_HINT}</code>
              <button
                type="button"
                className={copied ? "icon-btn copied" : "icon-btn"}
                title={copied ? t("copied") : t("copy")}
                aria-label={copied ? t("copied") : t("copy")}
                onClick={() => void copyPath()}
              >
                {copied ? <CheckIcon size={14} /> : <CopyIcon size={14} />}
              </button>
            </div>
            {copied ? <p className="settings-alert-inline">{t("copied")}</p> : null}
          </div>
        ) : null}
        {error ? <p className="settings-error">{error}</p> : null}
        {confirmReplace ? (
          <div className="settings-confirm">
            <p>{t("cliReplaceConfirm")}</p>
            <div className="settings-actions">
              <button type="button" className="tool-btn" onClick={() => setConfirmReplace(false)} disabled={busy !== null}>
                {t("cancel")}
              </button>
              <button type="button" className="settings-primary" onClick={() => void install(true)} disabled={locked || busy !== null}>
                {busy === "install" ? t("replacing") : t("replace")}
              </button>
            </div>
          </div>
        ) : (
          <div className="settings-actions">
            <button
              type="button"
              className={alreadyLinked ? "tool-btn" : "settings-primary"}
              onClick={() => void install(false)}
              disabled={locked || busy !== null || !view.bundled}
            >
              {busy === "install" ? (alreadyLinked ? t("linking") : t("installing")) : alreadyLinked ? t("relink") : t("installCli")}
            </button>
            <button type="button" className="tool-btn" onClick={() => void uninstall()} disabled={locked || busy !== null || !alreadyLinked}>
              {busy === "uninstall" ? t("removing") : t("remove")}
            </button>
          </div>
        )}
      </div>
    </div>
  )
}

function AboutSection({ version, inApp }: { version: string | null; inApp: boolean }) {
  return (
    <div>
      <div className="settings-card">
        <dl className="settings-facts">
          <div>
            <dt>{t("version")}</dt>
            <dd className="mono">{inApp ? display(version) : "—"}</dd>
          </div>
        </dl>
      </div>
      <div className="settings-card">
        <h3 className="settings-subhead" style={{ marginTop: 0 }}>{t("shortcuts")}</h3>
        <ul className="shortcuts settings-shortcuts">
          {shortcuts.map((item) => (
            <li key={item.labelKey}>
              <span className="settings-keys">
                {item.keys.map((key) => (
                  <kbd key={key}>{key}</kbd>
                ))}
              </span>
              <span>{t(item.labelKey)}</span>
            </li>
          ))}
        </ul>
      </div>
    </div>
  )
}
