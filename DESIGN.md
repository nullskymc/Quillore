# Quillore Design Document (v0.6)

> Architecture & product specification for the **Two-Stage Research Workspace** redesign implemented in v0.6.

---

## 1. Two-Stage Spatial Architecture

Quillore separates literature discovery/synthesis from deep reading into two focused stages:

1. **Browse Stage (`Browse` — Two Columns)**
   - **Left Sidebar (`256px` resizable)**:
     - Library & Smart Queues (`All Papers`, `Continue Reading`, `Inbox`, `Starred`, `Unfiled`, `Trash`).
     - Hierarchical Collections tree with right-click management, drag-drop item filing, and green status indicator dots when bound to an auto-exported `refs.bib` file.
     - Tag filter governance panel (rename, merge, delete tags).
     - Footer sync telemetry + conflict resolver modal launcher.
   - **Topic Desk (`TopicDesk`)**:
     - Header filter bar (`q`, year picker, `>= 4*` high-inspiration filter, unread toggle, Group By score/status/tag, Gallery vs Comparison Matrix switcher).
     - **Insight Digest Card Gallery (`DigestCardGrid`)**: Cards surface split short title, venue/year pill, AI card `# AI精读卡片` 5-star badge, one-line insight, `Code` link, PDF figure cover thumbnails (`quillore://figure/<annKey>`), read status, and star toggle—without nesting child attachment/note lists.
     - **Comparison Matrix (`LiteratureMatrix`)**: Sticky paper column + columns extracted deterministically by `ai-card-parser.ts` (score, one-line insight, core method, limitations, takeaways/personal note) + one-click Markdown table copy.
     - Floating **Batch Action Bar** for multi-selected cards (organize collections/tags, copy `\cite{}` / BibTeX, soft-trash, restore/purge).
   - **Command Palette (`⌘K`)**: Hybrid search (lexical/semantic + `year:`/`score:` operators) with multi-passage deep links directly into PDF pages/sections.

2. **Co-Reading Studio Stage (`ReadingStudio`)**
   - **Single `44px` Unified Topbar (`StudioTopBar`)** with `84px` macOS traffic-light clearance:
     - Left: `← 展台` return button, `论文简称 ▾` breadcrumb opening push `QuickSwitcherDrawer` (`⌘L`), multi-PDF switcher.
     - Center: Jump history `‹` `›` (`⌘[` / `⌘]`), editable page capsule (`4 / 28`), `150% ▾` native menu (zoom modes, **Auto-Crop Margins**, **Paper Tone**: `warmMatte` / `pureWhite` / `smartDark`, page rotation).
     - Right: Push outline sidebar toggle, Find (`⌘F`), Area Selection (`⇧⌘A` / `⌥`-drag), `InfoCitePopover`, Open in New Window (`⌘⇧O`), and Companion Pane toggle (`⌘\`).
   - **Native PDF Engine (`NativePDFView.swift`)**:
     - CoreGraphics/PDFKit renderer with in-memory `.cropBox` auto-cropping (filtering arXiv side stamps and isolated headers/footers without mutating PDFs or annotation coordinates).
     - `PaperToneOverlayView` warm-matte multiply tint (`#E6E3DA`) and `smartDark` hue-preserving color inversion.
     - Persistent reading progress (`ReadingProgressRecorder`) and jump history stack.
     - Compact selection bubble (5 color dots, underline, comment, excerpt-to-note, copy) and rectangular figure/area capture (`PDFFigureRenderer` 2.5x PNG cache, `quillore://figure/<annKey>`, Pin as Card Cover).
   - **Right Companion Pane (`CompanionPane`)**:
     - **Upper**: Collapsible `# AI精读卡片` accordion parsed via `ai-card-parser.ts`.
     - **Lower**: Isolated `Personal Notes` scratchpad (800ms debounced auto-save, `quillore://open` jumps, `[[CiteKey]]` wiki-links + hover preview) and `Annotation Stream` with figure thumbnails and card cover pinning.
     - **Strict Isolation Rule**: Personal scratchpad and PDF excerpts never overwrite or mutate `# AI精读卡片` notes.

---

## 2. Four Architectural Invariants

1. **Native PDF Layer Occlusion (`NativePDFContainerView` > `WKWebView`)**: Any WebApp modal, backdrop, drag-drop overlay, or `InfoCitePopover` calls `pdf.layout({ visible: false })`. Navigation drawers and sidebars (`QuickSwitcherDrawer`, `OutlineSidebar`, `CompanionPane`) are push flex siblings resized via `ResizeObserver`. Menus use native `NSMenu`.
2. **External Finder Drop Interception**: `QuilloreWebView` and `QuillorePDFView` intercept Finder `.pdf`/`.bib` drags (`sender.draggingSource == nil`) and forward them to `QuilloreHostView`, while passing internal `application/x-quillore-item` drags through to DOM handlers.
3. **Standalone Multi-Window Parity (`?standalone=1`)**: Detached windows hide `← 展台` and `QuickSwitcherDrawer` while sharing the full `StudioTopBar`, native PDF upgrades, and `CompanionPane`.
4. **Bilingual Completeness (`zh` / `en`)**: All WebApp strings in `WebApp/src/i18n.ts` and native AppKit/SwiftUI strings in `Quillore/Localization.swift` maintain 100% bilingual parity.

---

## 3. Milestone 4 Ingestion, Export & Sync Conflict Pipelines

- **BibTeX Importer/Exporter (`BibTeX.swift`)**: Parses multi-entry `.bib` files with LaTeX brace unescaping and deduplicates by normalized DOI, arXiv ID, or CiteKey; atomic `BibTeXExporter` feeds per-collection/vault `AutoExportBibRunner` rules (`~/.config/quillore/config.json`) after local mutations, ingests, and cloud sync writes.
- **Non-Stealing Ingest Queue (`IngestQueueManager` + `IngestQueuePill`)**: Processes Finder `.pdf`/`.bib` drops and `quillore://ingest?source=...` deep links (plus Bookmarklet) concurrently in the background without stealing window focus.
- **Metadata Refresh (`IngestService.proposeMetadataRefresh`)**: Queries Crossref/arXiv to preview and apply venue/year/DOI/volume/issue/pages upgrades without overwriting user tags, collections, or notes.
- **Sync Conflict Resolver (`SyncConflictResolver` + `ConflictsModal`)**: Unifies HLC metadata outbox conflicts and `notes.conflict-*.md` file conflicts with side-by-side comparison and Local/Remote/Merged resolution.
