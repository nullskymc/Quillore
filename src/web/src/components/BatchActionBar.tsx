import type { JSX } from "preact"
import { copyToClipboard } from "./Annotations"
import { buildCollectionMenuItems, openContextMenuAt } from "./ContextMenu"
import { batchOrganizeItems, purgeItems, restoreItems, showEditToast, trashItems } from "../edit-state"
import { t } from "../i18n"
import { bibtex, citeKey } from "../library"
import { collectionsSignal, itemsSignal } from "../library-data"
import { clearDeskSelection, selectedCollectionKey, visibleSelectedItemKeys } from "../state"
import { CloseIcon, CopyIcon, FolderIcon, RestoreIcon, TrashIcon } from "./Icons"

export function BatchActionBar(): JSX.Element | null {
  const visibleKeys = visibleSelectedItemKeys.value
  if (visibleKeys.length === 0) return null

  const selectedSet = new Set(visibleKeys)
  const selectedItems = itemsSignal.value.filter((item) => selectedSet.has(item.key))
  if (selectedItems.length === 0) return null
  const keys = selectedItems.map((item) => item.key)
  const inTrash =
    selectedCollectionKey.value === "trash" ||
    (selectedItems.length > 0 && selectedItems.every((item) => item.trashedAt != null))

  function openCollectionsMenu(event: MouseEvent): void {
    const rect = (event.currentTarget as HTMLElement).getBoundingClientRect()
    const cols = collectionsSignal.value
    if (cols.length === 0) return
    const addMenu = buildCollectionMenuItems(
      null,
      (col) => void batchOrganizeItems(keys, { addCollections: [col.key] }, t("addedToCollection", col.name)),
      (col) => t("addDirectlyToCollection", col.name),
    )
    const removeMenu = buildCollectionMenuItems(
      null,
      (col) => void batchOrganizeItems(keys, { removeCollections: [col.key] }, t("collectionFallback")),
      (col) => t("removeDirectlyFromCollection", col.name),
    )
    openContextMenuAt(rect.left, rect.top - 8, [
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
    ])
  }

  function openTagsMenu(event: MouseEvent): void {
    const rect = (event.currentTarget as HTMLElement).getBoundingClientRect()
    const presentTags = [...new Set(selectedItems.flatMap((item) => item.tags))].sort()
    openContextMenuAt(rect.left, rect.top - 8, [
      {
        type: "item",
        label: t("batchAddTag"),
        onSelect: () => {
          const input = window.prompt(t("batchEnterTagPrompt"))
          const tag = input?.trim()
          if (tag) {
            void batchOrganizeItems(keys, { addTags: [tag] }, t("tagRenamed"))
          }
        },
      },
      ...(presentTags.length > 0
        ? [
            {
              type: "item" as const,
              label: t("batchRemoveTag"),
              children: presentTags.map((tag) => ({
                type: "item" as const,
                label: tag,
                onSelect: () => void batchOrganizeItems(keys, { removeTags: [tag] }, t("tagDeleted")),
              })),
            },
          ]
        : []),
    ])
  }

  return (
    <div className="batch-bar" role="region" aria-label={t("batchSelectedCount", keys.length)}>
      <span className="batch-count">{t("batchSelectedCount", keys.length)}</span>
      <span className="batch-sep" />
      {inTrash ? (
        <>
          <button type="button" className="batch-btn" onClick={() => void restoreItems(keys)}>
            <RestoreIcon size={14} />
            <span>{t("restoreFromTrash")}</span>
          </button>
          <button type="button" className="batch-btn danger" onClick={() => void purgeItems(keys)}>
            <TrashIcon size={14} />
            <span>{t("purgeForever")}</span>
          </button>
        </>
      ) : (
        <>
          <button type="button" className="batch-btn" onClick={openCollectionsMenu}>
            <FolderIcon size={14} />
            <span>{t("batchCollections")}</span>
          </button>
          <button type="button" className="batch-btn" onClick={openTagsMenu}>
            <span># {t("batchTags")}</span>
          </button>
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
