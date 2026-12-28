import type { JSX } from "preact"
import { copyToClipboard } from "./Annotations"
import { MenuTriggerButton } from "./a11y/MenuTriggerButton"
import { buildCollectionMenuItems, openContextMenuAt, useContextMenuTriggerState } from "./ContextMenu"
import {
  batchOrganizeItems,
  isPurgePending,
  openBatchTagModal,
  purgeItems,
  restoreItems,
  showEditToast,
  trashItems,
} from "../edit-state"
import { t } from "../i18n"
import { bibtex, citeKey, findItem } from "../library"
import { collectionsSignal } from "../library-data"
import { useNarrowViewport } from "../lib/viewport"
import { clearDeskSelection, selectedCollectionKey, visibleSelectedItemKeys } from "../state"
import type { LibraryItem } from "../types"
import { CloseIcon, CopyIcon, FolderIcon, MoreHorizontalIcon, RestoreIcon, TrashIcon } from "./Icons"
import { useAnimatedPresence, usePresenceSnapshot } from "./useAnimatedPresence"

const BATCH_COLLECTIONS_MENU_ID = "batch-collections-menu"
const BATCH_TAGS_MENU_ID = "batch-tags-menu"
const BATCH_MORE_MENU_ID = "batch-more-menu"

export function BatchActionBar(): JSX.Element | null {
  const isNarrowViewport = useNarrowViewport()
  const visibleKeys = visibleSelectedItemKeys.value
  const currentPayload = (() => {
    if (visibleKeys.length === 0) return null
    const selectedItems: LibraryItem[] = []
    for (const key of visibleKeys) {
      const item = findItem(key)
      if (item) selectedItems.push(item)
    }
    if (selectedItems.length === 0) return null
    const keys = selectedItems.map((item) => item.key)
    const inTrash =
      selectedCollectionKey.value === "trash" ||
      (selectedItems.length > 0 && selectedItems.every((item) => item.trashedAt != null))
    return { selectedItems, keys, inTrash }
  })()

  const { mounted, state, onAnimationEnd } = useAnimatedPresence(Boolean(currentPayload))
  const snapshot = usePresenceSnapshot(currentPayload, mounted)
  const isVisible = Boolean(mounted && snapshot)
  const collectionsMenu = useContextMenuTriggerState(isVisible ? BATCH_COLLECTIONS_MENU_ID : null)
  const tagsMenu = useContextMenuTriggerState(isVisible ? BATCH_TAGS_MENU_ID : null)
  const moreMenu = useContextMenuTriggerState(isVisible ? BATCH_MORE_MENU_ID : null)
  if (!mounted || !snapshot) return null

  const { selectedItems, keys, inTrash } = snapshot
  const isClosing = state === "closing"
  const purgePending = isPurgePending(keys)

  function openCollectionsMenu(event: MouseEvent): void {
    const triggerElement = event.currentTarget as HTMLElement
    const rect = triggerElement.getBoundingClientRect()
    const cols = collectionsSignal.value
    if (cols.length === 0) return
    const addMenu = buildCollectionMenuItems(
      null,
      (col) => void batchOrganizeItems(keys, { addCollections: [col.key] }, t("addedToCollection", col.name)),
      (col) => t("addDirectlyToCollection", col.name),
    )
    const removeMenu = buildCollectionMenuItems(
      null,
      (col) => void batchOrganizeItems(keys, { removeCollections: [col.key] }, t("removedFromCollection", col.name)),
      (col) => t("removeDirectlyFromCollection", col.name),
    )
    openContextMenuAt(
      rect.left,
      rect.top - 8,
      [
        {
          type: "item",
          label: t("batchAddToCollection"),
          children: addMenu,
        },
        {
          type: "item",
          label: t("batchRemoveFromCollection"),
          children: removeMenu,
        },
      ],
      {
        triggerId: BATCH_COLLECTIONS_MENU_ID,
        menuId: BATCH_COLLECTIONS_MENU_ID,
        triggerElement,
      },
    )
  }

  function openTagsMenu(event: MouseEvent): void {
    const triggerElement = event.currentTarget as HTMLElement
    const rect = triggerElement.getBoundingClientRect()
    const presentTags = [...new Set(selectedItems.flatMap((item) => item.tags))].sort()
    openContextMenuAt(
      rect.left,
      rect.top - 8,
      [
        {
          type: "item",
          label: t("batchAddTag"),
          onSelect: () => openBatchTagModal(keys),
        },
        ...(presentTags.length > 0
          ? [
              {
                type: "item" as const,
                label: t("batchRemoveTag"),
                children: presentTags.map((tag) => ({
                  type: "item" as const,
                  label: tag,
                  onSelect: () => void batchOrganizeItems(keys, { removeTags: [tag] }, t("batchTagRemoved", tag)),
                })),
              },
            ]
          : []),
      ],
      {
        triggerId: BATCH_TAGS_MENU_ID,
        menuId: BATCH_TAGS_MENU_ID,
        triggerElement,
      },
    )
  }

  function openMoreMenu(event: MouseEvent): void {
    const triggerElement = event.currentTarget as HTMLElement
    const rect = triggerElement.getBoundingClientRect()
    openContextMenuAt(
      rect.left,
      rect.top - 8,
      [
        {
          type: "item",
          label: t("batchCopyCite"),
          onSelect: () => {
            copyToClipboard(`\\cite{${selectedItems.map(citeKey).join(",")}}`)
            showEditToast(t("copied"))
          },
        },
        {
          type: "item",
          label: t("batchCopyBibtex"),
          onSelect: () => {
            copyToClipboard(selectedItems.map(bibtex).join("\n\n"))
            showEditToast(t("copied"))
          },
        },
      ],
      {
        triggerId: BATCH_MORE_MENU_ID,
        menuId: BATCH_MORE_MENU_ID,
        triggerElement,
      },
    )
  }

  return (
    <div
      className="batch-bar"
      role="region"
      aria-label={t("batchSelectedCount", keys.length)}
      data-state={state}
      aria-hidden={isClosing ? "true" : undefined}
      onAnimationEnd={onAnimationEnd}
    >
      <span className="batch-count">{t("batchSelectedCount", keys.length)}</span>
      <span className="batch-sep" />
      {inTrash ? (
        <>
          <button type="button" className="batch-btn" onClick={() => void restoreItems(keys)}>
            <RestoreIcon size={14} />
            <span>{t("restoreFromTrash")}</span>
          </button>
          <button
            type="button"
            className="batch-btn danger"
            disabled={purgePending}
            aria-busy={purgePending ? "true" : undefined}
            onClick={() => void purgeItems(keys)}
          >
            <TrashIcon size={14} />
            <span>{t("purgeForever")}</span>
          </button>
        </>
      ) : (
        <>
          <MenuTriggerButton
            as="native"
            className="batch-btn"
            expanded={collectionsMenu.expanded}
            controls={collectionsMenu.controls}
            onClick={openCollectionsMenu}
          >
            <FolderIcon size={14} />
            <span>{t("batchCollections")}</span>
          </MenuTriggerButton>
          <MenuTriggerButton
            as="native"
            className="batch-btn"
            expanded={tagsMenu.expanded}
            controls={tagsMenu.controls}
            onClick={openTagsMenu}
          >
            <span># {t("batchTags")}</span>
          </MenuTriggerButton>
          {isNarrowViewport ? (
            <MenuTriggerButton
              as="native"
              className="icon-btn batch-more"
              label={t("batchMoreActions")}
              title={t("batchMoreActions")}
              expanded={moreMenu.expanded}
              controls={moreMenu.controls}
              onClick={openMoreMenu}
            >
              <MoreHorizontalIcon size={14} />
            </MenuTriggerButton>
          ) : (
            <>
              <button
                type="button"
                className="batch-btn"
                onClick={() => {
                  copyToClipboard(`\\cite{${selectedItems.map(citeKey).join(",")}}`)
                  showEditToast(t("copied"))
                }}
              >
                <CopyIcon size={14} />
                <span>{t("batchCopyCite")}</span>
              </button>
              <button
                type="button"
                className="batch-btn"
                onClick={() => {
                  copyToClipboard(selectedItems.map(bibtex).join("\n\n"))
                  showEditToast(t("copied"))
                }}
              >
                <span>{t("batchCopyBibtex")}</span>
              </button>
            </>
          )}
          <button type="button" className="batch-btn danger" onClick={() => void trashItems(keys)}>
            <TrashIcon size={14} />
            <span>{t("moveToTrash")}</span>
          </button>
        </>
      )}
      <button
        type="button"
        className="icon-btn batch-clear"
        title={t("batchClearSelection")}
        aria-label={t("batchClearSelection")}
        onClick={clearDeskSelection}
      >
        <CloseIcon size={13} />
      </button>
    </div>
  )
}
