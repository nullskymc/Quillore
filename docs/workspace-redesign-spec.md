# Quillore v0.6 交互重构与功能补完完整技术设计规范

> [!IMPORTANT]
> 本文档为 **Execution-Ready（可直接交由执行 Agent 编码落地）** 的完整产品交互与系统架构规范。所有表结构变更、HLC 跨机同步协议、`WKWebView ↔ AppKit` Bridge 契约、前端组件树拆分与原生 `PDFKit` 渲染改造均严格对齐当前仓库（v0.5.0）真实代码结构，确保 **Mac Mini 与 MacBook Air 双机云同步 100% 向后兼容**。

---

## 1. 重构背景与设计北极星（Design North Star）

### 1.1 现存「类 Zotero 三栏条目式 UI」的四大病灶
1. **空间互斥冲突**：将「挑文献/看专题全貌」与「沉浸精读单篇」硬塞在同一常驻三栏屏幕中——浏览时中间 `340px` 窄列表把标题全截断成 `...` 且看不见已有 `# AI精读卡片` 的核心结论；精读时左侧两栏占掉近 `42%` 窗口宽度，二十多行截断英文标题持续干扰余光。
2. **底层数据库结构裸露**：列表展开暴露出 `XHJ88W4X.pdf` 等内部哈希附件行与子笔记层级，右侧又将同一篇论文割裂为 `阅读 / 概览 / 笔记 / 引用` 四个互斥全屏 Tab，违背「一篇论文 = 原文 + 精读思考」的一体化直觉。
3. **顶栏叠床架屋与眩光疲劳**：阅读区顶部堆叠三层工具条（文档标签栏 + 视图切换栏 + PDF 工具栏，吃掉约 `130px` 垂直空间）且右上角常驻 5 个高饱和彩色圆点；深色外壳直接包裹纯白 `#FFFFFF` PDF 页面（四周大片白边与左侧竖排 `arXiv` 水印未裁切），明暗强反差极易引发视觉疲劳。
4. **零视觉锚点**：所有条目均为等高纯文本行，缺少简称主视觉、启发星级、一句话中文直觉与架构图锚点，破坏空间记忆。

### 1.2 核心重构原则
- **两态独立空间 + 滑出式速切抽屉**：彻底拆掉常驻三栏，解耦为 **浏览态（Browse Stage：左分类导航 + 全宽专题展台）** 与 **精读态（Reading Studio：全屏单顶栏左文右记共生台 + 滑出速切抽屉）**。
- **Quiet Academic Instrument 边界**：保持 `DESIGN.md` 确立的宁静学术器物美学——**严禁在阅读器内塞入臃肿的内嵌 AI 聊天侧栏**；AI 能力通过外部 `quillore` CLI / Agent 批处理生产结构化 `# AI精读卡片`，UI 负责将其优雅投射为卡片洞察、对比矩阵与伴读导读块。
- **Local-First & 双机无损同步**：一切交互读写本地 SQLite（WAL）与本地文件；阅读进度页码、星标、回收站软删除、钉选架构图封面全部通过可选字段纳入 `BlobMetadataSync.swift` HLC 协议，在 Mac Mini 与 MacBook Air 间自动同步。

```mermaid
stateDiagram-v2
    [*] --> BrowseStage: 启动应用 / ⌘0

    state "浏览态 (Browse Stage)" as BrowseStage {
        Sidebar["左侧宽导航栏 (智能队列 / 专题树 / 标签治理)"]
        Gallery["专题展台 · 洞察卡片墙 (默认)"]
        Matrix["专题展台 · 领域对比矩阵"]
        Gallery --> Matrix: 切换矩阵视角
        Matrix --> Gallery: 切换卡片视角
    }

    state "精读态 (Reading Studio)" as ReadingStudio {
        UnifiedBar["单行 44px 顶栏 (返回展台 / 面包屑 / 回退与页码 / 纸面菜单 / 引用 Popover)"]
        PDFCanvas["左主画布: 智能裁白边 + 暖灰护眼 PDF + 选区跟随气泡"]
        Companion["右伴读栏: 上层折叠式 AI 精读卡 + 下层隔离式个人手记 / 批注流"]
        SlideDrawer["滑出式速切抽屉 (同专题论文 & 最近打开会话)"]
    }

    BrowseStage --> ReadingStudio: 点击卡片或矩阵行 / ⌘K 命中回车 / DeepLink
    ReadingStudio --> BrowseStage: 点击「← 展台」 / ⌘⇧[
    ReadingStudio --> ReadingStudio: 速切抽屉选篇 / ⌃Tab 循环最近会话 / 点击 [[citeKey]]
```

---

## 2. 数据层、HLC 云同步与检索底座扩展（`QuilloreCore`）

### 2.1 SQLite Schema 幂等扩展
在 `Packages/QuilloreCore/Sources/QuilloreCore/Storage/DatabaseStore.swift` 的 `addedColumns` 中追加以下向后兼容列（老库打开时通过 `ALTER TABLE` 自动补齐，不丢任何数据）：

| 表名 | 新增列名 | 类型与默认值 | 用途说明 |
| :--- | :--- | :--- | :--- |
| `items` | `starred` | `INTEGER NOT NULL DEFAULT 0` | 星标重点文献（`0` / `1`） |
| `items` | `read_status` | `TEXT` | 显式状态覆盖：`NULL`（自动推断）、`'inbox'`、`'reading'`、`'read'` |
| `items` | `trashed_at` | `INTEGER` | 软删除 Unix 秒级时间戳；`NULL` 表示正常在库，非空表示位于回收站 |
| `items` | `cover_annotation_key` | `TEXT` | 钉选为卡片封面的矩形框选批注 Key（指向 `annotations.zotero_key`） |
| `attachments` | `last_read_page` | `INTEGER` | 上次阅读页码（1-based），跨重启与跨设备恢复阅读位置 |
| `attachments` | `last_read_scale` | `REAL` | 上次手动缩放比例 |
| `attachments` | `last_read_zoom_mode` | `TEXT` | `'fit-width'` / `'fit-page'` / `'manual'` |
| `attachments` | `last_read_dest_y` | `REAL` | 页面内垂直滚动锚点（PDF `mediaBox` 坐标 Y） |
| `attachments` | `auto_crop` | `INTEGER` | 单文档裁白边覆盖开关：`NULL`（跟随全局默认开启）、`1`（开）、`0`（关） |

