import { useState } from "preact/hooks"
import { bridgeAvailable, callBridge } from "../bridge"
import { t } from "../i18n"
import type { ZoteroAccountStatus } from "../types"
import { ExternalIcon, EyeIcon, EyeSlashIcon } from "./Icons"

const ZOTERO_KEY_URL = "https://www.zotero.org/settings/keys/new"
const ZOTERO_KEYS_URL = "https://www.zotero.org/settings/keys"

function present(error: unknown): string {
  if (error instanceof Error && error.message.trim()) return error.message
  return t("operationFailed")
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
        <p>{t("zoteroReadOnlyAlert")}</p>
        <button
          type="button"
          className="text-btn"
          disabled={disabled}
          onClick={() => {
            void callBridge("system.openExternal", { url: ZOTERO_KEYS_URL }).catch((reason) => setError(present(reason)))
          }}
        >
          {t("zoteroEditPermsLink")}
          <ExternalIcon size={12} />
        </button>
        {error ? <p className="settings-error">{error}</p> : null}
      </div>
    )
  }

  return (
    <div>
      <div className="settings-card">
        <p className="settings-copy">
          {t("zoteroApiIntro")}
        </p>
        <div className="settings-actions">
          <button type="button" className="tool-btn" onClick={() => void createKey()} disabled={disabled}>
            <ExternalIcon size={13} />
            {busy === "link" ? t("opening") : t("createKeyOnZotero")}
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
              placeholder={t("apiKeyPlaceholder")}
              disabled={disabled}
              onInput={(event) => setApiKey((event.currentTarget as HTMLInputElement).value)}
              onKeyDown={(event) => {
                if (event.key === "Enter") {
                  event.preventDefault()
                  void connect()
                }
              }}
            />
            <button
              type="button"
              className="icon-btn"
              aria-pressed={reveal}
              aria-label={reveal ? t("hide") : t("show")}
              title={reveal ? t("hide") : t("show")}
              disabled={locked || !inApp}
              onClick={() => setReveal(!reveal)}
            >
              {reveal ? <EyeSlashIcon size={15} /> : <EyeIcon size={15} />}
            </button>
          </span>
        </label>
        {error ? <p className="settings-error">{error}</p> : null}
        <div className="settings-actions">
          <button type="button" className="settings-primary" onClick={() => void connect()} disabled={disabled || !apiKey.trim()}>
            {busy === "connect" ? t("verifying") : t("verifyAndConnect")}
          </button>
        </div>
      </div>
    </div>
  )
}
