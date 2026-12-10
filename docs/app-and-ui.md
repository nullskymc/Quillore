# macOS 桌面应用与前端设计（沿用 Aureways 风格）

Quillore 桌面端采用与 [Aureways](file:///Volumes/Data/DevelopProject/Aureways/README.zh-CN.md) 相同的原生轻壳架构：**Swift/AppKit (macOS 26+ Liquid Glass) + 单 `WKWebView` (Preact + `@preact/signals` + Vite)**，但定位严格聚焦在**文献浏览、PDF 精读、批注与 Markdown 笔记**，不内嵌 ACP Agent 侧边栏。

---

## 1. 界面布局（三栏专注模式）

```text
┌──────────────────┬───────────────────────────┬─────────────────────────────────────────┐
│ 侧栏 (Liquid     │ 文献列表 / 搜索栏         │ 主阅读区 (多标签页)                     │
│ Glass 透明玻璃)  │ ⌘K 混合搜索 (ANE + FTS5)  │ [PDF 精读] [Notes.md] [BibTeX / 元数据] │
│                  │                           │                                         │
│ • 全部文献 (68)  │ ┌───────────────────────┐ │  PDF 页面渲染 + 高亮/下划线批注层       │
│ • 最近阅读       │ │ Tent: Fully Test-Time │ │  (选中文字弹出轻量色块批注条)           │
│ • 未归类         │ │ Wang et al. · 2021    │ │                                         │
│                  │ │ [ICLR] [TTA] ● 本地   │ │  右侧可折叠精简 Inspector (⌥⌘I):        │
│ 分类树           │ └───────────────────────┘ │   - 论文元信息 / arXiv / DOI 快捷复制   │
│ ▾ TTI / TTA /TTT │ ┌───────────────────────┐ │   - 当前论文批注列表 (点击跳转页码)     │
│   00 Surveys     │ │ DUET - Dual-Persp...  │ │   - 关联 notes.md 快捷编辑 /            │
│   01 Vision TTA  │ │ Lee et al. · 2025     │ │     按条编辑 notes，投影到 notes.md     │
│ ▾ Domain Adapt.  │ │ [NeurIPS] ☁ 按需云端  │ │                                         │
│   02 SFDA        │ └───────────────────────┘ │                                         │
│                  │                           │                                         │
│ 同步状态徽章     │ 底部: 拖拽 PDF / ⌘I 导入  │                                         │
└──────────────────┴───────────────────────────┴─────────────────────────────────────────┘
```

### 核心交互细节
- **红绿灯与玻璃质感**：隐藏系统标题栏，红绿灯落在左侧 Liquid Glass 侧栏顶部，支持跟随系统 / 浅色 / 深色主题。
- **极速检索（`⌘K`）**：在顶部搜索框输入自然语言或关键词，直接调 `QuilloreCore.HybridSearchEngine`，毫秒级返回匹配文献并直接高亮命中的页码片段，回车直达对应 PDF 页。
- **多标签阅读**：主区支持同时打开多篇论文 PDF 或 `notes.md`，切换零重载；侧栏和列表可一键收起（`⌘\`）进入全屏沉浸精读模式。
- **拖拽归类**：把文献拖到侧栏分类上是加入该分类；按住 ⌥ 再放下是移动（离开原来的分类）。松开后有撤销。
- **拖拽与快捷入库（`⌘I`）**：粘贴 arXiv ID / DOI / URL 或把 PDF 拖进窗口，后台抓取元数据、归档到 `library/`、建向量并入队同步。不存在的目标分类会报错，不会自动创建。
- **笔记**：多条 child note 在 App 里按条保存（桥 `notes.save` / `notes.delete`）。`notes.md` 是数据库投影，外部直接改它会被下次投影覆盖，所以不再把「在 Aureways 里改同一份 notes.md」当作回写通道。
- **同步状态**：侧栏状态点表示同步中、空闲、出错或有冲突。点冲突数打开冲突界面。后台在启动约 5 秒后同步一次，之后每 15 分钟，回到前台也会再试。

---

## 2. Swift 原生壳 ↔ `WKWebView` 桥接协议

### 2.1 自定义资源协议（`WKURLSchemeHandler`）
注册 `quillore://` 协议，避免把大 PDF 经 Base64 塞进 JS Bridge：
- `quillore://app/...`：加载 Vite 构建的前端静态资源（开发期切换至 `http://localhost:5173` 热更新）。
- `quillore://pdf/<attachmentKey>`：以字节流和 `Range` 响应本地 PDF。文件不在时立刻 **404**，JSON 为 `{"category":"missing","local_state":"...","downloadable":true|false}`，不在这个请求里阻塞下载。
- `quillore://thumb/<attachmentKey>`：返回 `PDFKit` 生成并缓存的首页缩略图。

### 2.2 强类型 RPC Bridge（`window.quilloreBridge`）
通过 `WKScriptMessageHandlerWithReply` 实现 Promise 风格异步调用（前端 TypeScript 与 Swift `Codable` 严格对齐）：

| 方法 | 作用 |
| :--- | :--- |
| `library.snapshot` | 一次取回侧栏、列表和当前库要用的快照 |
| `items.organize` | 改一篇文献的分类与标签 |
| `search.query` | `{ query, mode, top, collectionKey }`。`mode` 为 `hybrid`（默认）、`semantic` 或 `lexical` |
| `notes.save` | 保存一条笔记。`noteKey` 为空则新建。其他笔记不动 |
| `notes.delete` | 删除一条笔记。未同步过的只删本地 |
| `annotations.list` / `create` / `update` / `delete` | 按附件列出或改批注 |
| `attachments.materialize` | 把缺失的 PDF 拉到本地。进度事件是 `attachment.download` |
| `sync.status` / `sync.runNow` | 读侧栏状态，或立刻跑完整同步流水线 |
| `sync.conflicts` / `sync.resolveConflict` | 列出并处理 `conflict:` 行 |
| `sync.configureZotero` / `sync.zoteroStatus` / `sync.disconnectZotero` | API Key。设置页有「去 Zotero 创建 Key」；只读 Key 会警告无法推回 |
| `sync.googleDriveLogin` / `Logout` / `Cancel` | Drive PKCE。内置客户端走中转，见 [oauth-relay.md](oauth-relay.md) |
| `settings.blobConfig` / `saveBlobConfig` | `activeBlobBackend`、`cachePolicy`、`maxCacheGB`、`localBlobPath` |
| `cli.status` / `cli.install` / `cli.uninstall` | 见 2.4 |
| `system.revealInFinder` / `system.openExternal` | 在 Finder 中显示、打开外链 |

### 2.3 原生 → 前端推送事件
- 库变更：CLI 或后台同步写完库之后发 Darwin notification，壳再通知 WebView 刷新列表。这不监视 `notes.md` 的外部编辑。
- `attachment.download`：`attachments.materialize` 的进度与失败。
- 同步状态由 `sync.status` 轮询进侧栏的点，不靠一条单独的进度 scheme。

### 2.4 内置 CLI
App 包里带 `Contents/Helpers/quillore`（连同旁边的依赖 bundle，ad-hoc 签名）。设置页「命令行工具」把它链接到 `~/.local/bin/quillore`。

- 桥：`cli.status`、`cli.install`、`cli.uninstall`。
- 该路径若已是别的链接或普通文件，安装返回需要确认；再调 `cli.install` 且 `force: true` 才会替换。卸载只拆指向本 App 的链接。
- `pathContainsBin == false` 时，设置页提示把 `export PATH="$HOME/.local/bin:$PATH"` 加进 shell 配置。App 与这条 CLI 读同一份 `~/.config/quillore/credentials.json`。

---

## 3. PDF 阅读与批注渲染选型

- **原生渲染**：在 `QuilloreHostView` 中嵌入 macOS 原生 `PDFKit.PDFView`，精确对齐前端预留的 `.pdf-native-stage` 区域，直接读取本地 PDF 文件；选区菜单、高亮/下划线/便签批注叠层与批注编辑气泡均由原生 AppKit/SwiftUI 弹出层承载，右侧批注侧栏与工具栏保留在 `WKWebView` (Preact) 中并通过 Bridge 双向同步。
- **坐标对齐**：`PDFSelection` / `PDFAnnotation` 直接使用 PDF 用户空间点坐标（原点左下、y 向上）写入 `position_json`，保留 3 位小数并计算真实 `textOffset` 与 `sortIndex`（`PPPPP|OOOOOO|TTTTT`）。发给 Zotero 的 `annotationPosition` 是这段 JSON 的字符串，不含 `pageLabel`；`pageLabel` 留在本地 `position_json`，并另以 `annotationPageLabel` 推送。细节见 [zotero-sync.md](zotero-sync.md)。
- **备选外部打开**：任意时刻支持一键用 macOS 原生 Preview / PDF Expert 打开同一本地文件（`⇧⌘O`）。

---

## 4. 前端技术栈（与 Aureways 保持一致）

- **框架**：Preact 10 + `@preact/signals`（极小包体、细粒度响应）
- **构建**：Vite 6 + TypeScript 5
- **Markdown / 公式**：`marked` + `katex` + `dompurify` + `@shikijs/core`（直接沿用 Aureways 依赖栈，渲染 `notes.md` 与论文摘要公式）
- **测试**：`node` + `linkedom` 前端逻辑单测 + Swift `XCTest` / `Swift Testing` 覆盖 `QuilloreCore` 同步、存储与检索。