> [!TIP]
> **阅读状态自动推断规则（零手动负担）**：当 `items.read_status` 为 `NULL` 时，由快照层按真实行为自动计算有效状态 `effectiveReadStatus`：
> 1. 若关联主 PDF `last_read_page >= 2` 或该文献下 `annotationCount > 0` 或拥有非 AI 个人手记 → **`reading`（继续阅读）**；
> 2. 否则 → **`inbox`（待读收件箱）**；
> 3. 用户在卡片或研读台顶栏点击「标为已读」时写入 `read_status = 'read'`（也可手动切回 `'inbox'` / `'reading'`）。

### 2.2 HLC `BlobMetadataSync` 双机同步兼容协议
在 `Packages/QuilloreCore/Sources/QuilloreCore/Sync/BlobMetadataSync.swift` 中扩展传输记录：
1. **`SyncItemRecord` 新增可选属性**（全部使用 `decodeIfPresent`，旧版客户端忽略未知字段，新版读旧版 JSON 默认 `nil`/`false`）：
   - `starred: Bool?`
   - `readStatus: String?`
   - `trashedAt: Int64?`
   - `coverAnnotationKey: String?`
2. **`SyncAttachmentRecord` 新增可选属性**：
   - `lastReadPage: Int?`
   - `lastReadZoomMode: String?`
   - `lastReadDestY: Double?`
   - *防抖策略*：`AppLibrarySnapshot.swift` 中的 `AttachmentAccessRecorder` 扩展为 `ReadingProgressRecorder`：翻页时**立即更新本地 SQLite**（保证重启秒恢复），但仅在停留超过 `10s`、关闭文档或页码变化 `>= 3` 页时才将 `attachments.sync_state` 置为 `'dirty'` 进入同步队列，避免高频翻页刷爆同步 Outbox。
3. **软删除（Trash）同步语义**：
   - 普通删除调用 `store.trashItem(key:)`（设置 `trashed_at = now` 并标记 `items` 为 `dirty` 同步到另一台 Mac，**不立即发物理删除墓碑**，保留笔记与批注）。
   - 仅在「回收站 → 彻底删除 / 清空回收站」或超过 30 天自动清理时，调用原有硬删除 `store.purgeItem(key:)` 清理 SQLite、本地文件夹与远端 Blob 墓碑。
   - `AppLibrarySnapshot.swift`、`ListCommand.swift`、`HybridSearch.swift` 与 `BibTeX.swift` 默认过滤 `trashed_at IS NULL`（`AppLibrarySnapshot` 通过 `trashedAt: number | null` 字段供前端「回收站」智能视图渲染软删除项）。

### 2.3 全文与混合检索升级（覆盖批注评论 + 多段证据透传）
1. **将 PDF 批注纳入 `fts_items` 检索**：
   - 修改 `LibraryStore.swift` 中的 `refreshSearchIndex(_ db: Database, itemKey: String)`：聚合该 `itemKey` 下所有 `annotations` 的 `comment` 与高亮 `text`，并入 `fts_items.notes` 索引文本（在 `AnnotationStore.swift` 增删改批注时同步触发 `refreshSearchIndex`）。
2. **Bridge 完整透传多段证据 `passages[]` 与年份区间**：
   - 当前 `Quillore/WebShell/BridgeHandlers.swift` 的 `SearchQueryRequest` 仅接收单个 `year: Int?`，且前端 `WebApp/src/types.ts` 的 `SearchHit` 丢失了 `passages`。
   - 升级 `SearchQueryRequest` 支持 `yearSpec: String?`（如 `"2025-2026"`，复用 `YearRange.parse`）；升级前端 `SearchHit` 包含 `passages: { page: number | null; text: string; score: number }[]` 及命中来源标记（`source: "pdf" | "note" | "annotation" | "meta"`）。

### 2.4 本机分类 `refs.bib` 自动同步导出（Auto-Export）与 `.bib` 解析导入
1. **配置存储位置**：在 `~/.config/quillore/config.json`（`QuilloreUserConfig.swift`）新增本机专属映射 `autoExportBib: [String: AutoExportBibRule]`（`collectionKey -> { targetPath: String, recursive: Bool, lastExportedAt: Int64? }`）。路径跟机器走，避免 Mac Mini（`/Volumes/Data/...`）与 MacBook Air（`~/...`）路径冲突。
2. **触发机制**：当 `EditBridge` 或 `BackgroundSync` 完成元数据变更后，后台异步检查受影响分类，调用 `BibTeXExporter` 以临时文件原子替换（atomic rename）写出最新 `.bib`。
3. **`.bib` 批量导入解析器**：在 `BibTeX.swift` 新增 `BibTeXImporter.parse(_ text: String) -> [CreateItemInput]`，解析 `@inproceedings` / `@article` / `@misc` 条目（含 `author`、`title`、`year`、`booktitle`/`journal`、`doi`、`eprint`/`url`、`abstract` 及原 `citeKey`），按 DOI / arXiv / CiteKey 自动去重入库。

### 2.5 DeepLink `quillore://ingest` 与 CLI 批处理修复
1. **扩展 `QuilloreDeepLink.swift`**：
   - 新增枚举分支 `.ingest(source: String, collection: String? = nil, tags: [String] = [])`，匹配 `quillore://ingest?source=<URL|DOI|arXiv>[&col=<COL>][&tags=a,b]`。
   - App 收到该 DeepLink 后无需打断当前阅读窗口，直接送入右下角非阻塞后台入库队列，完成后弹出轻量 Toast（含「立即打开」按钮）。
   - Settings 新增「浏览器一键入库书签（Bookmarklet）」复制卡片：`javascript:location.href='quillore://ingest?source='+encodeURIComponent(location.href)`。
