import { useEffect, useId, useRef, useState } from "preact/hooks"
import {
  BridgeCallError,
  callBridge,
  setModelProgressListener,
  setSearchIndexProgressListener,
} from "../../bridge"
import { t } from "../../i18n"
import { detectPlatform } from "../../lib/platform"
import type {
  ModelDownloadProgress,
  ModelStatus,
  RemoteSearchSettingsSnapshot,
  RemoteSearchTestResult,
  RemoteSearchTokenReply,
  SearchIndexProgress,
  SearchIndexStatus,
} from "../../types"
import { TabList, TabPanel } from "../AriaPrimitives"
import {
  CheckIcon,
  CopyIcon,
  CpuIcon,
  EyeIcon,
  EyeSlashIcon,
  GlobeIcon,
  ServerIcon,
  SparklesIcon,
  SyncIcon,
} from "../Icons"
import {
  composeDescribedBy,
  ConfirmBox,
  CopyIconButton,
  Disclosure,
  FactRow,
  FormField,
  formatMiB,
  InlineBanner,
  presentError,
  SettingRow,
  SettingsGroup,
  StatusPill,
  ToggleSwitch,
} from "./SettingsPrimitives"

type SearchSubTab = "local" | "client" | "host"

const previewModelStatus: ModelStatus = {
  embedderID: "qwen3-embedding-0.6b-s128-int8",
  installed: false,
  isManagedInstall: false,
  neuralEngineAvailable: true,
  path: "~/Library/Application Support/Quillore/models/qwen3_ane",
  installDirectory: "~/Library/Application Support/Quillore/models/qwen3_ane",
  diskBytes: 0,
  downloadURL:
    "https://modelscope.cn/models/nullskymc/quillore-qwen3-embedding-0.6b-ane/resolve/master/qwen3-embedding-0.6b-s128-int8.tar.gz",
  expectedDownloadBytes: 537_152_077,
  expectedSHA256: "",
}

