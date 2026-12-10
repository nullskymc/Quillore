import { useState } from "preact/hooks"
import { bridgeAvailable, callBridge } from "../bridge"
import type { ZoteroAccountStatus } from "../types"

const ZOTERO_KEY_URL = "https://www.zotero.org/settings/keys/new"
const ZOTERO_KEYS_URL = "https://www.zotero.org/settings/keys"

function present(error: unknown): string {
  if (error instanceof Error && error.message.trim()) return error.message
  return "操作失败"
}

export function ZoteroKeyForm({
  account,
  locked = false,
  onAccount,
}: {
  account: ZoteroAccountStatus
  locked?: boolean
  onAccount: (account: ZoteroAccountStatus) => void
}) {
  const [apiKey, setApiKey] = useState("")
  const [reveal, setReveal] = useState(false)
  const [busy, setBusy] = useState<"connect" | "link" | null>(null)
  const [error, setError] = useState("")
  const inApp = bridgeAvailable()
  const disabled = locked || !inApp || busy !== null

  async function createKey() {
    if (disabled) return
    setBusy("link")
    setError("")
    try {
      await callBridge("system.openExternal", { url: ZOTERO_KEY_URL })
    } catch (reason) {
      setError(present(reason))
    } finally {
      setBusy(null)
    }
  }

  async function connect() {
    const key = apiKey.trim()
    if (disabled || !key) return
    setBusy("connect")
    setError("")
    try {
      const result = (await callBridge("sync.configureZotero", { apiKey: key }, 25_000)) as ZoteroAccountStatus
      setApiKey("")
      setReveal(false)
      onAccount(result)
    } catch (reason) {
      setError(present(reason))
    } finally {
      setBusy(null)
    }
  }

  if (account.connected) {
    if (account.permissions?.write !== false) return null
    return (
      <div className="settings-alert" role="status">
        <p>此 Key 只读，Quillore 的修改无法推回 Zotero</p>
        <button
          type="button"
          className="text-btn"
          disabled={disabled}
          onClick={() => {
            void callBridge("system.openExternal", { url: ZOTERO_KEYS_URL }).catch((reason) => setError(present(reason)))
          }}
        >
          去 Zotero 修改权限
        </button>
        {error ? <p className="settings-error">{error}</p> : null}
      </div>
    )
  }

  return (
    <div>
      <div className="settings-card">
        <p className="settings-copy">
          Quillore 通过 Zotero Web API 同步条目、分类、标签和笔记。需要一个允许访问个人文献库并开启写权限的 API Key。
        </p>
        <div className="settings-actions">
          <button type="button" className="tool-btn" onClick={() => void createKey()} disabled={disabled}>
            {busy === "link" ? "正在打开…" : "去 Zotero 创建 Key"}
          </button>
        </div>
      </div>
      <div className="settings-card">
        <label className="settings-field">
          <span>API Key</span>
          <span className="settings-keyline">
            <input
              type={reveal ? "text" : "password"}
              value={apiKey}
              autoComplete="off"
              autoCorrect="off"
              autoCapitalize="off"
              spellcheck={false}
              name="quillore-zotero-key"
              placeholder="24 位字母或数字"
              disabled={disabled}
              onInput={(event) => setApiKey((event.currentTarget as HTMLInputElement).value)}
              onKeyDown={(event) => {
                if (event.key === "Enter") {
                  event.preventDefault()
                  void connect()
                }
              }}
            />
            <button type="button" className="tool-btn" aria-pressed={reveal} disabled={locked || !inApp} onClick={() => setReveal(!reveal)}>
              {reveal ? "隐藏" : "显示"}
            </button>
          </span>
        </label>
        {error ? <p className="settings-error">{error}</p> : null}
        <div className="settings-actions">
          <button type="button" className="settings-primary" onClick={() => void connect()} disabled={disabled || !apiKey.trim()}>
            {busy === "connect" ? "正在验证…" : "验证并连接"}
          </button>
        </div>
      </div>
    </div>
  )
}
