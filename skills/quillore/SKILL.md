---
name: quillore
description: Search, read, annotate, organize, ingest, and export BibTeX from the user's local academic paper library via the native quillore CLI (ANE hybrid search and Zotero sync).
---

# Quillore Academic Library Skill

Use the `quillore` CLI for the local library. Pass `--json` whenever you parse the result. Do not call the legacy Zotero MCP tools or `ane_semantic_search` for this workflow.

The old MCP servers stay in place. Do not retire or shut them down until a numeric similarity check of the same query against `ane_mcp_server.py` is under 1e-3.

## Do this in order

1. **Concept search.** Find papers by concept or keyword:

   `quillore search "<query>" --top 8 --json`

   Optional flags from the command contract: `--col "<name>"`, `--tag "<tag>"`, `--year 2023-2026`, `--mode hybrid|semantic|lexical`.

2. **Read a page range.** Keep the context small:

   `quillore read <key> --pages 1-3 --json`

   Optional: `--outline`, `--annotations`, `--notes`, `--max-chars 12000`.

3. **Append a note.**

   `quillore note <key> append --text "<markdown>"`

   Related note commands, when you need them: `quillore note <key> get --json` and `quillore note <key> set --stdin`.

4. **Export BibTeX.** `quillore bib` is the export step:

   `quillore bib --col "<collection>" -o refs.bib`

   or `quillore bib --keys <k1>,<k2> --stdout`.

## Other commands

- Browse: `quillore list --tree --json` or `quillore list --col "<name>" --json`
- Metadata: `quillore show <key> --json`
- Annotations: `quillore annotate <key> list --json`, `quillore annotate <key> add --page N --text "..." --comment "..."`, `quillore annotate <key> delete <annKey>`
- Ingest: `quillore ingest <arxiv_id_or_doi_or_pdf> --col "<collection>" --tag "<tag>" --json`
- Organize: `quillore organize <key> --add-col "<collection>" --add-tag "<tag>"`
- Sync: `quillore sync --json`

Global flags: `--json`, `--vault <path>`, `--quiet`. Do not default a write to `/Volumes/Data/QuilloreVault`.
