# 系统总体架构

## 1. 设计目标与非目标

### 目标
1. **彻底取代卡顿的 Zotero 桌面端**：提供原生 macOS（Liquid Glass + 单 `WKWebView`）极速浏览、PDF 精读、批注与 Markdown 笔记体验。
2. **复用 Zotero 免费云端生态**：通过 Zotero Web API v3 双向增量同步条目、目录、标签、笔记与批注；保留浏览器 Zotero Connector 一键抓取能力。
3. **透明可读的本地与云端目录**：兼容 Zotero 多分类（多对多）与多附件模型，同时在本地 Finder 与云盘保持人类可读且永不因改目录搬家。
4. **通用化附件存储**：以统一 `BlobStore` 抽象取代脆弱的 WebDAV；一期接入 Google Drive 原生 API v3，二期无缝扩展 S3 协议（Cloudflare R2 / MinIO / AWS S3）。
5. **CLI-First 的 Agent 集成**：用极轻量的原生 `quillore` CLI + `SKILL.md`（内置 CoreML ANE 混合检索）替代庞大的 Zotero MCP 与独立的 Python ANE MCP。

### 明确非目标（刻意不做）
- **不直接 Fork `zotero/zotero`**：彻底避开 Firefox/Gecko/XUL 历史包袱。
- **不兼容 Zotero WebDAV `.zip/.prop` 协议**：彻底废弃 `rclone serve webdav` 与 ECS 中转链路。
- **不在应用内嵌 ACP Agent 侧边栏**：App 专注阅读与文献管理，AI 协作交由外部 Agent App（Antigravity / Claude Code / Codex / Hermes）通过 `quillore` CLI Skill 驱动。
- **不以 MCP 作为主协议**：避免几十个工具 Schema 污染上下文和常驻进程开销（核心在 CLI；若未来有强需求，MCP 仅作为极薄的 CLI 包装层存在）。
- **不内置 Word 动态引文插件**：写作引用通过干净的 `.bib`（LaTeX）与 CSL-JSON / Pandoc（Word）满足。

---

## 2. 分层架构总览

```mermaid
flowchart TB
    subgraph Surfaces["双端出口 (共享同一内核)"]
        App["Quillore.app (macOS 26+)<br/>Swift/AppKit Liquid Glass 壳<br/>+ 单 WKWebView (Preact + Signals)"]
        CLI["quillore CLI (arm64 原生二进制)<br/>+ skills/quillore/SKILL.md<br/>供终端与外部 Agent 调用"]
    end

    subgraph Core["Packages/QuilloreCore (共享 Swift Package)"]
        Vault["VaultManager<br/>library/ 实体真源 + collections/ 软链投影"]
        DB["DatabaseStore<br/>SQLite (WAL + FTS5) + 迁移管理"]
        Sync["ZoteroSyncEngine<br/>Web API v3 增量 Pull + Outbox Push"]
        Blob["BlobStore 协议层<br/>GoogleDriveBlobStore | S3BlobStore | LocalBlobStore"]
        Search["HybridSearchEngine<br/>CoreML ANE (Qwen3-0.6B) + PDFKit + FTS5"]
        Bib["BibTeX / CSL Exporter<br/>CiteKey 生成与导出"]
        Auth["FileCredentialStore<br/>~/.config/quillore/credentials.json<br/>Zotero Key 与 Drive / S3 令牌"]
    end

    subgraph External["外部服务"]
        ZCloud["Zotero Cloud (api.zotero.org)<br/>免费无限元数据 / 目录 / 笔记 / 批注"]
        CloudBlob["云端对象/网盘存储<br/>一期: Google Drive API v3（drive.file）<br/>二期: S3 / Cloudflare R2"]
        Broker["OAuth 令牌中转<br/>quillore.nullskymc.site<br/>只补 client_secret，不存令牌"]
        MetaAPI["开放学术元数据 API<br/>arXiv / CrossRef / OpenAlex / Semantic Scholar"]
    end

    App --> Core
    CLI --> Core
    CLI -. "SQLite WAL + Darwin Notification" .-> App
    Sync <--> ZCloud
    Blob <--> CloudBlob
    Auth -. "内置客户端换 token" .-> Broker
    Vault --> MetaAPI
```

---

## 3. 核心模块职责划分

