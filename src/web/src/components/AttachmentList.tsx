import { Badge, Button, TextField } from "@radix-ui/themes"
import type { JSX } from "preact"
import { useEffect, useId, useRef, useState } from "preact/hooks"
import { bridgeAvailable, callBridge } from "../bridge"
import {
  addLinkAttachmentToItem,
  attachFileToItem,
  deleteAttachmentItem,
  openAttachmentItem,
  renameAttachmentItem,
  requestConfirm,
  revealAttachmentItem,
  setPrimaryAttachmentItem,
} from "../edit-state"
import { t } from "../i18n"
import { attachmentKind, primaryPdf } from "../library"
import { enterStudio, externalDragActive, focusChild } from "../state"
import type { Attachment, LibraryItem } from "../types"
import { AccessibleIconButton } from "./a11y/AccessibleIconButton"
import { MenuTriggerIconButton } from "./a11y/MenuTriggerButton"
import {
  handleContextMenuKeyDown,
  openContextMenuAt,
  toContextMenuId,
  useContextMenuTriggerState,
  type ContextMenuItem,
  type OpenContextMenuOptions,
} from "./ContextMenu"
import { DocIcon, ExternalIcon, GlobeIcon, MoreHorizontalIcon, PaperclipIcon, PlusIcon, TrashIcon } from "./Icons"
import "./attachment-list.css"

interface AttachmentRowItemProps {
  att: Attachment
  isPrimary: boolean
  isActive: boolean
  isRenaming: boolean
  renameDraft: string
  onRenameDraftChange: (value: string) => void
  onCommitRename: (att: Attachment) => void
  onCancelRename: () => void
  onOpen: (att: Attachment) => void
  onOpenMenu: (att: Attachment, x: number, y: number, options?: OpenContextMenuOptions) => void
  buildMenuItems: (att: Attachment) => ContextMenuItem[]
  onDelete: (attKey: string, displayTitle: string) => void
}

function AttachmentRowItem({
  att,
  isPrimary,
  isActive,
  isRenaming,
  renameDraft,
  onRenameDraftChange,
  onCommitRename,
  onCancelRename,
  onOpen,
  onOpenMenu,
  buildMenuItems,
  onDelete,
}: AttachmentRowItemProps): JSX.Element {
  const kind = attachmentKind(att)
  const displayTitle = att.title || att.filename || att.url || "Attachment"
  const subtitle = attachmentSubtitle(att)
  const menuId = toContextMenuId("att-menu", att.key)
  const menuTrigger = useContextMenuTriggerState(menuId)

  return (
    <li
      className={isActive ? "att-row active" : "att-row"}
      onContextMenu={(e) => {
        e.preventDefault()
        e.stopPropagation()
        onOpenMenu(att, e.clientX, e.clientY, { triggerId: menuId, menuId })
      }}
      onKeyDown={(e) => {
        if (isRenaming) return
        handleContextMenuKeyDown(e, () => buildMenuItems(att), {
          triggerId: menuId,
          menuId,
        })
      }}
    >
      {isRenaming ? (
        <TextField.Root
          size="1"
          type="text"
          className="att-rename-input"
          aria-label={t("attachRenameLabel")}
          value={renameDraft}
          autoFocus
          onInput={(e) => onRenameDraftChange((e.currentTarget as HTMLInputElement).value)}
          onBlur={() => onCommitRename(att)}
          onKeyDown={(e) => {
            if (e.key === "Enter") {
              e.preventDefault()
              onCommitRename(att)
            } else if (e.key === "Escape") {
              e.preventDefault()
              onCancelRename()
            }
          }}
        />
      ) : (
        <button
          type="button"
          className="att-row-main"
          onClick={() => onOpen(att)}
          title={kind === "link" ? att.url ?? displayTitle : att.filename ?? displayTitle}
        >
          <span className="att-row-icon">
            <AttachmentKindIcon att={att} />
          </span>
          <span className="att-row-body">
            <span className="att-row-title-line">
              <span className="att-row-title">{displayTitle}</span>
              {isPrimary ? <Badge size="1" variant="soft">{t("attachPrimaryBadge")}</Badge> : null}
            </span>
            {subtitle ? <span className="att-row-sub">{subtitle}</span> : null}
          </span>
          {kind === "link" ? <ExternalIcon size={11} className="att-row-ext" /> : null}
        </button>
      )}
      <MenuTriggerIconButton
        size="1"
        variant="ghost"
        color="gray"
        className="att-row-more"
        label={t("attachmentActionsAria", displayTitle)}
        expanded={menuTrigger.expanded}
        controls={menuTrigger.controls}
        onClick={(e) => {
          e.stopPropagation()
          const triggerElement = e.currentTarget as HTMLElement
          const rect = triggerElement.getBoundingClientRect()
          onOpenMenu(att, rect.left, rect.bottom + 4, {
            triggerId: menuId,
            menuId,
            triggerElement,
          })
        }}
      >
        <MoreHorizontalIcon size={13} />
      </MenuTriggerIconButton>
      <AccessibleIconButton
        size="1"
        variant="ghost"
        color="red"
        className="att-row-del"
        label={t("attachDelete")}
        onClick={(e) => {
          e.stopPropagation()
          onDelete(att.key, displayTitle)
        }}
      >
        <TrashIcon size={12} />
      </AccessibleIconButton>
    </li>
  )
}

