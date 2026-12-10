<p align="center">
  <img src="../Assets/AppIcon.iconset/icon_128x128@2x.png" width="96" height="96" alt="Quillore Icon" />
</p>

<h1 align="center">Quillore</h1>

<p align="center">
  <strong>原生 macOS 本地优先学术文献管理与阅读工具</strong><br />
  轻快阅读 · 兼容 Zotero 同步 · 离线语义检索 · AI Agent 友好
</p>

<p align="center">
  <a href="../README.md">English</a> · <strong>简体中文</strong>
</p>

<p align="center">
  <em>适用于 Apple Silicon Mac · macOS 26 及以上</em>
</p>

---

Quillore 是一套专为 macOS 打造的本地优先（Local-First）学术文献库。你可以用它管理、阅读和批注论文，同时无缝接入现有的 Zotero 生态，并借助 Apple Neural Engine 实现完全离线的语义检索，或通过内置命令行工具让 AI 助手直接协助你的科研工作流。

## 核心特性

- **原生 PDF 阅读与多标签工作台**
  基于原生 PDFKit 渲染，支持书签目录导航、适合宽度/整页缩放、多色高亮与批注、专注阅读模式（`⌘\`），以及多标签页同时对照阅读多篇论文。
- **多种方式快速收录论文**
  支持输入 **DOI、arXiv ID 或论文链接**自动抓取元数据与 PDF，支持导入本地 PDF 并自动识别文献信息，也支持手动新建与编辑。内置 Markdown 笔记与一键复制/导出 BibTeX。
- **与 Zotero 无缝双向同步（也可独立使用）**
  填入 Zotero Personal API Key 即可双向同步条目、分类、标签、笔记和 PDF 批注；你依然可以继续用 Zotero 浏览器插件或移动端收藏文献，改动会自动同步回 Quillore。如果不使用 Zotero，也可以创建纯本地文献库。
- **摆脱 300 MB 空间限制，PDF 归你掌控**
  PDF 附件不占用 Zotero 免费云空间，可同步至你自己的 **Google Drive**（支持「全部下载」或「按需下载 + 本地缓存上限」），也支持本地镜像目录或 S3 兼容对象存储。
- **人类可读的本地目录结构**
  所有论文与附件都以清晰可读的文件夹保存在你的本地文献库中，同时自动维护按分类组织的符号链接目录。直接在 Finder 中查找、备份或归档，不再面对 8 位随机哈希文件夹。
- **离线混合语义检索（Apple Neural Engine 加速）**
  内置极速全文关键词检索，并支持按需下载本地 `Qwen3-Embedding` 模型（约 512 MiB），通过 Apple 神经网络引擎实现语义 + 关键词混合搜索。模型按需加载、不占安装包体积，检索过程无需联网。
- **内置命令行工具与 AI Agent 支持**
  App 内一键安装 `quillore` CLI，全面支持 `--json` 结构化输出，并附带标准 Agent Skill（[`skills/quillore/SKILL.md`](../skills/quillore/SKILL.md)），让 Claude、Cursor、Antigravity 等 AI 工具直接检索、精读、批注和整理你的文献库。

---

## 安装与快速上手

### 1. 下载安装

前往 [GitHub Releases](https://github.com/nullskymc/Quillore/releases) 下载最新的 `Quillore-*.dmg`，打开后将 **Quillore.app** 拖入「应用程序」文件夹。

> **首次打开提示**：由于目前没有 Apple 开发者签名证书与公证（Notarization），首次打开时 macOS 可能会提示“无法验证开发者”或“文件已损坏”。请在终端清除隔离属性并在本机自签名后重新打开：
> ```bash
> xattr -cr /Applications/Quillore.app
> codesign --force --deep --sign - /Applications/Quillore.app
> ```

### 2. 首次启动向导

打开 Quillore 后，引导流程会带你完成初始化：

1. **选择使用方式**
   - **连接 Zotero（推荐）**：前往 [Zotero API Keys 页面](https://www.zotero.org/settings/keys) 创建一个具有文献库与笔记读写权限的 Personal API Key 并粘贴到 Quillore。
   - **不使用 Zotero**：建立只保存在当前 Mac 上的独立文献库（之后随时可在设置中连接 Zotero）。
   - **打开已有文献库**：直接打开已有的 Quillore 文献库文件夹。
2. **选择文献库位置**：指定一个新文件夹或空文件夹用于存放论文、PDF、笔记和本地索引。
3. **找回历史链接 PDF**（如有）：如果你曾在 Zotero 中使用过本地链接附件（如 OneDrive/ZotFile），向导会自动扫描并引导你批量导入进文献库。
4. **连接 Google Drive（可选）**：用于跨设备同步 PDF 附件；可在向导中登录，也可稍后在「设置 → Google Drive / 附件存储」中随时配置。

### 3. 开启语义检索（可选）

Quillore 安装包默认不包含大体积模型，未安装模型时 `⌘K` 会自动使用关键词全文检索。

如需开启语义混合搜索，请打开 **设置（`⌘,`）→ 语义检索**，点击 **下载并安装**（约 512 MiB，默认从 ModelScope 下载，支持自定义镜像地址或本地 `.tar.gz` 离线包）。也可以在终端执行：

```bash
quillore model install
```

### 4. 安装命令行工具（可选）

打开 **设置（`⌘,`）→ 命令行工具**，点击 **安装到 `~/.local/bin`**，即可在终端直接使用 `quillore` 命令。如果 `~/.local/bin` 尚未加入 `PATH`，将其添加到 `~/.zshrc`：

```bash
export PATH="$HOME/.local/bin:$PATH"
```

---

## 常用快捷键

| 快捷键 | 功能 |
| :--- | :--- |
| `⌘K` | 搜索文献（关键词 / 混合语义检索） |
| `⌘N` | 新增文献（DOI、arXiv、本地 PDF 或手动新建） |
| `↑` / `↓` | 在文献列表中切换条目 |
| `⌘\` | 开启 / 退出专注阅读模式 |
| `⌘1` – `⌘4` | 切换「阅读 / 概览 / 笔记 / 引用」视图 |
| `⌘W` | 关闭当前文献标签页 |
| `⌘⇧[` / `⌘⇧]` 或 `⌃Tab` | 切换相邻标签页 |
| `⌘,` | 打开偏好设置 |

---

## 命令行与 AI Agent 工作流

安装 CLI 后，你可以在终端或脚本中完成文献库的所有操作（在任意子命令后加上 `--json` 即可输出结构化 JSON）：

```bash
# 混合语义检索论文
quillore search "test-time adaptation entropy minimization" --top 8