2. **修复 `Packages/QuilloreCore/Sources/QuilloreCLI/NoteCommand.swift` 批处理痛点**：
   - `.append` 分支改为调用 `try readMarkdown(requireFlagForSet: false)`，正式支持 `quillore note <id> append --stdin --json`。
   - 核对 `.set` 下 `--note-key <KEY>` 与位置参数 `<targetKey>` 优先级与单元测试；在 CLI `DatabaseStore` 写事务外层增加针对 `SQLITE_BUSY` 的指数退避重试（最多 5 次，`50ms → 800ms`），彻底消除 16–32 并发 Agent 写卡片时的偶发 `rc=2` 失败。

---

## 3. 前端架构重构：两态空间与组件树（`WebApp`）

```mermaid
flowchart TD
    App["App.tsx (Stage Router + Global DropZone + CommandPalette)"]
    App -->|"workspaceStage === 'browse'"| Browse["BrowseWorkspace"]
    App -->|"workspaceStage === 'studio'"| Studio["ReadingStudio"]

    Browse --> Sidebar["SidebarNav (256px: 智能阅读队列 / 宽专题树 / 标签右键治理 / 同步与冲突入口)"]
    Browse --> TopicDesk["TopicDesk (全宽主画布)"]
    TopicDesk --> DeskBar["TopicDeskHeader (专题标题 / 即时筛选条 / 分组器 / 卡片墙↔对比矩阵切换)"]
    TopicDesk --> DigestGrid["DigestCardGrid (简称主视觉 + 5★启发徽章 + 一句话直觉 + 钉选架构图封面)"]
    TopicDesk --> LitMatrix["LiteratureMatrix (冻结首列 + AI精读卡片结构化多维横评表)"]
    TopicDesk --> BatchBar["BatchActionBar (多选浮动操作栏)"]

    Studio --> StudioBar["StudioTopBar (单行 44px: ←展台 / 面包屑速切 / ⌘[回退 / 可输入页码 / 纸面菜单 / 引用Popover)"]
    Studio --> QuickDrawer["QuickSwitcherDrawer (滑出式毛玻璃抽屉: 已开会话 + 同专题速切)"]
    Studio --> SplitCanvas["StudioSplitCanvas"]
    SplitCanvas --> PdfStage["PdfView + NativePDFContainerView (智能裁白边 / 暖灰纸面 / 选区气泡 & 框选截图)"]
    SplitCanvas --> Companion["CompanionPane (上层: 按节折叠 AI精读卡 | 下层: 隔离式个人研读手记 / 批注流)"]

    App --> IngestPill["IngestQueuePill (右下角非阻塞批量导入进度胶囊)"]
    App --> ConflictsModal["ConflictsModal (本地 vs 云端并排冲突解决面板)"]
```

### 3.1 `# AI精读卡片` 确定性结构解析器（`WebApp/src/ai-card-parser.ts`）
直接解析库内 `item.notes` 中以 `# AI精读卡片` 开头的笔记（纯前端内存计算，按 `note.key + note.updatedAt` Memoize 缓存，零后端开销）：

```typescript
export type ParsedAICard = {
  noteKey: string
  headerMeta: string | null          // 括号内的会议/机构行，如 "ACL 2026 Long Papers..."
  codeUrl: string | null             // 自动提取 github.com/... 或 huggingface.co/... 链接
  insight: string                    // 「一句话直觉（Insight）」正文（去粗体前缀）
  methodPoints: { title: string; detail: string }[]      // 「核心方法与公式」编号要点
  experimentMarkdown: string | null  // 「关键实验与证据」表格与结论原文
  limitationPoints: { title: string; detail: string }[]  // 「核心局限性」编号要点
  inspirationScore: number | null    // 从「对我的启发（1-5分）：5 分」提取 1~5 数值
  inspirationBody: string | null     // 「对我的启发」具体可迁移要点正文
}

export type TitleParts = {
  shortName: string | null           // 冒号/破折号前的简称（<= 26 字符，如 "Meta-TTL", "Dream-RSI"）
  subtitle: string                   // 冒号后的副标题或完整标题
}
```

- **标题简称切分规则（`splitPaperTitle`）**：匹配首个 `: `、`：` 或 ` — `；若前缀长度在 `2..26` 字符之间且包含字母/数字（排除 `"On"`、`"Towards"` 等纯介词开头无缩写词的情况），提取为 `shortName`，其余作为 `subtitle`。

### 3.2 浏览态（Browse Stage）交互细节

#### A. 左侧宽导航栏（`SidebarNav`，默认 `256px`）
1. **智能队列区**：
   - `全部文献`（未入回收站总数）
   - `📖 继续阅读`（`effectiveReadStatus === "reading"`，按 `lastOpenedAt` 倒序）
   - `📥 待读收件箱`（`effectiveReadStatus === "inbox"`，按入库时间倒序）
   - `⭐ 重点与高启发`（`starred === true || inspirationScore >= 4`）
   - `未归类`
   - `🗑️ 回收站`（当 `trashedCount > 0` 时显示数量徽标，进入后展台顶部提供「全部恢复」与「清空回收站」）
2. **分类树区**：行高适度放松，长专题名（如 `04 Tool & Agent Adaptation (TTL)`）支持更宽可视区与完整悬浮提示；右键菜单新增 **「绑定自动导出 `refs.bib`…」**（显示绿色已绑定小点）与 **「导出本分类对比矩阵 Markdown」**。
3. **标签右键治理**：在标签胶囊上右键弹出原生 `NSMenu`：**`重命名标签…`**、**`合并到其他标签…`**、**`删除该标签`**（底层在 `LibraryCRUD.swift` 新增 `renameTag(from:to:)` 与 `deleteTag(_:)`，批量更新关联 `items` 的 `raw_zotero_json` 并入队同步）。

