import { useEffect, useState } from "preact/hooks"
import { bridgeAvailable, callBridge, setOnboardingProgressListener } from "../bridge"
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

const phaseLabels: Record<PhaseID, string> = {
  catalog: "建立文献库",
  sync: "从 Zotero 云端同步",
  linking: "查找链接的 PDF",
  done: "完成",
}

const previewInspection: OnboardingInspection = {
  defaultPath: "/Users/preview/Quillore",
  locationEmpty: true,
  freeBytes: 51_520_000_000,
}

const previewBacklog: LinkedAttachmentBacklog = {
  missing: 31,
  stored: 12,
  suggestedFolder: "/Users/preview/Library/CloudStorage/OneDrive-个人/论文",
  sampleNames: ["Tent - Fully Test-Time Adaptation.pdf", "MEMO.pdf", "CoTTA.pdf"],
}

function present(error: unknown): string {
  if (error instanceof Error && error.message.trim()) return error.message
  return "操作失败"
}

function count(value: number | null | undefined): number {
  return typeof value === "number" && Number.isFinite(value) ? value : 0
}

function formatBytes(value: number | null | undefined): string {
  if (typeof value !== "number" || !Number.isFinite(value) || value < 0) return "剩余空间未知"
  const units = ["B", "KB", "MB", "GB", "TB"]
  let size = value
  let unit = 0
  while (size >= 1024 && unit < units.length - 1) {
    size /= 1024
    unit += 1
  }
  const digits = size >= 10 || unit === 0 ? 0 : 1
  return `剩余 ${size.toFixed(digits)} ${units[unit]}`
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
      setSummary((current) => (first.copied > 0 ? `${current}，复制了 ${first.copied} 个链接的 PDF` : current))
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
        throw new Error(status.message?.trim() || "同步没有完成")
      }
    } catch (reason) {
      setError(`${present(reason)}。文献库已经建好，可以重试，也可以稍后在主界面同步。`)
      setSyncFailed(true)
      return
    }
    setSummary("已从 Zotero 同步")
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
      setSummary("文献库已建好")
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
            <h1>欢迎使用 Quillore</h1>
            <p className="onboard-lead">Quillore 使用自己独立的文献库，通过 Zotero 云端与 Zotero 双向同步。</p>
            <div className="onboard-choices">
              <button type="button" className="onboard-choice recommended" disabled={busy} onClick={() => chooseMode("zotero")}>
                <span className="onboard-choice-title">
                  连接 Zotero
                  <span className="onboard-badge">推荐</span>
                </span>
                <span className="onboard-choice-copy">条目、分类、标签、笔记和批注与 Zotero 保持同步，在 Zotero 里的改动也会回到这里。</span>
              </button>
              <button type="button" className="onboard-choice" disabled={busy} onClick={() => chooseMode("standalone")}>
                <span className="onboard-choice-title">不使用 Zotero</span>
                <span className="onboard-choice-copy">新建只在这台 Mac 上的文献库，以后可以在设置里连接 Zotero。</span>
              </button>
              <button type="button" className="onboard-choice" disabled={busy} onClick={() => void openExisting()}>
                <span className="onboard-choice-title">打开已有文献库</span>
                <span className="onboard-choice-copy">选择一个已经包含 Quillore 文献库的文件夹。</span>
              </button>
            </div>
            {error ? <p className="onboard-error">{error}</p> : null}
          </>
        ) : null}

        {step === "zotero" ? (
          <>
            <p className="onboard-kicker">第 1 步 · Zotero</p>
            <h1>连接 Zotero 账户</h1>
            <p className="onboard-lead">API Key 只保存在这台 Mac 上，不会经过任何第三方服务器。</p>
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
              <p className="onboard-connected">已连接 {account.displayName || account.username || "Zotero"}</p>
            ) : null}
            {error ? <p className="onboard-error">{error}</p> : null}
            <div className="onboard-actions">
              <button type="button" className="tool-btn" onClick={() => go("welcome")}>
                返回
              </button>
              <button type="button" className="settings-primary" disabled={!account.connected} onClick={() => go("location")}>
                继续
              </button>
            </div>
          </>
        ) : null}

        {step === "location" ? (
          <>
            <p className="onboard-kicker">{mode === "zotero" ? "第 2 步 · 位置" : "文献库位置"}</p>
            <h1>文献库放在哪里</h1>
            <p className="onboard-lead">需要一个新文件夹或空文件夹，PDF、笔记和数据库都会放在这里。</p>
            <div className="onboard-card">
              <p className="onboard-path-label">完整路径</p>
              <p className="onboard-path">{path || "尚未选择"}</p>
              <div className="onboard-row">
                <span className="onboard-space">{formatBytes(freeBytes)}</span>
                <button type="button" className="tool-btn" disabled={busy} onClick={() => void changeLocation()}>
                  更改…
                </button>
              </div>
              {!locationEmpty ? <p className="onboard-error">这个位置已经有内容，请换一个文件夹</p> : null}
            </div>
            {error ? <p className="onboard-error">{error}</p> : null}
            <div className="onboard-actions">
              <button type="button" className="tool-btn" disabled={busy} onClick={() => go(mode === "zotero" ? "zotero" : "welcome")}>
                返回
              </button>
              <button type="button" className="settings-primary" disabled={busy || !path || !locationEmpty} onClick={() => void create()}>
                {mode === "zotero" ? "创建并同步" : "创建文献库"}
              </button>
            </div>
          </>
        ) : null}

        {step === "working" ? (
          <>
            <p className="onboard-kicker">{finished ? "完成" : mode === "zotero" ? "第 3 步 · 同步" : "正在创建"}</p>
            <h1>{finished ? summary || "文献库已就绪" : mode === "zotero" ? "正在从 Zotero 同步" : "正在建立文献库"}</h1>
            <p className="onboard-progress-label">
              {finished
                ? "可以开始使用了"
                : counting
                  ? `${phaseLabels.linking} ${count(progress.completed)}/${count(progress.total)}`
                  : phaseLabels[progress.phase as PhaseID] || "请稍候"}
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
                    {phaseLabels[id]}
                  </li>
                )
              })}
            </ol>
            {error ? <p className="onboard-error">{error}</p> : null}
            <div className="onboard-actions">
              {syncFailed ? (
                <>
                  <button type="button" className="onboard-skip" onClick={() => go("drive")}>
                    稍后再同步
                  </button>
                  <button type="button" className="settings-primary" onClick={() => void syncWithZotero()}>
                    重试同步
                  </button>
                </>
              ) : (
                <button type="button" className="settings-primary" disabled={!finished} onClick={afterWorking}>
                  继续
                </button>
              )}
            </div>
          </>
        ) : null}

        {step === "linked" ? (
          <>
            <p className="onboard-kicker">第 4 步 · 找回 PDF</p>
            <h1>{linkedLeft > 0 ? `还有 ${linkedLeft} 个 PDF 没找到` : "PDF 都已就位"}</h1>
            {backlog && linkedLeft > 0 ? <p className="onboard-lead">{explainMissing(backlog)}</p> : null}
            {linkedLeft > 0 ? (
              <div className="onboard-card">
                {backlog?.suggestedFolder ? (
                  <>
                    <p className="onboard-path-label">Zotero 记录的位置</p>
                    <p className="onboard-path">{backlog.suggestedFolder}</p>
                  </>
                ) : null}
                {backlog?.sampleNames.length ? (
                  <ul className="onboard-files">
                    {backlog.sampleNames.map((name) => (
                      <li key={name}>{name}</li>
                    ))}
                    {linkedLeft > backlog.sampleNames.length ? <li className="more">另外 {linkedLeft - backlog.sampleNames.length} 个</li> : null}
                  </ul>
                ) : null}
              </div>
            ) : null}
            {linkedResult ? (
              <p className="onboard-connected">
                复制了 {linkedResult.copied} 个{linkedResult.remaining > 0 ? `，还有 ${linkedResult.remaining} 个不在这个文件夹里` : ""}
              </p>
            ) : null}
            {error ? <p className="onboard-error">{error}</p> : null}
            <div className="onboard-actions">
              {linkedLeft > 0 ? (
                <>
                  <button type="button" className="onboard-skip" disabled={busy} onClick={() => go("drive")}>
                    以后再说
                  </button>
                  <button type="button" className="settings-primary" disabled={busy} onClick={() => void pickLinkedFolder()}>
                    {busy ? "正在复制…" : linkedResult ? "再选一个文件夹…" : "选择文件夹…"}
                  </button>
                </>
              ) : (
                <button type="button" className="settings-primary" onClick={() => go("drive")}>
                  继续
                </button>
              )}
            </div>
          </>
        ) : null}

        {step === "drive" ? (
          <>
            <p className="onboard-kicker">可选</p>
            <h1>PDF 存到 Google Drive</h1>
            <p className="onboard-lead">
              Zotero 免费空间只有 300 MB。PDF 可以改存到你自己的 Google Drive，其他设备打开时按需下载。Quillore 只能访问它自己创建的文件。
            </p>
            {error ? <p className="onboard-error">{error}</p> : null}
            <div className="onboard-actions">
              <button type="button" className="onboard-skip" disabled={busy} onClick={onDone}>
                跳过
              </button>
              <button type="button" className="settings-primary" disabled={busy} onClick={() => void connectDrive()}>
                {busy ? "正在登录…" : "登录 Google Drive"}
              </button>
            </div>
          </>
        ) : null}
      </div>
    </div>
  )
}
