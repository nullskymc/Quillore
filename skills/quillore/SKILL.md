---
name: quillore
description: Search, read, annotate, organize, ingest, edit, sync, and export BibTeX from the user's local academic paper library via the native quillore CLI (ANE hybrid search and Zotero sync).
---

# Quillore Academic Library Skill

Use the `quillore` CLI for all local library operations. Never edit `.quillore/library.sqlite` or vault files directly — every write command updates SQLite, vault projections, and the Zotero sync outbox atomically.

## Conventions

- **Subcommand flags**: `--json`, `--vault <path>`, and `--quiet` go **after** the subcommand (e.g. `quillore list --tree --json`, NOT `quillore --json list`). Always pass `--json` when parsing output; `--json` emits structured JSON on stdout (including `{"error":{"code":...,"message":...}}` on errors) and suppresses stderr progress noise.
- **Vault auto-resolution**: Defaults to `vaultRoot` in `~/.config/quillore/config.json`; pass `--vault <path>` only when targeting another vault.
- **Item `<id>`**: Accepts a Zotero key (`RQ9PIQ55`), citation key (`vaswani2017attention`), or arXiv ID (`1706.03762`).
- **Collection `<col>`**: Accepts a collection key, unique name, or slash-separated path (`"Domain Adaptation/03 Pseudo Labeling"`). Collections must exist before filing into them — check `quillore list --tree --json` or create one first with `quillore collection create`.

## Core Workflow

1. **Search papers** (ANE v2 hybrid search: Accelerate dense `VectorMatrix` + full-page `fts_chunks` body BM25 + `fts_items` metadata BM25 with CJK `NLTokenizer` segmentation & 3-way paper-level RRF):
   ```bash
   quillore search "<query>" --top 8 --json
   ```
   Optional filters: `--col "<col>"`, `--tag "<tag>"`, `--year 2023-2026`, `--mode hybrid|semantic|lexical`.
   Each JSON hit includes `item_key`, `cite_key`, `title`, `year`, `score`, `dense_score`, `lexical_score`, `folder_path`, `page_num`, `text`, and `passages` (up to 3 ranked evidence passages with `page_num`, `score`, `text`, covering all pages including tables and appendices).

2. **Browse collections & metadata**:
   ```bash
   quillore list --tree --json
   quillore list --col "<col>" --json        # also: --unfiled, --tag "<tag>", --recent 10
   quillore show <id> --json
   ```

3. **Read PDF pages, outline, notes, and annotations** (keep context focused with `--pages`):
   ```bash
   quillore read <id> --pages 1-3 --json
   ```
   Optional: `--outline` (returns PDF bookmark tree or heuristic section outline with `outline_source`: `"pdf" | "inferred" | "none"`; omitted when `--outline` is not passed), `--notes`, `--annotations`, `--max-chars 12000`. Also accepts a local PDF path containing `/`.

   For complex equations, figures, or dense multi-column tables, render specific pages to PNG images for visual inspection:
   ```bash
   quillore render <id> --pages 4-5 --dpi 150 --json
   ```
   Optional: `--out <dir>`. Renders to a temporary directory by default and outputs `image_path`, `width`, `height` per page.

4. **Notes & PDF annotations**:
   ```bash
   quillore note <id> get --json
   quillore note <id> append --text "<markdown>" --json
   quillore note <id> create --text "<markdown>" --json       # or --stdin
   quillore note <id> set --stdin --json                      # optional: --note-key <key>
   quillore note <id> delete <noteKey> --json

   quillore annotate <id> list --json
   quillore annotate <id> add --page N --text "<exact quote>" --comment "..." --color "#ffd400" --json  # optional: --to-note
   quillore annotate <id> update <annKey> --comment "..." --color "#2ea8e5" --json
   quillore annotate <id> delete <annKey> --json
   ```

5. **Ingest, create, edit, attach, organize, and delete**:
   ```bash
   # Ingest from DOI, arXiv ID, paper URL, or local PDF path
   quillore ingest <doi|arxiv|url|pdf> --col "<col>" --tag "<tag>" --json
   # Optional: --dry-run, --no-sync, --no-index, --offline

   # Manual item CRUD
   quillore item create --title "..." --type conferencePaper --author "First Last" --year 2026 --venue "ACL" --col "<col>" --tag "<tag>" --json
   quillore item update <id> --title "..." --venue "..." --publisher "..." --doi "..." --json
   quillore item delete <id> --json

   # PDF attachments
   quillore attach add <id> /path/to/paper.pdf --json
   quillore attach delete <attachmentKey> --json

   # Collections & tags
   quillore collection create "<name>" --parent "<parentCol>" --json
   quillore collection rename "<col>" "<newName>" --json
   quillore collection delete "<col>" --json
   quillore organize <id> --add-col "<col>" --rm-col "<col>" --add-tag "<tag>" --rm-tag "<tag>" --json
   ```

6. **Export BibTeX**:
   ```bash
   quillore bib --col "<col>" -o refs.bib
   quillore bib --keys <k1>,<k2> --stdout
   ```

7. **Sync, index, and diagnostics**:
   ```bash
   quillore sync --dry-run --json             # preview sync plan safely
   quillore sync --json                       # full pull + files + push + index (or --meta-only / --files / --reindex)
   quillore sync zotero --pull-only --json    # or --push-only
   quillore doctor --json                     # library health check (add --fix to repair collection symlinks)
   quillore init <emptyDir> --json            # initialize a new empty vault
   quillore index --json                      # incrementally index PDFs (full-page Chunker v2 + fts_chunks; add --rebuild to re-index all)
   quillore model status --json               # ANE embedding model status
   quillore auth zotero status --json         # Zotero credential status
   ```
