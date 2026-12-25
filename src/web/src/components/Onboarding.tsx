import { useEffect, useState } from "preact/hooks"
import { bridgeAvailable, callBridge } from "../bridge"
import { t } from "../i18n"
import { SERVICE_DEFAULTS } from "../service-defaults.generated"
import { syncStatus } from "../state"
import type {
  OnboardingInspection,
  OnboardingLocationChoice,
  VaultChoiceResult,
} from "../types"

type Step = "welcome" | "location" | "drive"

const previewInspection: OnboardingInspection = {
  defaultPath: "/Users/preview/Quillore",
  locationEmpty: true,
  freeBytes: 51_520_000_000,
}

function present(error: unknown): string {
  if (error instanceof Error && error.message.trim()) return error.message
  return t("operationFailed")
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
    case "location":
    case "drive":
      return preview
    default:
      return null
  }
}

export function Onboarding({ preview, onDone }: { preview?: string | null; onDone: () => void }) {
  const [step, setStep] = useState<Step>(previewStep(preview) ?? "welcome")
  const [path, setPath] = useState(preview ? previewInspection.defaultPath : "")
  const [locationEmpty, setLocationEmpty] = useState(true)
  const [freeBytes, setFreeBytes] = useState<number | null>(preview ? previewInspection.freeBytes ?? null : null)
  const [error, setError] = useState("")
  const [busy, setBusy] = useState(false)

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
    return () => {
      cancelled = true
    }
  }, [preview])

  function go(next: Step) {
    setError("")
    setStep(next)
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

  async function openExistingVault() {
    if (busy || preview) return
    setBusy(true)
    setError("")
    try {
      const result = (await callBridge("onboarding.openExisting", {}, 0)) as VaultChoiceResult
      if (result.cancelled) return
      if (result.isVault) {
        onDone()
      } else {
        setError(t("notQuilloreVault"))
      }
    } catch (reason) {
      setError(present(reason))
    } finally {
      setBusy(false)
    }
  }

  async function createVault() {
    if (busy || preview) return
    if (!path.trim()) {
      setError(t("chooseFolderDots"))
      return
    }
    setBusy(true)
    setError("")
    try {
      await callBridge("onboarding.createEmpty", { path }, 60_000)
      go("drive")
    } catch (reason) {
      setError(present(reason))
    } finally {
      setBusy(false)
    }
  }

  async function connectDrive() {
    if (busy || preview) return
    setBusy(true)
    setError("")
    try {
      await callBridge("sync.googleDriveLogin", {}, 0)
      await callBridge("settings.saveBlobConfig", {
        activeBlobBackend: "gdrive",
        cachePolicy: "on_demand",
        postgresSyncURL: SERVICE_DEFAULTS.postgresSync.defaultEndpoint,
      }, 15_000)
      void callBridge("sync.runNow", {}, 0).catch((reason) => {
        syncStatus.value = {
          ...syncStatus.value,
          state: "error",
          message: reason instanceof Error ? reason.message : String(reason),
        }
      })
      onDone()
    } catch (reason) {
      setError(present(reason))
    } finally {
      setBusy(false)
    }
  }

  async function signInAndRestore() {
    if (busy || preview) return
    setBusy(true)
    setError("")
    try {
      const targetPath = path.trim()
      if (targetPath && locationEmpty) {
        await callBridge("onboarding.createEmpty", { path: targetPath }, 60_000)
      }
      await callBridge("sync.googleDriveLogin", {}, 0)
      await callBridge("settings.saveBlobConfig", {
        activeBlobBackend: "gdrive",
        cachePolicy: "on_demand",
        postgresSyncURL: SERVICE_DEFAULTS.postgresSync.defaultEndpoint,
      }, 15_000)
      void callBridge("sync.runNow", {}, 0).catch((reason) => {
        syncStatus.value = {
          ...syncStatus.value,
          state: "error",
          message: reason instanceof Error ? reason.message : String(reason),
        }
      })
      onDone()
    } catch (reason) {
      setError(present(reason))
    } finally {
      setBusy(false)
    }
  }

  return (
    <main className="ob-shell">
      <div className="ob-card">
        {step === "welcome" ? (
          <section className="ob-step">
            <h1 className="ob-title">Quillore</h1>
            <p className="ob-sub">{t("onboardingWelcomeSub")}</p>
            {error ? <p className="ob-error" role="alert">{error}</p> : null}
            <div className="ob-actions">
              <button type="button" className="settings-primary" onClick={() => void signInAndRestore()} disabled={busy}>
                {busy ? t("connecting") : t("onboardingSignInRestore")}
              </button>
              <button type="button" className="tool-btn" onClick={() => go("location")} disabled={busy}>
                {t("createNewLibrary")}
              </button>
              <button type="button" className="tool-btn" onClick={() => void openExistingVault()} disabled={busy}>
                {t("openExistingLibrary")}
              </button>
            </div>
          </section>
        ) : null}

        {step === "location" ? (
          <section className="ob-step">
            <h1 className="ob-title">{t("chooseVaultLocationTitle")}</h1>
            <div className="ob-path-row">
              <code className="ob-path mono">{path || "—"}</code>
              <button type="button" className="tool-btn" onClick={() => void changeLocation()} disabled={busy}>
                {t("changeFolderDots")}
              </button>
            </div>
            <p className="ob-meta">
              {locationEmpty ? t("folderEmptyReady") : t("folderNotEmptyWarn")} · {formatBytes(freeBytes)}
            </p>
            {error ? <p className="ob-error" role="alert">{error}</p> : null}
            <div className="ob-actions">
              <button type="button" className="tool-btn" onClick={() => go("welcome")} disabled={busy}>
                {t("back")}
              </button>
              <button
                type="button"
                className="settings-primary"
                onClick={() => void createVault()}
                disabled={busy || !locationEmpty}
              >
                {busy ? t("creating") : t("continue")}
              </button>
            </div>
          </section>
        ) : null}

        {step === "drive" ? (
          <section className="ob-step">
            <h1 className="ob-title">{t("connectGoogleDriveTitle")}</h1>
            <p className="ob-sub">{t("connectGoogleDriveSub")}</p>
            {error ? <p className="ob-error" role="alert">{error}</p> : null}
            <div className="ob-actions">
              <button type="button" className="tool-btn" onClick={() => onDone()} disabled={busy}>
                {t("skipForNow")}
              </button>
              <button type="button" className="settings-primary" onClick={() => void connectDrive()} disabled={busy}>
                {busy ? t("connecting") : t("signInGoogleDrive")}
              </button>
            </div>
          </section>
        ) : null}
      </div>
    </main>
  )
}
