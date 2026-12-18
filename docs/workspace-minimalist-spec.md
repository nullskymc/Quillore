# Quillore v0.6.2 去 AI 强耦合与极简工作台重构规范（Execution-Ready Spec）

> [!IMPORTANT]
> 本规范为当前仓库的**唯一权威修订规范**（替代此前围绕 `# AI精读卡片` 构建的卡片摘要与对比矩阵方案）。核心原则：**彻底解除 UI 对任何特定 AI 笔记模板的强耦合，让浏览层回归 100% 确定性的纯粹文献本体元数据，让所有笔记回归平权通用 Markdown 笔记，彻底消灭内部 Info 浮层导致的原生 PDF 白屏与字段重复堆砌**。

---

## 1. 核心架构反思与重构目标

| 模块 | 现存问题（根因） | v0.6.2 极简重构目标 |
| :--- | :--- | :--- |
| **数据与模型边界** | 前端与快照层硬编码解析 `# AI精读卡片`（提取 `4★` 启发分、一句话直觉、方法/局限胶囊、`≥4★` 筛选、将 48/64 篇文献塞入「重点与高启发」），把质量不稳定的普通笔记拔高成一级 UI 数据源 | **100% 零 AI 模板耦合**：删除 `ai-card-parser.ts` 与所有 `# AI精读卡片` 字符串判断；「星标文献」严格回归 `item.starred === true`；阅读状态仅由页码进度（`lastReadPage >= 2`）、PDF 批注或显式状态决定 |
| **浏览态（文献展台）** | 在挑论文的目录层强塞多行 AI 总结与 5 列对比矩阵，造成信息噪音与信任负担 | **清爽全宽行清单（默认 `⌘1`）+ 极简名片网格（可选 `⌘2`）**：删除对比矩阵与 `≥4★` 筛选；仅展示**完整标题、作者、顶会缩写年份、领域标签、星标与阅读页码进度**；补齐缺失的**排序选择器** |
| **精读态 · 笔记区** | 伴读栏上下硬拆为「AI 手风琴 + 个人手记」两半，挤压纵向书写空间且绑定固定字段 | **全高通用多笔记面板**：所有笔记完全平权；顶部用轻量胶囊栏切换不同笔记或 `+ 新建笔记`，下方占满全高，统一走完整 `MarkdownView`（GFM 表格 + KaTeX 块级/行内公式 + 代码高亮 + `[p.X]` / `[[CiteKey]]` 跳转）与 `800ms` 自动保存 |
| **精读态 · 信息与引用** | `InfoCitePopover` 为防原生 `PDFView` 遮挡直接隐藏了整个 PDF（导致左半屏变成刺眼大白板）；内部重复挂载两遍「分类/标签」且铺满 `出版社/卷期/页码` 等 20+ 项低频字段 | **废除浮层，永不白屏**：删除 `InfoCitePopover.tsx`；改为伴读栏第 3 个并排 Tab（`笔记 \| 批注 \| 概览`），概览仅留**标题/作者/来源链接/阅读状态/单份分类标签/原始 Abstract**；低频出版字段收归「编辑元数据…」弹窗；顶栏引用按钮调用原生 `NSMenu` 一键复制 |

```mermaid
flowchart LR
    subgraph Browse["浏览态 Browse Stage (纯文献本体元数据)"]
        Sidebar["左侧栏: 全部 / 继续阅读 / 待读 / 星标文献 / 专题树 / 标签"]
        ListView["默认 ⌘1 · 清爽全宽行清单 (完整标题 + 作者 + 顶会缩写 + 标签 + 页码进度)"]
        CardView["可选 ⌘2 · 极简名片网格 (无摘要字墙，仅元信息 + 可选钉选架构图)"]
    end

    subgraph Studio["精读态 Reading Studio (左 PDF 永不白屏 + 右全高三 Tab 伴读栏)"]
        TopBar["44px 单顶栏: ← 展台 / 速切面包屑 / 页码缩放 / 原生 NSMenu 一键引用"]
        PDF["左: 原生 PDFView (裁白边 + 暖灰纸张)"]
        RightPane["右: 全高 CompanionPane (笔记 | 批注 | 概览)"]
    end

    Browse -->|"单击条目 / 回车"| Studio
    Studio -->|"← 展台 / ⌘⇧["| Browse
```

