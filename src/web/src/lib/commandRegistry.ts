import { bridgeAvailable, callBridge } from "../bridge"
import { openAddItemModal, openEditItemModal, showEditToast } from "../edit-state"
import { t, type MessageKey } from "../i18n"
import { bibtex, citeKey, isVirtualCollection } from "../library"
import {
  openCompanionTab,
  openSettings,
  outlineSidebarOpen,
  selectCollection,
  selectedCollectionKey,
  setDeskView,
  setOutlineSidebarOpen,
  standaloneMode,
  studioItem,
  studioPdfState,
  toggleCompanionPane,
  toggleDeskInspector,
  toggleSidebar,
} from "../state"
import type { LibraryItem } from "../types"
import { copyToClipboard } from "./clipboard"
import { getPdfController, invokePdfController, type PdfControllerCapabilities } from "./pdfController"
import { formatShortcut } from "./platform"

export type CommandCategory = "library" | "view" | "navigation" | "reader" | "citation"

export type CommandIcon =
  | "plus"
  | "sync"
  | "focus"
  | "settings"
  | "search"
  | "outline"
  | "companion"
  | "info"
  | "note"
  | "zoom"
  | "display"
  | "crop"
  | "tone"
  | "rotate"
  | "copy"
  | "edit"
  | "inspector"
  | "list"
  | "cards"
  | "books"
  | "book-open"
  | "tray"

export type CommandContext = {
  isStandalone: boolean
  selectedCollectionKey: string
  studioItem: LibraryItem | null
  pdfReady: boolean
  pdfCapabilities: PdfControllerCapabilities
}

export type CommandDefinition = {
  id: string
  labelKey: MessageKey
  keywords: readonly string[]
  shortcut?: () => string
  icon: CommandIcon
  category: CommandCategory
  isAvailable: (ctx: CommandContext) => boolean
  run: (ctx: CommandContext) => void
}

export type ResolvedCommand = {
  id: string
  label: string
  keywords: readonly string[]
  shortcut?: string
  icon: CommandIcon
  category: CommandCategory
  run: () => void
}

export type ScoredCommand = {
  command: ResolvedCommand
  score: number
}

const DEFAULT_CAPABILITIES: PdfControllerCapabilities = {
  autoCrop: false,
  areaSelect: false,
}

export function buildCommandContext(overrides?: Partial<CommandContext>): CommandContext {
  const controller = getPdfController()
  return {
    isStandalone: overrides?.isStandalone ?? standaloneMode.value,
    selectedCollectionKey: overrides?.selectedCollectionKey ?? selectedCollectionKey.value,
    studioItem: overrides?.studioItem !== undefined ? overrides.studioItem : studioItem.value,
    pdfReady: overrides?.pdfReady ?? studioPdfState.value.phase === "ready",
    pdfCapabilities: overrides?.pdfCapabilities ?? controller?.capabilities ?? DEFAULT_CAPABILITIES,
  }
}

