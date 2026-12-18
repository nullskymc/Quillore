# Quillore v0.6.3 浏览态宽屏「速览抽屉」与黄金行宽布局规范（Execution-Ready Spec）

> [!IMPORTANT]
> 本规范在当前已完成的 **v0.6.2 纯元数据清爽工作台** 基础上，专项解决**宽窗口（`1500px–2560px`）下列表行中间出现 `800–900px` 空白断裂带、空间利用率不足**的问题。纯 `WebApp` 前端布局与交互增强（无需改动 Swift 或 SQLite），改完运行 `npm test && npm run build` 并按 `AGENTS.md` 本地签名部署即可。

---

## 1. 空间几何重构目标（Finder / Readwise Reader 范式）

在宽窗口浏览态下，引入右侧可折叠、可拖拽调宽的 **「速览抽屉（`DeskInspector`，默认 `380px`）」**，形成黄金三段比例，而在进入 PDF 精读时依然切换为全屏无干扰的 **精读态（Reading Studio）**：

```mermaid
flowchart LR
    subgraph Browse["浏览态 Browse Stage (宽屏黄金三段)"]
        Nav["左导航栏 256px\n(队列 / 专题树 / 标签)"]
        List["中列表区 flex:1 (内容限宽 max-width: 1080px)\n完整标题不截断 + 消除中间 900px 空白带\n支持 ↑/↓ 键流式游走"]
        Inspector["右速览抽屉 380px (⌘I 可折叠 / 可拖拽调宽)\n「阅读原文 ↵」+ 引用菜单 + 分类/标签整理\n「原始 Abstract | 已有笔记预览」一键切换"]
    end

    subgraph Studio["精读态 Reading Studio (全屏沉浸阅读)"]
        PDF["左原生 PDFView"]
        Companion["右全高伴读栏 (笔记 | 批注 | 概览)"]
    end

    List -->|"单击 / ↑↓ 方向键"| Inspector
    List -->|"双击 / 回车 / 点击行内「阅读 →」"| Studio
    Inspector -->|"点击「阅读原文 ↵」"| Studio
```

### 一并顺手修复的 2 处实机细节
1. **顶栏两个「年份」胶囊撞名**：当前排序按钮 `[↓ 年份 ▾]` 与年份筛选按钮 `[年份 ▾]` 紧挨着同名显示。将排序按钮文案改为带前缀的 **`排序: 年份`**（英文 `Sort: Year`），年份筛选未选时改为 **`全部年份`**（复用 `deskAllYears`）。
2. **`ReasoningBank` 等仅在 `url` 或 `doi` 含 `arxiv` 的文献只显示裸年份 `2026`**：在 `abbreviateVenue` 中补充对 `item.url`（含 `arxiv.org`）与 `item.doi`（含 `10.48550/arxiv`）的识别，统一归一为 **`arXiv '26`**。

---

## 2. 状态与焦点模型设计（`WebApp/src/state.ts`）

必须将 **「单篇速览焦点（`deskActiveKey`）」** 与 **「多选批处理集合（`selectedItemKeys`）」** 严格解耦——单击或按 `↑/↓` 切换速览论文时，**绝不能弹出底部的 `BatchActionBar`（已选 1 篇）**！