---

## 2. 模块一：彻底剥离 `# AI精读卡片` 耦合（Swift + TypeScript）

### 2.1 待删除文件清单
直接删除以下不再需要的文件：
1. `WebApp/src/ai-card-parser.ts`
2. `WebApp/tests/ai-card-parser.test.ts`
3. `WebApp/src/components/LiteratureMatrix.tsx`
4. `WebApp/src/components/InfoCitePopover.tsx`

### 2.2 Swift 快照层去耦合（`AppLibrarySnapshot.swift` & 单测同步）
1. 在 `Packages/QuilloreCore/Sources/QuilloreCore/Storage/AppLibrarySnapshot.swift` 的 `computeEffectiveReadStatus`（约第 278–292 行）中，移除对笔记内容 `!trimmed.hasPrefix("# AI精读卡片")` 的硬编码嗅探，仅依据客观阅读行为推断：
   ```swift
   private static func computeEffectiveReadStatus(
       explicit: String?,
       attachments: [AppAttachment]
   ) -> String {
       if let explicit, explicit == "inbox" || explicit == "reading" || explicit == "read" {
           return explicit
       }
       let hasReadProgress = attachments.contains { ($0.lastReadPage ?? 0) >= 2 }
       let hasAnnotations = attachments.contains { $0.annotationCount > 0 }
       return (hasReadProgress || hasAnnotations) ? "reading" : "inbox"
   }
   ```
   *(原因：用户库中已有批量导入的预置笔记，若把「存在任意笔记」当作 `reading`，会导致全部未读论文误入「继续阅读」队列；只以 `lastReadPage >= 2` 或 `annotationCount > 0` 或显式状态判定最为准确且与笔记内容完全解耦。)*
2. 同步更新 `Packages/QuilloreCore/Tests/QuilloreCoreTests/Storage/WorkspaceRedesignM1Tests.swift` 中相关测试注释与调用，确保 `swift test --package-path Packages/QuilloreCore` 全部通过。

### 2.3 前端核心库清理与纯文献辅助函数（`WebApp/src/library.ts`）
1. **迁入纯文献标题切分函数 `splitPaperTitle(title: string): { shortName: string | null; subtitle: string }`**（仅根据学术论文标准 `ShortName: Subtitle` / `ShortName — Subtitle` 语法提取冒号前 `2..26` 字符的简称，与 AI 完全无关；将其单测迁入 `WebApp/tests/venue-tags.test.ts`）。
2. **保留 `abbreviateVenue(item)` 与 `visibleCardTags(tags, venueBadge)`**：
   - `abbreviateVenue` 将冗长会议/期刊全称归一为 `ICML '26`、`IJCAI '26`、`Findings EMNLP '26`、`TPAMI '26`、`arXiv '26` 等短标识；
   - `visibleCardTags` 在列表/名片行上隐藏无区分度的 `ai-read`、`unread`、`inbox`、`arXiv:*`、`doi:*` 及与当前会议徽章重复的年份标签（侧边栏标签树与搜索仍保留全部原始标签）。
3. **清理 AI 派生逻辑**：
   - 删除 `isHighInspirationItem` 与 `buildComparisonMatrixMarkdown`；
   - `scope("starred")` 严格改为：`return activeItems.filter((item) => item.starred === true)`；
   - `effectiveReadStatus(item)` 与 Swift 严格对齐：优先 `item.readStatus`，回退 `item.effectiveReadStatus`，本地兜底仅检查 `hasProgress || hasAnnotations`；
   - `haystack(item)` 移除 `parseAICard`，直接拼接 `parts.shortName`、`item.title`、`authors`、`venue`、`tags`、`year`、附件文件名及全部 `item.notes` 的 `title + markdown`。
