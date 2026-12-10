import { useEffect, useRef, useState } from "preact/hooks"
import { BridgeCallError, bridgeAvailable, callBridge, setModelProgressListener } from "../bridge"
import { closeSettings, noteZoteroStatus } from "../state"
import type {
  BlobSettings,
  CLIStatus,
  GoogleDriveStatus,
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
import { ZoteroKeyForm } from "./ZoteroKeyForm"
import "./settings-cli.css"
import "./settings-gdrive.css"

const APP_NOTE = "需要在 Quillore.app 中运行"

const sections = [
  { id: "zotero", label: "Zotero 账户" },
  { id: "library", label: "文献库" },
  { id: "drive", label: "Google Drive" },
  { id: "storage", label: "附件存储" },
  { id: "search", label: "语义检索" },
  { id: "cli", label: "命令行工具" },
  { id: "about", label: "关于" },
] as const

type SectionId = (typeof sections)[number]["id"]

const permissionRows: { key: keyof ZoteroPermissions; label: string }[] = [
  { key: "library", label: "文献库" },
  { key: "notes", label: "笔记" },
  { key: "files", label: "附件" },
  { key: "write", label: "写入" },
]

const shortcuts: { keys: string[]; label: string }[] = [
  { keys: ["⌘", "K"], label: "搜索" },
  { keys: ["↑", "↓"], label: "选择文献" },
  { keys: ["⌘", "\\"], label: "专注阅读" },
  { keys: ["⌘", "1–3"], label: "概览、笔记、引用" },
  { keys: ["⌘", ","], label: "设置" },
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
  return "操作失败"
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
  const [section, setSection] = useState<SectionId>("zotero")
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

  const title = sections.find((item) => item.id === section)?.label ?? "设置"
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
        <nav className="settings-nav" aria-label="设置分区">
          <p className="settings-nav-caption">偏好设置</p>
          {sections.map((item) => (
            <button
              key={item.id}
              type="button"
              className={section === item.id ? "settings-nav-btn active" : "settings-nav-btn"}
              aria-current={section === item.id ? "page" : undefined}
              onClick={() => selectSection(item.id)}
            >
              {item.label}
            </button>
          ))}
          <span className="settings-nav-version mono">{appVersion ? `v${appVersion}` : "Quillore"}</span>
        </nav>
        <section className="settings-main">
          <header className="settings-head">
            <h2 id="settings-title">{title}</h2>
            <button type="button" className="tool-btn" onClick={() => closeSettings()}>
              完成
            </button>
          </header>
          <div className="settings-content">
            {locked ? <p className="settings-note">{APP_NOTE}</p> : null}
            {!loaded ? <p className="settings-copy">正在读取设置…</p> : null}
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
    const name = account.displayName?.trim() || account.username?.trim() || "已连接"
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
              <dt>用户名</dt>
              <dd>{display(account.username)}</dd>
            </div>
            <div>
              <dt>显示名</dt>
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
            <div className="settings-perms" aria-label="权限">
              {permissionRows.map((row) => {
                const allowed = account.permissions?.[row.key] === true
                return (
                  <span key={row.key} className={allowed ? "chip settings-perm ok" : "chip settings-perm"}>
                    {allowed ? "✓" : "✗"} {row.label}
                  </span>
                )
              })}
            </div>
          ) : (
            <p className="settings-copy">权限需要重新验证后显示。</p>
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
              <p>只删除本机凭据文件 ~/.config/quillore/credentials.json 中的 Key（仅当前用户可读），不会在 Zotero 上撤销。</p>
              <div className="settings-actions">
                <button type="button" className="tool-btn" onClick={onCancelDisconnect} disabled={busy !== null}>
                  取消
                </button>
                <button type="button" className="settings-primary" onClick={onDisconnect} disabled={locked || busy !== null}>
                  {busy === "disconnect" ? "正在断开…" : "断开连接"}
                </button>
              </div>
            </div>
          ) : (
            <div className="settings-actions" style={{ marginTop: 0 }}>
              <button type="button" className="tool-btn" onClick={onVerify} disabled={locked || busy !== null}>
                {busy === "verify" ? "正在验证…" : "重新验证"}
              </button>
              <button type="button" className="tool-btn settings-danger" onClick={onAskDisconnect} disabled={locked || busy !== null}>
                断开连接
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
          <p className="settings-copy">文献库路径保存在本机配置中，配置文件不含密钥。</p>
        ) : (
          <p className="settings-copy">尚未选择文献库文件夹。选择后，路径会写入本机配置，不含任何密钥。</p>
        )}
        <dl className="settings-facts">
          <div>
            <dt>路径</dt>
            <dd className="settings-path">{display(vault.path)}</dd>
          </div>
          <div>
            <dt>文件夹</dt>
            <dd>{vault.path ? (vault.exists ? "存在" : "不存在") : "—"}</dd>
          </div>
          <div>
            <dt>文献库</dt>
            <dd>{vault.path ? (vault.isVault ? "是 Quillore vault" : "还不是 Quillore vault") : "—"}</dd>
          </div>
          <div>
            <dt>缓存策略</dt>
            <dd className="mono">{display(vault.cachePolicy)}</dd>
          </div>
          <div>
            <dt>存储后端</dt>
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
            {busy === "vault" ? "正在选择…" : vaultReady ? "更改文件夹…" : "选择文件夹…"}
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
      setError(reason instanceof Error && reason.message ? reason.message : "操作失败")
    } finally {
      setBusy(false)
    }
  }

  if (!backlog || (backlog.missing === 0 && !result)) return null
  return (
    <div className="settings-card">
      <h3 className="settings-subhead" style={{ marginTop: 0 }}>
        {backlog.missing > 0 ? `还有 ${backlog.missing} 个 PDF 不在文献库里` : "缺失的 PDF"}
      </h3>
      <p className="settings-copy">{backlog.missing > 0 ? explainMissing(backlog) : "PDF 都已复制进文献库。"}</p>
      {backlog.missing > 0 && backlog.suggestedFolder ? (
        <dl className="settings-facts">
          <div>
            <dt>原来的位置</dt>
            <dd className="settings-path">{backlog.suggestedFolder}</dd>
          </div>
        </dl>
      ) : null}
      {result ? (
        <p className="settings-copy">
          复制了 {result.copied} 个{result.remaining > 0 ? `，还有 ${result.remaining} 个不在这个文件夹里` : ""}。
        </p>
      ) : null}
      {error ? <p className="settings-error">{error}</p> : null}
      {backlog.missing > 0 ? (
        <div className="settings-actions">
          <button type="button" className="settings-primary" onClick={() => void pick()} disabled={locked || busy}>
            {busy ? "正在复制…" : "选择文件夹…"}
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
  const stateLabel = signedIn ? "已登录" : "未登录"
  const modeLabel = custom ? "自定义客户端" : "内置客户端"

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
            <dt>状态</dt>
            <dd>{stateLabel}</dd>
          </div>
          <div>
            <dt>客户端</dt>
            <dd>{modeLabel}</dd>
          </div>
          <div>
            <dt>根文件夹</dt>
            <dd>{status.state === "signedIn" ? (status.rootFolderReady ? "已就绪" : "尚未就绪") : "—"}</dd>
          </div>
        </dl>
        <p className="settings-gdrive-note">
          只申请 drive.file 权限，只能访问 Quillore 创建的文件。登录令牌经 quillore.nullskymc.site 中转，服务器不保存任何令牌。
          {" "}
          <a className="text-btn" href={DRIVE_PRIVACY_URL} target="_blank" rel="noreferrer" onClick={(event) => {
            if (locked) return
            event.preventDefault()
            void openTrusted(DRIVE_PRIVACY_URL)
          }}>
            隐私政策
          </a>
        </p>
        {status.reloginRequired ? <p className="settings-alert-inline">已切换客户端，需要重新登录</p> : null}
        {waiting ? <p className="settings-alert-inline">请在浏览器中完成授权</p> : null}
        {error ? <p className="settings-error">{error}</p> : null}
        <div className="settings-actions">
          {waiting ? (
            <button type="button" className="tool-btn" onClick={() => void cancelLogin()}>
              取消
            </button>
          ) : (
            <button
              type="button"
              className={needsLogin ? "settings-primary" : "tool-btn"}
              disabled={locked || busy !== null}
              onClick={() => void login()}
            >
              {busy === "login" ? "正在等待…" : signedIn ? "重新登录" : "登录 Google Drive"}
            </button>
          )}
          <button type="button" className="tool-btn" disabled={locked || busy !== null || !signedIn} onClick={() => void logout()}>
            {busy === "logout" ? "正在退出…" : "退出"}
          </button>
        </div>
      </div>
      <div className="settings-card">
        <details
          className="settings-gdrive-advanced"
          open={advancedOpen}
          onToggle={(event) => setAdvancedOpen((event.currentTarget as HTMLDetailsElement).open)}
        >
          <summary>高级：使用自己的 OAuth 客户端</summary>
          <p className="settings-copy">Client Secret 只保存在本机凭据里。这里不回显密钥，只记录是否已设置。</p>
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
                placeholder={status.clientSecretSet ? "已设置，留空则保持不变" : "Desktop client secret"}
                disabled={locked || busy !== null}
                onInput={(event) => setClientSecret((event.currentTarget as HTMLInputElement).value)}
              />
            </span>
          </label>
          <div className="settings-actions">
            <button type="button" className="tool-btn" disabled={locked || busy !== null || !clientId.trim()} onClick={() => void saveClient()}>
              {busy === "save" ? "正在保存…" : "保存客户端"}
            </button>
            {custom ? (
              <button type="button" className="tool-btn" disabled={locked || busy !== null} onClick={() => void clearClient()}>
                {busy === "clear" ? "正在恢复…" : "恢复内置客户端"}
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
        <p className="settings-copy">附件可以留在本机、放到 Google Drive，或先不指定后端。</p>
        <p className="settings-label">存储后端</p>
        <div className="segmented settings-segment" role="radiogroup" aria-label="存储后端">
          {(
            [
              ["none", "无"],
              ["gdrive", "Google Drive"],
              ["local", "本地目录"],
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
        <p className="settings-label">缓存策略</p>
        <div className="segmented settings-segment" role="radiogroup" aria-label="缓存策略">
          {(
            [
              ["full", "全部下载"],
              ["on_demand", "按需下载"],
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
            <span>最大缓存 GB</span>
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
            <span>本地目录</span>
            <span className="settings-keyline">
              <input value={settings.localBlobPath ?? ""} disabled={locked} spellcheck={false} onInput={(event) => patch({ localBlobPath: (event.currentTarget as HTMLInputElement).value })} />
              <button type="button" className="tool-btn" disabled={locked || busy !== null} onClick={() => void pickDirectory()}>
                {busy === "pick" ? "正在选择…" : "选择文件夹…"}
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
            {busy === "save" ? "正在保存…" : "保存"}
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
  if (!status.bundled && status.bundledPath) return "本 App 未包含命令行工具"
  switch (status.installed) {
    case "linked":
      return "已链接到本 App"
    case "otherLink":
      return "指向其他文件"
    case "file":
      return "该位置已有普通文件"
    case "none":
      return "尚未安装"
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
        return `正在下载 ${pct}% (${formatMiB(progress.bytesCompleted)} / ${formatMiB(progress.totalBytes)})`
      }
      return `正在下载 ${formatMiB(progress.bytesCompleted)}`
    }
    case "verifying":
      return "正在校验 SHA-256…"
    case "extracting":
      return "正在解压安装…"
    case "done":
      return "安装完成"
    default:
      return "正在准备…"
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
        ? "已安装（按需托管）"
        : "已安装（外部目录）"
      : "未安装（当前仅使用关键词检索）"
    : "正在读取…"

  return (
    <div>
      <div className="settings-card">
        <p className="settings-copy">
          语义检索使用 Apple Neural Engine 运行本地 Qwen3-Embedding 模型（可选按需下载，不占用安装包体积）。未安装时 ⌘K 检索会自动降级为关键词检索。
        </p>
        <dl className="settings-facts">
          <div>
            <dt>状态</dt>
            <dd>{stateLabel}</dd>
          </div>
          <div>
            <dt>模型</dt>
            <dd className="mono">{view.embedderID}</dd>
          </div>
          <div>
            <dt>神经网络引擎</dt>
            <dd>{view.neuralEngineAvailable ? "可用" : "不可用"}</dd>
          </div>
          <div>
            <dt>目录</dt>
            <dd className="settings-path">{view.path}</dd>
          </div>
          <div>
            <dt>{view.installed ? "占用空间" : "安装包大小"}</dt>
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
              <span>镜像或本地压缩包地址（默认使用 ModelScope 官方源，支持 https:// 或本地 .tar.gz 路径）</span>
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
              <span>跳过内置 SHA-256 校验（仅使用自定义重打包模型时需要）</span>
            </label>
          </div>
        ) : null}

        {error ? <p className="settings-error">{error}</p> : null}

        <div className="settings-actions">
          {busy === "install" ? (
            <button type="button" className="tool-btn" onClick={() => void cancelInstall()}>
              取消下载
            </button>
          ) : (
            <button
              type="button"
              className={!view.installed || (showCustomURL && customURL.trim() !== "") ? "settings-primary" : "tool-btn"}
              onClick={() => void install()}
              disabled={locked || busy !== null || (view.installed && !view.isManagedInstall && !showCustomURL)}
            >
              {view.installed ? "重新下载安装" : "下载并安装"}
            </button>
          )}
          {view.isManagedInstall ? (
            <button type="button" className="tool-btn" onClick={() => void uninstall()} disabled={locked || busy !== null}>
              {busy === "uninstall" ? "正在卸载…" : "卸载模型"}
            </button>
          ) : null}
          <button
            type="button"
            className="tool-btn"
            onClick={() => setShowCustomURL((prev) => !prev)}
            disabled={busy !== null}
          >
            {showCustomURL ? "收起镜像设置" : "镜像 / 本地包"}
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
      setError("无法写入剪贴板")
    }
  }

  return (
    <div>
      <div className="settings-card">
        <p className="settings-copy">
          把 quillore 链接到 ~/.local/bin。命令行工具和 App 读取同一份本机凭据文件 ~/.config/quillore/credentials.json（仅当前用户可读）。
        </p>
        <dl className="settings-facts">
          <div>
            <dt>状态</dt>
            <dd>{inApp && !status ? "正在读取…" : cliStateLabel(view)}</dd>
          </div>
          <div>
            <dt>链接</dt>
            <dd className="settings-path">{view.linkPath}</dd>
          </div>
          {view.target ? (
            <div>
              <dt>指向</dt>
              <dd className="settings-path">{view.target}</dd>
            </div>
          ) : null}
        </dl>
        {!view.pathContainsBin ? (
          <div className="settings-alert" role="status">
            <p>终端的 PATH 里还没有 ~/.local/bin。可以把下面这行加到 shell 配置里。</p>
            <div className="settings-cli-command">
              <code>{PATH_HINT}</code>
              <button type="button" className="tool-btn" onClick={() => void copyPath()}>
                复制
              </button>
            </div>
            {copied ? <p className="settings-alert-inline">已复制</p> : null}
          </div>
        ) : null}
        {error ? <p className="settings-error">{error}</p> : null}
        {confirmReplace ? (
          <div className="settings-confirm">
            <p>该位置已有其他文件。确认后才会替换成指向本 App 的链接。</p>
            <div className="settings-actions">
              <button type="button" className="tool-btn" onClick={() => setConfirmReplace(false)} disabled={busy !== null}>
                取消
              </button>
              <button type="button" className="settings-primary" onClick={() => void install(true)} disabled={locked || busy !== null}>
                {busy === "install" ? "正在替换…" : "替换"}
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
              {busy === "install" ? (alreadyLinked ? "正在链接…" : "正在安装…") : alreadyLinked ? "重新链接" : "安装到 ~/.local/bin"}
            </button>
            <button type="button" className="tool-btn" onClick={() => void uninstall()} disabled={locked || busy !== null || !alreadyLinked}>
              {busy === "uninstall" ? "正在移除…" : "移除"}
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
            <dt>版本</dt>
            <dd className="mono">{inApp ? display(version) : "—"}</dd>
          </div>
        </dl>
      </div>
      <div className="settings-card">
        <h3 className="settings-subhead" style={{ marginTop: 0 }}>快捷键</h3>
        <ul className="shortcuts settings-shortcuts">
          {shortcuts.map((item) => (
            <li key={item.label}>
              <span className="settings-keys">
                {item.keys.map((key) => (
                  <kbd key={key}>{key}</kbd>
                ))}
              </span>
              <span>{item.label}</span>
            </li>
          ))}
        </ul>
      </div>
    </div>
  )
}
