import test from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { resolve } from "node:path"

const WEB_SRC = resolve(import.meta.dirname, "../src")
const stylesCss = readFileSync(resolve(WEB_SRC, "styles.css"), "utf8")
const settingsCss = readFileSync(resolve(WEB_SRC, "components/settings/settings.css"), "utf8")
const menusModalsCss = readFileSync(resolve(WEB_SRC, "components/menus-modals.css"), "utf8")
const notionNoteCss = readFileSync(resolve(WEB_SRC, "components/notion-note.css"), "utf8")
const readerInspectorCss = readFileSync(resolve(WEB_SRC, "components/reader-inspector.css"), "utf8")
const annotationsCss = readFileSync(resolve(WEB_SRC, "components/annotations.css"), "utf8")
const appTsx = readFileSync(resolve(WEB_SRC, "app.tsx"), "utf8")
const topicDeskTsx = readFileSync(resolve(WEB_SRC, "components/TopicDesk.tsx"), "utf8")
const readerTsx = readFileSync(resolve(WEB_SRC, "components/Reader.tsx"), "utf8")
const deskInspectorTsx = readFileSync(resolve(WEB_SRC, "components/DeskInspector.tsx"), "utf8")
const companionPaneTsx = readFileSync(resolve(WEB_SRC, "components/CompanionPane.tsx"), "utf8")
const digestCardGridTsx = readFileSync(resolve(WEB_SRC, "components/DigestCardGrid.tsx"), "utf8")
const pdfViewTsx = readFileSync(resolve(WEB_SRC, "components/PdfView.tsx"), "utf8")
const pdfJsStageTsx = readFileSync(resolve(WEB_SRC, "components/PdfJsStage.tsx"), "utf8")
const pdfOutlinePanelTsx = readFileSync(resolve(WEB_SRC, "components/PdfOutlinePanel.tsx"), "utf8")
const slideOverDrawerTsx = readFileSync(resolve(WEB_SRC, "components/SlideOverDrawer.tsx"), "utf8")
const conflictsModalTsx = readFileSync(resolve(WEB_SRC, "components/ConflictsModal.tsx"), "utf8")

function extractBlock(css: string, startMarker: string): string {
  const idx = css.indexOf(startMarker)
  assert.notEqual(idx, -1, `Expected to find block starting with ${startMarker}`)
  const open = css.indexOf("{", idx)
  let depth = 0
  for (let i = open; i < css.length; i++) {
    if (css[i] === "{") depth++
    else if (css[i] === "}") {
      depth--
      if (depth === 0) return css.slice(open + 1, i)
    }
  }
  throw new Error(`Unclosed block for ${startMarker}`)
}