#### B. 专题展台（`TopicDesk`）双视图与分组器
1. **展台单行控制栏**：
   - 实时筛选输入框（支持过滤当前专题的简称、标题、作者、标签、`一句话直觉`）+ 快捷筛选胶囊（`年份 ▾`、`≥4★ 高启发`、`仅看未读`）。
   - **分组折叠器（Group By）**：
     - `不分组`
     - `按启发评分`（自动分为 `★★★★★ 核心必读 (5分)`、`★★★★ 重要参考 (4分)`、`★★★ 及以下`、`待生成精读卡` 四组可折叠区块）
     - `按阅读状态`（`继续阅读` / `待读` / `已读完`）
     - `按标签`
   - **视图切换器**：`洞察卡片墙 (⌘1)` | `领域对比矩阵 (⌘2)`。
2. **洞察卡片墙（`DigestCardGrid`）单卡解剖**：
   - **彻底移除附件/笔记展开子行**（不再出现 `XHJ88W4X.pdf`）。
   - **顶行**：左侧大号醒目简称 `Meta-TTL`（`16px/700`）+ 会议年份淡色胶囊 `Preprint '26`；右侧 **`5★` 启发评分徽章** + 星标收藏按钮。无简称论文直接显示两行衬线/半粗标题。
   - **副标题行**：紧凑单行/双行副标题 + 第一作者/机构简写。
   - **按需架构图横幅（仅当 `coverAnnotationKey` 存在时渲染）**：高度 `112px`、`object-fit: contain`，深色模式下衬以柔和哑光纸底 `#E4E2DA`，绝不显示千篇一律的整页文字缩略图。
   - **洞察摘要区**：展示 3 行中文 `一句话直觉`（`13px`，高可读行高 `1.55`）；若暂无 AI 精读卡，则回退展示英文/中文 `abstract` 摘要首句并标注柔和的 `摘要` 标记。
   - **底栏**：最多 2 个流派标签胶囊 + 代码仓库 `GitHub` 快捷外链图标（若解析出 `codeUrl`）+ 右对齐阅读进度（如细进度环/条 `p.4/28` 或绿色 `✓ 已读`）。
3. **领域对比矩阵（`LiteratureMatrix`）**：
   - 表格支持列宽拖拽与首列 `简称 + 年份` 冻结（`position: sticky; left: 0`）：
     - **论文简称 & 来源** | **启发分 (`★`)** | **一句话直觉（核心机制）** | **核心方法拆解（编号粗体要点胶囊）** | **核心局限性** | **可迁移启发 / 我的手记**
   - 单击/双击进入该篇 `Reading Studio`；右上角提供 **「复制为 Markdown 表格」** 按钮。
4. **多选与批量操作**：
   - 支持 `⌘Click`、`⇧Click`、`⌘A` 以及卡片左上角悬停复选框；多选后底部居中浮现毛玻璃操作栏（批量归类、批量加/删标签、合并复制 `\cite{k1,k2}` 或合并 BibTeX、移入回收站）。

---

## 4. 精读态详细设计：单顶栏共生研读台（`ReadingStudio`）

### 4.1 极致单行 `44px` 顶栏（`StudioTopBar`）
彻底废除旧版三层工具条，整个阅读窗口顶部**永远只有 1 行 `44px` 统一顶栏**（左侧预留 `84px` macOS 窗口红黄绿按钮区）：

| 区域 | 控件组成 | 交互与快捷键 |
| :--- | :--- | :--- |
| **左导航区** | `← 展台` 按钮 + `论文简称 ▾` 面包屑按钮（多 PDF 附件时旁附 `Main PDF ▾`） | 点击 `← 展台`（或 `⌘⇧[`）返回刚才的浏览展台并保持滚动位置；点击 `论文简称 ▾`（或 `⌘L`）滑出 **速切抽屉**；`⌃Tab` / `⌃⇧Tab` 在最近打开的会话栈中秒切 |
| **中阅读控制区** | `‹` `›` 跳转历史回退/前进 · `4 / 28` 可输入页码胶囊 · `150% ▾` 视图与纸面菜单 | 点击 PDF 内部引用跳去参考文献/附录后，按 `⌘[` 秒回原段落位置；点击 `4 / 28` 直接敲数字回车跳页；`150% ▾` 内含缩放、适宽/适页、**智能裁白边**、**纸面色调（暖灰/原白/智能深色）**、旋转页面 |
| **右工具区** | `目录浮层` · `搜索 (⌘F)` · `矩形框选 (⇧⌘A)` · `引用与信息 Popover` · `新窗口 (⌘⇧O)` · `伴读栏开关 (⌘\)` | 常驻五彩圆点彻底移除；`引用与信息 Popover` 一键复制 `\cite{key}` / `[@key]` / BibTeX / Agent 引用、编辑元数据、或点 **「在线刷新正式发表元数据」** |

### 4.2 原生 PDF 引擎三大核心升级（`Quillore/WebShell/NativePDFView.swift`）

#### 1. 页内跳转回退栈（Jump History Stack，`⌘[` / `⌘]`）
- 在 `NativePDFContainerView` 中维护 `backStack: [PDFSavedDestination]` 与 `forwardStack: [PDFSavedDestination]`（记录 `(pageIndex, pointInPage)`）。
- 拦截以下所有「非连续滚动的大跨度跳转」自动将跳转前位置压入 `backStack`：
  1. 点击 PDF 内部超链接（重写/监听 `PDFViewDelegate` 或捕获点击前后页码跨度 `>= 2` 页的内部 `PDFActionGoTo`）；
  2. 点击目录大纲（`goToPage`）、搜索命中跳转、右侧笔记 `[p.X]` 锚点跳转。
- 通过 `pdf.state` 事件向前端同步 `canGoBack: Bool` 与 `canGoForward: Bool`，并支持 `pdf.goBack` / `pdf.goForward` Bridge 方法及 `⌘[` / `⌘]` 键盘快捷键。