const previewRemoteSnapshot: RemoteSearchSettingsSnapshot = {
  client: {
    policy: "off",
    url: "",
    timeoutSeconds: 3,
    tokenConfigured: false,
    maskedToken: null,
  },
  host: {
    installed: false,
    running: false,
    plistPath: "~/Library/LaunchAgents/com.quillore.serve.plist",
    host: "0.0.0.0",
    port: 7420,
    idleTimeoutSeconds: 600,
    tokenConfigured: false,
    maskedToken: null,
    health: null,
  },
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

export function SearchSection({
  locked,
  modelStatus,
  onModelStatusChange,
  remoteSnapshot,
  onRemoteSnapshotChange,
}: {
  locked: boolean
  modelStatus: ModelStatus | null
  onModelStatusChange: (next: ModelStatus) => void
  remoteSnapshot: RemoteSearchSettingsSnapshot | null
  onRemoteSnapshotChange: (next: RemoteSearchSettingsSnapshot) => void
}) {
  const [subTab, setSubTab] = useState<SearchSubTab>("local")
  const inApp = !locked
  const isWindows =
    detectPlatform() === "windows" ||
    (typeof document !== "undefined" && document.documentElement.dataset.platform === "windows")

  useEffect(() => {
    if (!inApp) return
    let cancelled = false
    if (!modelStatus) {
      void callBridge("model.status", {}, 20_000)
        .then((result) => {
          if (!cancelled) onModelStatusChange(result as ModelStatus)
        })
        .catch(() => undefined)
    }
    if (!isWindows && !remoteSnapshot) {
      void callBridge("remoteSearch.status", {}, 10_000)
        .then((result) => {
          if (!cancelled) onRemoteSnapshotChange(result as RemoteSearchSettingsSnapshot)
        })
        .catch(() => undefined)
    }
    return () => {
      cancelled = true
    }
  }, [inApp, isWindows])

  if (isWindows) {
    return (
      <div className="settings-stack">
        <LocalModelTab
          locked={locked}
          isWindows
          status={modelStatus}
          onStatusChange={onModelStatusChange}
        />
      </div>
    )
  }

  const localInstalled = (modelStatus ?? previewModelStatus).installed
  const clientEnabled = (remoteSnapshot ?? previewRemoteSnapshot).client.policy === "remote"
  const hostRunning = (remoteSnapshot ?? previewRemoteSnapshot).host.running

  return (
    <div className="settings-stack">
      <TabList
        idPrefix="settings-search"
        label={t("settingsSearch")}
        value={subTab}
        className="s-subtabs"
        tabClassName="s-subtab"
        activeTabClassName="s-subtab active"
        options={[
          {
            id: "local",
            content: (
              <>
                <SparklesIcon size={14} />
                <span>{t("searchTabLocal")}</span>
                {localInstalled ? <span className="s-subtab-dot ok" aria-hidden="true" /> : null}
              </>
            ),
          },
          {
            id: "client",
            content: (
              <>
                <GlobeIcon size={14} />
                <span>{t("searchTabClient")}</span>
                {clientEnabled ? <span className="s-subtab-dot accent" aria-hidden="true" /> : null}
              </>
            ),
          },
          {
            id: "host",
            content: (
              <>
                <ServerIcon size={14} />
                <span>{t("searchTabHost")}</span>
                {hostRunning ? <span className="s-subtab-dot ok" aria-hidden="true" /> : null}
              </>
            ),
          },
        ]}
        onChange={setSubTab}
      />

      <TabPanel idPrefix="settings-search" tabId="local" active={subTab === "local"} className="settings-stack">
        <LocalModelTab
          locked={locked}
          isWindows={false}
          status={modelStatus}
          onStatusChange={onModelStatusChange}
        />
      </TabPanel>

      <TabPanel idPrefix="settings-search" tabId="client" active={subTab === "client"} className="settings-stack">
        <RemoteClientTab
          locked={locked}
          snapshot={remoteSnapshot}
          onSnapshotChange={onRemoteSnapshotChange}
        />
      </TabPanel>

      <TabPanel idPrefix="settings-search" tabId="host" active={subTab === "host"} className="settings-stack">
        <HostServiceTab
          locked={locked}
          snapshot={remoteSnapshot}
          onSnapshotChange={onRemoteSnapshotChange}
        />
      </TabPanel>
    </div>
  )
}

function LocalModelTab({
  locked,
  isWindows,
  status,
  onStatusChange,
}: {
  locked: boolean
  isWindows: boolean
  status: ModelStatus | null
  onStatusChange: (next: ModelStatus) => void
}) {
  const inApp = !locked
  const [busy, setBusy] = useState<"install" | "uninstall" | null>(null)
  const [progress, setProgress] = useState<ModelDownloadProgress | null>(null)
  const [mirrorOpen, setMirrorOpen] = useState(false)
  const [customURL, setCustomURL] = useState("")
  const [skipVerify, setSkipVerify] = useState(false)
  const [error, setError] = useState("")
  const errorId = useId()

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
      onStatusChange(next)
      setProgress(null)
    } catch (reason) {
      if (!(reason instanceof BridgeCallError && reason.category === "cancelled")) {
        setError(presentError(reason))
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
      onStatusChange(next)
    } catch (reason) {
      setError(presentError(reason))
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

  const stateLabel =
    !inApp || status
      ? view.installed
        ? view.isManagedInstall
          ? t("modelInstalledManaged")
          : t("modelInstalledExternal")
        : t("modelNotInstalled")
      : t("loadingStatus")

  return (
    <>
      <SettingsGroup title={t("modelSectionTitle")}>
        <div className="s-card">
          <div className="s-card-head">
            <div className="s-card-head-left">
              <StatusPill tone={view.installed ? "ok" : "neutral"}>{stateLabel}</StatusPill>
            </div>
            <StatusPill tone={view.neuralEngineAvailable ? "accent" : "warn"} dot={false}>
              <CpuIcon size={12} />
              <span>
                {view.acceleratorLabel
                  ? view.acceleratorLabel
                  : isWindows
                    ? t("onnxRuntimeLabel")
                    : `${t("neuralEngineLabel")} · ${view.neuralEngineAvailable ? t("available") : t("unavailable")}`}
              </span>
            </StatusPill>
          </div>

          <div className="s-card-body">
            <p className="settings-copy">{isWindows ? t("modelIntroOnnx") : t("modelIntro")}</p>
            {busy === "install" && progress ? (
              <div className="s-progress-wrap" role="status">
                <div className="s-progress-track">
                  <div className="s-progress-fill" style={{ width: `${Math.round(ratio * 100)}%` }} />
                </div>
                <p className="s-row-desc s-mt-0">
                  {modelProgressText(progress)}
                </p>
              </div>
            ) : null}
          </div>

          <dl className="s-facts s-hairline-top">
            <FactRow label={t("modelLabel")} value={view.embedderID} mono />
            <FactRow
              label={t("directoryLabel")}
              value={view.path}
              mono
              action={<CopyIconButton value={view.path} onError={setError} />}
            />
            <FactRow
              label={view.installed ? t("diskUsedLabel") : t("packageSizeLabel")}
              value={formatMiB(view.installed ? view.diskBytes : view.expectedDownloadBytes)}
              mono
            />
          </dl>

          <div className="s-card-foot">
            {busy === "install" ? (
              <div className="s-row-control">
                <button type="button" className="tool-btn" onClick={() => void cancelInstall()}>
                  {t("cancelDownload")}
                </button>
              </div>
            ) : view.installed && !view.isManagedInstall && !mirrorOpen ? (
              <span className="s-inline-note">{t("modelExternalInstallNote")}</span>
            ) : (
              <div className="s-row-control">
                <button
                  type="button"
                  className={!view.installed || (mirrorOpen && customURL.trim() !== "") ? "settings-primary" : "tool-btn"}
                  onClick={() => void install()}
                  disabled={locked || busy !== null}
                >
                  {view.installed ? t("redownloadInstall") : t("downloadAndInstall")}
                </button>
                {view.isManagedInstall ? (
                  <button
                    type="button"
                    className="tool-btn settings-danger"
                    onClick={() => void uninstall()}
                    disabled={locked || busy !== null}
                  >
                    {busy === "uninstall" ? t("uninstalling") : t("uninstallModel")}
                  </button>
                ) : null}
              </div>
            )}
          </div>
        </div>

        {error ? <InlineBanner id={errorId} tone="error">{error}</InlineBanner> : null}
      </SettingsGroup>

      <Disclosure summary={t("modelMirrorSummary")} open={mirrorOpen} onToggle={setMirrorOpen}>
        <FormField
          label={isWindows ? t("mirrorInputLabelOnnx") : t("mirrorInputLabel")}
          invalid={Boolean(error)}
          describedBy={error ? errorId : undefined}
        >
          {(controlProps) => (
            <input
              {...controlProps}
              type="text"
              className="s-input mono"
              value={customURL}
              placeholder={view.downloadURL}
              spellcheck={false}
              onInput={(e) => setCustomURL((e.currentTarget as HTMLInputElement).value)}
              disabled={busy !== null}
            />
          )}
        </FormField>
        <div className="s-mt-md">
          <label className="s-check">
            <input
              type="checkbox"
              checked={skipVerify}
              onChange={(e) => setSkipVerify((e.target as HTMLInputElement).checked)}
              disabled={busy !== null}
            />
            <span>{t("skipShaVerify")}</span>
          </label>
        </div>
      </Disclosure>

      {isWindows && view.installed ? <LocalVectorIndexGroup locked={locked} /> : null}
    </>
  )
}

function LocalVectorIndexGroup({ locked }: { locked: boolean }) {
  const inApp = !locked
  const [indexStatus, setIndexStatus] = useState<SearchIndexStatus | null>(null)
  const [progress, setProgress] = useState<SearchIndexProgress | null>(null)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState("")
  const errorId = useId()

  async function refreshStatus() {
    if (!inApp) return
    try {
      const next = (await callBridge("search.indexStatus", {}, 10_000)) as SearchIndexStatus
      setIndexStatus(next)
    } catch {
      // Ignore transient status fetch failure.
    }
  }

  useEffect(() => {
    void refreshStatus()
    setSearchIndexProgressListener((payload) => {
      if (!payload || typeof payload !== "object") return
      const row = payload as Partial<SearchIndexProgress>
      const state = typeof row.state === "string" ? row.state : "indexing"
      setProgress({
        state,
        indexed: typeof row.indexed === "number" ? row.indexed : 0,
        skipped: typeof row.skipped === "number" ? row.skipped : 0,
        failed: typeof row.failed === "number" ? row.failed : 0,
        total: typeof row.total === "number" ? row.total : 0,
        currentTitle: typeof row.currentTitle === "string" ? row.currentTitle : null,
        message: typeof row.message === "string" ? row.message : null,
      })
      if (state === "done" || state === "cancelled" || state === "error") {
        setBusy(false)
        void refreshStatus()
      } else if (state === "indexing") {
        setBusy(true)
      }
    })
    return () => setSearchIndexProgressListener(() => undefined)
  }, [inApp])

  async function runIndex(rebuild: boolean) {
    if (!inApp || busy) return
    setBusy(true)
    setError("")
    setProgress({ state: "indexing", indexed: 0, skipped: 0, failed: 0, total: indexStatus?.totalLocalPdfs ?? 0 })
    try {
      const reply = (await callBridge("search.reindex", { rebuild }, 0)) as { stats?: SearchIndexStatus }
      if (reply?.stats) setIndexStatus(reply.stats)
      else await refreshStatus()
      setProgress(null)
    } catch (reason) {
      setError(presentError(reason))
      setProgress(null)
    } finally {
      setBusy(false)
    }
  }

  async function cancelIndex() {
    if (!inApp || !busy) return
    try {
      await callBridge("search.cancelIndex", {}, 10_000)
    } catch {
      // Ignore cancel errors if indexing just finished.
    }
  }

  const doneCount = progress ? progress.indexed + progress.skipped + progress.failed : 0
  const ratio =
    progress && progress.total > 0 ? Math.max(0, Math.min(1, doneCount / progress.total)) : 0

  return (
    <SettingsGroup title={t("vectorIndexTitle")}>
      <div className="s-card">
        <div className="s-card-body">
          <p className="settings-copy">
            {indexStatus
              ? indexStatus.totalLocalPdfs > 0
                ? t(
                    "vectorIndexSummary",
                    indexStatus.indexedAttachments,
                    indexStatus.totalLocalPdfs,
                    indexStatus.totalChunks,
                  )
                : t("vectorIndexEmpty")
              : t("loadingStatus")}
          </p>
          {busy && progress && progress.state === "indexing" ? (
            <div className="s-progress-wrap" role="status">
              <div className="s-progress-track">
                <div className="s-progress-fill" style={{ width: `${Math.round(ratio * 100)}%` }} />
              </div>
              <p className="s-row-desc s-mt-0">
                {t("vectorIndexIndexing", doneCount, progress.total, progress.currentTitle ?? "…")}
              </p>
            </div>
          ) : null}
        </div>

        {indexStatus ? (
          <dl className="s-facts s-hairline-top">
            <FactRow
              label={t("vectorIndexPapersLabel")}
              value={`${indexStatus.indexedAttachments} / ${indexStatus.totalLocalPdfs}`}
              mono
            />
            <FactRow
              label={t("vectorIndexChunksLabel")}
              value={String(indexStatus.totalChunks)}
              mono
            />
          </dl>
        ) : null}

        <div className="s-card-foot">
          {busy ? (
            <div className="s-row-control">
              <button type="button" className="tool-btn" onClick={() => void cancelIndex()}>
                {t("vectorIndexCancel")}
              </button>
            </div>
          ) : (
            <div className="s-row-control">
              <button
                type="button"
                className="settings-primary"
                aria-describedby={error ? errorId : undefined}
                onClick={() => void runIndex(false)}
                disabled={locked || (indexStatus?.totalLocalPdfs ?? 0) === 0}
              >
                {t("vectorIndexBuild")}
              </button>
              <button
                type="button"
                className="tool-btn"
                aria-describedby={error ? errorId : undefined}
                onClick={() => void runIndex(true)}
                disabled={locked || (indexStatus?.totalLocalPdfs ?? 0) === 0}
              >
                {t("vectorIndexRebuild")}
              </button>
            </div>
          )}
        </div>
      </div>

      {error ? <InlineBanner id={errorId} tone="error">{error}</InlineBanner> : null}
    </SettingsGroup>
  )
}

function RemoteClientTab({
  locked,
  snapshot,
  onSnapshotChange,
}: {
  locked: boolean
  snapshot: RemoteSearchSettingsSnapshot | null
  onSnapshotChange: (next: RemoteSearchSettingsSnapshot) => void
}) {
  const inApp = !locked
  const client = (snapshot ?? previewRemoteSnapshot).client

  const [policy, setPolicy] = useState<"off" | "remote">(client.policy === "remote" ? "remote" : "off")
  const [url, setUrl] = useState(client.url ?? "")
  const [tokenInput, setTokenInput] = useState("")
  const [clearToken, setClearToken] = useState(false)
  const [revealToken, setRevealToken] = useState(false)
  const [timeoutSec, setTimeoutSec] = useState(String(client.timeoutSeconds ?? 3))
  const [busy, setBusy] = useState<"save" | "test" | null>(null)
  const [error, setError] = useState("")
  const [testResult, setTestResult] = useState<RemoteSearchTestResult | null>(null)
  const [savedNotice, setSavedNotice] = useState(false)
  const savedTimerRef = useRef<number | null>(null)
  const errorId = useId()
  const testErrorId = useId()

  useEffect(() => {
    return () => {
      if (savedTimerRef.current !== null) window.clearTimeout(savedTimerRef.current)
    }
  }, [])

  useEffect(() => {
    if (!snapshot) return
    setPolicy(snapshot.client.policy === "remote" ? "remote" : "off")
    setUrl(snapshot.client.url ?? "")
    setTimeoutSec(String(snapshot.client.timeoutSeconds ?? 3))
  }, [snapshot?.client.policy, snapshot?.client.url, snapshot?.client.timeoutSeconds])

  const savedPolicy = client.policy === "remote" ? "remote" : "off"
  const savedUrl = (client.url ?? "").trim()
  const savedTimeout = Number(client.timeoutSeconds ?? 3)
  const parsedTimeout = Number(timeoutSec)

  const dirty =
    policy !== savedPolicy ||
    url.trim() !== savedUrl ||
    (Number.isFinite(parsedTimeout) ? parsedTimeout : 3) !== savedTimeout ||
    tokenInput.trim() !== "" ||
    clearToken

  function discard() {
    setPolicy(savedPolicy)
    setUrl(client.url ?? "")
    setTimeoutSec(String(client.timeoutSeconds ?? 3))
    setTokenInput("")
    setClearToken(false)
    setError("")
    setTestResult(null)
  }

  async function saveClient() {
    if (!inApp || busy || !dirty) return
    setBusy("save")
    setError("")
    setTestResult(null)
    try {
      const params: Record<string, unknown> = {
        policy,
        url: url.trim(),
        timeoutSeconds: Number(timeoutSec) || 3,
      }
      if (clearToken) params.clearToken = true
      else if (tokenInput.trim()) params.token = tokenInput.trim()

      const next = (await callBridge("remoteSearch.saveClient", params, 10_000)) as RemoteSearchSettingsSnapshot
      onSnapshotChange(next)
      setTokenInput("")
      setClearToken(false)
      setRevealToken(false)
      setSavedNotice(true)
      if (savedTimerRef.current !== null) window.clearTimeout(savedTimerRef.current)
      savedTimerRef.current = window.setTimeout(() => setSavedNotice(false), 2500)
    } catch (reason) {
      setError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  async function testConnection() {
    if (!inApp || busy) return
    setBusy("test")
    setError("")
    setTestResult(null)
    try {
      const params: Record<string, unknown> = {
        policy,
        url: url.trim(),
        timeoutSeconds: Number(timeoutSec) || 3,
      }
      if (!clearToken && tokenInput.trim()) params.token = tokenInput.trim()
      const result = (await callBridge("remoteSearch.testClient", params, 15_000)) as RemoteSearchTestResult
      setTestResult(result)
    } catch (reason) {
      setError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  const showConfigFields = policy === "remote" || Boolean(savedUrl) || dirty
  const hasTestError = Boolean(testResult && !testResult.ok)
  const hasRemoteError = Boolean(error || hasTestError)
  const remoteErrorDescribedBy = composeDescribedBy(
    hasTestError ? testErrorId : null,
    error ? errorId : null,
  )

  return (
    <>
      <SettingsGroup title={t("remoteClientHeading")}>
        <div className="s-card">
          <SettingRow title={t("remoteEnableToggleTitle")} description={t("remoteEnableToggleDesc")}>
            <ToggleSwitch
              checked={policy === "remote"}
              disabled={locked || busy !== null}
              label={t("remoteEnableToggleTitle")}
              onChange={(checked) => {
                setSavedNotice(false)
                setPolicy(checked ? "remote" : "off")
              }}
            />
          </SettingRow>

          {showConfigFields ? (
            <div className="s-card-body s-hairline-top">
              <FormField
                label={t("remoteUrlLabel")}
                hint={t("remoteHostUrlHint")}
                invalid={hasRemoteError}
                describedBy={remoteErrorDescribedBy}
              >
                {(controlProps) => (
                  <input
                    {...controlProps}
                    type="text"
                    className="s-input mono"
                    value={url}
                    placeholder="http://10.1.1.5:7420"
                    spellcheck={false}
                    disabled={locked || busy !== null}
                    onInput={(e) => {
                      setSavedNotice(false)
                      setUrl((e.currentTarget as HTMLInputElement).value)
                    }}
                  />
                )}
              </FormField>

              <div className="s-form-grid-token s-mt-lg">
                <FormField
                  id="remote-search-token"
                  label={t("remoteTokenLabel")}
                  invalid={hasRemoteError}
                  describedBy={remoteErrorDescribedBy}
                >
                  {(controlProps) => (
                    <div className="s-input-row">
                      <input
                        {...controlProps}
                        type={revealToken ? "text" : "password"}
                        className="s-input mono"
                        value={tokenInput}
                        autoComplete="off"
                        spellcheck={false}
                        placeholder={
                          clearToken
                            ? t("remoteTokenWillClear")
                            : client.tokenConfigured && client.maskedToken
                              ? t("remoteTokenConfiguredPlaceholder", client.maskedToken)
                              : t("remoteTokenPlaceholder")
                        }
                        disabled={locked || busy !== null || clearToken}
                        onInput={(e) => {
                          setSavedNotice(false)
                          setClearToken(false)
                          setTokenInput((e.currentTarget as HTMLInputElement).value)
                        }}
                      />
                      <button
                        type="button"
                        className="icon-btn"
                        aria-label={revealToken ? t("hide") : t("show")}
                        title={revealToken ? t("hide") : t("show")}
                        disabled={locked || clearToken}
                        onClick={() => setRevealToken((prev) => !prev)}
                      >
                        {revealToken ? <EyeSlashIcon size={14} /> : <EyeIcon size={14} />}
                      </button>
                      {client.tokenConfigured && !clearToken ? (
                        <button
                          type="button"
                          className="tool-btn"
                          disabled={locked || busy !== null}
                          onClick={() => {
                            setTokenInput("")
                            setClearToken(true)
                          }}
                        >
                          {t("remoteClearToken")}
                        </button>
                      ) : null}
                    </div>
                  )}
                </FormField>

                <FormField
                  label={t("remoteTimeoutLabel")}
                  invalid={hasRemoteError}
                  describedBy={remoteErrorDescribedBy}
                >
                  {(controlProps) => (
                    <div className="s-input-unit-wrap">
                      <input
                        {...controlProps}
                        type="number"
                        min="0.5"
                        max="60"
                        step="0.5"
                        className="s-input mono"
                        value={timeoutSec}
                        disabled={locked || busy !== null}
                        onInput={(e) => {
                          setSavedNotice(false)
                          setTimeoutSec((e.currentTarget as HTMLInputElement).value)
                        }}
                      />
                      <span className="s-input-unit">s</span>
                    </div>
                  )}
                </FormField>
              </div>
            </div>
          ) : null}
        </div>

        {!showConfigFields ? <InlineBanner tone="info">{t("remoteDisabledNote")}</InlineBanner> : null}

        {testResult ? (
          <InlineBanner id={testResult.ok ? undefined : testErrorId} tone={testResult.ok ? "ok" : "error"}>
            {testResult.message} ({testResult.latencyMs} ms)
          </InlineBanner>
        ) : null}

        {error ? <InlineBanner id={errorId} tone="error">{error}</InlineBanner> : null}
      </SettingsGroup>

      {showConfigFields ? (
        <div className="s-savebar">
          <div className="s-savebar-actions">
            <button
              type="button"
              className="tool-btn"
              disabled={locked || busy !== null || !url.trim()}
              onClick={() => void testConnection()}
            >
              {busy === "test" ? t("remoteTesting") : t("remoteTestConn")}
            </button>
            <span role="status" className={`s-savebar-status ${dirty ? "dirty" : savedNotice ? "saved" : ""}`}>
              {dirty ? t("unsavedChanges") : savedNotice ? t("configSynced") : ""}
            </span>
          </div>

          <div className="s-savebar-actions">
            {dirty ? (
              <button type="button" className="tool-btn" disabled={locked || busy !== null} onClick={discard}>
                {t("discardChanges")}
              </button>
            ) : null}
            <button
              type="button"
              className={dirty ? "settings-primary" : "tool-btn"}
              disabled={locked || busy !== null || !dirty}
              onClick={() => void saveClient()}
            >
              {busy === "save" ? t("saving") : t("saveChangesBtn")}
            </button>
          </div>
        </div>
      ) : null}
    </>
  )
}

function HostServiceTab({
  locked,
  snapshot,
  onSnapshotChange,
}: {
  locked: boolean
  snapshot: RemoteSearchSettingsSnapshot | null
  onSnapshotChange: (next: RemoteSearchSettingsSnapshot) => void
}) {
  const inApp = !locked
  const host = (snapshot ?? previewRemoteSnapshot).host

  const [hostAddr, setHostAddr] = useState(host.host || "0.0.0.0")
  const [hostPort, setHostPort] = useState(String(host.port || 7420))
  const [idleSec, setIdleSec] = useState(String(host.idleTimeoutSeconds || 600))
  const [busy, setBusy] = useState<"enable" | "disable" | "copy" | "rotate" | "refresh" | null>(null)
  const [error, setError] = useState("")
  const [tokenNotice, setTokenNotice] = useState("")
  const [copiedToken, setCopiedToken] = useState(false)
  const [confirmRotate, setConfirmRotate] = useState(false)
  const copyTimerRef = useRef<number | null>(null)
  const errorId = useId()

  useEffect(() => {
    return () => {
      if (copyTimerRef.current !== null) window.clearTimeout(copyTimerRef.current)
    }
  }, [])

  useEffect(() => {
    if (!snapshot) return
    setHostAddr(snapshot.host.host || "0.0.0.0")
    setHostPort(String(snapshot.host.port || 7420))
    setIdleSec(String(snapshot.host.idleTimeoutSeconds || 600))
  }, [snapshot?.host.host, snapshot?.host.port, snapshot?.host.idleTimeoutSeconds])

  async function refresh() {
    if (!inApp || busy) return
    setBusy("refresh")
    setError("")
    try {
      const next = (await callBridge("remoteSearch.status", {}, 10_000)) as RemoteSearchSettingsSnapshot
      onSnapshotChange(next)
    } catch (reason) {
      setError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  async function enableHost() {
    if (!inApp || busy) return
    setBusy("enable")
    setError("")
    setTokenNotice("")
    try {
      const next = (await callBridge(
        "remoteSearch.enableHost",
        {
          host: hostAddr.trim() || "0.0.0.0",
          port: Number(hostPort) || 7420,
          idleTimeoutSeconds: Number(idleSec) || 600,
        },
        15_000,
      )) as RemoteSearchSettingsSnapshot
      onSnapshotChange(next)
    } catch (reason) {
      setError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  async function disableHost() {
    if (!inApp || busy) return
    setBusy("disable")
    setError("")
    setTokenNotice("")
    try {
      const next = (await callBridge("remoteSearch.disableHost", {}, 15_000)) as RemoteSearchSettingsSnapshot
      onSnapshotChange(next)
    } catch (reason) {
      setError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  async function copyToken() {
    if (!inApp || busy) return
    setBusy("copy")
    setError("")
    setTokenNotice("")
    try {
      const reply = (await callBridge("remoteSearch.copyToken", {}, 10_000)) as RemoteSearchTokenReply
      await navigator.clipboard.writeText(reply.token)
      setCopiedToken(true)
      setTokenNotice(t("remoteTokenCopied"))
      if (copyTimerRef.current !== null) window.clearTimeout(copyTimerRef.current)
      copyTimerRef.current = window.setTimeout(() => setCopiedToken(false), 2000)
      const next = (await callBridge("remoteSearch.status", {}, 10_000)) as RemoteSearchSettingsSnapshot
      onSnapshotChange(next)
    } catch (reason) {
      setError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  async function rotateToken() {
    if (!inApp || busy) return
    setBusy("rotate")
    setError("")
    setTokenNotice("")
    try {
      const reply = (await callBridge("remoteSearch.rotateToken", {}, 15_000)) as RemoteSearchTokenReply
      if (reply.status) onSnapshotChange(reply.status)
      await navigator.clipboard.writeText(reply.token)
      setConfirmRotate(false)
      setTokenNotice(t("remoteTokenRotated"))
    } catch (reason) {
      setError(presentError(reason))
    } finally {
      setBusy(null)
    }
  }

  const stateTone = host.running ? "ok" : host.installed ? "warn" : "neutral"
  const stateText =
    inApp && !snapshot
      ? t("loadingStatus")
      : host.running
        ? t("remoteHostRunning", host.health?.model_loaded ? t("remoteHostModelWarm") : t("remoteHostModelIdle"))
        : host.installed
          ? t("remoteHostStopped")
          : t("remoteHostNotInstalled")

  return (
    <>
      <SettingsGroup title={t("remoteHostHeading")}>
        <div className="s-card">
          <div className="s-card-head">
            <div className="s-card-head-left">
              <StatusPill tone={stateTone}>{stateText}</StatusPill>
            </div>
            <button type="button" className="tool-btn" disabled={locked || busy !== null} onClick={() => void refresh()}>
              <SyncIcon size={13} />
              {t("remoteRefreshStatus")}
            </button>
          </div>

          <div className="s-card-body">
            <p className="settings-copy">{t("remoteHostIntro")}</p>
          </div>

          {host.installed ? (
            <dl className="s-facts s-hairline-top">
              <FactRow
                label="LaunchAgent"
                value={host.plistPath}
                mono
                action={<CopyIconButton value={host.plistPath} onError={setError} />}
              />
            </dl>
          ) : null}
        </div>
      </SettingsGroup>

      <SettingsGroup title={t("remoteHostConfigTitle")}>
        <div className="s-card s-card-pad">
          <div className="s-form-grid-3">
            <FormField
              label={t("remoteListenHostLabel")}
              invalid={Boolean(error)}
              describedBy={error ? errorId : undefined}
            >
              {(controlProps) => (
                <input
                  {...controlProps}
                  type="text"
                  className="s-input mono"
                  value={hostAddr}
                  placeholder="0.0.0.0"
                  spellcheck={false}
                  disabled={locked || busy !== null}
                  onInput={(e) => setHostAddr((e.currentTarget as HTMLInputElement).value)}
                />
              )}
            </FormField>
            <FormField
              label={t("remotePortLabel")}
              invalid={Boolean(error)}
              describedBy={error ? errorId : undefined}
            >
              {(controlProps) => (
                <input
                  {...controlProps}
                  type="number"
                  min="1"
                  max="65535"
                  className="s-input mono"
                  value={hostPort}
                  disabled={locked || busy !== null}
                  onInput={(e) => setHostPort((e.currentTarget as HTMLInputElement).value)}
                />
              )}
            </FormField>
            <FormField
              label={t("remoteIdleTimeoutLabel")}
              invalid={Boolean(error)}
              describedBy={error ? errorId : undefined}
            >
              {(controlProps) => (
                <div className="s-input-unit-wrap">
                  <input
                    {...controlProps}
                    type="number"
                    min="10"
                    max="86400"
                    step="60"
                    className="s-input mono"
                    value={idleSec}
                    disabled={locked || busy !== null}
                    onInput={(e) => setIdleSec((e.currentTarget as HTMLInputElement).value)}
                  />
                  <span className="s-input-unit">s</span>
                </div>
              )}
            </FormField>
          </div>

          <div className="settings-actions">
            <button
              type="button"
              className="settings-primary"
              disabled={locked || busy !== null}
              onClick={() => void enableHost()}
            >
              {busy === "enable"
                ? t("remoteEnablingHost")
                : host.installed
                  ? t("remoteUpdateRestartHost")
                  : t("remoteEnableHost")}
            </button>
            {host.installed ? (
              <button
                type="button"
                className="tool-btn settings-danger"
                disabled={locked || busy !== null}
                onClick={() => void disableHost()}
              >
                {busy === "disable" ? t("remoteDisablingHost") : t("remoteDisableHost")}
              </button>
            ) : null}
          </div>
        </div>
      </SettingsGroup>

      <SettingsGroup title={t("remoteHostCredentialsTitle")}>
        <div className="s-card">
          <dl className="s-facts">
            <FactRow
              label={t("remoteTokenLabel")}
              value={host.tokenConfigured ? (host.maskedToken ?? "••••") : "—"}
              mono
              muted={!host.tokenConfigured}
              action={
                <div className="s-row-control">
                  <button
                    type="button"
                    className="tool-btn"
                    disabled={locked || busy !== null}
                    onClick={() => void copyToken()}
                  >
                    {copiedToken ? <CheckIcon size={13} /> : <CopyIcon size={13} />}
                    {copiedToken ? t("copied") : t("remoteCopyToken")}
                  </button>
                  <button
                    type="button"
                    className="tool-btn"
                    disabled={locked || busy !== null}
                    onClick={() => setConfirmRotate(true)}
                  >
                    {busy === "rotate" ? t("remoteRotatingToken") : t("remoteRotateToken")}
                  </button>
                </div>
              }
            />
          </dl>

          {confirmRotate ? (
            <div className="s-card-body s-hairline-top">
              <ConfirmBox
                message={t("remoteRotateConfirm")}
                confirmLabel={t("remoteRotateConfirmBtn")}
                busyLabel={t("remoteRotatingToken")}
                busy={busy === "rotate"}
                danger
                disabled={locked || busy !== null}
                onCancel={() => setConfirmRotate(false)}
                onConfirm={() => void rotateToken()}
              />
            </div>
          ) : null}
        </div>

        {tokenNotice ? <InlineBanner tone="ok">{tokenNotice}</InlineBanner> : null}
        {error ? <InlineBanner id={errorId} tone="error">{error}</InlineBanner> : null}
      </SettingsGroup>
    </>
  )
}
