import { useEffect, useState } from "preact/hooks"
import { BridgeCallError, callBridge } from "../../bridge"
import { t, type MessageKey } from "../../i18n"
import { detectPlatform } from "../../lib/platform"
import type { CLIStatus } from "../../types"
import {
  ConfirmBox,
  CopyField,
  CopyIconButton,
  FactRow,
  InlineBanner,
  presentError,
  SettingsGroup,
  StatusPill,
  type PillTone,
} from "./SettingsPrimitives"

const PATH_HINT = 'export PATH="$HOME/.local/bin:$PATH"'
const BOOKMARKLET_URL =
  "javascript:(function(){location.href='quillore://ingest?source='+encodeURIComponent(location.href);})();"

const previewCLI: CLIStatus = {
  bundled: false,
  bundledPath: "",
  linkPath: "~/.local/bin/quillore",
  installed: "none",
  pathContainsBin: false,
}

const quickCommands: { cmd: string; descKey: MessageKey }[] = [
  { cmd: 'quillore search "<query>"', descKey: "cliCmdSearchDesc" },
  { cmd: "quillore sync", descKey: "cliCmdSyncDesc" },
  { cmd: "quillore status", descKey: "cliCmdStatusDesc" },
]

function cliStateMeta(status: CLIStatus): { tone: PillTone; label: string } {
  if (!status.bundled && status.bundledPath) return { tone: "warn", label: t("cliNotBundled") }
  switch (status.installed) {
    case "linked":
      return { tone: "ok", label: t("cliLinked") }
    case "otherLink":
      return { tone: "warn", label: t("cliOtherLink") }
    case "file":
      return { tone: "warn", label: t("cliOrdinaryFile") }
    case "none":
      return { tone: "neutral", label: t("cliNotInstalled") }
  }
}

export function CLISection({
  locked,
  status,
  onStatusChange,
}: {
  locked: boolean
  status: CLIStatus | null
  onStatusChange: (next: CLIStatus) => void
}) {
  const inApp = !locked
  const [busy, setBusy] = useState<"install" | "uninstall" | null>(null)
  const [error, setError] = useState("")
  const [confirmReplace, setConfirmReplace] = useState(false)

  useEffect(() => {
    if (!inApp || status) return
    let cancelled = false
    void callBridge("cli.status", {}, 20_000)
      .then((result) => {
        if (!cancelled) onStatusChange(result as CLIStatus)
      })
      .catch((reason) => {
        if (!cancelled) setError(presentError(reason))
      })
    return () => {
      cancelled = true
    }
  }, [inApp])

  const view = status ?? previewCLI
  const isWindows =
    detectPlatform() === "windows" ||
    (typeof document !== "undefined" && document.documentElement.dataset.platform === "windows")
  const pathHint = isWindows ? `$env:Path += ";${view.linkPath}"` : PATH_HINT
  const alreadyLinked = view.installed === "linked"
  const isOtherLink = view.installed === "otherLink"
  const stateMeta = cliStateMeta(view)

  async function install(force: boolean) {
    if (!inApp || busy) return
    setBusy("install")
    setError("")
    try {
      const result = (await callBridge("cli.install", force ? { force: true } : {}, 20_000)) as CLIStatus
      onStatusChange(result)
      setConfirmReplace(false)
    } catch (reason) {
      if (reason instanceof BridgeCallError && reason.category === "needsConfirmation") {
        setConfirmReplace(true)
      } else {
        setError(presentError(reason))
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
      onStatusChange((await callBridge("cli.uninstall", {}, 20_000)) as CLIStatus)
    } catch (reason) {
      setError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  return (
    <div className="settings-stack">
      <SettingsGroup title={t("settingsCli")}>
        <div className="s-card">
          <div className="s-card-head">
            <div className="s-card-head-left">
              <StatusPill tone={stateMeta.tone}>
                {inApp && !status ? t("loadingStatus") : stateMeta.label}
              </StatusPill>
            </div>
            <div className="s-row-control">
              <button
                type="button"
                className={alreadyLinked ? "tool-btn" : "settings-primary"}
                onClick={() => void install(false)}
                disabled={locked || busy !== null || !view.bundled}
              >
                {busy === "install"
                  ? alreadyLinked
                    ? t("linking")
                    : t("installing")
                  : alreadyLinked
                    ? t("relink")
                    : isOtherLink
                      ? t("relinkToThisApp")
                      : t("installCli")}
              </button>
              <button
                type="button"
                className="tool-btn settings-danger"
                onClick={() => void uninstall()}
                disabled={locked || busy !== null || !alreadyLinked}
              >
                {busy === "uninstall" ? t("removing") : t("remove")}
              </button>
            </div>
          </div>

          <div className="s-card-body">
            <p className="settings-copy">{isWindows ? t("cliIntroWin") : t("cliIntro")}</p>
          </div>

          <dl className="s-facts" style={{ borderTop: "0.5px solid var(--hairline)" }}>
            <FactRow
              label={isWindows ? t("linkLabelWin") : t("linkLabel")}
              value={view.linkPath}
              mono
              action={<CopyIconButton value={view.linkPath} onError={setError} />}
            />
            {view.target ? (
              <FactRow
                label={t("targetLabel")}
                value={view.target}
                mono
                action={<CopyIconButton value={view.target} onError={setError} />}
              />
            ) : null}
            {isOtherLink && view.bundledPath ? (
              <FactRow
                label={t("bundledAppLabel")}
                value={view.bundledPath}
                mono
                action={<CopyIconButton value={view.bundledPath} onError={setError} />}
              />
            ) : null}
          </dl>

          {confirmReplace ? (
            <div className="s-card-body" style={{ borderTop: "0.5px solid var(--hairline)" }}>
              <ConfirmBox
                message={t("cliReplaceConfirm")}
                confirmLabel={t("replace")}
                busyLabel={t("replacing")}
                busy={busy === "install"}
                disabled={locked || busy !== null}
                onCancel={() => setConfirmReplace(false)}
                onConfirm={() => void install(true)}
              />
            </div>
          ) : null}
        </div>

        {!view.pathContainsBin ? (
          <InlineBanner tone="warn">
            <p style={{ margin: "0 0 8px" }}>{isWindows ? t("cliPathMissingWin") : t("cliPathMissing")}</p>
            <CopyField value={pathHint} onError={setError} />
          </InlineBanner>
        ) : null}

        {error ? <InlineBanner tone="error">{error}</InlineBanner> : null}
      </SettingsGroup>

      <SettingsGroup title={t("cliCommandsTitle")}>
        <div className="s-card">
          {quickCommands.map((item) => (
            <div key={item.cmd} className="s-cmd-row">
              <code className="s-cmd-code">{item.cmd}</code>
              <span className="s-cmd-desc">{t(item.descKey)}</span>
              <CopyIconButton value={item.cmd} onError={setError} />
            </div>
          ))}
        </div>
      </SettingsGroup>

      <SettingsGroup title={t("bookmarkletTitle")}>
        <div className="s-card">
          <div className="s-card-body">
            <p className="settings-copy">{t("bookmarkletDesc")}</p>
            <p className="settings-copy" style={{ marginTop: "6px", color: "var(--text-3)" }}>
              {t("bookmarkletHint")}
            </p>
            <div style={{ marginTop: "8px" }}>
              <CopyField value={BOOKMARKLET_URL} onError={setError} />
            </div>
          </div>
        </div>
      </SettingsGroup>
    </div>
  )
}