#### 2. 智能裁白边（Auto-Crop Margins，自动隐藏侧边 arXiv 水印）
- **核心痛点**：论文四周留白（及左侧竖排 `arXiv:xxxx.xxxxx [cs.LG]` 水印）吃掉约 `22%–28%` 水平有效宽度。
- **无损实现方案（不改动原 PDF 文件、不偏移批注 `mediaBox` 存储坐标）**：
  1. 新增 `PDFAutoCropDetector`：对文档采样前 5 页（及当前可见页）通过 `page.selection(for: mediaBox)?.selectionsByLine()` 获取所有文本行矩形（扫描版无文本层时回退为 `100 DPI` 灰度缩略图像素投影）。
  2. **侧边水印剔除启发式**：过滤掉位于左右边缘 `12%` 宽度内且高度/宽度比 `> 4.0`（竖排窄条，即 arXiv 侧边戳）或距顶/底边缘 `< 5%` 的孤立页码行，求正文主体的并集包围盒 `contentRect`，四边向外扩展 `18pt` 舒适边距并与 `mediaBox` 求交，得到归一化裁切框。
  3. 开启 `autoCrop` 时，动态将 `pdfView.displayBox = .cropBox` 并设置内存态 `PDFPage.setBounds(croppedRect, for: .cropBox)`（关闭开关时恢复原始 `originalCropBox`）。因为 `PDFKit` 的批注坐标始终基于页面空间（且 `buildSelectionDraft` 统一与原始 `mediaBox` 对齐校验），既有批注与新画批注 **100% 精准重合，零存储迁移成本**！

#### 3. 柔和哑光暖灰纸面（Warm Matte Paper Tone）
- 新增 `PDFPaperTone` 枚举：`pureWhite` | `warmMatte`（Dark Mode 默认）| `smartDark`。
- **实现方式**：
  - `warmMatte`：在 `QuillorePDFView` 之上覆盖一层不拦截鼠标事件（`hitTest` 返回 `nil`）的轻量滤镜层，采用 `multiplyBlendMode` 叠加 `#E6E3DA`（深色模式下将纯白 `#FFFFFF` 压制为柔和暖灰羊皮纸色，对比度柔和不刺眼，同时**完全不反转任何 RGB 曲线图、热力图与高亮色相**）；舞台背景色同步匹配为 `#1E1E20`。
  - `smartDark`：使用 `CIColorInvert` + `CIHueAdjust`（旋转 `π` 弧度保色相）滤镜组合，供深夜纯文字阅读按需切换。

#### 4. 选区跟随气泡 & 矩形框选架构图（Area / Figure Crop & Cover Pin）
- **文字划选气泡（升级 `PDFSelectionMenuView`）**：
  - 紧凑单排毛玻璃胶囊：`5 色高亮圆点（点击直接以该色高亮）` | `U 下划线` | `💬 评论` | `📝 摘录到手记` | `复制`。
  - 点击 **「摘录到手记」**：同时创建高亮批注并通过 Bridge 事件 `pdf.excerptToNote` 将格式化 Markdown 引用块 `> “选中文本” ([p.4](quillore://open?item=KEY&page=4&annotation=ANN_KEY))` 追加至右侧「我的研读手记」。
- **矩形框选工具（Area Selection Mode）**：
  - 触发方式：点顶栏「框选」图标（`⇧⌘A`）或**在任意时刻按住 `⌥ Option` 键在 PDF 页面上拖拽十字准星**（用橡皮筋选框 `CAShapeLayer` 实时绘制矩形，松手完成框选）。
  - 松手后将该 PDF 页面 `rect` 以 `2.5x` 缩放渲染为高清 `NSImage` / PNG 数据，弹出框选动作气泡：
    1. **`复制截图`**：高清 PNG 直接写入 `NSPasteboard.general`；
    2. **`摘录到手记`**：保存 `type: "image"` 的 `StoredAnnotation` 记录，并在「我的研读手记」追加 `![Figure p.3](quillore://figure/<annKey>) ([p.3](quillore://open?item=KEY&page=3&annotation=ANN_KEY))`；
    3. **`设为卡片封面`**：保存 `type: "image"` 批注并将 `items.cover_annotation_key` 设为该 `annKey`——回到专题展台后，该论文卡片立即展示这张干净的架构图封面！

### 4.3 右侧伴读栏：数据隔离的上下双层结构（`CompanionPane`）

> [!WARNING]
> **防覆盖铁律**：用户的外部 Agent 批量精读工作流（见 `skills/quillore/SKILL.md`）会按 `# AI精读卡片` 前缀定位并用 `quillore note <id> set <noteKey>` **整条覆盖重写**。因此 UI 层必须将 `# AI精读卡片` 与用户的个人手记严格存为**两条独立的 `notes` 记录**，任何 PDF 摘录与手工随笔严禁写入 `# AI精读卡片` 记录！

1. **上层分区：`AI 精读导读卡`（Collapsible Structured Digest）**
   - 当存在 `# AI精读卡片` 时，使用 `ai-card-parser.ts` 解析并渲染为结构化手风琴：
     - **默认展开**：「一句话直觉」与「对我的启发（含 `5★` 评分与可迁移点）」；
     - **默认折叠为单行标题胶囊（点击展开）**：「核心方法与公式（KaTeX 渲染）」、「关键实验与证据（表格）」、「核心局限性」；
     - 标题栏右上角提供 `全部展开/收起` 与 `编辑原文` 小按钮。
2. **下层分区：`我的研读手记`（Personal Scratchpad & Excerpts）**
   - 自动绑定该文献下第一条**不以 `# AI精读卡片` 开头**的 Note（若尚无个人手记，展示安静的输入占位区，首次输入或点击 PDF「摘录到手记」时自动创建标题为 `研读手记` 的独立 Note）。
   - **自动防抖保存（Debounce Auto-Save）**：编辑状态下停止输入 `800ms` 或切换论文/失焦时自动静默保存，彻底移除打断心流的 `window.confirm("有未保存的笔记草稿…")` 阻塞弹窗！
   - **页码与跨文献双向跳转**：扩展 `WebApp/src/markdown/render.ts` 与容器点击事件代理：
     - 拦截 `quillore://open?...` 链接：若 `itemKey` 为当前论文，直接在左侧 PDF 平滑跳转到 `page` / `annotation`；若为其他论文，直接切换研读台（`⌘Click` 开新独立窗口）。
     - 支持 `[[CiteKey]]`（如 `[[Wu2026Beyond]]`）双链语法高亮渲染，悬停预览对方「一句话直觉」，点击直跳该文献。

