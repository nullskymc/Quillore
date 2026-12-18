---
name: quillore
description: Search, read, annotate, organize, ingest, edit, sync, and export BibTeX from the user's local academic paper library via the native quillore CLI (ANE hybrid search and cloud storage sync).
---

# Quillore Academic Library Skill

Use the `quillore` CLI for all local library operations. Never edit `.quillore/library.sqlite` or vault files directly — every write command updates SQLite, vault projections, and the cloud sync outbox atomically.

## Conventions

- **Subcommand flags**: `--json`, `--vault <path>`, and `--quiet` go **after** the subcommand (e.g. `quillore list --tree --json`, NOT `quillore --json list`). Always pass `--json` when parsing output; `--json` emits structured JSON on stdout (including `{"error":{"code":...,"message":...}}` on errors) and suppresses stderr progress noise.
- **Vault auto-resolution**: Defaults to `vaultRoot` in `~/.config/quillore/config.json`; pass `--vault <path>` only when targeting another vault.
- **Item `<id>`**: Accepts an item key (`RQ9PIQ55`), citation key (`vaswani2017attention`), or arXiv ID (`1706.03762`). Citation keys are case-sensitive (`Long2017Conditional`, not `long2017conditional`) — copy the exact `cite_key` from `search`/`show --json` output; a wrong-case key fails with `Item not found` (exit 4).
- **Collection `<col>`**: Accepts a collection key, unique name, or slash-separated path (`"Domain Adaptation/03 Pseudo Labeling"`). Collections must exist before filing into them — check `quillore list --tree --json` or create one first with `quillore collection create`.

## Core Workflow

1. **Search papers** (ANE v2 hybrid search: Accelerate dense `VectorMatrix` + full-page `fts_chunks` body BM25 + `fts_items` metadata BM25 with CJK `NLTokenizer` segmentation & 3-way paper-level RRF):
   ```bash
   quillore search "<query>" --top 8 --json
   ```
   Result-count flag is `--top`; there is no `--limit`.
   Optional filters: `--col "<col>"`, `--tag "<tag>"`, `--year 2023-2026`, `--mode hybrid|semantic|lexical`.
   Each JSON hit includes `item_key`, `cite_key`, `title`, `year`, `score`, `dense_score`, `lexical_score`, `folder_path`, `page_num`, `text`, `deep_link`, and `passages` (up to 3 ranked evidence passages with `page_num`, `score`, `text`, covering all pages including tables and appendices).

2. **Deep Links & Opening in Quillore.app**:
   - `search --json`, `show --json`, and `read --json` all emit a `deep_link` field (`quillore://open?item=<KEY>&page=<N>&tab=read`).
   - In literature reviews, Q&A answers, and reading summaries, include clickable markdown deep links such as `[Paper Title (p.12)](quillore://open?item=KEY&page=12)` so the user can jump straight to the exact page or note in Quillore.app.
   - Hermes desktop chat silently drops custom-scheme links (its main-process `externalUrlTarget` only passes http/https/mailto/file), so a `quillore://` link may render but never launch the app. When the user wants a paper opened, don't just post the link — run `quillore open <id>` (no `--url`) so Quillore.app actually launches; keep the markdown link for copy/paste or other machines.
   - To proactively open a paper or specific page in Quillore.app (or generate a link without launching via `--url` / `--json`):
     ```bash
     quillore open <id> --page 12                  # jump to page 12 in main window
     quillore open <id> --page 12 --new-window     # open in an independent side-by-side reader window
     quillore open <id> --tab notes --note <KEY>   # jump to a specific note
     quillore open <id> --annotation <ANN_KEY>     # jump to a specific PDF highlight
     quillore open <id> --page 5 --url             # print quillore:// URL without launching
     ```

3. **Browse collections & metadata**:
   ```bash
   quillore list --tree --json
   quillore list --col "<col>" --json        # also: --unfiled, --tag "<tag>", --recent 10
   quillore show <id> --json
   ```

3. **Read PDF pages, outline, notes, and annotations** (keep context focused with `--pages`):
   ```bash
   quillore read <id> --pages 1-3 --json
   ```
   JSON shape: `{"pages": [{"page": N, "text": "..."}], "path": "...", "truncated": bool}` — page text lives in `pages[]`; there is no top-level `title`/`text` field, so parsing a nonexistent top-level key yields empty output silently.

   Optional: `--outline` (returns PDF bookmark tree or heuristic section outline with `outline_source`: `"pdf" | "inferred" | "none"`; omitted when `--outline` is not passed), `--notes`, `--annotations`, `--max-chars 12000`. Also accepts a local PDF path containing `/`.

   For complex equations, figures, or dense multi-column tables, render specific pages to PNG images for visual inspection:
   ```bash
   quillore render <id> --pages 4-5 --dpi 150 --json
   ```
   Optional: `--out <dir>`. Renders to a temporary directory by default and outputs `image_path`, `width`, `height` per page.

