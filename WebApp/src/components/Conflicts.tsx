import { useEffect, useState } from "preact/hooks"
import { bridgeAvailable, callBridge } from "../bridge"
import { t } from "../i18n"
import { conflictsOpen } from "../state"
import type { SyncConflict, SyncConflictList, SyncNoteFile } from "../types"
import { CloseIcon, FolderIcon } from "./Icons"

function getSampleList(): SyncConflictList {
  return {
    conflicts: [
      {
        id: 1,
        entityType: "item",
        entityKey: "8WZPBSM7",
        title: "Tent: Fully Test-Time Adaptation by Entropy Minimization",
        fields: [
          {
            field: t("sortTitle"),
            localValue: "Tent: Fully Test-Time Adaptation",
            remoteValue: "Tent: Fully Test-Time Adaptation by Entropy Minimization",
          },
          { field: t("tags"), localValue: "TTA, entropy", remoteValue: "test-time adaptation" },
        ],
      },
      {
        id: 2,
        entityType: "note",
        entityKey: "NOTE2345",
        title: t("noteFallback"),
        fields: [{ field: t("noteFallback"), localValue: t("localSide"), remoteValue: t("remoteUpdated") }],
      },
    ],
    noteFiles: [{ name: "notes.conflict-20261209.md", path: "" }],
  }
}

function present(error: unknown): string {
  if (error instanceof Error && error.message.trim()) return error.message
  return t("operationFailed")
}

export function ConflictsPanel() {
  const inApp = bridgeAvailable()
  const [list, setList] = useState<SyncConflictList>(() => (inApp ? { conflicts: [], noteFiles: [] } : getSampleList()))
  const [error, setError] = useState("")
  const [busy, setBusy] = useState<number | null>(null)

  useEffect(() => {
    function onKey(event: KeyboardEvent) {
      if (event.key !== "Escape") return
      event.preventDefault()
      event.stopPropagation()
      conflictsOpen.value = false
    }
    window.addEventListener("keydown", onKey)
    return () => window.removeEventListener("keydown", onKey)
  }, [])

  useEffect(() => {
    if (!inApp) return
    let cancelled = false
    void callBridge("sync.conflicts")
      .then((result) => {
        if (!cancelled) setList(normalize(result))
      })
      .catch((reason) => {
        if (!cancelled) setError(present(reason))
      })
    return () => {
      cancelled = true
    }
  }, [inApp])

  async function resolve(conflict: SyncConflict, choice: "keepLocal" | "takeRemote") {
    if (!inApp || busy !== null) return
    setBusy(conflict.id)
    setError("")
    try {
      const result = await callBridge("sync.resolveConflict", { id: conflict.id, choice })
      setList(normalize(result))
    } catch (reason) {
      setError(present(reason))
    } finally {
      setBusy(null)
    }
  }

  async function reveal(file: SyncNoteFile) {
    if (!inApp || !file.path) return
    setError("")
    try {
      await callBridge("system.revealInFinder", { path: file.path })
    } catch (reason) {
      setError(present(reason))
    }
  }

  return (
    <div
      className="settings-backdrop"
      onMouseDown={(event) => {
        if (event.target === event.currentTarget) conflictsOpen.value = false
      }}
    >
      <div className="conflict-window" role="dialog" aria-modal="true" aria-labelledby="conflict-title">
        <header className="settings-head">
          <h2 id="conflict-title">{t("syncConflicts")}</h2>
          <button
            type="button"
            className="icon-btn"
            aria-label={t("done")}
            title={`${t("done")} (Esc)`}
            onClick={() => (conflictsOpen.value = false)}
          >
            <CloseIcon size={14} />
          </button>
        </header>
        <div className="conflict-body">
          {!inApp ? <p className="settings-note">{t("conflictsDevNote")}</p> : null}
          {list.conflicts.length === 0 ? <p className="settings-copy">{t("noPendingConflicts")}</p> : null}
          {list.conflicts.map((conflict) => (
            <article key={conflict.id} className="conflict-card">
              <header className="conflict-card-head">
                <h3>{conflict.title}</h3>
                <span className="conflict-key">{conflict.entityKey}</span>
              </header>
              {conflict.fields.map((field) => (
                <div key={field.field} className="conflict-field">
                  <p className="conflict-field-name">{field.field}</p>
                  <div className="conflict-compare">
                    <div className="conflict-side">
                      <h4>{t("localSide")}</h4>
                      <p>{field.localValue || t("emptyValue")}</p>
                    </div>
                    <div className="conflict-side">
                      <h4>Zotero</h4>
                      <p>{field.remoteValue || t("remoteUpdated")}</p>
                    </div>
                  </div>
                </div>
              ))}
              <div className="settings-actions">
                <button type="button" className="tool-btn" disabled={!inApp || busy !== null} onClick={() => void resolve(conflict, "keepLocal")}>
                  {busy === conflict.id ? t("processing") : t("keepLocal")}
                </button>
                <button type="button" className="settings-primary" disabled={!inApp || busy !== null} onClick={() => void resolve(conflict, "takeRemote")}>
                  {t("useZotero")}
                </button>
              </div>
            </article>
          ))}
          {list.noteFiles.length > 0 ? (
            <section className="conflict-notes">
              <h3>{t("noteConflictFiles")}</h3>
              <p className="settings-copy">{t("noteConflictHint")}</p>
              <ul>
                {list.noteFiles.map((file) => (
                  <li key={file.path || file.name}>
                    <span>{file.name}</span>
                    <button type="button" className="text-btn" disabled={!inApp || !file.path} onClick={() => void reveal(file)}>
                      <FolderIcon size={12} />
                      {t("revealInFinder")}
                    </button>
                  </li>
                ))}
              </ul>
            </section>
          ) : null}
          {error ? <p className="settings-error">{error}</p> : null}
        </div>
      </div>
    </div>
  )
}

function normalize(value: unknown): SyncConflictList {
  const row = value && typeof value === "object" ? (value as Record<string, unknown>) : {}
  const conflicts = Array.isArray(row.conflicts) ? row.conflicts.flatMap(parseConflict) : []
  const noteFiles = Array.isArray(row.noteFiles) ? row.noteFiles.flatMap(parseFile) : []
  return { conflicts, noteFiles }
}

function parseConflict(value: unknown): SyncConflict[] {
  if (!value || typeof value !== "object") return []
  const row = value as Record<string, unknown>
  const id = typeof row.id === "number" ? row.id : Number(row.id)
  if (!Number.isFinite(id)) return []
  const fields = Array.isArray(row.fields)
    ? row.fields.flatMap((field) => {
        if (!field || typeof field !== "object") return []
        const item = field as Record<string, unknown>
        const name = typeof item.field === "string" ? item.field : t("syncFieldDefault")
        return [{ field: name, localValue: typeof item.localValue === "string" ? item.localValue : "", remoteValue: typeof item.remoteValue === "string" ? item.remoteValue : t("remoteUpdated") }]
      })
    : []
  return [
    {
      id,
      entityType: typeof row.entityType === "string" ? row.entityType : "item",
      entityKey: typeof row.entityKey === "string" ? row.entityKey : "",
      title: typeof row.title === "string" && row.title ? row.title : t("unnamed"),
      fields,
    },
  ]
}

function parseFile(value: unknown): SyncNoteFile[] {
  if (!value || typeof value !== "object") return []
  const row = value as Record<string, unknown>
  const name = typeof row.name === "string" ? row.name : ""
  if (!name) return []
  return [{ name, path: typeof row.path === "string" ? row.path : "" }]
}