test("styles.css defines narrow-viewport reflow breakpoint below 640px for browse, desk, and studio", () => {
  const narrowBlock = extractBlock(stylesCss, "@media (max-width: 640px)")

  const appBrowse = extractBlock(narrowBlock, ".app.browse {")
  assert.match(appBrowse, /grid-template-columns:\s*minmax\(0,\s*1fr\)/)

  const paneResizer = extractBlock(narrowBlock, ".pane-resizer {")
  assert.match(paneResizer, /display:\s*none/)

  const deskHeader = extractBlock(narrowBlock, ".desk-header {")
  assert.match(deskHeader, /height:\s*auto/)
  assert.match(deskHeader, /flex-wrap:\s*wrap/)
  assert.match(deskHeader, /overflow:\s*visible/)

  const deskControls = extractBlock(narrowBlock, ".desk-controls {")
  assert.match(deskControls, /flex-wrap:\s*wrap/)
  assert.match(deskControls, /min-width:\s*0/)

  const deskSearch = extractBlock(narrowBlock, ".desk-search {")
  assert.match(deskSearch, /min-width:\s*0/)

  // Narrow viewport keeps desk-main-col uncollapsed and routes inspector through SlideOverDrawer
  assert.doesNotMatch(narrowBlock, /\.desk-workspace\s*\{/)
  assert.doesNotMatch(narrowBlock, /\.desk-main-col\s*\{/)
  assert.doesNotMatch(narrowBlock, /\.desk-inspector\s*\{[\s\S]*?position:\s*static/)
  assert.doesNotMatch(narrowBlock, /\.sidebar\s*\{[\s\S]*?max-height:\s*36vh/)

  const deskInspectorResizer = extractBlock(narrowBlock, ".desk-inspector-resizer {")
  assert.match(deskInspectorResizer, /display:\s*none/)

  const deskInspectorDrawer = extractBlock(narrowBlock, ".desk-inspector.is-drawer {")
  assert.match(deskInspectorDrawer, /width:\s*min\(420px,\s*100%\)/)

  const paperRow = extractBlock(narrowBlock, ".paper-row {")
  assert.match(paperRow, /flex-wrap:\s*wrap/)

  const paperRowMeta = extractBlock(narrowBlock, ".paper-row-meta {")
  assert.match(paperRowMeta, /flex:\s*1\s+0\s+100%/)

  const paperRowTitles = extractBlock(narrowBlock, ".paper-row-title-line,\n  .paper-row-title-btn {")
  assert.match(paperRowTitles, /white-space:\s*normal/)
  assert.match(paperRowTitles, /overflow-wrap:\s*anywhere/)

  const paperRowAuthor = extractBlock(narrowBlock, ".paper-row-author {")
  assert.match(paperRowAuthor, /white-space:\s*normal/)
  assert.match(paperRowAuthor, /overflow-wrap:\s*anywhere/)

  const batchBar = extractBlock(narrowBlock, ".batch-bar {")
  assert.match(batchBar, /position:\s*static/)
  assert.match(batchBar, /width:\s*100%/)

  const notesPillScroll = extractBlock(narrowBlock, ".notes-pill-scroll {")
  assert.match(notesPillScroll, /flex-wrap:\s*wrap/)
  assert.match(notesPillScroll, /overflow-x:\s*visible/)

  const notesPillTablist = extractBlock(narrowBlock, ".notes-pill-tablist {")
  assert.match(notesPillTablist, /flex-wrap:\s*wrap/)

  const studioTopbar = extractBlock(narrowBlock, ".studio-topbar {")
  assert.match(studioTopbar, /flex-wrap:\s*wrap/)
  assert.match(studioTopbar, /padding:\s*6px\s+max\(12px,\s*var\(--titlebar-inset-end\)\)\s+6px\s+max\(12px,\s*var\(--titlebar-inset-start\)\)/)

  // Narrow viewport keeps studio-body horizontal and routes CompanionPane through SlideOverDrawer
  assert.doesNotMatch(narrowBlock, /\.studio-body\s*\{[\s\S]*?flex-direction:\s*column/)
  assert.doesNotMatch(narrowBlock, /\.companion-pane\s*\{[\s\S]*?position:\s*static/)

  const companionResizer = extractBlock(narrowBlock, ".companion-resizer {")
  assert.match(companionResizer, /display:\s*none/)

  const companionDrawer = extractBlock(narrowBlock, ".companion-pane.is-drawer {")
  assert.match(companionDrawer, /width:\s*min\(420px,\s*100%\)/)
  assert.match(companionDrawer, /max-width:\s*100%/)
  assert.match(companionDrawer, /height:\s*100%/)
})

test("styles.css applies 1060px desk drawer media query down to the narrowest supported width", () => {
  assert.doesNotMatch(stylesCss, /@media\s*\(min-width:\s*641px\)\s*and\s*\(max-width:\s*1060px\)/)
  const drawerBand = extractBlock(stylesCss, "@media (max-width: 1060px)")
  assert.match(drawerBand, /\.desk-inspector\s*\{[\s\S]*?position:\s*absolute/)
  assert.match(drawerBand, /\.desk-inspector-resizer\s*\{[\s\S]*?display:\s*none/)
})

test("settings.css stacks settings modal into a single column with wrapping nav and headers below 640px", () => {
  const narrowBlock = extractBlock(settingsCss, "@media (max-width: 640px)")

  const backdrop = extractBlock(narrowBlock, ".settings-backdrop {")
  assert.match(backdrop, /padding:\s*8px/)

  const win = extractBlock(narrowBlock, ".settings-window {")
  assert.match(win, /width:\s*100%/)
  assert.match(win, /grid-template-columns:\s*minmax\(0,\s*1fr\)/)
  assert.match(win, /grid-template-rows:\s*auto\s+minmax\(0,\s*1fr\)/)

  const nav = extractBlock(narrowBlock, ".settings-nav {")
  assert.match(nav, /flex-direction:\s*row/)
  assert.match(nav, /flex-wrap:\s*wrap/)

  const head = extractBlock(narrowBlock, ".settings-head {")
  assert.match(head, /flex-wrap:\s*wrap/)

  const content = extractBlock(narrowBlock, ".settings-content {")
  assert.match(content, /padding:\s*12px/)
})

test("notion-note.css wraps note formatting toolbar by default across all pane widths", () => {
  const baseToolbar = extractBlock(notionNoteCss, ".notion-workspace .notion-toolbar {")
  assert.match(baseToolbar, /flex-wrap:\s*wrap/)
  assert.match(baseToolbar, /overflow-x:\s*visible/)
  assert.match(baseToolbar, /row-gap:\s*4px/)
  assert.doesNotMatch(baseToolbar, /overflow-x:\s*auto/)
  assert.doesNotMatch(notionNoteCss, /\.notion-workspace\s+\.notion-toolbar::-webkit-scrollbar/)

  const narrowBlock = extractBlock(notionNoteCss, "@media (max-width: 640px)")
  const narrowToolbar = extractBlock(narrowBlock, ".notion-workspace .notion-toolbar {")
  assert.match(narrowToolbar, /padding:\s*5px\s+10px/)
})

test("menus-modals.css stacks modal grids to single column and tightens padding below 520px", () => {
  const narrowBlock = extractBlock(menusModalsCss, "@media (max-width: 520px)")

  const backdrop = extractBlock(narrowBlock, ".modal-backdrop {")
  assert.match(backdrop, /padding:\s*10px/)

  const body = extractBlock(narrowBlock, ".modal-body {")
  assert.match(body, /padding:\s*14px\s+12px\s+16px/)

  const grids = extractBlock(narrowBlock, ".modal-grid-2,\n  .modal-grid-3 {")
  assert.match(grids, /grid-template-columns:\s*1fr/)
})

test("layout components suppress inline width overrides on narrow viewports", () => {
  assert.match(appTsx, /useNarrowViewport\(\)/)
  assert.match(appTsx, /!isNarrowViewport\s*&&\s*(?:sidebarWidth\.value|effectiveSidebarWidth)\s*!==\s*null/)

  assert.match(topicDeskTsx, /useNarrowViewport\(\)/)
  assert.match(
    topicDeskTsx,
    /if\s*\(isDrawer\s*\|\|\s*isNarrowViewport\)\s*\{[\s\S]*?removeProperty\("--desk-inspector-w"\)/,
  )
  assert.doesNotMatch(topicDeskTsx, /<DeskInspector[\s\S]*?style=\{[\s\S]*?width:/)

  assert.match(readerTsx, /useNarrowViewport\(\)/)
  assert.match(readerTsx, /style=\{isNarrowViewport\s*\?\s*undefined\s*:\s*\{\s*"--companion-w":/)
  assert.match(
    readerTsx,
    /<SlideOverDrawer[\s\S]*?panelStyle=\{\s*isCompanionDrawer\s*&&\s*!isNarrowViewport\s*\?\s*\{\s*"--companion-w":\s*`\$\{effectiveCompanionWidth\}px`\s*\}\s*:\s*undefined\s*\}/,
  )
  assert.match(readerTsx, /width=\{isNarrowViewport\s*\?\s*null\s*:\s*(?:currentCompanionWidth|effectiveCompanionWidth)\}/)

  assert.doesNotMatch(companionPaneTsx, /<aside\b/)
})

test("SlideOverDrawer unifies drawer focus management, DigestCardGrid uses isDeskInspectorVisible, and PdfView occludes on companion drawer", () => {
  // SlideOverDrawer uses useModalFocus and handleBackdropMouseDown, applying dialog ARIA only when asDrawer is true
  assert.match(slideOverDrawerTsx, /useModalFocus\(/)
  assert.match(slideOverDrawerTsx, /open:\s*open\s*&&\s*asDrawer/)
  assert.match(slideOverDrawerTsx, /handleBackdropMouseDown\(/)
  assert.match(slideOverDrawerTsx, /role=\{asDrawer\s*\?\s*"dialog"\s*:\s*undefined\}/)
  assert.match(slideOverDrawerTsx, /aria-modal=\{asDrawer\s*\?\s*"true"\s*:\s*undefined\}/)
  assert.match(slideOverDrawerTsx, /tabIndex=\{asDrawer\s*\?\s*-1\s*:\s*undefined\}/)
  assert.match(slideOverDrawerTsx, /"drawer-inline-host"/)
  assert.match(slideOverDrawerTsx, /hidden=\{!(?:open|isVisible)\}|hidden=\{hidden\}/)

  const inlineHost = extractBlock(stylesCss, ".drawer-inline-host {")
  assert.match(inlineHost, /display:\s*contents/)
  const hiddenHost = extractBlock(stylesCss, ".drawer-backdrop[hidden],\n.drawer-inline-host[hidden] {")
  assert.match(hiddenHost, /display:\s*none/)

  // Drawer entry animations use backwards fill-mode so no transform remains after entry,
  // while exit animations keep both so closing drawers stay off-screen until unmounted.
  const deskDrawer = extractBlock(stylesCss, ".desk-inspector.is-drawer {")
  assert.match(deskDrawer, /animation:\s*drawerSlideIn\s+var\(--dur-moderate\)\s+var\(--ease-enter-snappy\)\s+backwards/)
  const deskDrawerClosing = extractBlock(stylesCss, '.desk-inspector.is-drawer[data-state="closing"] {')
  assert.match(deskDrawerClosing, /animation:\s*drawerSlideOut\s+var\(--dur-basic\)\s+var\(--ease-exit-snappy\)\s+both/)
  const companionDrawer = extractBlock(stylesCss, ".companion-pane.is-drawer {")
  assert.match(companionDrawer, /animation:\s*drawerSlideIn\s+var\(--dur-moderate\)\s+var\(--ease-enter-snappy\)\s+backwards/)
  const companionDrawerClosing = extractBlock(stylesCss, '.companion-pane.is-drawer[data-state="closing"] {')
  assert.match(companionDrawerClosing, /animation:\s*drawerSlideOut\s+var\(--dur-basic\)\s+var\(--ease-exit-snappy\)\s+both/)

  // App, TopicDesk, and Reader route drawers through SlideOverDrawer
  assert.match(appTsx, /<SlideOverDrawer[\s\S]*?panelClassName="sidebar-drawer-panel"/)
  assert.match(topicDeskTsx, /<SlideOverDrawer[\s\S]*?panelClassName="desk-inspector is-drawer"/)
  assert.match(
    readerTsx,
    /<SlideOverDrawer[\s\S]*?asDrawer=\{isCompanionDrawer\}[\s\S]*?keepMounted[\s\S]*?panelClassName="companion-pane is-drawer"[\s\S]*?inlinePanelClassName="companion-pane"/,
  )
  // Reader hosts CompanionPane in a single SlideOverDrawer slot (no conditional remount branch)
  assert.equal((readerTsx.match(/<CompanionPane\b/g) ?? []).length, 1)
  assert.equal((readerTsx.match(/<SlideOverDrawer\b/g) ?? []).length, 1)

  // Reader delegates companion drag lifecycle and cleanup to usePaneResizeDrag
  assert.match(readerTsx, /usePaneResizeDrag\(\{[\s\S]*?containerRef:\s*studioBodyRef[\s\S]*?cssVar:\s*"--companion-w"[\s\S]*?disabled:\s*!showCompanionResizer/)

  // Docked/stacked DeskInspector and CompanionPane omit dialog ARIA attributes
  assert.doesNotMatch(deskInspectorTsx, /role="dialog"|role=\{/)
  assert.doesNotMatch(deskInspectorTsx, /aria-modal=/)
  assert.doesNotMatch(companionPaneTsx, /role="dialog"|role=\{/)
  assert.doesNotMatch(companionPaneTsx, /aria-modal=/)

  // app.tsx delegates drawer Escape dismissal to modalStack
  assert.doesNotMatch(appTsx, /companionDrawerMode\.value\s*&&\s*companionDrawerOpen\.value/)
  assert.doesNotMatch(appTsx, /deskDrawerMode\.value\s*&&\s*deskDrawerOpen\.value/)

  // DigestCardGrid uses isDeskInspectorVisible() instead of raw deskInspectorOpen.value
  assert.doesNotMatch(digestCardGridTsx, /\bdeskInspectorOpen\b/)
  assert.match(digestCardGridTsx, /isDeskInspectorVisible\(\)/)

  // PdfView occludes native PDF view when companion drawer is open and tracks isCompanionVisible()
  assert.match(pdfViewTsx, /isCompanionDrawerOpen\(\)/)
  assert.match(pdfViewTsx, /isCompanionVisible\(\)/)
  assert.match(pdfViewTsx, /const occluded =[\s\S]*?companionDrawer/)
  assert.match(pdfViewTsx, /\[\s*phase,\s*occluded,\s*outlineOpen,\s*findOpen,\s*companion,\s*companionDrawer/)
})

test("styles.css routes header insets through CSS variables across platforms and viewports", () => {
  assert.match(stylesCss, /:root\s*\{\s*--titlebar-inset-start:\s*84px;\s*--titlebar-inset-end:\s*12px;\s*\}/)

  const fullscreenInsets = extractBlock(stylesCss, 'html[data-fullscreen="true"] {')
  assert.match(fullscreenInsets, /--titlebar-inset-start:\s*14px;/)

  const platformInsets = extractBlock(stylesCss, 'html[data-platform="windows"],\nhtml[data-platform="linux"] {')
  assert.match(platformInsets, /--titlebar-inset-start:\s*12px;/)
  assert.match(platformInsets, /--titlebar-inset-end:\s*12px;/)

  const overlayInsets = extractBlock(stylesCss, 'html[data-titlebar-overlay="true"] {')
  assert.match(overlayInsets, /--titlebar-inset-end:\s*140px;/)

  const sidebarBar = extractBlock(stylesCss, ".sidebar-bar {")
  assert.match(sidebarBar, /padding-left:\s*var\(--titlebar-inset-start\)/)
  assert.match(sidebarBar, /padding-right:\s*10px/)
  assert.doesNotMatch(sidebarBar, /--titlebar-inset-end/)

  const deskHeader = extractBlock(stylesCss, ".desk-header {")
  assert.match(deskHeader, /padding-right:\s*max\(14px,\s*var\(--titlebar-inset-end\)\)/)

  const deskHeaderTrafficPad = extractBlock(stylesCss, ".desk-header.traffic-pad {")
  assert.match(deskHeaderTrafficPad, /padding-left:\s*var\(--titlebar-inset-start\)/)

  const studioTopbar = extractBlock(stylesCss, ".studio-topbar {")
  assert.match(studioTopbar, /padding:\s*0\s+var\(--titlebar-inset-end\)\s+0\s+var\(--titlebar-inset-start\)/)

  // High-specificity platform selectors must not override header padding or shadow @media (max-width: 640px).
  assert.doesNotMatch(stylesCss, /html\[data-platform="(?:windows|linux)"\]\s+\.sidebar-bar/)
  assert.doesNotMatch(stylesCss, /html\[data-platform="(?:windows|linux)"\]\s+\.desk-header\.traffic-pad/)

  // Studio responsive breakpoints must be ordered 900px -> 720px -> 640px so narrower rules win.
  const studio900Idx = stylesCss.lastIndexOf("@media (max-width: 900px)")
  const studio720Idx = stylesCss.indexOf("@media (max-width: 720px)")
  const narrow640Idx = stylesCss.indexOf("@media (max-width: 640px)")
  assert.ok(studio900Idx !== -1 && studio720Idx !== -1 && narrow640Idx !== -1)
  assert.ok(studio900Idx < studio720Idx, "Expected @media (max-width: 900px) before @media (max-width: 720px)")
  assert.ok(studio720Idx < narrow640Idx, "Expected @media (max-width: 720px) before @media (max-width: 640px)")

  const studio900Block = extractBlock(stylesCss.slice(studio900Idx), "@media (max-width: 900px)")
  const studio900Topbar = extractBlock(studio900Block, ".studio-topbar {")
  assert.match(studio900Topbar, /padding:\s*6px\s+var\(--titlebar-inset-end\)\s+6px\s+var\(--titlebar-inset-start\)/)

  const studio720Block = extractBlock(stylesCss.slice(studio720Idx), "@media (max-width: 720px)")
  const studio720Topbar = extractBlock(studio720Block, ".studio-topbar {")
  assert.match(studio720Topbar, /padding:\s*6px\s+max\(12px,\s*var\(--titlebar-inset-end\)\)\s+6px\s+max\(12px,\s*var\(--titlebar-inset-start\)\)/)

  const narrow640Block = extractBlock(stylesCss, "@media (max-width: 640px)")
  const narrowSidebarBar = extractBlock(narrow640Block, ".sidebar-bar {")
  assert.match(narrowSidebarBar, /padding-left:\s*max\(12px,\s*var\(--titlebar-inset-start\)\)/)
  assert.match(narrowSidebarBar, /padding-right:\s*max\(12px,\s*var\(--titlebar-inset-end\)\)/)

  const narrowDeskHeader = extractBlock(narrow640Block, ".desk-header {")
  assert.match(narrowDeskHeader, /padding:\s*8px\s+max\(12px,\s*var\(--titlebar-inset-end\)\)\s+8px\s+max\(12px,\s*var\(--titlebar-inset-start\)\)/)

  const narrowDeskTrafficPad = extractBlock(narrow640Block, ".desk-header.traffic-pad {")
  assert.match(narrowDeskTrafficPad, /padding-left:\s*max\(12px,\s*var\(--titlebar-inset-start\)\)/)
})

test("ConflictsModal uses .modal-window surface, busy guard, and single-column narrow reflow below 640px", () => {
  assert.match(conflictsModalTsx, /import\s+["']\.\/menus-modals\.css["']/)
  assert.match(conflictsModalTsx, /dialogClassName="modal-window conflicts-modal"/)
  assert.doesNotMatch(conflictsModalTsx, /\bmodal-panel\b/)
  assert.match(conflictsModalTsx, /dismissDisabled=\{busy\}/)
  assert.match(conflictsModalTsx, /aria-label=\{t\("close"\)\}[\s\S]*?disabled=\{busy\}/)

  const desktopConflictsModal = extractBlock(stylesCss, ".modal-window.conflicts-modal {")
  assert.match(desktopConflictsModal, /width:\s*min\(880px,\s*94vw\)/)

  const narrowBlock = extractBlock(stylesCss, "@media (max-width: 640px)")

  const narrowConflictsModal = extractBlock(narrowBlock, ".modal-window.conflicts-modal {")
  assert.match(narrowConflictsModal, /width:\s*min\(100%,\s*calc\(100vw\s*-\s*20px\)\)/)
  assert.match(narrowConflictsModal, /max-height:\s*calc\(100vh\s*-\s*20px\)/)

  const narrowSplit = extractBlock(narrowBlock, ".conflicts-split {")
  assert.match(narrowSplit, /grid-template-columns:\s*minmax\(0,\s*1fr\)/)

  const narrowList = extractBlock(narrowBlock, ".conflicts-list {")
  assert.match(narrowList, /max-height:\s*/)
  assert.match(narrowList, /border-right:\s*0/)
  assert.match(narrowList, /border-bottom:\s*0\.5px\s+solid\s+var\(--hairline\)/)

  const narrowDiffGrid = extractBlock(narrowBlock, ".conflict-diff-grid {")
  assert.match(narrowDiffGrid, /grid-template-columns:\s*minmax\(0,\s*1fr\)/)

  const narrowActions = extractBlock(narrowBlock, ".conflict-actions {")
  assert.match(narrowActions, /flex-wrap:\s*wrap/)
})

test("PDF outline unifies into shared PdfOutlinePanel routed through SlideOverDrawer with narrow occlusion and forced-colors border", () => {
  // Shared PdfOutlinePanel routes through SlideOverDrawer with collapsible branches, close button, and auto-close in drawer mode
  assert.match(
    pdfOutlinePanelTsx,
    /<SlideOverDrawer[\s\S]*?asDrawer=\{asDrawer\}[\s\S]*?panelClassName="pdf-outline-sidebar is-drawer"[\s\S]*?inlinePanelClassName="pdf-outline-sidebar"/,
  )
  assert.match(pdfOutlinePanelTsx, /aria-expanded=\{!isCollapsed\}/)
  assert.match(pdfOutlinePanelTsx, /label=\{t\("hideOutline"\)\}/)
  assert.match(pdfOutlinePanelTsx, /if\s*\(asDrawer\)\s*\{\s*onClose\(\)/)
  assert.doesNotMatch(pdfOutlinePanelTsx, /role="dialog"|aria-modal=/)

  // Both PdfView and PdfJsStage route their outlines through PdfOutlinePanel using useNarrowViewport()
  assert.match(pdfViewTsx, /useNarrowViewport\(\)/)
  assert.match(pdfViewTsx, /<PdfOutlinePanel[\s\S]*?asDrawer=\{isNarrowViewport\}/)
  assert.doesNotMatch(pdfViewTsx, /\bOutlineSidebar\b/)

  assert.match(pdfJsStageTsx, /useNarrowViewport\(\)/)
  assert.match(pdfJsStageTsx, /<PdfOutlinePanel[\s\S]*?asDrawer=\{isNarrowViewport\}/)
  assert.doesNotMatch(pdfJsStageTsx, /\bOutlineTree\b/)
  assert.doesNotMatch(pdfJsStageTsx, /pdf-js-outline-drawer/)

  // PdfView occludes native PDF surface when narrow-viewport outline drawer is open
  assert.match(pdfViewTsx, /const outlineDrawer =[\s\S]*?outlineOpen[\s\S]*?isNarrowViewport/)
  assert.match(pdfViewTsx, /const occluded =[\s\S]*?outlineDrawer/)
  assert.match(
    pdfViewTsx,
    /\[\s*phase,\s*occluded,\s*outlineOpen,\s*findOpen,\s*companion,\s*companionDrawer,\s*outlineDrawer/,
  )

  // reader-inspector.css defines left-aligned bounded slide-over drawer styles and annotations.css removes duplicate outline rules
  const outlineDrawer = extractBlock(readerInspectorCss, ".pdf-outline-sidebar.is-drawer {")
  assert.match(outlineDrawer, /position:\s*absolute/)
  assert.match(outlineDrawer, /left:\s*0/)
  assert.match(outlineDrawer, /width:\s*min\(280px,\s*88vw\)/)
  assert.match(outlineDrawer, /max-width:\s*100%/)

  const outlineDrawerClosing = extractBlock(readerInspectorCss, '.pdf-outline-sidebar.is-drawer[data-state="closing"] {')
  assert.match(outlineDrawerClosing, /pointer-events:\s*none/)

  assert.doesNotMatch(annotationsCss, /\.pdf-js-outline-/)

  // styles.css defines forced-colors right border and reduced-motion override for the outline drawer
  const forcedColors = extractBlock(stylesCss, "@media (forced-colors: active)")
  const forcedOutlineDrawer = extractBlock(forcedColors, ".pdf-outline-sidebar.is-drawer {")
  assert.match(forcedOutlineDrawer, /border-right:\s*1px\s+solid\s+CanvasText/)

  const reducedMotion = extractBlock(stylesCss, "@media (prefers-reduced-motion: reduce)")
  assert.match(reducedMotion, /\.pdf-outline-sidebar\.is-drawer/)
})

