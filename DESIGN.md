# DESIGN.md — Quillore Design System

> **Single source of truth** for Quillore's visual language across macOS native shell (`AppKit` + Liquid Glass) and `WKWebView` (`Preact` + `@preact/signals`). Formatted for Google Stitch (`create_design_system_from_design_md` / `upload_design_md`) and AI-assisted UI refinement.

---

## 1. Product Essence & Visual Atmosphere

**Quillore** is a local-first, native macOS academic literature library, PDF close-reading studio, and Markdown notes companion.

* **Aesthetic Direction**: **Quiet Academic Instrument** — calm, editorial, high-information-density yet uncluttered; feels like a fusion of **macOS 26+ Liquid Glass**, **Apple Books**, and **Linear/Craft**.
* **Core Mood**: Tactile paper-and-ink clarity in the reading canvas paired with translucent native chrome in the navigation rail. No noisy marketing gradients, no heavy drop shadows, no bloated SaaS chrome.
* **Platform Context**: Desktop-first macOS app (`WKWebView` inside a borderless/unified macOS window with native traffic-light controls at top-left). Supports **Light** and **Dark** appearance seamlessly via system `color-scheme`.

---

## 2. Color Palette & Semantic Tokens

All UI surfaces use layered tonal separation and `0.5px` hairline borders rather than heavy boxes.

### Surfaces & Backgrounds

| Token | Light Mode | Dark Mode | Role |
| :--- | :--- | :--- | :--- |
| `--window` | `#ececef` | `#1b1b1d` | Window base & modal backdrop container |
| `--sidebar` | `rgba(232, 232, 237, 0.78)` | `rgba(38, 38, 42, 0.82)` | Left Liquid Glass navigation rail (`blur(30px) saturate(1.6)`) |
| `--list` | `#f7f7f9` | `#1f1f22` | Middle literature list & search column |
| `--reader` | `#ffffff` | `#19191b` | Primary reading, PDF, & notes canvas |
| `--raised` | `#ffffff` | `#262629` | Elevated cards, active segment, popovers, search-focus input |
| `--well` | `rgba(0, 0, 0, 0.035)` | `rgba(255, 255, 255, 0.04)` | Recessed wells, search bar, segmented track, shortcut keys |

### Text & Hairlines

| Token | Light Mode | Dark Mode | Role |
| :--- | :--- | :--- | :--- |
| `--text` | `#1d1d1f` | `#f2f2f5` | Primary ink (titles, active controls, body prose) |
| `--text-2` | `rgba(29, 29, 31, 0.66)` | `rgba(242, 242, 245, 0.68)` | Secondary metadata (authors, snippets, inactive labels) |
| `--text-3` | `rgba(29, 29, 31, 0.44)` | `rgba(242, 242, 245, 0.42)` | Tertiary hints (counts, page numbers, timestamps, section headers) |
| `--hairline` | `rgba(0, 0, 0, 0.08)` | `rgba(255, 255, 255, 0.08)` | `0.5px` internal dividers and row separators |
| `--hairline-strong` | `rgba(0, 0, 0, 0.13)` | `rgba(255, 255, 255, 0.14)` | Pane borders, window strokes, tree guide lines |
| `--hover` | `rgba(0, 0, 0, 0.045)` | `rgba(255, 255, 255, 0.05)` | Subtle hover fill for rows and icon buttons |

### Brand Accent & Status

| Token | Light Mode | Dark Mode | Role |
| :--- | :--- | :--- | :--- |
| `--accent` | `#3b63d6` | `#7d9bff` | Cobalt Academic Blue — sidebar icons, active indicators, syncing pulse |
| `--accent-text` | `#2f55c4` | `#9db3ff` | High-contrast link & interactive label blue |
| `--accent-soft` | `rgba(59, 99, 214, 0.10)` | `rgba(125, 155, 255, 0.14)` | Selected list row, active attachment highlight, focus halo |
| `--accent-ring` | `rgba(59, 99, 214, 0.38)` | `rgba(125, 155, 255, 0.45)` | Keyboard focus ring (`2px`) & focused input border |
| `--selected-nav` | `rgba(0, 0, 0, 0.075)` | `rgba(255, 255, 255, 0.08)` | Active collection row in Liquid Glass sidebar |
| `--ok` | `#2f8f5b` | `#5cc28a` | Local PDF ready, live sync healthy dot |
| `--warn` | `#b5671b` | `#e69a4c` | Missing attachment, sync error, or unresolved conflict |

