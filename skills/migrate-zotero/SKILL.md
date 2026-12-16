---
name: migrate-zotero
description: Migrate a local Zotero library (~/Zotero/zotero.sqlite, storage/, linked PDFs, notes, collections, tags, and annotations) into Quillore using read-only SQLite inspection and the quillore CLI. Use when a user wants to import or migrate papers from Zotero to Quillore.
---

# Migrate Zotero Library to Quillore

Migrate a user's existing Zotero library into Quillore without touching or modifying the original Zotero database or PDF files. All writes into Quillore go strictly through the `quillore` CLI (`--json` after every subcommand).

## Principles

1. **Read-only on Zotero**: Never write to `~/Zotero/zotero.sqlite` or move/delete files in `~/Zotero/storage/`. Copy the SQLite file to a temporary path (e.g. `/tmp/zotero-copy.sqlite`) before querying if Zotero might be open (to avoid SQLite lock errors).
2. **Dry-run & audit first**: Always present a concise inventory (collections, top-level items, found vs. missing PDFs, notes, annotations) and confirm any ambiguous linked-file path mappings with the user before writing to Quillore.
3. **Idempotent & resumable**: Keep a progress map (`zotero_item_id -> quillore_item_key`) in a temporary JSON file so interrupted runs can resume without creating duplicates.
4. **CLI-only writes**: Never edit `.quillore/library.sqlite` directly. Use `quillore collection create`, `quillore item create`, `quillore attach add`, `quillore note create`, `quillore annotate add`, and `quillore sync`.

## Step 1: Inspect the Zotero Library (Read-Only)

Locate `~/Zotero/zotero.sqlite` (or ask the user for their Zotero data directory) and copy it to `/tmp/zotero-readonly.sqlite`:

```bash
cp ~/Zotero/zotero.sqlite /tmp/zotero-readonly.sqlite
```

Run a quick Python script against `/tmp/zotero-readonly.sqlite` to extract:
- **Collections** (`collections`: `collectionID`, `collectionName`, `parentCollectionID`, `key`)
- **Top-level items** (`items` joined with `itemTypes`, excluding `attachment`, `note`, `annotation`, and `deletedItems`):
  - Fields from `itemData` + `itemDataValues` + `fields` (`title`, `date`, `DOI`, `url`, `abstractNote`, `publicationTitle`, `proceedingsTitle`, `bookTitle`, `publisher`, `volume`, `issue`, `pages`, `place`, `extra`)
  - Creators from `itemCreators` + `creators` + `creatorTypes` (ordered by `orderIndex`)
  - Collection memberships from `collectionItems`
  - Tags from `itemTags` + `tags`
- **PDF attachments** (`itemAttachments` where `parentItemID` is a top-level item and `contentType = 'application/pdf'` or path ends in `.pdf`):
  - `linkMode = 0` (`imported_file`): file lives at `~/Zotero/storage/<attachment_key>/<filename>` (strip `storage:` prefix from `path`).
  - `linkMode = 2` (`linked_file`): `path` is an absolute path or `attachments:<relative>` (Zotero Linked Attachment Base Directory).
  - Watch out for HTML-encoded filenames (e.g. `&#x3f;`, `&amp;`) or moved cloud folders (OneDrive / Dropbox / iCloud). If a linked PDF is missing at its recorded path, ask the user for any extra PDF directories and match by decoded filename / fuzzy normalized stem.
- **Child notes** (`itemNotes` where `parentItemID` is a top-level item): convert HTML to clean Markdown (preserving headings, lists, links, bold/italic, code blocks).
- **PDF annotations** (`itemAnnotations` if present in Zotero 6/7/8): `type`, `color`, `text`, `comment`, `position` (JSON with `pageIndex` and `rects`), `pageLabel`.

Report the summary table to the user and confirm before Step 2.

## Step 2: Ensure Target Quillore Vault Exists

Check if a Quillore vault is already configured, or initialize a new one:

```bash
quillore doctor --json
# Or initialize a brand-new empty vault:
quillore init ~/Quillore --json
```

## Step 3: Create Collection Hierarchy

Topologically sort Zotero collections (parents before children) and create them in Quillore, recording `zotero_collection_id -> quillore_collection_key`:

```bash
quillore collection create "<name>" --json
quillore collection create "<childName>" --parent "<parentKey>" --json
```

> Note: Quillore automatically sanitizes `/` and `:` when projecting `collections/` symlinks, so you can pass the original collection name cleanly.

## Step 4: Import Items, Attachments, Notes, and Annotations

For each top-level item (skipping any already recorded in your resume JSON):

1. **Create the item**:
   ```bash
   quillore item create \
     --title "<title>" \
     --type "<itemType>" \
     --author "First Last" \
     --year 2024 \
     --venue "<venue>" \
     --doi "<doi>" \
     --arxiv "<arxivId>" \
     --url "<url>" \
     --abstract "<abstract>" \
     --col "<quilloreColKey>" \
     --tag "<tag>" \
     --json
   ```
   (Repeat `--author`, `--col`, `--tag` as needed; omit empty optional flags; pass via `subprocess.run([...])` in Python to avoid shell quoting issues.)

2. **Attach local PDFs**:
   ```bash
   quillore attach add <itemKey> "/path/to/file.pdf" --json
   ```

3. **Import child notes** (pipe Markdown to stdin):
   ```bash
   quillore note <itemKey> create --stdin --json
   ```

4. **Import PDF annotations** (optional, if present):
   ```bash
   quillore annotate <itemKey> add --page <1-based-page> --text "<quote>" --comment "<comment>" --color "<#rrggbb>" --json
   ```

## Step 5: Verify, Sync to Cloud Storage, and Index

```bash
quillore doctor --fix --json
quillore sync --json          # uploads metadata snapshot, PDFs, and notes to Google Drive / S3, then indexes PDFs
```

Clean up `/tmp/zotero-readonly.sqlite` and any temporary progress file once the user confirms everything looks right in Quillore.app.