### 3.1 `Packages/QuilloreCore`（纯 Swift 6.4 Package）
所有业务逻辑集中在 `QuilloreCore`，确保桌面端和 CLI 零代码分叉：
- **`VaultLayout`**：路径规范化、确定性目录命名、非法字符转义（`/` → `·`）、`collections/` 相对符号链接投影。
- **`DatabaseStore`**：基于 SQLite（`GRDB.swift` 或轻量 C SQLite3 封装），强制开启 `journal_mode=WAL`、`foreign_keys=ON`、`busy_timeout=5000`。
- **`ZoteroSyncEngine`**：封装 `ZoteroAuthProvider`（只要 Personal API Key，不做 Zotero OAuth）、版本游标拉取、Outbox 推送、412 时取回该对象再合并并重试一次。`notes.md` 由数据库投影，不从磁盘反向解析。
- **`BlobStorage`**：通用 `BlobStore` 协议、本地磁盘按需缓存管理（支持全量模式与 LRU 按需模式）、SHA-256 完整性校验；内置 `GoogleDriveBlobStore`，预留 `S3BlobStore`。
- **`SearchEngine`**：`PDFKit` 提取文本，CoreML 在 ANE 上算 Qwen3-Embedding-0.6B。块在 `chunks` 表。混合分是 cosine 加关键词命中加分；词法模式用 `-bm25`。云端 PDF 先下到临时目录索引再删掉。
- **`IngestService`**：支持从 arXiv ID、DOI、URL 或本地 PDF 抓取元数据、自动归档、写入本地库并入队推送至 Zotero。

### 3.2 `Quillore.app`（macOS 原生阅读器）
沿用 Aureways 已验证的轻量原生壳模式：
- 隐藏标题栏，红绿灯落在 Liquid Glass 侧栏上，全窗单 `WKWebView`。
- 通过自定义 `WKURLSchemeHandler`（`quillore://`）零拷贝提供本地 PDF 流与内部资源，通过 `WKScriptMessageHandler` 提供强类型 RPC。
- 监听 `Darwin Notification`（`com.nullskymc.quillore.vaultDidChange`）：当 CLI 在后台完成 `sync`、`ingest` 或 `note` 写入后，前端视图自动刷新。

### 3.3 `quillore` CLI（arm64 原生命令行）
- 源码在 `Packages/QuilloreCore/Sources/QuilloreCLI/`。Xcode 把它和依赖 bundle 打进 `Quillore.app/Contents/Helpers/quillore`，ad-hoc 签名。设置页「命令行工具」再链接到 `~/.local/bin/quillore`。
- 不启动桌面 App 也能检索、阅读、入库、记笔记、同步和导出 BibTeX。与 App 共用同一份凭据文件。
- 与 `skills/quillore/SKILL.md` 配套。`note set` 仍只改第一条笔记。

---

## 4. 双 Mac 对等拓扑（Mac Mini + MacBook Air）

两台 Mac **完全对等**，不依赖中心服务器、Tailscale 或自建 ECS WebDAV：

```mermaid
flowchart LR
    subgraph Mini["Mac Mini (主力机 / 归档全量)"]
        MiniVault["/Volumes/Data/QuilloreVault<br/>缓存策略: Full (全量本地 PDF)<br/>ANE 模型: 本地常备"]
    end

    subgraph Air["MacBook Air (移动机 / 省空间)"]
        AirVault["~/QuilloreVault<br/>缓存策略: On-Demand LRU (按需拉取)<br/>ANE 模型: 按需同步/共用索引"]
    end

    ZCloud["Zotero Cloud<br/>元数据 / 目录 / 笔记 / 批注"]
    GDrive["Google Drive (后续可切 R2/S3)<br/>library/ 规范目录与 PDF 实体"]

    MiniVault <-->|"Web API v3"| ZCloud
    AirVault <-->|"Web API v3"| ZCloud
    MiniVault <-->|"BlobStore (GDrive API)"| GDrive
    AirVault <-->|"BlobStore (GDrive API)"| GDrive
```

- **路径解耦**：数据库内永远只存相对于 Vault 根目录的相对路径（如 `library/2021_Wang_Tent [8WZPBSM7]/paper.pdf`），两台机器各自在本地配置文件中声明 `vaultRoot`，彻底消除路径撕裂。
- **凭据**：各机一份 `~/.config/quillore/credentials.json`（目录 `0700`、文件 `0600`）。不用钥匙串共享：ad-hoc 签名下钥匙串 ACL 绑 cdhash，CLI 与 App 互读会弹窗或失败，重编译后也会失效。明文落盘，靠文件权限。Google Drive 内置客户端的 token 交换走 [oauth-relay.md](oauth-relay.md)，中转不保存令牌。
- **并发安全**：同一台机器上 `Quillore.app` 与 `quillore` CLI 并发访问同一 SQLite 数据库，由 WAL + `busy_timeout` + 写锁串行化保障一致性。

---

## 5. 工具链与运行环境

基于本机已核实的开发环境：
- **OS**：macOS 26+（当前开发机 macOS 27.3 arm64）
- **Swift / Xcode**：Swift 6.4 / Xcode 27.0（Strict Concurrency 开启）
- **前端**：Node.js 26+、Preact 10、@preact/signals、Vite 6、TypeScript 5
- **ANE 模型**：复用 `/Volumes/Data/AcademicService/models/qwen3_ane/`（`qwen3-embedding-0.6b-s128-int8.mlmodelc` + `tokenizer.json`）