---

## 5. 新增/扩展 Bridge RPC 接口契约汇总

在 `Quillore/WebShell/QuilloreBridge.swift` 与 `WebApp/src/types.ts` 中新增以下方法与事件：

| 方法 / 事件名 | 方向 | 参数结构 | 返回 / 用途 |
| :--- | :--- | :--- | :--- |
| `items.updateState` | JS → Native | `{ itemKey, starred?: boolean, readStatus?: "inbox"\|"reading"\|"read"\|null, coverAnnotationKey?: string\|null }` | 更新星标、阅读状态、钉选架构图封面 |
| `items.trash` / `items.restore` / `items.purge` | JS → Native | `{ itemKeys: string[] }` | 批量移入回收站、从回收站恢复、永久物理删除 |
| `items.batchOrganize` | JS → Native | `{ itemKeys: string[], addCollections?: string[], removeCollections?: string[], addTags?: string[], removeTags?: string[] }` | 多选批量归类与批量标签修改 |
| `items.refreshMetadata` | JS → Native | `{ itemKey: string, apply: boolean }` | `apply: false` 在线探测 Crossref/arXiv 正式发表元数据并返回 diff；`apply: true` 原位写回升级 |
| `items.dropImport` | JS → Native | `{ paths: string[], collectionKeys: string[], tags: string[] }` | Finder 拖入多个 `.pdf` / `.bib` 路径，进入后台非阻塞入库队列 |
| `tags.rename` / `tags.delete` | JS → Native | `{ from: string, to: string }` / `{ tag: string }` | 左侧标签树全局重命名/合并同义标签与删除 |
| `collections.setAutoExportBib` | JS → Native | `{ collectionKey: string, chooseFile?: boolean, clear?: boolean }` | 绑定/解绑分类自动同步导出本地 `refs.bib` |
| `sync.listConflicts` / `sync.resolveConflict` | JS → Native | `{}` / `{ id: number, strategy: "keepLocal"\|"keepRemote"\|"merged", mergedMarkdown?: string }` | 获取与解决双机同步元数据/笔记冲突 |
| `pdf.goBack` / `pdf.goForward` | JS → Native | `{}` | PDF 页内大跨度跳转历史后退/前进（`⌘[` / `⌘]`） |
| `pdf.setViewOptions` | JS → Native | `{ autoCrop?: boolean, paperTone?: "pureWhite"\|"warmMatte"\|"smartDark", rotateDelta?: -90\|90, areaSelectMode?: boolean }` | 控制智能裁白边、护眼纸色、旋转与矩形框选模式 |
| `ingest.progress` / `pdf.excerptToNote` | Native → JS | 队列进度快照 / `{ itemKey, markdownSnippet, annotationKey }` | 驱动右下角非阻塞导入胶囊与 PDF 一键摘录落入个人手记 |

> [!NOTE]
> **图片与封面资源 URL Scheme**：扩展 `Quillore/WebShell/QuilloreSchemeHandler.swift` 支持 `quillore://figure/<annotationKey>`——若本地 `.quillore/cache/figures/<annotationKey>.png` 已存在则直接流式返回，若不存在则后台打开所属本地 PDF 按该批注 `pageIndex + rects` 即时裁剪生成 PNG 并写入缓存后返回。这样跨设备同步到 MacBook Air 时，无需额外同步零散小图片文件，只要有 PDF + 批注坐标就能自动还原高清架构图封面！

### 5.2 执行 Agent 必看：四大底层架构陷阱与标准解法

1. **陷阱一：`NativePDFContainerView` 位于 `WKWebView` 上方导致 DOM 浮层被遮挡**
   - **成因**：在 `Quillore/WebShell/QuilloreHostView.swift` 中，`pdfContainer` 作为 `NSView` 子视图叠在 `webView` 之上，任何越过 `stageSlotRef` 边界的 HTML DOM 下拉菜单/抽屉都会被原生 PDF 视图盖住。
   - **标准解法（按组件分类处理）**：
     - **全屏模态框**（`SettingsPanel`、`CommandPalette`、`ConflictsModal`、`EditItemModal`）：沿用现有 `modalOpen` 机制，打开期间令 `pdf.layout({ visible: false })`。
     - **推挤式侧栏**（左侧 `QuickSwitcherDrawer` 或目录侧栏、右侧 `CompanionPane`）：作为 Flex/Grid 兄弟列推挤 `stageSlotRef`（由 `ResizeObserver` 实时驱动 `pdf.layout` 收缩宽度），既不遮挡 PDF 又能同屏并排。
     - **轻量顶栏菜单与卡片**（`150% ▾` 视图与纸面菜单、多附件切换菜单）：优先复用已有的原生 `system.showContextMenu`（`NSMenu` 原生菜单，天然浮在所有 `NSView` 之上且最具 macOS 原生质感）；对于富交互的 `InfoCitePopover`，将其锚定在顶栏最右侧（浮于右侧 `CompanionPane` DOM 区域上方），或在展开该 Popover 时暂时隐藏原生 PDF 层/展示静态视口快照，关闭后恢复。
2. **陷阱二：`WKWebView` 内 HTML `DragEvent` 拿不到 Finder 拖入文件的本地绝对路径**
   - **成因**：WebKit 沙箱下的 `event.dataTransfer.files` 不暴露 `file.path`。
   - **标准解法**：在 `QuilloreHostView`（AppKit 层）注册 `registerForDraggedTypes([.fileURL])` 实现 `NSDraggingDestination`：
     - 当 `draggingSource == nil`（外部 Finder 拖入）且包含 `.pdf` 或 `.bib` 文件 URL 时，向前端发送 `bridge.emit(name: "window.externalFileDrag", payload: ["phase": "enter"|"leave"|"drop", "paths": urls.map(\.path)])`；
     - 前端渲染全屏/展台高亮落点提示框，并在收到 `drop` 事件后携带当前激活的 `selectedCollectionKey`（或研读台当前 `itemKey` 作为补充附件）回调 `items.dropImport`。内部卡片拖拽归类（`application/x-quillore-item`）仍走原有 Web DOM Drag & Drop，互不干扰。
