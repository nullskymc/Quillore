import type { JSX } from "preact"
import { useEffect, useRef, useState } from "preact/hooks"
import { bridgeAvailable, callBridge } from "../bridge"
import { t, type MessageKey } from "../i18n"
import { closeSettings, noteZoteroStatus, syncStatus } from "../state"
import type {
  BlobSettings,
  CLIStatus,
  GoogleDriveStatus,
  ModelStatus,
  RemoteSearchSettingsSnapshot,
  SettingsSnapshot,
  VaultChoiceResult,
  VaultStatus,
  ZoteroAccountStatus,
} from "../types"
import {
  BooksIcon,
  CloseIcon,
  InfoIcon,
  PersonCircleIcon,
  SlidersIcon,
  SparklesIcon,
  StorageIcon,
  TerminalIcon,
} from "./Icons"
import { AboutSection } from "./settings/AboutSection"
import { CLISection } from "./settings/CLISection"
import { GeneralSection } from "./settings/GeneralSection"
import { LibrarySection } from "./settings/LibrarySection"
import { SearchSection } from "./settings/SearchSection"
import { presentError } from "./settings/SettingsPrimitives"
import { StorageSection } from "./settings/StorageSection"
import { ZoteroSection } from "./settings/ZoteroSection"
import "./settings/settings.css"

export type SettingsSectionId = "general" | "library" | "zotero" | "storage" | "search" | "cli" | "about"

type SectionMeta = {
  id: SettingsSectionId
  labelKey: MessageKey
  descKey: MessageKey
  icon: () => JSX.Element
}

const sectionGroups: { groupKey: MessageKey; items: SectionMeta[] }[] = [
  {
    groupKey: "settingsGroupPreferences",
    items: [
      { id: "general", labelKey: "settingsGeneral", descKey: "settingsGeneralDesc", icon: () => <SlidersIcon size={15} /> },
    ],
  },
  {
    groupKey: "settingsGroupLibrarySync",
    items: [
      { id: "library", labelKey: "settingsLibrary", descKey: "settingsLibraryDesc", icon: () => <BooksIcon size={15} /> },
      { id: "zotero", labelKey: "settingsZotero", descKey: "settingsZoteroDesc", icon: () => <PersonCircleIcon size={15} /> },
      { id: "storage", labelKey: "settingsStorage", descKey: "settingsStorageDesc", icon: () => <StorageIcon size={15} /> },
    ],
  },
  {
    groupKey: "settingsGroupSearchTools",
    items: [
      { id: "search", labelKey: "settingsSearch", descKey: "settingsSearchDesc", icon: () => <SparklesIcon size={15} /> },
      { id: "cli", labelKey: "settingsCli", descKey: "settingsCliDesc", icon: () => <TerminalIcon size={15} /> },
      { id: "about", labelKey: "settingsAbout", descKey: "settingsAboutDesc", icon: () => <InfoIcon size={15} /> },
    ],
  },
]

const allSections = sectionGroups.flatMap((group) => group.items)

