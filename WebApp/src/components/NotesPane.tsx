import { useEffect, useLayoutEffect, useRef } from "preact/hooks"
import {
  askDeleteNote,
  beginNoteEdit,
  deleteNote,
  deletePromptKey,
  discardNoteDraft,
  noteDraft,
  noteSaving,
  savedNoteKeys,
  saveNoteDraft,
  updateNoteDraft,
} from "../edit-state"
import { locale, t } from "../i18n"
import { MarkdownView, splitFrontMatter } from "../markdown/render"
import { focusedChildKey } from "../state"
import type { LibraryItem, Note } from "../types"
import { CheckIcon, NoteIcon, PenIcon, PlusIcon, TrashIcon } from "./Icons"
import "./editing.css"

export function NotesPane({ item }: { item: LibraryItem }) {
  const draft = noteDraft.value?.itemKey === item.key ? noteDraft.value : null
  const saving = noteSaving.value
  const notes = item.notes
  const orphan = draft?.noteKey && !notes.some((note) => note.key === draft.noteKey) ? draft : null

  return (
    <>
      {notes.length === 0 && !draft ? (
        <div className="tab-empty">
          <p>{t("noNotesLong")}</p>
          <p className="muted">{t("notesHint")}</p>
        </div>
      ) : null}
      {notes.map((note) =>
        draft?.noteKey === note.key ? (
          <NoteEditor key={note.key} title={note.title || t("noteFallback")} saving={saving} />
        ) : (
          <NoteView key={note.key} itemKey={item.key} note={note} focused={focusedChildKey.value === note.key} />
        ),
      )}
      {orphan ? <NoteEditor key={orphan.noteKey ?? "draft"} title={t("noteFallback")} saving={saving} /> : null}
      {draft?.noteKey === null ? <NoteEditor key="new-note" title={t("newNote")} saving={saving} /> : null}
      {draft?.noteKey === null ? null : (
        <button type="button" className="text-btn note-new" onClick={() => beginNoteEdit(item.key, null)}>
          <PlusIcon size={13} />
          {t("newNote")}
        </button>
      )}
    </>
  )
}

function MarkdownBody({ markdown }: { markdown: string }) {
  const ref = useRef<HTMLDivElement>(null)
  const view = useRef<MarkdownView | null>(null)
  const currentLocale = locale.value

  useLayoutEffect(() => {
    const root = ref.current
    if (!root) return
    view.current = new MarkdownView(root)
    return () => view.current?.dispose()
  }, [])

  useLayoutEffect(() => {
    view.current?.set(markdown, currentLocale)
  }, [markdown, currentLocale])

  return <div ref={ref} />
}

function stripDuplicateHeading(markdown: string, title: string): string {
  const normalizedTitle = title.replace(/\s+/g, " ").trim()
  if (!normalizedTitle) return markdown
  const front = splitFrontMatter(markdown)
  const body = front ? front.body : markdown
  const match = body.match(/^[ \t\r\n]*#[ \t]+([^\r\n]+)(?:\r?\n|$)/)
  if (!match) return markdown
  const headingText = match[1].replace(/[ \t]+#+[ \t]*$/, "").replace(/\s+/g, " ").trim()
  if (headingText !== normalizedTitle) return markdown
  const rest = body.slice(match[0].length).replace(/^(?:[ \t]*\r?\n)+/, "")
  return front ? `${front.raw}${rest}` : rest
}

function NoteView({ itemKey, note, focused }: { itemKey: string; note: Note; focused: boolean }) {
  const saved = savedNoteKeys.value[note.key] === true
  const confirming = deletePromptKey.value === note.key
  const displayMarkdown = stripDuplicateHeading(note.markdown, note.title)
  return (
    <section className={focused ? "note-block focused" : "note-block"} data-child={note.key}>
      <header className="note-block-head">
        <h3>{note.title}</h3>
        <span className="note-actions">
          {saved ? <span className="note-saved">{t("noteSavedPendingSync")}</span> : <span className="note-card-date">{t("updatedAt", note.updatedAt)}</span>}
          {confirming ? (
            <span className="note-confirm">
              {t("confirmDeleteNotePrompt")}
              <button type="button" className="text-btn note-delete" onClick={() => void deleteNote(itemKey, note.key)}>
                {t("delete")}
              </button>
              <button type="button" className="text-btn" onClick={() => askDeleteNote(note.key)}>
                {t("cancel")}
              </button>
            </span>
          ) : (
            <>
              <button
                type="button"
                className="icon-btn"
                style={{ width: "24px", height: "24px" }}
                title={t("edit")}
                aria-label={t("edit")}
                onClick={() => beginNoteEdit(itemKey, note)}
              >
                <PenIcon size={13} />
              </button>
              <button
                type="button"
                className="icon-btn note-delete"
                style={{ width: "24px", height: "24px" }}
                title={t("delete")}
                aria-label={t("delete")}
                onClick={() => askDeleteNote(note.key)}
              >
                <TrashIcon size={13} />
              </button>
            </>
          )}
        </span>
      </header>
      <MarkdownBody markdown={displayMarkdown} />
    </section>
  )
}

function NoteEditor({ title, saving }: { title: string; saving: boolean }) {
  const draft = noteDraft.value
  const area = useRef<HTMLTextAreaElement>(null)
  const text = draft?.draft ?? ""

  useEffect(() => {
    area.current?.focus()
  }, [])

  useEffect(() => {
    const node = area.current
    if (!node) return
    node.style.height = "auto"
    node.style.height = `${node.scrollHeight}px`
  }, [text])

  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      const mod = event.metaKey || event.ctrlKey
      const target = event.target
      const inOtherField =
        target instanceof HTMLElement &&
        target !== area.current &&
        (target.tagName === "INPUT" || target.tagName === "TEXTAREA" || target.isContentEditable)
      if (inOtherField) return
      if (mod && (event.key === "s" || event.key === "Enter")) {
        event.preventDefault()
        void saveNoteDraft()
        return
      }
      if (event.key === "Escape" && !mod && !event.altKey) {
        event.preventDefault()
        discardNoteDraft()
      }
    }
    window.addEventListener("keydown", onKey)
    return () => window.removeEventListener("keydown", onKey)
  }, [])

  return (
    <section className="note-block" data-child={draft?.noteKey ?? "new-note"}>
      <header className="note-block-head">
        <h3 className="note-edit-title">
          <NoteIcon size={14} />
          {title}
        </h3>
      </header>
      <textarea
        ref={area}
        className="note-editor"
        aria-label={t("noteMarkdownAria")}
        value={text}
        spellcheck={false}
        disabled={saving}
        onInput={(event) => updateNoteDraft(event.currentTarget.value)}
      />
      <div className="note-edit-bar">
        <span className="note-edit-hint">{t("noteEditHint")}</span>
        <button type="button" className="tool-btn" disabled={saving} onClick={() => discardNoteDraft()}>
          {t("cancel")}
        </button>
        <button type="button" className="tool-btn note-save" disabled={saving} onClick={() => void saveNoteDraft()}>
          <CheckIcon size={13} />
          {saving ? t("savingShort") : t("save")}
        </button>
      </div>
    </section>
  )
}
