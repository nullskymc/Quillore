import { t } from "../i18n"
import type { LinkedAttachmentBacklog } from "../types"

export function explainMissing(backlog: LinkedAttachmentBacklog): string {
  const stored = backlog.stored ?? 0
  const linked = backlog.missing - stored
  if (stored === 0) {
    return t("explainMissingLinkedOnly")
  }
  if (linked === 0) {
    return t("explainMissingWebdavOnly")
  }
  return t("explainMissingMixed", linked, stored)
}
