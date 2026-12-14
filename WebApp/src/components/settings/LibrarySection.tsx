import { useEffect, useState } from "preact/hooks"
import { bridgeAvailable, callBridge } from "../../bridge"
import { t } from "../../i18n"
import type {
  BlobSettings,
  LinkedAttachmentBacklog,
  LinkedAttachmentImportReport,
  VaultStatus,
} from "../../types"
import { ChevronRightIcon, FolderIcon } from "../Icons"
import { explainMissing } from "../missingFiles"
import {
  CopyField,
  FactRow,
  InlineBanner,
  presentError,
  SettingRow,
  SettingsGroup,
  StatusPill,
  type PillTone,
} from "./SettingsPrimitives"

export type SettingsNavigateSection = "general" | "library" | "zotero" | "storage" | "search" | "cli" | "about"

function formatStorageSummary(blob: BlobSettings, vault: VaultStatus): { title: string; detail?: string } {
  const rawBackend = blob.activeBlobBackend || vault.activeBlobBackend || "none"
  const rawPolicy = blob.cachePolicy || vault.cachePolicy || "full"
  const policy = rawPolicy === "onDemand" ? "on_demand" : rawPolicy

  if (rawBackend === "none" || !rawBackend) {
    return { title: t("vaultLocalOnlySummary") }
  }

  const backendTitle =
    rawBackend === "gdrive"
      ? "Google Drive"
      : rawBackend === "local"
        ? blob.localBlobPath?.trim()
          ? `${t("storageLocalDir")} · ${blob.localBlobPath.trim()}`
          : t("storageLocalDir")
        : rawBackend

  const cacheText =
    policy === "on_demand"
      ? typeof blob.maxCacheGB === "number" && blob.maxCacheGB > 0
        ? t("vaultCacheOnDemandMax", blob.maxCacheGB)
        : t("cacheOnDemand")
      : t("cacheFull")

  return {
    title: backendTitle,
    detail: `${t("cachePolicy")}: ${cacheText}`,
  }
}

export function LibrarySection({
  locked,
  busy,
  vault,
  blob,
  error,
  onChoose,
  onNavigate,
}: {
  locked: boolean
  busy: string | null
  vault: VaultStatus
  blob: BlobSettings
  error: string
  onChoose: () => void
  onNavigate: (section: SettingsNavigateSection) => void
}) {
  const vaultReady = Boolean(vault.path && vault.exists && vault.isVault)

  let pillTone: PillTone = "neutral"
  let pillText = t("vaultStatusNotChosen")
  if (vault.path) {
    if (!vault.exists) {
      pillTone = "warn"
      pillText = t("vaultStatusMissing")
    } else if (!vault.isVault) {
      pillTone = "warn"
      pillText = t("vaultStatusInvalid")
    } else {
      pillTone = "ok"
      pillText = t("vaultStatusReady")
    }
  }

  const storageSummary = formatStorageSummary(blob, vault)

  return (
    <div className="settings-stack">
      <SettingsGroup title={t("vaultLocationTitle")}>
        <div className="s-card">
          <div className="s-card-head">
            <div className="s-card-head-left">
              <StatusPill tone={pillTone}>{pillText}</StatusPill>
            </div>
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

          {vault.path ? (
            <div className="s-card-body" style={{ paddingBottom: "10px" }}>
              <CopyField value={vault.path} />
            </div>
          ) : null}

          <dl className="s-facts" style={vault.path ? { borderTop: "0.5px solid var(--hairline)" } : undefined}>
            <FactRow
              label={t("folderLabel")}
              value={vault.path ? (vault.exists ? t("folderExists") : t("folderMissing")) : "—"}
              muted={!vault.path}
            />
            <FactRow
              label={t("library")}
              value={vault.path ? (vault.isVault ? t("isQuilloreVault") : t("notQuilloreVault")) : "—"}
              muted={!vault.path}
            />
          </dl>

          <div className="s-card-foot">
            <span className="s-inline-note">{vault.path ? t("vaultPathStoredNote") : t("vaultNotChosenNote")}</span>
          </div>
        </div>
        {error ? <InlineBanner tone="error">{error}</InlineBanner> : null}
      </SettingsGroup>

      <SettingsGroup title={t("vaultStorageOverview")}>
        <div className="s-card">
          <SettingRow
            title={storageSummary.title}
            description={storageSummary.detail ?? t("vaultStorageOverviewDesc")}
          >
            <button type="button" className="tool-btn" onClick={() => onNavigate("storage")}>
              <span>{t("configureStorageLink")}</span>
              <ChevronRightIcon size={13} />
            </button>
          </SettingRow>
        </div>
      </SettingsGroup>

      {vault.isVault ? <LinkedPDFCard key={vault.path ?? ""} locked={locked} /> : null}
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
    let cancelled = false
    void callBridge("onboarding.linkedBacklog", {})
      .then((value) => {
        if (!cancelled) setBacklog(value as LinkedAttachmentBacklog)
      })
      .catch(() => {
        if (!cancelled) setBacklog(null)
      })
    return () => {
      cancelled = true
    }
  }, [])

  async function pick() {
    if (busy || locked) return
    setBusy(true)
    setError("")
    try {
      const report = (await callBridge(
        "onboarding.importLinked",
        { pick: true, start: backlog?.suggestedFolder ?? undefined },
        0,
      )) as LinkedAttachmentImportReport
      if (report.cancelled) return
      setResult(report)
      setBacklog((await callBridge("onboarding.linkedBacklog", {})) as LinkedAttachmentBacklog)
    } catch (reason) {
      setError(presentError(reason))
    } finally {
      setBusy(false)
    }
  }

  if (!backlog || (backlog.missing === 0 && !result)) return null

  return (
    <SettingsGroup title={t("missingPdfsTitle")}>
      <div className="s-card">
        <div className="s-card-head">
          <div className="s-card-head-left">
            <StatusPill tone={backlog.missing > 0 ? "warn" : "ok"}>
              {backlog.missing > 0 ? t("missingPdfsCountTitle", backlog.missing) : t("missingPdfsResolved")}
            </StatusPill>
          </div>
          {backlog.missing > 0 ? (
            <button type="button" className="settings-primary" onClick={() => void pick()} disabled={locked || busy}>
              <FolderIcon size={13} />
              {busy ? t("copying") : t("chooseFolderDots")}
            </button>
          ) : null}
        </div>
        <div className="s-card-body">
          <p className="settings-copy">{backlog.missing > 0 ? explainMissing(backlog) : t("missingPdfsResolved")}</p>
          {result ? (
            <div style={{ marginTop: "10px" }}>
              <InlineBanner tone="ok">
                {t("copiedLinkedSummary", result.copied)}
                {result.remaining > 0 ? t("copiedLinkedRemaining", result.remaining) : ""}
                {t("sentenceEnd")}
              </InlineBanner>
            </div>
          ) : null}
          {error ? (
            <div style={{ marginTop: "10px" }}>
              <InlineBanner tone="error">{error}</InlineBanner>
            </div>
          ) : null}
        </div>
        {backlog.missing > 0 && backlog.suggestedFolder ? (
          <dl className="s-facts" style={{ borderTop: "0.5px solid var(--hairline)" }}>
            <FactRow label={t("originalLocation")} value={backlog.suggestedFolder} mono />
          </dl>
        ) : null}
      </div>
    </SettingsGroup>
  )
}