4. **Notes & PDF annotations**:
   ```bash
   quillore note <id> get --json
   quillore note <id> append --text "<markdown>" --json   # append takes --text ONLY (no --stdin); for long markdown pass it via python subprocess list-args to avoid shell quoting
   quillore note <id> create --text "<markdown>" --json       # or --stdin (--stdin works for create/set only)
   quillore note <id> set --stdin --json                      # optional: <noteKey> or --note-key <noteKey> to target a specific child note
   quillore note <id> delete <noteKey> --json

   quillore annotate <id> list --json
   quillore annotate <id> add --page N --text "<exact quote>" --comment "..." --color "#ffd400" --json  # optional: --to-note
   quillore annotate <id> update <annKey> --comment "..." --color "#2ea8e5" --json
   quillore annotate <id> delete <annKey> --json
   ```

   **Note-write tips**: `note set`: prefer the positional form `set <noteKey> --stdin` — the `--note-key <noteKey>` flag form misparses in the observed build (fails with "N unexpected arguments" echoing the cwd listing) while the positional form works. Rapid consecutive writes inside one loop/script can fail rc=2 (writer-side throttle) while isolated single calls succeed — retry failed writes as isolated calls or add delays. `note get --json` returns `notes[]` with `key` + `markdown` — locate an existing card note by its markdown prefix for in-place rewrites (`set` replaces that note; never create a duplicate). In `--json` mode, errors (including `rc=2` `invalidArgument` such as missing `--stdin`/`--text` or mismatched `noteKey`) are printed to **stdout** as `{"error":{"code":...,"message":...}}` with empty stderr — always inspect stdout when a `--json` command exits non-zero.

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
   quillore sync --json                       # full cloud pull + files + notes + push + index (or --meta-only / --files / --reindex)
   quillore doctor --json                     # library health check (add --fix to repair collection symlinks)
   quillore init <emptyDir> --json            # initialize a new empty vault
   quillore index --json                      # incrementally index PDFs (full-page Chunker v2 + fts_chunks; add --rebuild to re-index all)
   quillore model status --json               # ANE embedding model status
   quillore auth gdrive status --json         # Google Drive credential status
   ```

## Bulk close-reading orchestration (library-wide card jobs)

Workflow for "scan library → deep-read every item → write cards back → synthesize" jobs (user-supplied orchestrator templates of this shape recur; treat this as the standing procedure):

1. **Scan & breakpoint check**: `quillore list --json` (or `--tag "ai-read"`) → for each item run `quillore note <id> get --json`; items whose `notes[].markdown` starts with `# AI精读卡片` are done — skip. Write the todo list to a file (JSON), not in-context.
2. **Dispatch**: write ONE shared static protocol file in the workspace that all subagents read first (keeps child prompts byte-identical for prefix caching); keep each task's goal text identical and put item_key/cite_key/title in the context. One `delegate_task` call carries ≤10 tasks — issue several calls in one message for 16–32 concurrency. Protocol template: `references/bulk-card-protocol.md`.
3. **Track**: as each batch reports, append results to a tracking JSON (cite_key → item_key/note_key/status/verified/coverage). On a re-delivered identical prompt, check the tracking files first and dispatch only what is missing — never blindly re-dispatch finished work.
4. **Rewrite in place**: to replace an existing card, find its note key via `note get --json` (markdown prefix) and use `quillore note <id> set <noteKey> --stdin --json`; new items use `note create --stdin`, then `quillore organize <id> --add-tag "ai-read" --json`.
5. **Verify independently**: child reports are self-reports — before claiming success, re-check every item yourself (script pattern in the reference file): exactly one card note per item, new-structure markers present, local backup byte-identical to the note, `list --tag` count matches.
6. **Finish**: `quillore sync --json` after all writes land; report total / skipped / new / failed.

On unattended turns (started by a background delegation result rather than the user): heredoc and inline `python3 -c` scripts get blocked — write the script to a workspace file and run `python3 file.py`; `execute_code` is blocked there too. `write_file` refuses to overwrite an existing file until it is `read_file`-fresh in the current context — after an async delegation message arrives, re-read the target before overwriting, even for files you wrote earlier in the session.
