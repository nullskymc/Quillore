<p align="center">
  <img src="assets/AppIcon.iconset/icon_128x128@2x.png" width="96" height="96" alt="Quillore Icon" />
</p>

<h1 align="center">Quillore</h1>

<p align="center">
  <strong>A native, local-first academic paper library &amp; reader for macOS</strong><br />
  Fast Reading · Zotero Sync · Offline Semantic Search · AI Agent Ready
</p>

<p align="center">
  <strong>English</strong> · <a href="docs/README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <em>Apple Silicon Mac · macOS 26+</em>
</p>

---

Quillore is a native, local-first academic reference manager and PDF reader for macOS. Read, annotate, and organize your papers in a clean multi-tab workspace, sync with Zotero, run offline semantic search on Apple Neural Engine, and connect AI agents via the built-in CLI.

> **Install with an AI Agent** (Claude Code, Cursor, Codex, Antigravity, etc.):
> ```text
> Read https://raw.githubusercontent.com/nullskymc/Quillore/main/docs/install-with-agent.md and install & self-sign Quillore on this Mac.
> ```
> Prompt file: [`docs/install-with-agent.md`](docs/install-with-agent.md)

## Features

- **Native PDF Reader & Workspace**: Powered by Apple PDFKit with multi-color highlights & annotations, multi-tab comparison, Focus Mode (`⌘\`), Markdown + KaTeX notes, and one-click BibTeX export.
- **Quick Paper Capture**: Add papers by DOI, arXiv ID, paper URL, or local PDF with automatic metadata lookup.
- **Zotero Sync & Flexible Storage**: Optional two-way Zotero sync (or standalone local mode), with attachment sync via Google Drive, S3-compatible storage, or a local folder.
- **Readable Local Vault**: Plain folder layout (`library/` + `collections/` symlinks) easy to browse or back up in Finder.
- **Offline Semantic Search**: Instant full-text search (`⌘K`) out of the box, plus optional on-demand local `Qwen3-Embedding` (~512 MiB) hybrid search on Apple Neural Engine.
- **CLI & AI Agent Ready**: Built-in `quillore` CLI with `--json` output and [`skills/quillore/SKILL.md`](skills/quillore/SKILL.md) for Claude Code, Cursor, Codex, and Antigravity.

## Installation

1. Download the latest `Quillore-*.dmg` from [GitHub Releases](https://github.com/nullskymc/Quillore/releases) and drag **Quillore.app** into **Applications**.
2. > **First-launch note**: Because Quillore is currently built without an Apple Developer signing certificate or notarization, macOS Gatekeeper may report that the app cannot be verified or is damaged. Clear quarantine and self-sign it locally in Terminal before opening:
   > ```bash
   > xattr -cr /Applications/Quillore.app
   > codesign --force --deep --sign - /Applications/Quillore.app
   > ```
3. **Optional**: Enable offline semantic search under **Settings (`⌘,`) → Semantic Search** (or `quillore model install`), and install the CLI under **Settings → Command-Line Tool**.

## CLI Quick Reference

Append `--json` after any subcommand for structured output:

```bash
quillore search "test-time adaptation entropy minimization" --top 8
quillore ingest 2602.15927 --col "LLM" --tag "reading"
quillore read <id> --pages 1-3 --outline
quillore note <id> append --text "Key takeaway: ..."
quillore annotate <id> add --page 2 --text "exact quote" --comment "Compare baseline"
quillore bib --col "LLM" -o refs.bib
```

## Privacy & Development

- **Privacy**: Papers, PDFs, notes, and search embeddings stay locally on your Mac, and semantic search runs 100% offline. Google Drive sync requests only the least-privilege `drive.file` scope (see the [Privacy Policy](https://quillore.nullskymc.site/privacy)).
- **Build from source** (Xcode / macOS 26 SDK / Swift 6, Node.js 22+):
  ```bash
  cd src/web && npm ci && npm run build && cd ../..
  make test && make install-cli
  open src/macos/Quillore.xcodeproj
  ```
- Architecture & sync documentation: [`docs/README.md`](docs/README.md).