### Semantic Accents (Tags & PDF Annotations)

* **Dynamic Tag Pills**: HSL-derived per tag hue (`--tag-s: 52%`, `--tag-l: 42%`, `--tag-bg-l: 94%` in Light; `40% / 78% / 22%` in Dark).
* **Zotero-Compatible PDF Annotation Palette**:
  * Yellow: `#ffd400`
  * Red: `#ff6666`
  * Green: `#5fb236`
  * Blue: `#2ea8e5`
  * Purple: `#a28ae5`

---

## 3. Typography & Hierarchy

Three purposeful font stacks separate **chrome**, **scholarship**, and **identifiers**:

* **UI Sans (`--sans`)**: `-apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Hiragino Sans GB", sans-serif`
  * Base UI: `13px / 1.45`
  * Pane / List Title: `15px`, weight `650`
  * Card / Paper Row Title: `13px`, weight `600`, `line-height: 1.35` (clamped to 2 lines)
  * Metadata / Controls / Badges: `11px–12px`, `font-variant-numeric: tabular-nums` for counts, years, and page indicators
  * Section Kickers: `11px`, weight `600`, `letter-spacing: 0.02em–0.04em`
* **Editorial Serif (`--serif`)**: `"New York", "Iowan Old Style", "Source Han Serif SC", "Songti SC", Georgia, serif`
  * Paper Overview Title (`h1`): `30px`, weight `600`, `line-height: 1.22`, `letter-spacing: -0.01em` (`26px` below `1100px` width)
  * Abstracts & Note Prose (`.prose`): `16px`, `line-height: 1.75`
  * Note Card Excerpt: `14px`, `line-height: 1.6`
* **Technical Mono (`--mono`)**: `"SF Mono", ui-monospace, Menlo, monospace`
  * CiteKeys, BibTeX blocks, CLI commands: `12px / 1.6`

---

## 4. Shape, Radius & Elevation

* **Radius Scale**:
  * `4px`: `<kbd>` shortcut chips
  * `5px`: `.tag`, `.chip`, `.kind` badge
  * `6px–7px`: `.segment`, `.icon-btn`, `.tool-btn`, `.nav-row`, tree popovers
  * `8px`: `.search` box, `.segmented` track, `.attachment-icon`, `.ann-swatches`
  * `9px–10px`: `.row` (paper card), `.sidebar-foot`, `.attachments`, `.note-card`, `.code-card`, `.edit-pop`
  * `12px`: `.settings-window` modal
  * `999px`: `.ann-swatch` color dots, `.sync-dot` status indicators
* **Elevation Philosophy**: Flat surfaces separated by `0.5px` hairlines (`--hairline` / `--hairline-strong`).
  * **Raised controls/cards (`--shadow-raised`)**: `0 0 0 0.5px rgba(0,0,0,0.07), 0 1px 2px rgba(0,0,0,0.05)` (Dark: `0.08` border, `0.3` shadow).
  * **Floating Popovers (`.edit-pop`)**: `--shadow-raised` + `0 12px 28px rgba(0, 0, 0, 0.12)`.
  * **Modal Dialogs (`.settings-window`)**: `0 24px 70px rgba(0, 0, 0, 0.28)` + `0.5px` outer stroke.

---

## 5. Layout Architecture (Three-Pane Focus System)

* **Primary Grid (`.app`)**: `232px` (Sidebar) | `340px` (Literature List) | `minmax(0, 1fr)` (Reader), animating smoothly over `0.22s ease`.
  * Compact breakpoint (`<= 1100px`): `208px` | `300px` | `minmax(0, 1fr)`.