3. **陷阱三：`# AI精读卡片` 解析器必须严格兼容真实库内 Markdown 变体**
   - 经核验真实文献库笔记，`ai-card-parser.ts` 须兼容以下真实格式细节：
     - 标题行：`/^#\s*AI精读卡片[：:]\s*(.+)$/m`；紧随其后的可选全角/半角括号元信息段落 `/^[（(]([\s\S]*?)[）)]\s*$/m`（从中用 `/(?:https?:\/\/)?(?:www\.)?(github\.com\/[\w.-]+\/[\w.-]+|huggingface\.co\/[\w.-]+\/[\w.-]+)/i` 提取代码/模型链接）。
     - 五大一级列表项锚点（兼容括号内英文备注有/无、全角/半角冒号）：
       - `/^-\s*\*\*一句话直觉(?:[（(]Insight[）)])?\*\*[：:]\s*/m`
       - `/^-\s*\*\*核心方法与公式\*\*[：:]\s*/m`
       - `/^-\s*\*\*关键实验与证据\*\*[：:]\s*/m`
       - `/^-\s*\*\*核心局限性\*\*[：:]\s*/m`
       - `/^-\s*\*\*对我的启发(?:[（(]1-5\s*分[）)])?\*\*[：:]\s*/m`（从中匹配 `/([1-5](?:\.\d)?)\s*分/` 提取 `inspirationScore`）。
4. **陷阱四：双语国际化（`i18n.ts` / `Localization.swift`）与独立阅读窗口（`?standalone=1`）兼容**
   - 所有新增文案 Key 必须同步写入 `WebApp/src/i18n.ts` 的 `zh` 与 `en` 字典（以及原生气泡涉及的 `Quillore/Localization.swift`），保持 TypeScript 严格类型检查零错误。
   - 独立窗口模式（`standaloneMode.value === true`，由 `⌘⇧O` 或 `quillore open --new-window` 启动）：直接渲染 `ReadingStudio`，自动隐藏顶栏左侧的 `← 展台` 返回键与 `QuickSwitcherDrawer` 入口，其余单行控制、PDF 裁边护眼、右侧双层伴读栏与主窗口完全一致。

### 5.3 全局键盘快捷键规范矩阵

| 快捷键 | 作用域 | 动作说明 |
| :--- | :--- | :--- |
| `⌘K` | 全局 | 呼出/收起全局跨库语义证据检索 & 命令中心 |
| `⌘,` | 全局（主窗口） | 打开系统级设置面板 |
| `⌘0` | 全局 | 聚焦主窗口（在精读态下按 `⌘⇧[` 或点 `← 展台` 返回专题展台） |
| `⌘1` / `⌘2` | 浏览态（专题展台） | 切换「洞察卡片墙」/「领域对比矩阵」 |
| `⌘N` | 浏览态 | 打开添加文献弹窗（默认填入当前专题） |
| `⌘A` / `⌫` | 浏览态 | 全选当前筛选卡片 / 将选中项移入回收站 |
| `⌘L` | 精读态（研读台） | 呼出/收起左侧滑出式同专题 & 已开会话速切抽屉 |
| `⌃Tab` / `⌃⇧Tab` | 精读态 | 在最近打开的研读论文会话栈中正向/反向秒切 |
| `⌘[` / `⌘]` | 精读态（PDF） | PDF 页内大跨度跳转历史后退 / 前进（看附录/参考文献秒回原处） |
| `⌘F` | 精读态（PDF） | 页内文本查找条 |
| `⌘+` / `⌘-` | 精读态（PDF） | PDF 放大 / 缩小 |
| `⇧⌘A`（或按住 `⌥` 拖拽） | 精读态（PDF） | 矩形框选截图 / 架构图批注与封面钉选 |
| `⌘\` | 精读态 | 展开 / 收起右侧伴读栏（AI 精读卡 + 个人手记） |
| `⌘⇧O` | 浏览态 / 精读态 | 在独立对照阅读窗口中打开当前选中论文 |

---

## 6. 分阶段实施路线图（4 个独立可验收 Milestone）

执行 Agent 必须**按 Milestone 顺序逐阶段推进**，每个 Milestone 结束时必须保证 `swift test` 与前端 `npm run build` 100% 零报错通过。

### Milestone 1：数据底座、HLC 兼容同步、检索补齐与 CLI 修复（`QuilloreCore` & `QuilloreCLI`）
- **改动文件**：
  - `DatabaseStore.swift`（新增 `items` 与 `attachments` 幂等列）
  - `BlobMetadataSync.swift`（`SyncItemRecord` / `SyncAttachmentRecord` 可选字段同步）
  - `LibraryModels.swift`、`AppLibrarySnapshot.swift`（暴露阅读进度、星标、阅读状态、`trashedAt`、`coverAnnotationKey`）
  - `LibraryCRUD.swift`（软删除 `trashItem`/`restoreItem`/`purgeItem`、批量 `batchOrganize`、标签 `renameTag`/`deleteTag`）
  - `LibraryStore.swift` & `AnnotationStore.swift`（将批注 `comment` + `text` 纳入 `fts_items`）
  - `QuilloreDeepLink.swift`（新增 `quillore://ingest`）
  - `NoteCommand.swift`（`append --stdin` + 并发写 `SQLITE_BUSY` 退避重试）
- **验收标准**：新增单元测试覆盖旧库升级列、HLC 新旧 JSON 互解、软删除过滤、批注评论检索命中、`note append --stdin` 测试全部通过。