4. **清理其余引用点**：
   - `WebApp/src/components/Collections.tsx`：移除 `buildComparisonMatrixMarkdown` 导入及分类右键菜单中的「复制对比矩阵 Markdown」项（保留 BibTeX 导出功能）。
   - `WebApp/src/components/CommandPalette.tsx`：移除 `parseAICard` 导入及 `score:>=` 过滤分支（保留 `tag:`、`year:`、`status:` 与多命中段落 `p.X` 跳转）。

---

## 3. 模块二：浏览态重构——清爽全宽行清单 + 极简名片网格

### 3.1 状态枚举平滑迁移（`WebApp/src/state.ts`）
1. 将视图与分组枚举更新为纯元数据维度，并兼容旧 `localStorage` 值（自动回退默认值，不报错）：
   ```ts
   export type DeskView = "list" | "cards"
   export type GroupByMode = "none" | "status" | "year" | "tag"
   export type CompanionTab = "notes" | "annotations" | "overview"

   export const deskView = signal<DeskView>(readEnum("quillore.deskView", ["list", "cards"], "list"))
   export const groupBy = signal<GroupByMode>(readEnum("quillore.groupBy", ["none", "status", "year", "tag"], "none"))
   export const companionTab = signal<CompanionTab>("notes")

   export function openCompanionTab(tab: CompanionTab): void {
     companionTab.value = tab
     setCompanionOpen(true)
   }
   ```
2. 删除 `deskHighScoreOnly` 与 `infoPopoverOpen` 信号（同步清理 `app.tsx` 中 `infoPopoverOpen` 的 Escape 监听）。

### 3.2 展台顶栏控制区精简与排序补齐（`WebApp/src/components/TopicDesk.tsx`）
1. **删除** `≥4★ 高启发` 按钮与 `LiteratureMatrix` 分支。
2. **新增「排序」胶囊菜单按钮**（位于年份筛选左侧，调用 `openContextMenuAt`）：
   - 排序字段：`最近添加 (added)` / `发表年份 (year)` / `论文标题 (title)` / `第一作者 (author)`（调用现有 `setSortBy`）；
   - 分隔线后提供：`升序 (asc)` / `降序 (desc)`（调用现有 `toggleSortDir`）。
3. **分组菜单更新为 4 项**：`不分组 (none)` / `按阅读状态 (status)` / `按发表年份 (year)` / `按标签 (tag)`（其中 `year` 按年份降序分组，无年份归入「年份未知」）。
4. **视图切换器（`segmented desk-view-switch`）**：
   - 左按钮（`⌘1`，默认）：`ListIcon` — `清爽清单 (Clean List)`
   - 右按钮（`⌘2`）：`GridIcon` — `极简名片 (Minimal Cards)`

### 3.3 默认视图（`⌘1`）：清爽全宽行清单（Linear / Things 3 风格）
在 `WebApp/src/components/DigestCardGrid.tsx`（可原地重构导出 `PaperRowList` 与 `MinimalPaperGrid`，避免无谓改名引发导入断裂）中实现高呼吸感全宽列表：