export const COMMAND_REGISTRY: readonly CommandDefinition[] = [
  // Standalone Reader — PDF-dependent commands
  {
    id: "reader-find-in-pdf",
    labelKey: "commandPaletteActionFindInPdf",
    keywords: ["find", "find in pdf", "search pdf", "page find", "查找", "页内查找", "搜索"],
    shortcut: () => formatShortcut(["mod", "F"]),
    icon: "search",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone && ctx.pdfReady,
    run: () => {
      window.dispatchEvent(new CustomEvent("quillore:pdf-find"))
    },
  },
  {
    id: "reader-toggle-outline",
    labelKey: "commandPaletteActionToggleOutline",
    keywords: ["outline", "toc", "table of contents", "bookmarks", "toggle outline", "目录", "大纲", "书签"],
    icon: "outline",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone && ctx.pdfReady,
    run: () => {
      setOutlineSidebarOpen(!outlineSidebarOpen.value)
    },
  },
  {
    id: "reader-toggle-companion",
    labelKey: "commandPaletteActionToggleCompanion",
    keywords: ["companion", "toggle companion", "side pane", "notes pane", "伴读", "伴读栏", "切换伴读栏"],
    shortcut: () => formatShortcut(["mod", "\\"]),
    icon: "companion",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone,
    run: () => {
      toggleCompanionPane()
    },
  },
  {
    id: "reader-companion-overview",
    labelKey: "commandPaletteActionCompanionOverview",
    keywords: ["overview", "companion overview", "abstract", "info", "概览", "伴读概览", "摘要"],
    shortcut: () => formatShortcut(["mod", "2"]),
    icon: "info",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone,
    run: () => {
      openCompanionTab("overview")
    },
  },
  {
    id: "reader-companion-notes",
    labelKey: "commandPaletteActionCompanionNotes",
    keywords: ["notes", "companion notes", "markdown", "annotations", "笔记", "伴读笔记", "批注"],
    shortcut: () => formatShortcut(["mod", "3"]),
    icon: "note",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone,
    run: () => {
      openCompanionTab("notes")
    },
  },
  {
    id: "reader-zoom-in",
    labelKey: "zoomIn",
    keywords: ["zoom", "zoom in", "enlarge", "bigger", "放大", "缩放"],
    icon: "zoom",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone && ctx.pdfReady,
    run: () => {
      void invokePdfController("zoom", (ctrl) => ctrl.zoom({ action: "in" }))
    },
  },
  {
    id: "reader-zoom-out",
    labelKey: "zoomOut",
    keywords: ["zoom", "zoom out", "shrink", "smaller", "缩小", "缩放"],
    icon: "zoom",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone && ctx.pdfReady,
    run: () => {
      void invokePdfController("zoom", (ctrl) => ctrl.zoom({ action: "out" }))
    },
  },
  {
    id: "reader-zoom-actual",
    labelKey: "resetZoom100",
    keywords: ["zoom", "actual size", "100%", "reset zoom", "重置缩放", "实际大小", "原始大小"],
    icon: "zoom",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone && ctx.pdfReady,
    run: () => {
      void invokePdfController("zoom", (ctrl) => ctrl.zoom({ mode: "actual" }))
    },
  },
  {
    id: "reader-zoom-fit-width",
    labelKey: "fitWidth",
    keywords: ["zoom", "fit width", "width", "适合宽度", "适应宽度"],
    icon: "zoom",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone && ctx.pdfReady,
    run: () => {
      void invokePdfController("zoom", (ctrl) => ctrl.zoom({ mode: "fit-width" }))
    },
  },
  {
    id: "reader-zoom-fit-page",
    labelKey: "fitPage",
    keywords: ["zoom", "fit page", "whole page", "适合整页", "适应页面"],
    icon: "zoom",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone && ctx.pdfReady,
    run: () => {
      void invokePdfController("zoom", (ctrl) => ctrl.zoom({ mode: "fit-page" }))
    },
  },
  {
    id: "reader-display-single",
    labelKey: "pdfDisplaySingle",
    keywords: ["single page", "display mode", "continuous", "one page", "单页", "单页连续", "显示模式"],
    icon: "display",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone && ctx.pdfReady,
    run: () => {
      void invokePdfController("setViewOptions", (ctrl) => ctrl.setViewOptions({ displayMode: "single" }))
    },
  },
  {
    id: "reader-display-two-up",
    labelKey: "pdfDisplayTwoUp",
    keywords: ["two up", "two-up", "two pages", "spread", "double page", "display mode", "双页", "双页并排"],
    icon: "display",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone && ctx.pdfReady,
    run: () => {
      void invokePdfController("setViewOptions", (ctrl) => ctrl.setViewOptions({ displayMode: "twoUp" }))
    },
  },
  {
    id: "reader-auto-crop",
    labelKey: "autoCropMargins",
    keywords: ["crop", "auto crop", "margins", "arxiv", "裁白边", "智能裁白边", "去水印"],
    icon: "crop",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone && ctx.pdfReady && ctx.pdfCapabilities.autoCrop,
    run: () => {
      void invokePdfController("setViewOptions", (ctrl) =>
        ctrl.setViewOptions({ autoCrop: !(studioPdfState.value.autoCrop === true) }),
      )
    },
  },
  {
    id: "reader-area-select",
    labelKey: "commandPaletteActionAreaSelect",
    keywords: ["area select", "figure crop", "screenshot", "capture", "框选", "矩形框选", "截图"],
    shortcut: () => formatShortcut(["mod", "shift", "A"]),
    icon: "crop",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone && ctx.pdfReady && ctx.pdfCapabilities.areaSelect,
    run: () => {
      void invokePdfController("setViewOptions", (ctrl) =>
        ctrl.setViewOptions({ areaSelectMode: !studioPdfState.value.areaSelectMode }),
      )
    },
  },
  {
    id: "reader-tone-warm-matte",
    labelKey: "paperToneWarmMatte",
    keywords: ["paper tone", "tone", "warm", "warm matte", "sepia", "eye care", "暖灰", "护眼", "纸面"],
    icon: "tone",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone && ctx.pdfReady,
    run: () => {
      void invokePdfController("setViewOptions", (ctrl) => ctrl.setViewOptions({ paperTone: "warmMatte" }))
    },
  },
  {
    id: "reader-tone-pure-white",
    labelKey: "paperTonePureWhite",
    keywords: ["paper tone", "tone", "white", "pure white", "light", "纯白", "原始纯白", "纸面"],
    icon: "tone",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone && ctx.pdfReady,
    run: () => {
      void invokePdfController("setViewOptions", (ctrl) => ctrl.setViewOptions({ paperTone: "pureWhite" }))
    },
  },
  {
    id: "reader-tone-smart-dark",
    labelKey: "paperToneSmartDark",
    keywords: ["paper tone", "tone", "dark", "smart dark", "night", "invert", "深色", "深空", "夜间", "智能反色"],
    icon: "tone",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone && ctx.pdfReady,
    run: () => {
      void invokePdfController("setViewOptions", (ctrl) => ctrl.setViewOptions({ paperTone: "smartDark" }))
    },
  },
  {
    id: "reader-rotate-left",
    labelKey: "rotateLeft",
    keywords: ["rotate", "rotate left", "counterclockwise", "向左旋转", "左旋", "旋转"],
    icon: "rotate",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone && ctx.pdfReady,
    run: () => {
      void invokePdfController("setViewOptions", (ctrl) => ctrl.setViewOptions({ rotateDelta: -90 }))
    },
  },
  {
    id: "reader-rotate-right",
    labelKey: "rotateRight",
    keywords: ["rotate", "rotate right", "clockwise", "向右旋转", "右旋", "旋转"],
    icon: "rotate",
    category: "reader",
    isAvailable: (ctx) => ctx.isStandalone && ctx.pdfReady,
    run: () => {
      void invokePdfController("setViewOptions", (ctrl) => ctrl.setViewOptions({ rotateDelta: 90 }))
    },
  },

  // Standalone Reader — Item-level commands (work even without a ready PDF)
  {
    id: "reader-copy-bibtex",
    labelKey: "copyBibtex",
    keywords: ["bibtex", "copy bibtex", "citation", "cite", "复制 bibtex", "引用"],
    icon: "copy",
    category: "citation",
    isAvailable: (ctx) => ctx.isStandalone && ctx.studioItem !== null,
    run: (ctx) => {
      if (!ctx.studioItem) return
      void copyToClipboard(bibtex(ctx.studioItem))
      showEditToast(t("copied"))
    },
  },
  {
    id: "reader-copy-cite-key",
    labelKey: "copyCiteKey",
    keywords: ["cite", "cite key", "latex", "copy cite key", "citation", "引用键", "复制引用键"],
    icon: "copy",
    category: "citation",
    isAvailable: (ctx) => ctx.isStandalone && ctx.studioItem !== null,
    run: (ctx) => {
      if (!ctx.studioItem) return
      void copyToClipboard(`\\cite{${citeKey(ctx.studioItem)}}`)
      showEditToast(t("copied"))
    },
  },
  {
    id: "reader-copy-pandoc",
    labelKey: "citePandoc",
    keywords: ["pandoc", "markdown cite", "citation", "[@key]", "引用", "复制 pandoc"],
    icon: "copy",
    category: "citation",
    isAvailable: (ctx) => ctx.isStandalone && ctx.studioItem !== null,
    run: (ctx) => {
      if (!ctx.studioItem) return
      void copyToClipboard(`[@${citeKey(ctx.studioItem)}]`)
      showEditToast(t("copied"))
    },
  },
  {
    id: "reader-copy-agent-ref",
    labelKey: "copyAgentRef",
    keywords: ["agent", "agent ref", "deeplink", "citation", "复制 agent 引用", "引用"],
    icon: "copy",
    category: "citation",
    isAvailable: (ctx) => ctx.isStandalone && ctx.studioItem !== null,
    run: (ctx) => {
      if (!ctx.studioItem) return
      const key = citeKey(ctx.studioItem)
      void copyToClipboard(`[[${key}]] (quillore://open?item=${ctx.studioItem.key})`)
      showEditToast(t("copied"))
    },
  },
  {
    id: "reader-edit-item",
    labelKey: "editItemInfo",
    keywords: ["edit", "edit item", "metadata", "info", "编辑", "编辑文献信息", "元数据"],
    icon: "edit",
    category: "library",
    isAvailable: (ctx) => ctx.isStandalone && ctx.studioItem !== null,
    run: (ctx) => {
      if (!ctx.studioItem) return
      openEditItemModal(ctx.studioItem)
    },
  },

  // Browse mode commands
  {
    id: "new-item",
    labelKey: "commandPaletteActionNewItem",
    keywords: ["add", "add paper", "new", "new item", "import", "新增", "新增文献", "添加论文", "导入"],
    shortcut: () => formatShortcut(["mod", "N"]),
    icon: "plus",
    category: "library",
    isAvailable: (ctx) => !ctx.isStandalone,
    run: (ctx) => {
      const realCol = isVirtualCollection(ctx.selectedCollectionKey) ? null : ctx.selectedCollectionKey
      openAddItemModal(realCol)
    },
  },
  {
    id: "sync-now",
    labelKey: "commandPaletteActionSync",
    keywords: ["sync", "sync library", "sync now", "cloud", "同步", "立即同步", "同步文献库"],
    icon: "sync",
    category: "library",
    isAvailable: () => true,
    run: () => {
      if (bridgeAvailable()) {
        void callBridge("sync.runNow", {}, 60_000).catch((err) => {
          showEditToast(err instanceof Error ? err.message : t("operationFailed"))
        })
      }
    },
  },
  {
    id: "toggle-focus",
    labelKey: "commandPaletteActionFocus",
    keywords: ["focus", "focus mode", "sidebar", "toggle sidebar", "专注", "专注模式", "侧边栏", "切换侧边栏"],
    shortcut: () => formatShortcut(["mod", "\\"]),
    icon: "focus",
    category: "view",
    isAvailable: (ctx) => !ctx.isStandalone,
    run: () => {
      toggleSidebar()
    },
  },
  {
    id: "toggle-inspector",
    labelKey: "commandPaletteActionToggleInspector",
    keywords: ["inspector", "preview", "toggle inspector", "details", "速览", "速览栏", "检查器", "详情栏"],
    shortcut: () => formatShortcut(["mod", "I"]),
    icon: "inspector",
    category: "view",
    isAvailable: (ctx) => !ctx.isStandalone,
    run: () => {
      toggleDeskInspector()
    },
  },
  {
    id: "view-list",
    labelKey: "commandPaletteActionViewList",
    keywords: ["list", "list view", "clean list", "table", "清单", "清单视图", "列表"],
    shortcut: () => formatShortcut(["mod", "1"]),
    icon: "list",
    category: "view",
    isAvailable: (ctx) => !ctx.isStandalone,
    run: () => {
      setDeskView("list")
    },
  },
  {
    id: "view-cards",
    labelKey: "commandPaletteActionViewCards",
    keywords: ["cards", "card view", "minimal cards", "grid", "名片", "卡片", "名片视图", "网格"],
    shortcut: () => formatShortcut(["mod", "2"]),
    icon: "cards",
    category: "view",
    isAvailable: (ctx) => !ctx.isStandalone,
    run: () => {
      setDeskView("cards")
    },
  },
  {
    id: "open-settings",
    labelKey: "commandPaletteActionSettings",
    keywords: ["settings", "preferences", "config", "options", "设置", "偏好设置"],
    shortcut: () => formatShortcut(["mod", ","]),
    icon: "settings",
    category: "library",
    isAvailable: (ctx) => !ctx.isStandalone,
    run: () => {
      openSettings()
    },
  },
  {
    id: "nav-all-papers",
    labelKey: "commandPaletteActionGoAllPapers",
    keywords: ["all", "all papers", "library", "全部", "全部文献"],
    icon: "books",
    category: "navigation",
    isAvailable: (ctx) => !ctx.isStandalone,
    run: () => {
      selectCollection("all")
    },
  },
  {
    id: "nav-recent-reads",
    labelKey: "commandPaletteActionGoRecentReads",
    keywords: ["recent", "recent reads", "history", "最近", "最近阅读"],
    icon: "book-open",
    category: "navigation",
    isAvailable: (ctx) => !ctx.isStandalone,
    run: () => {
      selectCollection("recent")
    },
  },
  {
    id: "nav-unfiled",
    labelKey: "commandPaletteActionGoUnfiled",
    keywords: ["unfiled", "inbox", "unsorted", "未归类", "未分类"],
    icon: "tray",
    category: "navigation",
    isAvailable: (ctx) => !ctx.isStandalone,
    run: () => {
      selectCollection("unfiled")
    },
  },
]