* **Focus Mode (`⌘\`, `.app.focus`)**: Collapses sidebar & list (`0 0 minmax(0, 1fr)`) for distraction-free reading.
* **Unified Header Bar (`--bar-h: 52px`)**:
  * In normal mode, `.sidebar-bar` uses `padding-left: 84px` to leave room for macOS traffic-light window buttons.
  * In focus mode, `.reader-bar` shifts to `padding-left: 84px` so traffic lights never collide with reader controls.

### Pane Responsibilities

1. **Left Sidebar — Collections & Sync (`.sidebar`)**
   * Translucent Liquid Glass backdrop.
   * Smart filters (`全部文献`, `最近阅读`, `未归类`) + collapsible hierarchical Zotero collection tree with disclosure chevrons and right-aligned tabular counts.
   * Bottom **Sync Status Card (`.sidebar-foot`)**: status dot (`live` green / `syncing` pulsing blue / `bad` or `conflict` amber), concise status title + subtitle, conflict action link, and manual sync spin button.

2. **Middle Column — Literature List & Hybrid Search (`.list`)**
   * Top bar: active collection title + item count.
   * Search bar (`⌘K`): recessed field with focus ring; expands mode switcher (`混合 / 语义 / 关键词` or segmented modes) and semantic match snippets (2-line clamp + right-aligned `p.XX` page badge).
   * Paper rows (`.row`): hairline-separated cards (hairlines vanish on hover/open), displaying 2-line title, author/year byline, availability icon (`●` local green / `☁` cloud / missing amber), tag pills, and expandable child attachments/notes tree.

3. **Right Column — Multi-Mode Reader Workspace (`.reader`)**
   * Top toolbar: focus-mode toggle (`SidebarIcon`), centered segmented tab switcher (`阅读` / `概览` / `笔记` / `引用`, `⌘1–⌘4`), contextual actions, and Settings launch button.
   * **`阅读` (PDF View)**: Top tool strip (page jump, zoom, highlight mode toggle, 5-color swatch pill, annotation sidebar toggle) + scrollable centered PDF pages with interactive SVG/DOM highlight/underline/note layer + collapsible right annotation inspector.
   * **`概览` (Paper Overview)**: Centered `max-width: 720px` editorial sheet with kicker (`kind · venue · year`), `30px` Serif title, authors, hairline key-value metadata table (`dl.facts` with inline editable collections/tags), attachment cards, abstract prose, and linked note previews.
   * **`笔记` (Notes Pane)**: Markdown notes viewer/editor + quick "Open in Aureways" handoff button.
   * **`引用` (Cite & BibTeX)**: Styled `.code-card` displaying formatted BibTeX / cite key with one-click copy feedback.

4. **Modal Workflows**
   * **Settings (`.settings-window`, `880 × 640px`)**: macOS System Settings style split modal (`216px` grouped sidebar nav + content pane) organized into 3 groups (`Preferences`: General; `Library & Sync`: Library, Zotero Sync, Attachments + Google Drive; `Search & Tools`: Semantic Search with Local Model / Remote Client / Host Service sub-tabs, CLI, About).
   * **Conflicts Panel**: Focused side-by-side resolution view for local vs. remote Zotero metadata/note conflicts.

---

## 6. Design Priorities & Guardrails (For Stitch Generation)

### What Stitch Should Optimize
* **Visual clarity & polish** within the existing 3-pane desktop grammar: crisper spacing rhythm, cleaner list-card metadata hierarchy, refined `⌘K` search result presentation (highlighting matched semantic snippets & page badges), and cohesive PDF toolbar + annotation inspector ergonomics.
* **macOS-native Settings & Sync Diagnostics**: elevate `.settings-window` and `.sidebar-foot` to feel unmistakably like macOS Sequoia / Tahoe native apps.
* **Micro-feedback**: subtle active/selected states, download progress bars for on-demand cloud PDFs, and inline toast notifications without visual clutter.

### Guardrails (Do Not Break)
* **Do NOT** introduce marketing hero banners, bottom mobile tab bars, heavy colorful gradients, or floating multi-color SaaS dashboards.
* **Do NOT** remove the `84px` traffic-light clearance in `.sidebar-bar` / focus `.reader-bar`.
* **Do NOT** replace the Serif reading typography (`--serif`) with generic sans-serif on paper titles or abstracts.
* **Do NOT** add an embedded AI chat sidebar in the main reader (Quillore intentionally stays focused on reading, annotating, and note-taking; agent workflows run externally via `quillore` CLI / Aureways).
* **Keep CSS implementable** with clean CSS custom properties and Preact components (no Tailwind runtime assumptions required when translating back to `WebApp/src/styles.css`).