- **单行布局结构（`.paper-row`）**：
  - 采用 Flexbox 单行/自适应双行宽松排版（`min-height: 46px; padding: 9px 14px; border-bottom: 0.5px solid var(--hairline); gap: 14px; align-items: center;`），Hover 与选中态圆角高亮（`border-radius: 8px`），**绝不展示任何附件子行（如 `XHJ88W4X.pdf`）或笔记正文**。
  - **左侧指示与选择槽（固定 `20px` 宽）**：
    - 未悬停且未处于多选态时：若 `status === "reading"` 显示一枚安静的 `6px` 主题色圆点；若 `status === "read"` 显示浅绿色 `CheckIcon`；若 `inbox` 留空。
    - 鼠标悬停该行或 `anySelected` 为真时：原位切换为 `16×16` 多选勾选框（零位移！）。
  - **主信息区（`flex: 1; min-width: 0`）**：
    - **标题行**：不截断短标题，宽屏完整单行显示（窄屏最多自然折 2 行）：
      - 若 `splitPaperTitle(item.title)` 存在 `shortName`：`<span class="paper-row-short">{parts.shortName}</span><span class="paper-row-sep">: </span><span class="paper-row-sub">{parts.subtitle}</span>`（`shortName` 字重 `650`，`subtitle` 字重 `460`，均使用清晰主色 `var(--text)`）；
      - 若无 `shortName`：`<span class="paper-row-title">{item.title}</span>`（字重 `540`）。
    - **作者尾注**：紧随标题之后或次行浅色显示 `authorShort(item.authors)`（`12px`，`color: var(--text-3)`）。
  - **右侧元数据对齐区（`flex: none; display: flex; align-items: center; gap: 8px;`）**：
    1. 最多 **2 个纯净领域标签**（`visibleCardTags(item.tags, badge).slice(0, 2)`，点击可按标签过滤）；
    2. **阅读页码进度胶囊**（**仅当 `status === "reading"` 且 `page > 0` 时**显示迷你进度条 + `p.5/36`；`inbox` 完全不显示任何「待读收件箱」噪音字样；`read` 已由左侧绿勾表达，右侧不重复文字）；
    3. **顶会/期刊缩写胶囊**（`abbreviateVenue(item)`，如 `ICML '26`、`arXiv '26`，`max-width: 148px` 省略保护）；
    4. **星标按钮**（已星标常驻金色实心星 `★`；未星标默认 `opacity: 0`，行 `:hover` 时淡出 `opacity: 0.55`）。

### 3.4 可选视图（`⌘2`）：极简名片网格（`MinimalPaperGrid`）
彻底删除名片中的 2–3 行 AI 直觉/摘要段落与 `5★` AI 评分徽章，仅保留清爽名片要素：
- 网格列宽：`grid-template-columns: repeat(auto-fill, minmax(300px, 1fr)); gap: 14px;`；
- 多选框位于左上角悬浮层（`position: absolute; top: 8px; left: 8px;`，全卡文字左边缘 `0px` 严丝合缝对齐）；
- **可选钉选架构图横幅**（`height: 104px`）：**仅当用户手动框选钉选过 `item.coverAnnotationKey` 时**才渲染 `quillore://figure/${item.coverAnnotationKey}`；
- **标题区**：存在 `shortName` 时第一行显示加粗 `shortName` + 右侧星标按钮，第二行 `1–2` 行显示 `subtitle`；无 `shortName` 时最多 2 行完整标题；
- **来源行（1 行）**：`${firstAuthor} · ${abbreviateVenue(item)}`；
- **按需底栏**：仅当存在过滤后的领域标签、代码链接或实际阅读进度（`p.X/Y` / `✓ 已读`）或处于回收站时才渲染底栏；默认未读且无额外标签的文献名片底部干干净净，不留多余分割线。

---

## 4. 模块三：精读态伴读栏重构——全高通用多笔记 + 无白屏概览 Tab

### 4.1 顶栏一键引用原生菜单与无白屏概览切换（`Reader.tsx` & `PdfView.tsx`）
1. **`WebApp/src/components/PdfView.tsx`**：
   - 从 `occluded` 条件中彻底移除 `infoPopoverOpen.value`（保留 `settingsOpen`、`editModalOpen`、`commandPaletteOpen`、`conflictsModalOpen`、`contextMenuOpen`、`externalDragActive`）。**从此查看论文信息或复制引用时，左侧原生 PDF 永远保持正常渲染，绝不白屏！**