export function getAvailableCommands(ctx: CommandContext): ResolvedCommand[] {
  const resolved: ResolvedCommand[] = []
  for (const def of COMMAND_REGISTRY) {
    if (!def.isAvailable(ctx)) continue
    resolved.push({
      id: def.id,
      label: t(def.labelKey),
      keywords: def.keywords,
      shortcut: def.shortcut ? def.shortcut() : undefined,
      icon: def.icon,
      category: def.category,
      run: () => def.run(ctx),
    })
  }
  return resolved
}

const NON_ASCII_RE = /[^\x00-\x7f]/
const WORD_SPLIT_RE = /[\s\-_/·()（）【】[\],.:;]+/

function scoreSingleTarget(targetRaw: string, query: string): number {
  const target = targetRaw.trim().toLowerCase()
  if (!target) return 0
  if (target === query) return 100
  if (target.startsWith(query)) return 85

  const words = target.split(WORD_SPLIT_RE).filter(Boolean)
  for (const word of words) {
    if (word === query) return 80
    if (word.startsWith(query)) return 70
  }

  if (NON_ASCII_RE.test(query) && target.includes(query)) {
    return 75
  }

  if (query.length >= 2 && target.includes(query)) {
    return 40
  }

  return 0
}

function scoreTokensAcrossTargets(targets: readonly string[], tokens: readonly string[]): number {
  if (tokens.length <= 1) return 0
  let allStrong = true
  for (const token of tokens) {
    let bestTokenScore = 0
    for (const target of targets) {
      const s = scoreSingleTarget(target, token)
      if (s > bestTokenScore) bestTokenScore = s
      if (bestTokenScore >= 70) break
    }
    if (bestTokenScore === 0) return 0
    if (bestTokenScore < 70) allStrong = false
  }
  return allStrong ? 65 : 50
}