在 [state.ts](file:///Volumes/Data/DevelopProject/Quillore/WebApp/src/state.ts) 中新增：

```ts
export const DESK_INSPECTOR_WIDTH_DEFAULT = 380
export const DESK_INSPECTOR_WIDTH_MIN = 320
export const DESK_INSPECTOR_WIDTH_MAX = 520

export type DeskInspectorTab = "abstract" | "notes"

export const deskInspectorOpen = signal<boolean>(readBool("quillore.deskInspectorOpen", true))
export const deskInspectorWidth = signal<number>(
  readClampedInt("quillore.deskInspectorWidth", DESK_INSPECTOR_WIDTH_MIN, DESK_INSPECTOR_WIDTH_MAX) ??
    DESK_INSPECTOR_WIDTH_DEFAULT,
)
export const deskActiveKey = signal<string | null>(null)
export const deskInspectorTab = signal<DeskInspectorTab>(
  readEnum("quillore.deskInspectorTab", ["abstract", "notes"], "abstract"),
)

export function setDeskInspectorOpen(next: boolean): void {
  deskInspectorOpen.value = next
  writeStorage("quillore.deskInspectorOpen", next ? "true" : "false")
}

export function toggleDeskInspector(): void {
  setDeskInspectorOpen(!deskInspectorOpen.value)
}

export function setDeskInspectorWidth(width: number): void {
  const clamped = Math.min(DESK_INSPECTOR_WIDTH_MAX, Math.max(DESK_INSPECTOR_WIDTH_MIN, Math.round(width)))
  deskInspectorWidth.value = clamped
  writeStorage("quillore.deskInspectorWidth", String(clamped))
}

export function setDeskInspectorTab(tab: DeskInspectorTab): void {
  deskInspectorTab.value = tab
  writeStorage("quillore.deskInspectorTab", tab)
}
```

- 当 `enterStudio(itemKey)` 被调用时，同步写入 `deskActiveKey.value = itemKey`，以便按 `← 展台` 返回浏览态时，焦点与右侧速览抽屉依然停留在刚才阅读的那篇论文上。

---

## 3. 新建浏览态速览抽屉组件（`WebApp/src/components/DeskInspector.tsx`）

新建 `WebApp/src/components/DeskInspector.tsx`，当 `deskInspectorOpen.value === true` 时渲染在 `TopicDesk` 右侧：

### 3.1 当前预览文献解析规则
- 由父组件 `TopicDesk` 传入当前可见列表对应的 `activeItem: LibraryItem | null`：
  - 若 `deskActiveKey.value` 在当前过滤后的 `orderedKeys` 中，取该文献；
  - 否则自动回退取 `filteredItems[0] ?? null`（保证切换任意非空分类时，右侧抽屉立刻呈现第一篇文献概览，**永不出现空洞的「请选择一篇文献」死白板**）。
  - 仅当当前分类/筛选结果 `filteredItems.length === 0` 时，抽屉自动隐藏或展示安静空态。

### 3.2 抽屉内部结构（自上而下 4 个清爽区块，严禁冗余出版字段）

1. **顶部固定操作栏（`.desk-insp-topbar`）**：
   - 左侧主行动按钮（`.tool-btn.primary.desk-open-studio-btn`）：**`阅读原文 ↵`**（若处于回收站则显示 `从回收站恢复`），点击执行 `enterStudio(item.key)`。
   - 右侧紧凑工具组：
     - **`引用` 按钮**：点击通过 `openContextMenuAt` 调起原生菜单（`复制 \cite{key}`、`复制 [@key]`、`复制 BibTeX`、`复制 Agent 引用`、`---`、`在 Finder 中显示`、`编辑元数据…`）；
     - **`新窗口打开` 图标按钮**（`ExternalIcon`，`openItemInNewWindow(item.key)`）；
     - **`星标` 图标按钮**（`StarIcon`，切换 `item.starred`）。

2. **题名与阅读状态头（`.desk-insp-hero`）**：
   - **可选钉选架构图预览**：若 `item.coverAnnotationKey` 非空，在顶部展示圆角架构图缩略框（`max-height: 148px; object-fit: contain;`，点击图片同样可直达精读态）。
   - **完整可复制标题**（`15px`，`font-weight: 650`，`line-height: 1.4`，`user-select: text`）。
   - **完整作者列表**（`authorFull(item.authors)`，`12.5px`，`color: var(--text-2)`）。
   - **来源与唯一外部链接行**：显示完整或缩写来源年份（`[item.venue || abbreviateVenue(item), item.year > 0 ? String(item.year) : ""].filter(Boolean).join(" · ")`）+ **唯一去重外部链接胶囊**（优先级：`arXiv` > `DOI` > `URL`，不重复罗列）。
   - **三段式阅读状态切换条**：`待读 | 继续阅读 | ✓ 已读`（复用 `.icp-status-row` 样式，阅读中若 `lastReadPage > 0` 可在文字旁附带 `(p.4/31)`）。

3. **即时归属整理区（`.desk-insp-org`，单份无重复）**：
   - 直接挂载 `<dl className="facts facts-compact overview-facts"><CollectionEditor item={item} /><TagEditor item={item} /></dl>`。
   - 用户在收件箱里按 `↓` 键逐篇看 Abstract 时，不用打开任何弹窗或 PDF 就能顺手归入专题文件夹、增删标签！

4. **双模内容预览区（`摘要` | `笔记` 轻量分段切换）**：
   - 分段头部（`.desk-insp-tabs`）：
     - Tab 1：**`摘要`**（`Abstract`）
     - Tab 2：**`笔记`**（若有笔记显示篇数角标 `笔记 · 1`）
     - *记忆偏好*：切换状态保存在 `deskInspectorTab` 信号中——保持在 `摘要` 时按 `↓` 键可连续速览每篇论文的原始英文摘要；切到 `笔记` 时按 `↓` 键可连续翻看每篇论文已有的 Markdown 笔记！
   - **`摘要` 面板**：渲染 `item.abstract.trim()`（`13px`，`line-height: 1.62`，`color: var(--text-2)`，`user-select: text`；为空时浅色提示 `暂无摘要` + 快捷按钮 `在线补全元数据`）。
   - **`笔记` 面板**：
     - 若 `item.notes.length > 0`：若有多篇笔记则在顶部展示紧凑胶囊切换（复用通用 `compactNoteLabel`），正文使用只读 `MarkdownView` 完整渲染（支持 GFM 表格与 KaTeX 公式），右上角提供 `在研读台中编辑 →` 按钮（调用 `openCompanionTab("notes"); enterStudio(item.key)`）。
     - 若 `item.notes.length === 0`：浅色提示 `暂无笔记` + `新建笔记 →` 按钮（进入精读态并打开新建笔记编辑器）。

---

## 4. 列表行交互、键盘流与黄金版心（`TopicDesk.tsx` & `DigestCardGrid.tsx`）

### 4.1 展台主容器双栏拆分与最大行宽兜底（`TopicDesk.tsx` + `styles.css`）

1. **顶栏右侧新增「速览栏开关」按钮**：
   - 在 `TopicDesk.tsx` 顶栏 `+` 按钮右侧（或视图切换器旁）新增 `PanelRightIcon` 按钮：
     - `className={deskInspectorOpen.value ? "icon-btn active" : "icon-btn"}`
     - `title={`${t("toggleInspector")} (⌘I)`}`
     - 点击调用 `toggleDeskInspector()`。
2. **主体区域 `.desk-workspace` 横向拆分**：
   ```tsx
   <div className="desk-workspace">
     <div className="desk-main-col">
       <div ref={scrollRef} className="desk-body scroll" onScroll={...}>
         <div className="desk-body-inner">
           {/* PaperRowList 或 MinimalPaperGrid */}
         </div>
       </div>
       <BatchActionBar />
     </div>
     {deskInspectorOpen.value && filteredItems.length > 0 ? (
       <>
         <div className="desk-inspector-resizer" onPointerDown={startInspectorResize} />
         <DeskInspector item={activePreviewItem} style={{ width: `${deskInspectorWidth.value}px` }} />
       </>
     ) : null}
   </div>
   ```
3. **黄金行宽限制（彻底消灭超宽屏中间空白带）**：
   - `.desk-body-inner` 设置 `max-width: 1080px; width: 100%; margin: 0 auto;`：
     - 当 `1800px` 窗口开启 `256px` 侧栏 + `380px` 速览抽屉时，中间列表区本身就是舒适的 `~1120px`，`.desk-body-inner` 自然铺满；
     - 即使在 `2560px` 超宽显示器或用户手动关掉速览抽屉时，`1080px` 居中黄金版心也能确保标题与右侧 `ICML '26` 徽章始终保持在舒适的一眼视幅之内，**永远不会再拉出 900px 空白沙漠**！
   - 响应式保护：`@media (max-width: 1060px)` 下隐藏 `.desk-inspector` 或将其收起，确保窄窗口下中间列表仍有充足宽度完整显示论文长标题。

### 4.2 单击速览 vs 一键/双击精读（零摩擦交互规则）

在 `DigestCardGrid.tsx`（`PaperRow` 与 `MinimalPaperCard`）中区分 `deskInspectorOpen.value` 状态：

1. **当速览抽屉开启时（`deskInspectorOpen.value === true`）**：
   - **普通单击条目**：仅设置 `deskActiveKey.value = item.key`（该行呈现柔和 `.focused` 浅底高亮，右侧速览抽屉零延迟刷新为该篇内容；若此前有多选 `anySelected` 且未按修饰键，清空多选并聚焦该行）。
   - **进入全屏 PDF 精读的 3 条零摩擦路径**：
     1. **双击条目任意位置**（`onDblClick={() => enterStudio(item.key)}`）；
     2. **单点行内悬浮出现的 `阅读 →` 胶囊按钮**（`.paper-row-open-btn`：当行处于 `:hover` 或 `.focused` 时在右侧元数据区左侧平滑显现，鼠标党无需双击也能一键进 PDF！）；
     3. **按键盘 `Enter` 键**，或点击右侧抽屉顶部的 **`阅读原文 ↵`** 按钮。
2. **当速览抽屉关闭时（`deskInspectorOpen.value === false`）**：
   - **普通单击条目**：保持原有的直接进入精读态 `enterStudio(item.key)`，不增加任何多余点击！
3. **`⌘/Ctrl + 单击`、`Shift + 单击` 与点击左侧勾选框**：在两种模式下均保持一致的多选批处理行为。

### 4.3 浏览态键盘流（`WebApp/src/app.tsx`）

在 `app.tsx` 的全局键盘处理中补充浏览态（`workspaceStage.value === "browse"` 且焦点不在输入框/弹窗内）快捷键：
- **`ArrowDown` / `ArrowUp`**：在当前可见 `orderedKeys` 中上下移动 `deskActiveKey`（若未设置则跳至首篇），并通过 `document.querySelector(\`[data-paper-key="\${nextKey}"]\`)?.scrollIntoView({ block: "nearest" })` 自动跟随滚动（需在 `PaperRow` 与 `MinimalPaperCard` 根节点加上 `data-paper-key={item.key}` 属性）。
- **`Enter`**：若 `deskActiveKey` 指向非回收站有效文献，立即调用 `enterStudio(deskActiveKey.value)`。
- **`⌘I`（`mod && key === "i"`）**：
  - 在 `browse` 态调用 `toggleDeskInspector()`；
  - 在 `studio` 态切换/展开伴读栏的 `概览 (overview)` Tab。

---

## 5. 细节修正、多语言词条与验收清单

### 5.1 顺手修复项代码要点
1. **`WebApp/src/library.ts` `abbreviateVenue` 增强**：
   - 将参数类型扩充为 `Pick<LibraryItem, "venue" | "kind" | "year" | "arxiv" | "doi" | "url">`；
   - 当 `raw`（`venue`）为空时：若 `Boolean(item.arxiv) || /arxiv\.org/i.test(item.url ?? "") || /arxiv/i.test(item.doi ?? "")` 为真，统一令 `short = "arXiv"`（使 `ReasoningBank` 等文献正确显示 `arXiv '26` 而非孤零零的 `2026`）。
2. **`WebApp/src/components/TopicDesk.tsx` 顶栏按钮文案区分**：
   - 排序胶囊文案改为：`t("sortButtonPrefix", sortLabel)` → 中文 `"排序: 年份"` / `"排序: 最近添加"`，英文 `"Sort: Year"` / `"Sort: Date Added"`；
   - 年份筛选胶囊未选年份时使用 `t("deskAllYears")` → 中文 `"全部年份"`，英文 `"All Years"`。

### 5.2 新增双语词条（`WebApp/src/i18n.ts`）
- `toggleInspector`: `"显示/隐藏速览栏"` / `"Toggle Preview Pane"`
- `openInStudioEnter`: `"阅读原文 ↵"` / `"Read PDF ↵"`
- `rowReadAction`: `"阅读 →"` / `"Read →"`
- `inspectorTabAbstract`: `"摘要"` / `"Abstract"`
- `inspectorTabNotes`: `"笔记"` / `"Notes"`
- `editNoteInStudio`: `"在研读台中编辑 →"` / `"Edit in Studio →"`
- `sortButtonPrefix`: `(label: string) => \`排序: \${label}\`` / `(label: string) => \`Sort: \${label}\``

### 5.3 构建、单测与本地签名部署校验

```bash
# 1. 补充 abbreviateVenue(url 含 arxiv.org -> "arXiv '26") 单测后运行前端测试与构建
cd /Volumes/Data/DevelopProject/Quillore/WebApp && npm test && npm run build

# 2. 按 AGENTS.md 使用本地自签名证书编译更新 /Applications/Quillore.app（严禁改动 project.pbxproj 的 CODE_SIGN_IDENTITY = "-"）
cd /Volumes/Data/DevelopProject/Quillore
xcodebuild -project Quillore.xcodeproj -scheme Quillore -configuration Release CODE_SIGN_IDENTITY="Quillore Local Sign" -derivedDataPath .derived-local build
rsync -a --delete .derived-local/Build/Products/Release/Quillore.app/ /Applications/Quillore.app/
codesign --force --sign "Quillore Local Sign" -i com.nullskymc.quillore.cli /Applications/Quillore.app/Contents/Helpers/quillore
codesign --force --preserve-metadata=entitlements --sign "Quillore Local Sign" /Applications/Quillore.app
codesign --verify --deep --strict /Applications/Quillore.app
```
