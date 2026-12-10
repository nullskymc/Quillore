import { useEffect, useState } from "preact/hooks"
import { bridgeAvailable, callBridge, setOnboardingProgressListener } from "../bridge"
import { t, type MessageKey } from "../i18n"
import { noteZoteroStatus } from "../state"
import type {
  LinkedAttachmentBacklog,
  LinkedAttachmentImportReport,
  OnboardingInspection,
  OnboardingLocationChoice,
  OnboardingProgress,
  SyncStatus,
  VaultChoiceResult,
  ZoteroAccountStatus,
} from "../types"
import { explainMissing } from "./missingFiles"
import { ZoteroKeyForm } from "./ZoteroKeyForm"
import "./onboarding.css"

/** `zotero` keeps the vault in two-way sync through the Zotero Web API; `standalone` stays on this Mac. */
type Mode = "zotero" | "standalone"
type Step = "welcome" | "zotero" | "location" | "working" | "linked" | "drive"
type PhaseID = "catalog" | "sync" | "linking" | "done"

const phaseLabelKeys: Record<PhaseID, MessageKey> = {
  catalog: "phaseCatalog",
  sync: "phaseSync",
  linking: "phaseLinking",
  done: "phaseDone",
}

const previewInspection: OnboardingInspection = {
  defaultPath: "/Users/preview/Quillore",
  locationEmpty: true,
  freeBytes: 51_520_000_000,
}

const previewBacklog: LinkedAttachmentBacklog = {
  missing: 31,
  stored: 12,
  suggestedFolder: "/Users/preview/Library/CloudStorage/OneDrive/Papers",
  sampleNames: ["Tent - Fully Test-Time Adaptation.pdf", "MEMO.pdf", "CoTTA.pdf"],
}

function present(error: unknown): string {
  if (error instanceof Error && error.message.trim()) return error.message
  return t("operationFailed")
}

function count(value: number | null | undefined): number {
  return typeof value === "number" && Number.isFinite(value) ? value : 0
}

function formatBytes(value: number | null | undefined): string {
  if (typeof value !== "number" || !Number.isFinite(value) || value < 0) return t("freeSpaceUnknown")
  const units = ["B", "KB", "MB", "GB", "TB"]
  let size = value
  let unit = 0
  while (size >= 1024 && unit < units.length - 1) {
    size /= 1024
    unit += 1
  }
  const digits = size >= 10 || unit === 0 ? 0 : 1
  return t("freeSpaceFmt", `${size.toFixed(digits)} ${units[unit]}`)
}

function previewStep(preview: string | null | undefined): Step | null {
  switch (preview) {
    case "welcome":
    case "zotero":
    case "location":
    case "linked":
    case "drive":
      return preview
    case "progress":
      return "working"
    default:
      return null
  }
}