/**
 * Deterministic, synchronous command relevance scorer against localized label,
 * bilingual keywords, and command id.
 */
export function scoreCommand(command: ResolvedCommand, rawQuery: string): number {
  const query = rawQuery.trim().toLowerCase()
  if (!query) return 1

  const targets = [command.label, ...command.keywords, command.id.replaceAll("-", " ")]
  let best = 0
  for (const target of targets) {
    const score = scoreSingleTarget(target, query)
    if (score > best) best = score
    if (best === 100) return 100
  }

  const tokens = query.split(/\s+/).filter(Boolean)
  if (tokens.length > 1) {
    const tokenScore = scoreTokensAcrossTargets(targets, tokens)
    if (tokenScore > best) best = tokenScore
  }

  return best
}

export function matchCommands(
  commands: readonly ResolvedCommand[],
  rawQuery: string,
  options?: { minScore?: number; limit?: number },
): ScoredCommand[] {
  const minScore = options?.minScore ?? 1
  const query = rawQuery.trim()
  const scored: Array<ScoredCommand & { index: number }> = []

  for (let i = 0; i < commands.length; i += 1) {
    const command = commands[i]!
    const score = query ? scoreCommand(command, query) : 1
    if (score >= minScore) {
      scored.push({ command, score, index: i })
    }
  }

  scored.sort((a, b) => b.score - a.score || a.index - b.index)

  const capped = options?.limit !== undefined ? scored.slice(0, options.limit) : scored
  return capped.map(({ command, score }) => ({ command, score }))
}

export function parsePaletteDirectives(raw: string): {
  queryText: string
  yearSpec?: string
} {
  let yearSpec: string | undefined
  const remaining: string[] = []
  for (const token of raw.split(/\s+/)) {
    const yearMatch = /^year:(\d{4}(?:-\d{4})?)$/i.exec(token)
    if (yearMatch) {
      yearSpec = yearMatch[1]
      continue
    }
    if (token) remaining.push(token)
  }
  return { queryText: remaining.join(" "), yearSpec }
}