2. **`WebApp/src/components/Reader.tsx` 顶栏右侧按钮职责优化**：
   - **新增「引用」按钮**（点击通过 `openContextMenuAt(rect.left, rect.bottom + 4, [...])` 调起 macOS 原生 `NSMenu`，原生菜单天然浮于 `PDFView` 之上，零遮挡零白屏）：
     - `复制 \cite{CiteKey}`
     - `复制 [@CiteKey]`
     - `复制 BibTeX`
     - `复制 Agent 引用链接`
     - `---`
     - `打开原文网页`（若有 `arXiv` / `DOI` / `URL`）
     - `在 Finder 中显示`
     - `编辑元数据…`（打开 `EditItemModal`）
   - **保留 `ⓘ`（信息/概览）按钮**：点击逻辑改为：
     - 若当前伴读栏已打开且 `companionTab.value === "overview"`，则收起伴读栏或切回 `"notes"`；
     - 否则调用 `openCompanionTab("overview")`（平滑展开右侧伴读栏并定位到「概览」Tab，与 PDF 左右并排共存）。
   - 删除 `<InfoCitePopover />` 挂载。

### 4.2 全高三 Tab 伴读栏（`WebApp/src/components/CompanionPane.tsx`）

删除原有的上下分栏（`companion-ai-panel` + `companion-lower-panel`），改为统一顶栏 Tab 切换器 + **100% 全高内容区**：

- **顶部 Tab 栏（3 个等权 Tab）**：
  1. `笔记 (Notes)`（附带笔记篇数角标，当 `item.notes.length > 1` 时显示）
  2. `批注 (Annotations)`（附带批注数角标）
  3. `概览 (Overview)`

#### Tab 1：`笔记 (Notes)` —— 完全平权的通用多笔记工作区
1. **多笔记胶囊切换条（`.notes-pill-bar`）**：
   - 横向可滚动展示当前文献下所有 `item.notes` 的胶囊按钮：
     - 胶囊标题提取函数 `compactNoteLabel(note: Note, paperTitle: string): string`：取 `note.title`（或首行非空文本去除 `#` 与 `**`），若包含 `：` / `:` 且冒号后前缀与 `paperTitle` 重复（例如 `AI精读卡片：A Survey of Test-Time...`），自动裁掉冒号及后面的重复论文名，仅保留简洁前缀（如 `AI精读卡片`），最长不超过 `18` 字符（超出省略号），完全通用、不硬编码任何特定词！
   - 胶囊右侧紧跟 **`+` 新建笔记按钮**（点击立即创建一篇新草稿笔记并聚焦 `<textarea>` 开始输入）。
   - 工具条最右侧显示：`自动保存状态`（`保存中…` / `已保存`）、`编辑 / 完成` 切换按钮、以及当前笔记的轻量删除按钮（点击二次确认或通过 `deleteNote` 删除）。
2. **全高渲染与编辑体验**：
   - 非编辑态且笔记非空时：占满全高使用 `MarkdownView` 完整渲染（支持 GFM 表格、`$...$` 行内与 `$$...$$` 块级 KaTeX 公式、代码块高亮、`quillore://open` 页码批注跳转、`[[CiteKey]]` 双链悬停与点击跳转；双击正文任意处即可切入编辑态）。
   - 编辑态（或当前文献尚无任何笔记时）：占满全高展示无边框感 `<textarea>`，支持 `800ms` 防抖自动保存（`notes.save`），切换笔记胶囊、切换文献或失焦时自动 `flush`。
3. **PDF 摘录落点逻辑（更新 `edit-state.ts`）**：
   - 删除 `edit-state.ts` 中的 `isAiDigestNote` 与 `findPersonalNote`；
   - 新增通用函数 `appendExcerptToNote(itemKey: string, targetNoteKey: string | null, snippet: string): Promise<Note | null>`：
     - 当用户在 PDF 中点击「摘录到笔记」时，`CompanionPane` 自动切至 `笔记` Tab，将引用块追加到**当前激活的 `activeNoteKey` 笔记末尾**（若该文献尚无笔记，则自动新建一篇笔记写入）。

#### Tab 2：`批注 (Annotations)` —— 全高批注流
- 保持现有的 5 色筛选圆点、页码跳转卡片、框选截图缩略图与 `设为主视觉封面` 钉选开关，因去除了上方 AI 面板挤压，纵向可视空间翻倍。

