<p align="center">
  <img src="Assets/AppIcon.iconset/icon_128x128@2x.png" width="96" height="96" alt="Quillore Icon" />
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

Quillore is a local-first academic reference manager and PDF reader built natively for macOS. Read, annotate, and organize your papers with a clean multi-tab workspace, sync seamlessly with Zotero, run fully offline semantic search on Apple Neural Engine, and connect AI agents directly to your library via the built-in CLI.

## Features

- **Native PDF Reader & Multi-Tab Workspace**
  Powered by Apple's native PDFKit with document outline navigation, fit-to-width / fit-to-page zoom, multi-color highlights & annotations, Focus Mode (`⌘\`), and browser-style tabs for comparing multiple papers side by side.
- **Effortless Paper Capture**
  Add papers by **DOI, arXiv ID, or paper URL** to fetch metadata and PDFs automatically, import local PDFs with automatic metadata detection, or create and edit entries manually. Includes Markdown notes and one-click BibTeX copy/export.
- **Two-Way Zotero Sync (or Standalone Mode)**
  Connect your Zotero Personal API Key to sync items, collections, tags, notes, and PDF annotations bidirectionally. Keep saving papers with the official Zotero Browser Connector or mobile app—changes flow straight into Quillore. Prefer to stay completely offline? Run Quillore as a standalone local library.
- **No 300 MB Storage Cap — Own Your PDFs**
  PDFs never consume your Zotero storage quota. Sync attachments through your own **Google Drive** (choose **Download All** or **On-Demand** with a configurable local cache limit), a local mirror folder, or S3-compatible object storage.
- **Human-Readable Local Vault**
  Your library lives in a plain folder you can browse or back up in Finder anytime: actual paper files stay in clean `library/` folders, while `collections/` automatically projects your multi-collection hierarchy as relative symlinks—no cryptic 8-character hash directories.
- **Offline Hybrid Semantic Search (Apple Neural Engine)**
  Instant full-text keyword search works out of the box. Optionally download the local `Qwen3-Embedding` model (~512 MiB) on demand to unlock offline hybrid semantic + keyword search accelerated by Apple Neural Engine—zero cloud uploads, zero app bundle bloat.
- **Built-In CLI & AI Agent Integration**
  Install the native `quillore` CLI in one click from Settings. Every command supports structured `--json` output, and the repo ships with an agent skill ([`skills/quillore/SKILL.md`](skills/quillore/SKILL.md)) so AI assistants like Claude Code, Cursor, Codex, and Antigravity can search, read, annotate, and organize your library directly.

---

## Installation & Quick Start

### 1. Download & Install