const emptyVault: VaultStatus = {
  path: null,
  exists: false,
  isVault: false,
  cachePolicy: null,
  activeBlobBackend: null,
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

export function SettingsPanel() {
  const inApp = bridgeAvailable()
  const dialog = useRef<HTMLDivElement>(null)
  const [section, setSection] = useState<SettingsSectionId>("general")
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
  const [modelStatus, setModelStatus] = useState<ModelStatus | null>(null)
  const [remoteSnapshot, setRemoteSnapshot] = useState<RemoteSearchSettingsSnapshot | null>(null)
  const [cliStatus, setCliStatus] = useState<CLIStatus | null>(null)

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
        setFormError(presentError(error))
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

  function selectSection(next: SettingsSectionId) {
    setSection(next)
    setFormError("")
    setConfirmDisconnect(false)
  }

  function handleNavKeyDown(event: KeyboardEvent, currentId: SettingsSectionId) {
    if (event.key !== "ArrowDown" && event.key !== "ArrowUp") return
    event.preventDefault()
    const index = allSections.findIndex((item) => item.id === currentId)
    if (index === -1) return
    const delta = event.key === "ArrowDown" ? 1 : -1
    const next = allSections[(index + delta + allSections.length) % allSections.length]
    if (!next) return
    selectSection(next.id)
    const targetBtn = dialog.current?.querySelector(`[data-settings-nav="${next.id}"]`) as HTMLElement | null
    targetBtn?.focus()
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
      setFormError(presentError(error))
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
      setFormError(presentError(error))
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
        const nextBlob = (await callBridge("settings.blobConfig").catch(() => null)) as BlobSettings | null
        if (nextBlob) {
          setBlob(nextBlob)
          setSavedBlob(nextBlob)
        }
      }
    } catch (error) {
      setFormError(presentError(error))
    } finally {
      setBusy(null)
    }
  }

  function navDotTone(id: SettingsSectionId): "ok" | "warn" | "accent" | null {
    if (!inApp || !loaded) return null
    switch (id) {
      case "library":
        if (vault.path && (!vault.exists || !vault.isVault)) return "warn"
        return null
      case "zotero":
        if (!zotero.connected) return null
        if (syncStatus.value.conflicts > 0 || syncStatus.value.state === "error" || zotero.permissions?.write === false) {
          return "warn"
        }
        return null
      case "storage":
        if (savedBlob.activeBlobBackend === "gdrive") {
          return drive.state === "signedIn" && !drive.reloginRequired && drive.rootFolderReady ? null : "warn"
        }
        if (savedBlob.activeBlobBackend === "local") {
          return savedBlob.localBlobPath ? null : "warn"
        }
        return null
      case "search":
        if (remoteSnapshot?.client.policy === "remote" || remoteSnapshot?.host.running) return "accent"
        return null
      case "cli":
        if (cliStatus && (cliStatus.installed === "otherLink" || cliStatus.installed === "file")) return "warn"
        return null
      default:
        return null
    }
  }

  const currentSection = allSections.find((item) => item.id === section)
  const title = currentSection ? t(currentSection.labelKey) : t("settings")
  const subtitle = currentSection ? t(currentSection.descKey) : ""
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
          {sectionGroups.map((group) => (
            <div key={group.groupKey} className="settings-nav-group">
              <p className="settings-nav-group-title">{t(group.groupKey)}</p>
              {group.items.map((item) => {
                const dot = navDotTone(item.id)
                return (
                  <button
                    key={item.id}
                    type="button"
                    data-settings-nav={item.id}
                    className={section === item.id ? "settings-nav-btn active" : "settings-nav-btn"}
                    aria-current={section === item.id ? "page" : undefined}
                    onClick={() => selectSection(item.id)}
                    onKeyDown={(event) => handleNavKeyDown(event, item.id)}
                  >
                    {item.icon()}
                    <span className="settings-nav-label">{t(item.labelKey)}</span>
                    {dot ? <span className={`settings-nav-dot ${dot}`} aria-hidden="true" /> : null}
                  </button>
                )
              })}
            </div>
          ))}
          <div className="settings-nav-version mono">
            <span>Quillore</span>
            <span>{appVersion ? `v${appVersion}` : "dev"}</span>
          </div>
        </nav>

        <section className="settings-main">
          <header className="settings-head">
            <div className="settings-head-titles">
              <h2 id="settings-title">{title}</h2>
              {subtitle ? <p className="settings-head-sub">{subtitle}</p> : null}
            </div>
            <div className="settings-head-right">
              {locked && section !== "general" && section !== "about" ? (
                <span className="settings-dev-pill">{t("runInApp")}</span>
              ) : null}
              <button
                type="button"
                className="icon-btn"
                aria-label={t("done")}
                title={`${t("done")} (Esc)`}
                onClick={() => closeSettings()}
              >
                <CloseIcon size={14} />
              </button>
            </div>
          </header>

          <div className="settings-content">
            {!loaded && section !== "general" && section !== "about" ? (
              <p className="settings-copy">{t("loadingSettings")}</p>
            ) : null}

            {section === "general" ? <GeneralSection /> : null}

            {loaded && section === "library" ? (
              <LibrarySection
                locked={locked}
                busy={busy}
                vault={vault}
                blob={savedBlob}
                error={formError}
                onChoose={() => void chooseVault()}
                onNavigate={selectSection}
              />
            ) : null}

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

            {loaded && section === "storage" ? (
              <StorageSection
                locked={locked}
                settings={blob}
                saved={savedBlob}
                drive={drive}
                onChange={setBlob}
                onSaved={(next) => {
                  setBlob(next)
                  setSavedBlob(next)
                  setVault((prev) => ({
                    ...prev,
                    activeBlobBackend: next.activeBlobBackend ?? null,
                    cachePolicy: next.cachePolicy ?? null,
                  }))
                }}
                onDriveChange={setDrive}
                onError={setFormError}
                error={formError}
              />
            ) : null}

            {loaded && section === "search" ? (
              <SearchSection
                locked={locked}
                modelStatus={modelStatus}
                onModelStatusChange={setModelStatus}
                remoteSnapshot={remoteSnapshot}
                onRemoteSnapshotChange={setRemoteSnapshot}
              />
            ) : null}

            {loaded && section === "cli" ? (
              <CLISection
                locked={locked}
                status={cliStatus}
                onStatusChange={setCliStatus}
              />
            ) : null}

            {section === "about" ? <AboutSection version={appVersion} inApp={inApp} /> : null}
          </div>
        </section>
      </div>
    </div>
  )
}