# 通过 DOI、arXiv ID、论文链接或本地 PDF 快速收录
quillore ingest 2602.15927 --col "LLM" --tag "精读"
quillore ingest 10.18653/v1/2023.acl-long.1

# 浏览分类树与文献详情
quillore list --tree
quillore show <itemKey|citeKey|arxivId>

# 按页提取 PDF 文本、目录、笔记与批注
quillore read <id> --pages 1-3 --outline

# 记录笔记与添加 PDF 批注
quillore note <id> append --text "核心贡献：..."
quillore annotate <id> add --page 2 --text "exact quote" --comment "方法对比"

# 导出 BibTeX
quillore bib --col "LLM" -o refs.bib

# 同步元数据与附件、增量建索引、健康检查
quillore sync
quillore index
quillore doctor --fix

# 从本地 Zotero 数据目录离线迁移（先预览，再执行）
quillore migrate-zotero --from ~/Zotero --dry-run
quillore migrate-zotero --from ~/Zotero --vault ~/Quillore --apply
```

### 接入 AI 助手

仓库内已提供完整的 Agent Skill 说明文件 [`skills/quillore/SKILL.md`](../skills/quillore/SKILL.md)。将其复制到你使用的 AI 工具（如 Claude Code、Cursor、Codex、Antigravity 等）的 Skills 目录后，AI 助手即可自动调用 `quillore` CLI 帮你查文献、读指定页码、做批注、整理分类和生成参考文献。

---

## 文献库目录与隐私说明

### 目录结构

Quillore 的文献库（Vault）是一个普通的本地文件夹，你可以随时在 Finder 中查看或用 Time Machine 备份：

```text
你的文献库/
├── library/        # 按「年份_作者_标题 [Key]」存放的文献实体与 PDF 附件
├── collections/    # 按 Zotero 分类自动投影的符号链接树（支持一篇论文归属多个分类）
└── .quillore/      # 本地 SQLite 数据库、检索索引与非敏感配置
```

### 隐私与数据安全

- **数据留在本地**：文献元数据、PDF、笔记、全文索引与语义向量全部保存在你的 Mac 本地，AI 语义检索完全离线运行。
- **凭据最小权限**：Zotero API Key 与云存储凭据仅保存在本机 `~/.config/quillore/credentials.json`（仅当前用户可读），直连 Zotero 官方接口，不经过任何第三方服务器。
- **Google Drive 最小授权**：仅申请 `drive.file` 权限，Quillore **只能访问它自己创建的文件**，无法读取你网盘中的其他内容。内置 OAuth 登录仅通过无状态中转服务补全客户端密钥，不留存任何用户令牌（详见[隐私政策](https://quillore.nullskymc.site/privacy)）；你也可以在设置中随时切换为自己创建的 Google OAuth 客户端。

---

## 从源码构建与开发者文档

> 面向希望自行编译或参与开发的读者，需要 Xcode（macOS 26 SDK / Swift 6）与 Node.js 22+。

```bash
# 1. 构建前端界面资源
cd WebApp && npm ci && npm run build && cd ..

# 2. 运行核心测试或安装 CLI 到 ~/.local/bin
make test
make install-cli

# 3. 使用 Xcode 构建 macOS App
open Quillore.xcodeproj
```

完整的架构设计、存储协议、Zotero 同步流水线与检索实现文档请参阅 [`docs/README.md`](README.md)。