Download the latest `Quillore-*.dmg` from [GitHub Releases](https://github.com/nullskymc/Quillore/releases) and drag **Quillore.app** into your **Applications** folder.

> **First-launch note**: Because Quillore is currently built without an Apple Developer signing certificate or notarization, macOS Gatekeeper may report that the app cannot be verified or is damaged. Clear quarantine and self-sign it locally in Terminal before opening:
> ```bash
> xattr -cr /Applications/Quillore.app
> codesign --force --deep --sign - /Applications/Quillore.app
> ```

### 2. First-Run Setup Wizard

Launch Quillore and follow the guided onboarding:

1. **Choose your mode**
   - **Connect Zotero (Recommended)**: Generate a Personal API Key with library & notes read/write access on [zotero.org/settings/keys](https://www.zotero.org/settings/keys) and paste it into Quillore.
   - **Use without Zotero**: Create a standalone local library on your Mac (you can connect Zotero later in Settings).
   - **Open an Existing Library**: Point Quillore to an existing vault folder.
2. **Pick a vault location**: Choose a new or empty folder to store your papers, PDFs, notes, and local index.
3. **Import linked PDFs** (if applicable): If your Zotero library used linked PDFs (e.g., via OneDrive or ZotFile), Quillore detects missing files and guides you to copy them into your vault in bulk.
4. **Connect Google Drive (Optional)**: Enable cross-Mac PDF sync during onboarding, or configure it later under **Settings → Google Drive / Storage**.

### 3. Enable Semantic Search (Optional)

To keep the app lightweight, the embedding model is downloaded on demand. Without it, `⌘K` search automatically uses fast full-text keyword search.

To enable semantic search, open **Settings (`⌘,`) → Semantic Search** and click **Download & Install** (~512 MiB, fetched from ModelScope by default, with support for custom mirrors or local `.tar.gz` archives), or run:

```bash
quillore model install
```

### 4. Install the CLI (Optional)

Open **Settings (`⌘,`) → Command-Line Tool** and click **Install to `~/.local/bin`**. If `~/.local/bin` isn't already in your `PATH`, add it to `~/.zshrc`:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

---

## Keyboard Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `⌘K` | Search library (keyword / hybrid semantic) |
| `⌘N` | Add paper (DOI, arXiv, local PDF, or manual entry) |
| `↑` / `↓` | Select previous / next paper |
| `⌘\` | Toggle Focus Mode |
| `⌘1` – `⌘4` | Switch between Read / Overview / Notes / Cite views |
| `⌘W` | Close current tab |
| `⌘⇧[` / `⌘⇧]` or `⌃Tab` | Switch between open tabs |
| `⌘,` | Open Settings |

---

## CLI & AI Agent Workflow

Once installed, the `quillore` CLI gives you full scriptable control over your library (append `--json` after any subcommand for structured JSON output):

```bash
# Hybrid semantic + keyword search
quillore search "test-time adaptation entropy minimization" --top 8

# Ingest by DOI, arXiv ID, paper URL, or local PDF
quillore ingest 2602.15927 --col "LLM" --tag "reading"
quillore ingest 10.18653/v1/2023.acl-long.1

# Browse collections and inspect item details
quillore list --tree
quillore show <itemKey|citeKey|arxivId>

# Read specific PDF pages, outline, notes, and annotations
quillore read <id> --pages 1-3 --outline

# Append notes and add PDF annotations
quillore note <id> append --text "Key takeaway: ..."
quillore annotate <id> add --page 2 --text "exact quote" --comment "Compare with baseline"

# Export BibTeX
quillore bib --col "LLM" -o refs.bib

# Sync metadata & attachments, update search index, check vault health
quillore sync
quillore index
quillore doctor --fix

# Migrate directly from a local Zotero data directory (preview first, then apply)
quillore migrate-zotero --from ~/Zotero --dry-run
quillore migrate-zotero --from ~/Zotero --vault ~/Quillore --apply
```

### Connecting AI Assistants

Quillore includes a ready-to-use Agent Skill at [`skills/quillore/SKILL.md`](skills/quillore/SKILL.md). Copy it into the skills directory of your AI coding or research assistant (such as Claude Code, Cursor, Codex, or Antigravity) so it can search your library, read targeted PDF pages, write notes/annotations, file papers into collections, and export BibTeX automatically.

---

## Vault Layout & Privacy

### Vault Directory Structure

A Quillore vault is an ordinary folder on your Mac—easy to inspect in Finder or back up with Time Machine:

```text
YourVault/
├── library/        # Paper folders named "Year_Author_Title [Key]" containing PDFs & attachments
├── collections/    # Relative symlink tree mirroring your Zotero collections (supports multi-collection filing)
└── .quillore/      # Local SQLite database, search index, and non-sensitive vault config
```

### Privacy & Security

- **Local-first by design**: Your papers, PDFs, notes, full-text index, and semantic embeddings live locally on your Mac. Semantic search runs 100% offline.
- **Minimal local credentials**: Zotero API Keys and storage tokens are stored only in `~/.config/quillore/credentials.json` (readable only by your user account). Zotero sync connects directly to the official Zotero API.
- **Least-privilege Google Drive access**: Quillore requests only the `drive.file` scope, meaning it **can only access files it creates itself** and cannot see anything else in your Drive. Built-in OAuth sign-in uses a stateless token relay that stores no user tokens (see the [Privacy Policy](https://quillore.nullskymc.site/privacy)), and you can also configure your own Google OAuth client in Settings.

---

## Building from Source & Developer Docs

> Requires Xcode with macOS 26 SDK (Swift 6) and Node.js 22+.

```bash
# 1. Build the WebApp bundle
cd WebApp && npm ci && npm run build && cd ..

# 2. Run core tests or install the CLI to ~/.local/bin
make test
make install-cli

# 3. Open the Xcode project to build Quillore.app
open Quillore.xcodeproj
```

For architecture notes, storage protocols, Zotero sync design, and implementation details, see [`docs/README.md`](docs/README.md).