export function Onboarding({ preview, onDone }: { preview?: string | null; onDone: () => void }) {
  const [step, setStep] = useState<Step>(previewStep(preview) ?? "welcome")
  const [mode, setMode] = useState<Mode>("zotero")
  const [path, setPath] = useState(preview ? previewInspection.defaultPath : "")
  const [locationEmpty, setLocationEmpty] = useState(true)
  const [freeBytes, setFreeBytes] = useState<number | null>(preview ? previewInspection.freeBytes ?? null : null)
  const [account, setAccount] = useState<ZoteroAccountStatus>(
    preview && preview !== "zotero" ? { connected: true, username: "preview" } : { connected: false }
  )
  const [progress, setProgress] = useState<OnboardingProgress>(preview === "progress" ? { phase: "sync" } : { phase: "catalog" })
  const [summary, setSummary] = useState("")
  const [backlog, setBacklog] = useState<LinkedAttachmentBacklog | null>(preview ? previewBacklog : null)
  const [linkedResult, setLinkedResult] = useState<LinkedAttachmentImportReport | null>(null)
  const [error, setError] = useState("")
  const [busy, setBusy] = useState(false)
  const [syncFailed, setSyncFailed] = useState(false)

  useEffect(() => {
    setOnboardingProgressListener((payload) => {
      if (!payload || typeof payload !== "object") return
      const row = payload as OnboardingProgress
      setProgress({
        phase: typeof row.phase === "string" ? row.phase : "catalog",
        completed: count(row.completed),
        total: count(row.total),
      })
    })
    return () => setOnboardingProgressListener(() => undefined)
  }, [])

  useEffect(() => {
    if (preview || !bridgeAvailable()) return
    let cancelled = false
    void callBridge("onboarding.inspect", {}, 60_000)
      .then((result) => {
        if (cancelled) return
        const next = result as OnboardingInspection
        setPath(next.defaultPath)
        setLocationEmpty(next.locationEmpty)
        setFreeBytes(typeof next.freeBytes === "number" ? next.freeBytes : null)
      })
      .catch((reason) => {
        if (!cancelled) setError(present(reason))
      })
    void callBridge("sync.zoteroStatus", { verify: false }, 10_000)
      .then((result) => {
        const status = result as ZoteroAccountStatus
        if (cancelled || !status?.connected) return
        setAccount(status)
        noteZoteroStatus(status)
      })
      .catch(() => undefined)
    return () => {
      cancelled = true
    }
  }, [preview])

  const phases: PhaseID[] = mode === "zotero" ? ["catalog", "sync", "linking", "done"] : ["catalog", "done"]
  const activePhase = phases.indexOf(progress.phase as PhaseID)
  const finished = progress.phase === "done"

  function go(next: Step) {
    setError("")
    setStep(next)
  }

  function chooseMode(next: Mode) {
    setMode(next)
    go(next === "zotero" ? "zotero" : "location")
  }

  async function changeLocation() {
    if (busy || preview) return
    setBusy(true)
    setError("")
    try {
      const result = (await callBridge("onboarding.chooseLocation", { path }, 0)) as OnboardingLocationChoice
      if (!result.cancelled && result.path) {
        setPath(result.path)
        setLocationEmpty(result.empty !== false)
        setFreeBytes(typeof result.freeBytes === "number" ? result.freeBytes : null)
      }
    } catch (reason) {
      setError(present(reason))
    } finally {
      setBusy(false)
    }
  }

  async function openExisting() {
    if (busy || preview) return
    setBusy(true)
    setError("")
    try {
      const result = (await callBridge("onboarding.openExisting", {}, 0)) as VaultChoiceResult
      if (!result.cancelled) onDone()
    } catch (reason) {
      setError(present(reason))
    } finally {
      setBusy(false)
    }
  }

  /** Copies linked PDFs still reachable at the paths Zotero recorded, then reports what is left. */
  async function collectLinked() {
    setProgress({ phase: "linking" })
    try {
      const first = (await callBridge("onboarding.importLinked", { pick: false }, 0)) as LinkedAttachmentImportReport
      const left = (await callBridge("onboarding.linkedBacklog", {})) as LinkedAttachmentBacklog
      setBacklog(left)
      setSummary((current) => (first.copied > 0 ? `${current}${t("copiedLinkedOnboarding", first.copied)}` : current))
    } catch {
      setBacklog(null)
    }
    setProgress({ phase: "done" })
  }

  async function syncWithZotero() {
    setSyncFailed(false)
    setError("")
    setProgress({ phase: "sync" })
    try {
      const status = (await callBridge("sync.runNow", {}, 0)) as SyncStatus
      if (status.state === "error" || status.state === "offline") {
        throw new Error(status.message?.trim() || t("syncIncomplete"))
      }
    } catch (reason) {
      setError(t("syncRetryHint", present(reason)))
      setSyncFailed(true)
      return
    }
    setSummary(t("syncedFromZotero"))
    await collectLinked()
  }

  async function create() {
    if (busy || !path || !locationEmpty) return
    setSummary("")
    setSyncFailed(false)
    go("working")
    if (preview) return
    setBusy(true)
    setProgress({ phase: "catalog" })
    try {
      await callBridge("onboarding.createEmpty", { path }, 0)
    } catch (reason) {
      setBusy(false)
      setError(present(reason))
      setStep("location")
      return
    }
    if (mode === "zotero") {
      await syncWithZotero()
    } else {
      setSummary(t("vaultCreated"))
      setProgress({ phase: "done" })
    }
    setBusy(false)
  }

  function afterWorking() {
    go(mode === "zotero" && count(backlog?.missing) > 0 ? "linked" : "drive")
  }

  async function pickLinkedFolder() {
    if (busy || preview) return
    setBusy(true)
    setError("")
    try {
      const result = (await callBridge(
        "onboarding.importLinked",
        { pick: true, start: backlog?.suggestedFolder ?? undefined },
        0
      )) as LinkedAttachmentImportReport
      if (result.cancelled) return
      setLinkedResult(result)
      setBacklog((await callBridge("onboarding.linkedBacklog", {})) as LinkedAttachmentBacklog)
    } catch (reason) {
      setError(present(reason))
    } finally {
      setBusy(false)
    }
  }

  async function connectDrive() {
    if (busy || preview) {
      onDone()
      return
    }
    setBusy(true)
    setError("")
    try {
      await callBridge("sync.googleDriveLogin", {}, 0)
      await callBridge("settings.saveBlobConfig", { activeBlobBackend: "gdrive", cachePolicy: "full" })
      onDone()
    } catch (reason) {
      setError(present(reason))
    } finally {
      setBusy(false)
    }
  }

  const counting = progress.phase === "linking" && count(progress.total) > 0
  const indeterminate = !finished && !syncFailed && progress.phase === "sync"
  const fraction = finished
    ? 1
    : counting
      ? (activePhase + count(progress.completed) / count(progress.total)) / (phases.length - 1)
      : Math.max(0.06, activePhase / Math.max(1, phases.length - 1))
  const linkedLeft = count(backlog?.missing)

  return (
    <div className="onboard">
      <div className="onboard-wrap">
        {step === "welcome" ? (
          <>
            <p className="onboard-kicker">Quillore</p>
            <h1>{t("welcomeTitle")}</h1>
            <p className="onboard-lead">{t("welcomeLead")}</p>
            <div className="onboard-choices">
              <button type="button" className="onboard-choice recommended" disabled={busy} onClick={() => chooseMode("zotero")}>
                <span className="onboard-choice-title">
                  {t("connectZotero")}
                  <span className="onboard-badge">{t("recommended")}</span>
                </span>
                <span className="onboard-choice-copy">{t("connectZoteroCopy")}</span>
              </button>
              <button type="button" className="onboard-choice" disabled={busy} onClick={() => chooseMode("standalone")}>
                <span className="onboard-choice-title">{t("standaloneZotero")}</span>
                <span className="onboard-choice-copy">{t("standaloneZoteroCopy")}</span>
              </button>
              <button type="button" className="onboard-choice" disabled={busy} onClick={() => void openExisting()}>
                <span className="onboard-choice-title">{t("openExistingVault")}</span>
                <span className="onboard-choice-copy">{t("openExistingVaultCopy")}</span>
              </button>
            </div>
            {error ? <p className="onboard-error">{error}</p> : null}
          </>
        ) : null}

        {step === "zotero" ? (
          <>
            <p className="onboard-kicker">{t("step1Zotero")}</p>
            <h1>{t("connectZoteroTitle")}</h1>
            <p className="onboard-lead">{t("connectZoteroLead")}</p>
            <div className="onboard-form">
              <ZoteroKeyForm
                account={account}
                onAccount={(next) => {
                  setAccount(next)
                  noteZoteroStatus(next)
                }}
              />
            </div>
            {account.connected ? (
              <p className="onboard-connected">{t("connectedTo", account.displayName || account.username || "Zotero")}</p>
            ) : null}
            {error ? <p className="onboard-error">{error}</p> : null}
            <div className="onboard-actions">
              <button type="button" className="tool-btn" onClick={() => go("welcome")}>
                {t("back")}
              </button>
              <button type="button" className="settings-primary" disabled={!account.connected} onClick={() => go("location")}>
                {t("continue")}
              </button>
            </div>
          </>
        ) : null}

        {step === "location" ? (
          <>
            <p className="onboard-kicker">{mode === "zotero" ? t("step2Location") : t("vaultLocationKicker")}</p>
            <h1>{t("whereToPutVault")}</h1>
            <p className="onboard-lead">{t("vaultLocationLead")}</p>
            <div className="onboard-card">
              <p className="onboard-path-label">{t("fullPath")}</p>
              <p className="onboard-path">{path || t("notChosenYet")}</p>
              <div className="onboard-row">
                <span className="onboard-space">{formatBytes(freeBytes)}</span>
                <button type="button" className="tool-btn" disabled={busy} onClick={() => void changeLocation()}>
                  {t("changeDots")}
                </button>
              </div>
              {!locationEmpty ? <p className="onboard-error">{t("locationNotEmpty")}</p> : null}
            </div>
            {error ? <p className="onboard-error">{error}</p> : null}
            <div className="onboard-actions">
              <button type="button" className="tool-btn" disabled={busy} onClick={() => go(mode === "zotero" ? "zotero" : "welcome")}>
                {t("back")}
              </button>
              <button type="button" className="settings-primary" disabled={busy || !path || !locationEmpty} onClick={() => void create()}>
                {mode === "zotero" ? t("createAndSync") : t("createVault")}
              </button>
            </div>
          </>
        ) : null}

        {step === "working" ? (
          <>
            <p className="onboard-kicker">{finished ? t("done") : mode === "zotero" ? t("step3Sync") : t("creatingVaultKicker")}</p>
            <h1>{finished ? summary || t("vaultReady") : mode === "zotero" ? t("syncingFromZotero") : t("buildingVault")}</h1>
            <p className="onboard-progress-label">
              {finished
                ? t("readyToUse")
                : counting
                  ? `${t(phaseLabelKeys.linking)} ${count(progress.completed)}/${count(progress.total)}`
                  : phaseLabelKeys[progress.phase as PhaseID]
                    ? t(phaseLabelKeys[progress.phase as PhaseID])
                    : t("pleaseWait")}
            </p>
            <div className={`onboard-track${indeterminate ? " indeterminate" : ""}`} aria-hidden="true">
              <div className="onboard-fill" style={indeterminate ? undefined : { width: `${Math.round(fraction * 100)}%` }} />
            </div>
            <ol className="onboard-phases">
              {phases.map((id, index) => {
                const done = finished || index < activePhase
                return (
                  <li key={id} className={done ? "done" : index === activePhase ? "current" : undefined}>
                    <span className="onboard-phase-mark">{done ? "✓" : index === activePhase ? "•" : ""}</span>
                    {t(phaseLabelKeys[id])}
                  </li>
                )
              })}
            </ol>
            {error ? <p className="onboard-error">{error}</p> : null}
            <div className="onboard-actions">
              {syncFailed ? (
                <>
                  <button type="button" className="onboard-skip" onClick={() => go("drive")}>
                    {t("syncLater")}
                  </button>
                  <button type="button" className="settings-primary" onClick={() => void syncWithZotero()}>
                    {t("retrySync")}
                  </button>
                </>
              ) : (
                <button type="button" className="settings-primary" disabled={!finished} onClick={afterWorking}>
                  {t("continue")}
                </button>
              )}
            </div>
          </>
        ) : null}

        {step === "linked" ? (
          <>
            <p className="onboard-kicker">{t("step4Linked")}</p>
            <h1>{linkedLeft > 0 ? t("missingLinkedTitle", linkedLeft) : t("allPdfsInPlace")}</h1>
            {backlog && linkedLeft > 0 ? <p className="onboard-lead">{explainMissing(backlog)}</p> : null}
            {linkedLeft > 0 ? (
              <div className="onboard-card">
                {backlog?.suggestedFolder ? (
                  <>
                    <p className="onboard-path-label">{t("zoteroRecordedLocation")}</p>
                    <p className="onboard-path">{backlog.suggestedFolder}</p>
                  </>
                ) : null}
                {backlog?.sampleNames.length ? (
                  <ul className="onboard-files">
                    {backlog.sampleNames.map((name) => (
                      <li key={name}>{name}</li>
                    ))}
                    {linkedLeft > backlog.sampleNames.length ? <li className="more">{t("moreFilesCount", linkedLeft - backlog.sampleNames.length)}</li> : null}
                  </ul>
                ) : null}
              </div>
            ) : null}
            {linkedResult ? (
              <p className="onboard-connected">
                {t("copiedLinkedSummary", linkedResult.copied)}
                {linkedResult.remaining > 0 ? t("copiedLinkedRemaining", linkedResult.remaining) : ""}
              </p>
            ) : null}
            {error ? <p className="onboard-error">{error}</p> : null}
            <div className="onboard-actions">
              {linkedLeft > 0 ? (
                <>
                  <button type="button" className="onboard-skip" disabled={busy} onClick={() => go("drive")}>
                    {t("doLater")}
                  </button>
                  <button type="button" className="settings-primary" disabled={busy} onClick={() => void pickLinkedFolder()}>
                    {busy ? t("copying") : linkedResult ? t("chooseAnotherFolderDots") : t("chooseFolderDots")}
                  </button>
                </>
              ) : (
                <button type="button" className="settings-primary" onClick={() => go("drive")}>
                  {t("continue")}
                </button>
              )}
            </div>
          </>
        ) : null}

        {step === "drive" ? (
          <>
            <p className="onboard-kicker">{t("optionalKicker")}</p>
            <h1>{t("storePdfsInDrive")}</h1>
            <p className="onboard-lead">{t("storePdfsInDriveLead")}</p>
            {error ? <p className="onboard-error">{error}</p> : null}
            <div className="onboard-actions">
              <button type="button" className="onboard-skip" disabled={busy} onClick={onDone}>
                {t("skip")}
              </button>
              <button type="button" className="settings-primary" disabled={busy} onClick={() => void connectDrive()}>
                {busy ? t("loggingIn") : t("loginGoogleDrive")}
              </button>
            </div>
          </>
        ) : null}
      </div>
    </div>
  )
}