### Milestone 2：两态空间框架与「专题展台（洞察卡片墙 + 领域对比矩阵）」（`WebApp`）
- **改动文件**：
  - 新增 `WebApp/src/ai-card-parser.ts`（解析 `# AI精读卡片` 五段结构、启发评分、代码链接及论文简称切分，附单元测试）
  - 重构 `state.ts` 与 `app.tsx`：引入 `workspaceStage: "browse" | "studio"`、多选集合 `selectedItemKeys`、分组状态 `groupBy`、展台视图 `deskView: "gallery" | "matrix"`
  - 重构 `Collections.tsx`：加宽导航栏、智能阅读队列（继续阅读/待读/高启发/回收站）、标签右键治理菜单
  - 新增 `WebApp/src/components/TopicDesk.tsx`、`DigestCardGrid.tsx`、`LiteratureMatrix.tsx`、`BatchActionBar.tsx`（取代原 `340px` 窄列表 `ItemList.tsx`，彻底隐藏 `XHJ88W4X.pdf` 等内部附件行）
  - 升级 `CommandPalette.tsx`：展示每篇命中的多条 `passages` 页码胶囊，支持 `year:` / `score:` 快捷过滤语法
- **验收标准**：浏览态全宽渲染卡片墙与对比矩阵，支持按 5★ 启发分分组折叠、多选批量操作，点击任意论文丝滑切入精读态。

### Milestone 3：单顶栏「共生研读台」与原生 PDF 引擎升级（`Quillore` + `WebApp`）
- **改动文件**：
  - 重构 `Reader.tsx` & `PdfView.tsx`：合并为**单行 `44px` `StudioTopBar`**（含 `← 展台`、滑出式 `QuickSwitcherDrawer`、可点击输入页码胶囊、回退/前进按钮、纸面设置菜单、`InfoCitePopover`），废除 `阅读/概览/笔记/引用` 四个全屏 Tab 与常驻五彩圆点
  - 重构 `NotesPane.tsx` → `CompanionPane.tsx`：实现上层折叠式 `# AI精读卡片` + 下层数据隔离式 `我的研读手记`（防抖自动保存）+ `批注流` 轻切换；扩展 `markdown/render.ts` 支持同篇 `[p.X]` 与跨篇 `[[CiteKey]]` 点击直跳
  - 升级 `NativePDFView.swift` & `QuilloreSchemeHandler.swift`：
    1. 页内跳转回退栈（`⌘[` / `⌘]`）与阅读进度持久化；
    2. `PDFAutoCropDetector` 智能裁白边（剔除侧边 arXiv 水印）；
    3. `warmMatte` 暖灰护眼纸面与 `smartDark` 智能反色；
    4. 升级选区气泡（含下划线、一键带锚点摘录到手记）+ `⌥` 拖拽/`⇧⌘A` 矩形框选截图与「钉选为卡片封面」（`quillore://figure/<annKey>` 按需裁剪缓存）。
- **验收标准**：阅读界面仅一行 `44px` 顶栏；Dark Mode 下纸面柔和不刺眼且彩色图表不失真；`⌘[` 跳附录秒回；框选架构图可贴入手记或设为展台卡片封面；重启 App 自动回到上次阅读页码。

### Milestone 4：拖拽批量导入、元数据在线刷新、`refs.bib` 自动同步与冲突面板
- **改动文件**：
  - `QuilloreHostView.swift` / `QuilloreBridge.swift` / `EditBridge.swift`：支持 Finder 拖放多文件（`.pdf` / `.bib`）非阻塞队列入库、`quillore://ingest` 后台处理 + Settings Bookmarklet 指引
  - `BibTeX.swift` & `QuilloreUserConfig.swift`：实现 `.bib` 解析导入与分类绑定本地 `refs.bib` 变更自动导出
  - `IngestService.swift`：新增已有预印本条目的在线正式发表元数据探测与无损升级（`items.refreshMetadata`）
  - 新增 `WebApp/src/components/ConflictsModal.tsx` 与 `IngestQueuePill.tsx`
  - 同步更新 `DESIGN.md` 为 v0.6 两态工作台视觉规范

---

## 7. 执行 Agent 必读工程红线与本机部署规范

> [!CAUTION]
> 执行 Agent 在修改代码、运行测试与本地编译安装时，**必须严格遵守** `AGENTS.md` 中的以下红线：

1. **严禁直接读写线上文献库文件**：测试只能使用临时目录 Vault，绝不可在测试中直接改动 `/Volumes/Data/Quillore` 下的 `.quillore/library.sqlite`。
2. **严禁修改工程文件里的默认签名配置**：不得更改 `Quillore.xcodeproj/project.pbxproj` 或 `.github/workflows/release.yml` 中的 `CODE_SIGN_IDENTITY = "-"`（GitHub Release 必须保持 adhoc 签名）。
3. **本机（Mac Mini）编译、签名与安装标准流水线**：
   每次修改前端或 Swift 代码后，按以下顺序完整构建并用本机自签名证书 **`Quillore Local Sign`** 签名（防止 `cdhash` 变化导致外置盘 `/Volumes/Data/Quillore` 触发 macOS TCC 阻塞 `quillore serve`）：
   ```bash
   # 1. 前端构建与核心库单测
   cd WebApp && npm run build && cd ..
   swift test --package-path Packages/QuilloreCore

   # 2. Release 编译并使用 Quillore Local Sign 签名
   xcodebuild -project Quillore.xcodeproj -scheme Quillore -configuration Release -derivedDataPath .derived-release CODE_SIGN_IDENTITY="Quillore Local Sign" build

   # 3. 覆盖安装到 /Applications/Quillore.app 并严格校验签名与重启语义检索服务
   rsync -a --delete .derived-release/Build/Products/Release/Quillore.app/ /Applications/Quillore.app/
   codesign --force --sign "Quillore Local Sign" -i com.nullskymc.quillore.cli /Applications/Quillore.app/Contents/Helpers/quillore
   codesign --force --preserve-metadata=entitlements --sign "Quillore Local Sign" /Applications/Quillore.app
   codesign --verify --deep --strict /Applications/Quillore.app
   launchctl kickstart -k gui/$(id -u)/com.nullskymc.quillore.serve
   ```
4. **双机同步验证**：如果用户在 MacBook Air 上同步升级，确保新版写入 Google Drive BlobStore 的 `SyncItemRecord` / `SyncAttachmentRecord` 满足新旧双向容错（先跑 `quillore sync --dry-run --json` 验证无异常后再正式同步）。