function formatBytes(bytes: number | null | undefined): string {
  if (!bytes || bytes <= 0) return ""
  if (bytes < 1024) return `${bytes} B`
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`
}

function attachmentSubtitle(att: Attachment): string {
  const kind = attachmentKind(att)
  if (kind === "link") {
    const raw = att.url?.trim() ?? ""
    if (!raw) return ""
    try {
      return new URL(raw).host
    } catch {
      return raw
    }
  }
  const parts: string[] = []
  if (att.filename && att.filename !== att.title) parts.push(att.filename)
  if (att.pageCount && att.pageCount > 0) parts.push(`${att.pageCount} p.`)
  const size = formatBytes(att.sizeBytes)
  if (size) parts.push(size)
  if (att.localState === "missing") {
    parts.push(att.remoteBackend ? t("availCloud") : t("availMissing"))
  }
  return parts.join(" · ")
}

function AttachmentKindIcon({ att }: { att: Attachment }): JSX.Element {
  const kind = attachmentKind(att)
  if (kind === "link" || kind === "snapshot") return <GlobeIcon size={14} />
  if (kind === "pdf") return <DocIcon size={14} />
  return <PaperclipIcon size={14} />
}

export function AttachmentList({
  item,
  mode,
  activeAttachmentKey = null,
  showTitle = mode === "studio",
}: {
  item: LibraryItem
  mode: "desk" | "studio"
  activeAttachmentKey?: string | null
  showTitle?: boolean
}): JSX.Element {
  const rootRef = useRef<HTMLDivElement>(null)
  const [addingLink, setAddingLink] = useState(false)
  const [linkUrl, setLinkUrl] = useState("")
  const [linkTitle, setLinkTitle] = useState("")
  const [linkError, setLinkError] = useState("")
  const [submittingLink, setSubmittingLink] = useState(false)
  const [renamingKey, setRenamingKey] = useState<string | null>(null)
  const [renameDraft, setRenameDraft] = useState("")
  const linkErrorId = useId()

  const mainPdf = primaryPdf(item)
  const drag = externalDragActive.value
  const isDropActive = drag?.target === "attachment" && drag.itemKey === item.key

  useEffect(() => {
    setAddingLink(false)
    setLinkUrl("")
    setLinkTitle("")
    setLinkError("")
    setRenamingKey(null)
  }, [item.key])

  useEffect(() => {
    if (!bridgeAvailable()) return
    let rafId: number | null = null
    let isVisible = true
    let lastRect: { x: number; y: number; width: number; height: number } | null = null

    const reportRect = () => {
      rafId = null
      if (!isVisible) return
      const el = rootRef.current
      if (!el) return
      const r = el.getBoundingClientRect()
      if (r.width <= 0 || r.height <= 0) return
      const next = {
        x: Math.round(r.left),
        y: Math.round(r.top),
        width: Math.round(r.width),
        height: Math.round(r.height),
      }
      if (
        lastRect &&
        lastRect.x === next.x &&
        lastRect.y === next.y &&
        lastRect.width === next.width &&
        lastRect.height === next.height
      ) {
        return
      }
      lastRect = next
      void callBridge("attachments.setDropTarget", {
        itemKey: item.key,
        rect: next,
      }).catch(() => {})
    }

    const scheduleFrame = (cb: FrameRequestCallback): number =>
      typeof window.requestAnimationFrame === "function"
        ? window.requestAnimationFrame(cb)
        : typeof requestAnimationFrame === "function"
          ? requestAnimationFrame(cb)
          : window.setTimeout(() => cb(Date.now()), 0)

    const cancelFrame = (id: number): void => {
      if (typeof window.cancelAnimationFrame === "function") {
        window.cancelAnimationFrame(id)
      } else if (typeof cancelAnimationFrame === "function") {
        cancelAnimationFrame(id)
      } else {
        window.clearTimeout(id)
      }
    }

    const scheduleReport = () => {
      if (!isVisible || rafId !== null) return
      rafId = scheduleFrame(reportRect)
    }

    const el = rootRef.current
    const intersectionObserver =
      typeof IntersectionObserver !== "undefined"
        ? new IntersectionObserver((entries) => {
            const entry = entries[entries.length - 1]
            if (!entry) return
            const nextVisible = entry.isIntersecting
            const becameVisible = !isVisible && nextVisible
            isVisible = nextVisible
            if (becameVisible) {
              scheduleReport()
            } else if (!isVisible && rafId !== null) {
              cancelFrame(rafId)
              rafId = null
            }
          })
        : null
    if (intersectionObserver && el) intersectionObserver.observe(el)

    scheduleReport()

    const resizeObserver = typeof ResizeObserver !== "undefined" ? new ResizeObserver(scheduleReport) : null
    if (resizeObserver && el) resizeObserver.observe(el)
    window.addEventListener("resize", scheduleReport, { passive: true })
    window.addEventListener("scroll", scheduleReport, { capture: true, passive: true })
    return () => {
      if (rafId !== null) {
        cancelFrame(rafId)
        rafId = null
      }
      intersectionObserver?.disconnect()
      resizeObserver?.disconnect()
      window.removeEventListener("resize", scheduleReport)
      window.removeEventListener("scroll", scheduleReport, { capture: true })
      void callBridge("attachments.setDropTarget", { itemKey: null, rect: null }).catch(() => {})
    }
  }, [item.key, item.attachments.length, addingLink])

  async function submitLink(event: Event): Promise<void> {
    event.preventDefault()
    if (submittingLink) return
    const trimmedUrl = linkUrl.trim()
    if (!trimmedUrl) {
      setLinkError(t("attachLinkInvalidUrl"))
      return
    }
    setLinkError("")
    setSubmittingLink(true)
    try {
      const ok = await addLinkAttachmentToItem(item.key, trimmedUrl, linkTitle)
      if (ok) {
        setLinkUrl("")
        setLinkTitle("")
        setLinkError("")
        setAddingLink(false)
      } else {
        setLinkError(!bridgeAvailable() ? t("runInApp") : t("attachLinkInvalidUrl"))
      }
    } finally {
      setSubmittingLink(false)
    }
  }

  async function commitRename(att: Attachment): Promise<void> {
    const trimmed = renameDraft.trim()
    setRenamingKey(null)
    if (!trimmed || trimmed === (att.title || att.filename || "")) return
    await renameAttachmentItem(att.key, trimmed)
  }

  function handleOpen(att: Attachment): void {
    const kind = attachmentKind(att)
    if (kind === "pdf") {
      if (mode === "studio") {
        focusChild(att.key)
      } else {
        enterStudio(item.key, { tab: "read" })
        focusChild(att.key)
      }
      return
    }
    void openAttachmentItem(att.key)
  }

  function buildAttachmentMenuItems(att: Attachment): ContextMenuItem[] {
    const kind = attachmentKind(att)
    const isPrimary = mainPdf?.key === att.key
    const label = att.title || att.filename || att.url || "attachment"
    const items: ContextMenuItem[] = []

    items.push({
      type: "item" as const,
      label: kind === "link" ? t("openInBrowser") : kind === "pdf" ? t("openForReading") : t("openWithDefaultApp"),
      onSelect: () => handleOpen(att),
    })

    if (kind === "pdf" && !isPrimary) {
      items.push({
        type: "item" as const,
        label: t("attachSetPrimary"),
        onSelect: () => void setPrimaryAttachmentItem(item.key, att.key),
      })
    }

    items.push({
      type: "item" as const,
      label: t("attachRename"),
      onSelect: () => {
        setRenamingKey(att.key)
        setRenameDraft(att.title || att.filename || "")
      },
    })

    if (kind !== "link" && att.localState === "present") {
      items.push({
        type: "item" as const,
        label: t("revealInFinder"),
        onSelect: () => void revealAttachmentItem(att.key),
      })
    }

    items.push({ type: "separator" as const })
    items.push({
      type: "item" as const,
      label: t("attachDelete"),
      danger: true,
      onSelect: () => {
        void confirmDeleteAttachment(att.key, label)
      },
    })

    return items
  }

  function openMenu(
    att: Attachment,
    x: number,
    y: number,
    options?: OpenContextMenuOptions,
  ): void {
    openContextMenuAt(x, y, buildAttachmentMenuItems(att), options)
  }

  async function confirmDeleteAttachment(attachmentKey: string, label: string): Promise<void> {
    const confirmed = await requestConfirm({
      title: t("attachDelete"),
      message: t("attachDeleteConfirm", label),
      confirmLabel: t("attachDelete"),
      danger: true,
    })
    if (confirmed) {
      await deleteAttachmentItem(attachmentKey)
    }
  }

  return (
    <div
      ref={rootRef}
      className={isDropActive ? "att-list att-drop-active" : "att-list"}
    >
      <div className="att-list-head">
        {showTitle ? (
          <h3 className="overview-section-label">
            {item.attachments.length > 0
              ? `${t("attachSectionTitle")} · ${item.attachments.length}`
              : t("attachSectionTitle")}
          </h3>
        ) : (
          <span />
        )}
        <div className="att-list-actions">
          <Button
            type="button"
            size="1"
            variant="soft"
            color="gray"
            onClick={() => void attachFileToItem(item.key)}
          >
            <PlusIcon size={11} />
            <span>{t("attachFile")}</span>
          </Button>
          <Button
            type="button"
            size="1"
            variant="soft"
            color={addingLink ? "indigo" : "gray"}
            aria-expanded={addingLink}
            aria-controls={`att-link-form-${item.key}`}
            onClick={() => {
              setLinkError("")
              setAddingLink((prev) => !prev)
            }}
          >
            <GlobeIcon size={11} />
            <span>{t("attachLink")}</span>
          </Button>
        </div>
      </div>

      {addingLink ? (
        <form id={`att-link-form-${item.key}`} className="att-inline-form" onSubmit={(e) => void submitLink(e)}>
          <TextField.Root
            size="1"
            type="url"
            aria-label={t("attachLinkUrlLabel")}
            aria-invalid={linkError ? "true" : undefined}
            aria-describedby={linkError ? linkErrorId : undefined}
            placeholder={t("attachLinkUrlPlaceholder")}
            value={linkUrl}
            onInput={(e) => {
              setLinkError("")
              setLinkUrl((e.currentTarget as HTMLInputElement).value)
            }}
            required
            autoFocus
          />
          <TextField.Root
            size="1"
            type="text"
            aria-label={t("attachLinkTitleLabel")}
            placeholder={t("attachLinkTitlePlaceholder")}
            value={linkTitle}
            onInput={(e) => setLinkTitle((e.currentTarget as HTMLInputElement).value)}
          />
          {linkError ? (
            <p id={linkErrorId} className="att-inline-error" role="alert">
              {linkError}
            </p>
          ) : null}
          <div className="att-inline-form-actions">
            <Button
              type="button"
              size="1"
              variant="ghost"
              color="gray"
              onClick={() => {
                setLinkError("")
                setAddingLink(false)
              }}
            >
              {t("cancel")}
            </Button>
            <Button type="submit" size="1" variant="solid" disabled={submittingLink || !linkUrl.trim()}>
              {t("add")}
            </Button>
          </div>
        </form>
      ) : null}

      {isDropActive ? <div className="att-drop-banner">{t("attachDropHint")}</div> : null}

      {item.attachments.length === 0 ? (
        <p className="att-empty">{t("attachEmpty")}</p>
      ) : (
        <ul className="att-rows">
          {item.attachments.map((att) => (
            <AttachmentRowItem
              key={att.key}
              att={att}
              isPrimary={mainPdf?.key === att.key}
              isActive={mode === "studio" && activeAttachmentKey === att.key}
              isRenaming={renamingKey === att.key}
              renameDraft={renameDraft}
              onRenameDraftChange={setRenameDraft}
              onCommitRename={(target) => void commitRename(target)}
              onCancelRename={() => setRenamingKey(null)}
              onOpen={handleOpen}
              onOpenMenu={openMenu}
              buildMenuItems={buildAttachmentMenuItems}
              onDelete={(attKey, title) => void confirmDeleteAttachment(attKey, title)}
            />
          ))}
        </ul>
      )}
    </div>
  )
}
