import type { JSX } from "preact"
import { useEffect, useRef } from "preact/hooks"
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
import { focusedChildKey } from "../state"
import type { LibraryItem, Note } from "../types"
import { NoteIcon } from "./Icons"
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
          <p>这篇文献还没有笔记</p>
          <p className="muted">笔记会保存为论文目录下的 notes.md，并同步为 Zotero 子笔记。</p>
        </div>
      ) : null}
      {notes.map((note) =>
        draft?.noteKey === note.key ? (
          <NoteEditor key={note.key} title={note.title || "笔记"} saving={saving} />
        ) : (
          <NoteView key={note.key} itemKey={item.key} note={note} focused={focusedChildKey.value === note.key} />
        ),
      )}
      {orphan ? <NoteEditor key={orphan.noteKey ?? "draft"} title="笔记" saving={saving} /> : null}
      {draft?.noteKey === null ? <NoteEditor key="new-note" title="新笔记" saving={saving} /> : null}
      {draft?.noteKey === null ? null : (
        <button type="button" className="text-btn note-new" onClick={() => beginNoteEdit(item.key, null)}>
          新建笔记
        </button>
      )}
    </>
  )
}

function NoteView({ itemKey, note, focused }: { itemKey: string; note: Note; focused: boolean }) {
  const saved = savedNoteKeys.value[note.key] === true
  const confirming = deletePromptKey.value === note.key
  return (
    <section className={focused ? "note-block focused" : "note-block"} data-child={note.key}>
      <header className="note-block-head">
        <h3>{note.title}</h3>
        <span className="note-actions">
          {saved ? <span className="note-saved">已保存 · 待同步</span> : <span className="note-card-date">更新于 {note.updatedAt}</span>}
          {confirming ? (
            <span className="note-confirm">
              删除这条笔记？
              <button type="button" className="text-btn note-delete" onClick={() => void deleteNote(itemKey, note.key)}>
                删除
              </button>
              <button type="button" className="text-btn" onClick={() => askDeleteNote(note.key)}>
                取消
              </button>
            </span>
          ) : (
            <>
              <button type="button" className="text-btn" onClick={() => beginNoteEdit(itemKey, note)}>
                编辑
              </button>
              <button type="button" className="text-btn note-delete" onClick={() => askDeleteNote(note.key)}>
                删除
              </button>
            </>
          )}
        </span>
      </header>
      {paragraphs(note.markdown)}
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
        aria-label="笔记 Markdown"
        value={text}
        spellcheck={false}
        disabled={saving}
        onInput={(event) => updateNoteDraft(event.currentTarget.value)}
      />
      <div className="note-edit-bar">
        <span className="note-edit-hint">Markdown · ⌘S 保存 · Esc 取消</span>
        <button type="button" className="tool-btn" disabled={saving} onClick={() => discardNoteDraft()}>
          取消
        </button>
        <button type="button" className="tool-btn note-save" disabled={saving} onClick={() => void saveNoteDraft()}>
          {saving ? "保存中" : "保存"}
        </button>
      </div>
    </section>
  )
}

function paragraphs(markdown: string): JSX.Element[] {
  const blocks = markdown.split(/\n{2,}/)
  if (blocks.length === 0) return []
  return blocks.map((paragraph, index) => (
    <p key={index} className="prose">
      {paragraph}
    </p>
  ))
}