#### Tab 3：`概览 (Overview)` —— 极致克制、零重复的文献信息卡
严格只保留阅读时真正关心的 **5 个清爽区块**（严禁再调用会重复注入编辑器的复合组件叠加挂载）：
1. **文献题名头**：可复制的完整 `item.title` + 完整作者列表 `authorFull(item.authors)` + 单行来源与年份 + **唯一去重外部链接胶囊**（优先级：`arXiv` > `DOI` > `URL`，只展示一个最权威入口，不再同时罗列 `arXiv` 和相同的 `https://arxiv.org/...` 网址）。
2. **阅读状态与星标行**：三段式状态切换（`待读 | 继续阅读 | ✓ 已读`）+ 右侧星标收藏按钮。
3. **归属整理区（严格只渲染一次！）**：
   - `<dl className="facts facts-compact overview-facts"><CollectionEditor item={item} /><TagEditor item={item} /></dl>`
4. **原始论文摘要（`摘要 Abstract`）**：直接展示论文自身的 `item.abstract`（字号 `13px`，行高 `1.6`，无摘要时浅色提示 `暂无摘要`）。
5. **底部低频操作条**：
   - `编辑元数据…`（点击打开 `EditItemModal`——`条目类型 / 出版社 / 卷 / 期 / 页码 / 引用键 / DOI` 等低频出版字段全部只放在该弹窗内维护）；
   - `在线刷新元数据`（Crossref / arXiv 差异比对更新）；
   - `附加 PDF`（仅在当前文献缺少本地 PDF 时醒目展示，已有 PDF 时收进顶栏菜单）。

---

## 5. 多语言词条与测试验收清单

### 5.1 中英双语词条同步（`WebApp/src/i18n.ts`）
- 将 `queueStarred` 更新为：`"星标文献"` / `"Starred"`
- 新增/更新：
  - `deskViewList`: `"清爽清单"` / `"Clean List"`
  - `deskViewCards`: `"极简名片"` / `"Minimal Cards"`
  - `groupByYear`: `"按年份"` / `"By Year"`
  - `groupYearUnknown`: `"年份未知"` / `"Unknown Year"`
  - `companionTabOverview`: `"概览"` / `"Overview"`
  - `newNote`: `"新建笔记"` / `"New Note"`
  - `quickCite`: `"引用"` / `"Cite"`

### 5.2 自动化测试与构建验证步骤

执行 Agent 完成修改后，必须依次通过以下全部校验（严禁直接修改用户生产文献库 `/Volumes/Data/Quillore`）：

```bash
# 1. 确认全仓源码已零残留 AI 模板耦合
! grep -rn "ai-card-parser\|AI精读卡片" Packages/QuilloreCore/Sources Quillore WebApp/src

# 2. Swift 核心库单测（含更新后的 effectiveReadStatus 测试）
swift test --package-path /Volumes/Data/DevelopProject/Quillore/Packages/QuilloreCore

# 3. 前端单测（splitPaperTitle / abbreviateVenue / visibleCardTags / renderInlineMarkdown）与生产构建
cd /Volumes/Data/DevelopProject/Quillore/WebApp && npm test && npm run build

# 4. Mac Mini 本地自签名编译与部署（严格遵守 AGENTS.md，禁止修改 project.pbxproj 中的 CODE_SIGN_IDENTITY = "-"）
cd /Volumes/Data/DevelopProject/Quillore
xcodebuild -project Quillore.xcodeproj -scheme Quillore -configuration Release CODE_SIGN_IDENTITY="Quillore Local Sign" -derivedDataPath .derived-local build
rsync -a --delete .derived-local/Build/Products/Release/Quillore.app/ /Applications/Quillore.app/
codesign --force --sign "Quillore Local Sign" -i com.nullskymc.quillore.cli /Applications/Quillore.app/Contents/Helpers/quillore
codesign --force --preserve-metadata=entitlements --sign "Quillore Local Sign" /Applications/Quillore.app
codesign --verify --deep --strict /Applications/Quillore.app
```
