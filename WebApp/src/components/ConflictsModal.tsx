import { useEffect, useState } from "preact/hooks"
import { bridgeAvailable, callBridge } from "../bridge"
import { showEditToast } from "../edit-state"
import { t } from "../i18n"
import { refreshLibrary } from "../load-library"
import { conflictsModalOpen } from "../state"
import { AlertIcon, CloseIcon } from "./Icons"

type SyncConflictEntry = {
  id: string
  kind: "outbox" | "note" | string
  entityKey: string
  itemKey: string
  title: string
  localSummary: string
  remoteSummary: string
  localContent: string
  remoteContent: string
  updatedAt: number
}

export function ConflictsModal() {
  if (!conflictsModalOpen.value) return null

  const [loading, setLoading] = useState(true)
  const [conflicts, setConflicts] = useState<SyncConflictEntry[]>([])
  const [selectedId, setSelectedId] = useState<string | null>(null)
  const [mergedDraft, setMergedDraft] = useState("")
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState("")

  async function loadList() {
    if (!bridgeAvailable()) {
      setConflicts([])
      setLoading(false)
      return
    }
    setLoading(true)
    setError("")
    try {
      const res = (await callBridge("sync.listConflicts")) as { conflicts?: SyncConflictEntry[] }
      const list = Array.isArray(res?.conflicts) ? res.conflicts : []
      setConflicts(list)
      if (list.length > 0) {
        const nextSelected = list.find((c) => c.id === selectedId) ?? list[0]
        setSelectedId(nextSelected.id)
        setMergedDraft(nextSelected.localContent)
      } else {
        setSelectedId(null)
        setMergedDraft("")
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : t("operationFailed"))
    } finally {
      setLoading(false)
    }
  }

  useEffect(() => {
    void loadList()
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault()
        conflictsModalOpen.value = false
      }
    }
    window.addEventListener("keydown", onKey)
    return () => window.removeEventListener("keydown", onKey)
  }, [])

  const active = conflicts.find((c) => c.id === selectedId) ?? conflicts[0] ?? null

  useEffect(() => {
    if (active) setMergedDraft(active.localContent)
  }, [active?.id])

  async function resolve(strategy: "keepLocal" | "keepRemote" | "merged") {
    if (!active || busy || !bridgeAvailable()) return
    setBusy(true)
    setError("")
    try {
      await callBridge(
        "sync.resolveConflict",
        {
          id: active.id,
          strategy,
          mergedContent: strategy === "merged" ? mergedDraft : undefined,
        },
        20000,
      )
      await refreshLibrary()
      await loadList()
      showEditToast(t("saved"))
    } catch (err) {
      setError(err instanceof Error ? err.message : t("operationFailed"))
    } finally {
      setBusy(false)
    }
  }

  return (
    <div
      className="modal-backdrop"
      onMouseDown={(e) => {
        if (e.target === e.currentTarget) conflictsModalOpen.value = false
      }}
    >
      <div className="modal-panel conflicts-modal" role="dialog" aria-modal="true" aria-label={t("syncConflicts")}>
        <header className="modal-head">
          <div className="conflicts-title-row">
            <AlertIcon size={15} />
            <h2>{t("syncConflicts")}</h2>
          </div>
          <button
            type="button"
            className="icon-btn"
            aria-label={t("close")}
            onClick={() => (conflictsModalOpen.value = false)}
          >
            <CloseIcon size={14} />
          </button>
        </header>

        <div className="conflicts-body">
          {loading ? (
            <p className="conflicts-empty">{t("loadingSettings")}</p>
          ) : conflicts.length === 0 ? (
            <p className="conflicts-empty">{t("syncedJustNow")}</p>
          ) : (
            <div className="conflicts-split">
              <aside className="conflicts-list">
                {conflicts.map((entry) => (
                  <button
                    key={entry.id}
                    type="button"
                    className={active?.id === entry.id ? "conflict-item active" : "conflict-item"}
                    onClick={() => setSelectedId(entry.id)}
                  >
                    <span className="conflict-item-title">{entry.title || entry.entityKey}</span>
                    <span className="conflict-item-sub">
                      {entry.kind} · {entry.remoteSummary}
                    </span>
                  </button>
                ))}
              </aside>

              {active ? (
                <div className="conflict-detail">
                  <div className="conflict-diff-grid">
                    <div className="conflict-pane">
                      <div className="conflict-pane-head">
                        <span>{t("resolveKeepLocal")}</span>
                        <small>{active.localSummary}</small>
                      </div>
                      <pre>{active.localContent}</pre>
                    </div>
                    <div className="conflict-pane">
                      <div className="conflict-pane-head">
                        <span>{t("useRemote")}</span>
                        <small>{active.remoteSummary}</small>
                      </div>
                      <pre>{active.remoteContent}</pre>
                    </div>
                  </div>

                  <label className="conflict-merge-label">
                    <span>{t("mergedVersion")}</span>
                    <textarea value={mergedDraft} onInput={(e) => setMergedDraft(e.currentTarget.value)} />
                  </label>

                  {error ? <p className="conflict-error">{error}</p> : null}

                  <footer className="conflict-actions">
                    <button type="button" className="tool-btn" disabled={busy} onClick={() => void resolve("keepLocal")}>
                      {t("resolveKeepLocal")}
                    </button>
                    <button type="button" className="tool-btn" disabled={busy} onClick={() => void resolve("keepRemote")}>
                      {t("resolveKeepRemote")}
                    </button>
                    <button
                      type="button"
                      className="tool-btn primary"
                      disabled={busy}
                      onClick={() => void resolve("merged")}
                    >
                      {t("resolveSaveMerged")}
                    </button>
                  </footer>
                </div>
              ) : null}
            </div>
          )}
        </div>
      </div>
    </div>
  )
}
