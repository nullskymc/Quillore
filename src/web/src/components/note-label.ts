import { t } from "../i18n"
import { MarkdownNoteDocument } from "../markdown/note-document"
import type { Note } from "../types"

export function compactNoteLabel(note: Note, paperTitle: string): string {
  return MarkdownNoteDocument.compactLabel(note, paperTitle, t("notes"))
}
