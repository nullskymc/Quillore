# 现有库迁移方案与分阶段工程实施计划

本文基于对你 Mac Mini 上现有 Zotero 库的实测基线，制定**零数据丢失迁移流程**与 **M0–M5 分阶段落地计划**。

---

## 0. 当前进度（2026-12-09）

迁移流程的前三步已经在代码里实现，可以在本机用命令跑通。第四步是真实环境验收，尚未执行，要等你授权之后才做。

1. **第一步（已实现）**：`quillore migrate-zotero --dry-run`。只读源库，输出匹配表、OneDrive 路径重映射、HTML 实体文件名兜底和 SHA-256 去重报告。
2. **第二步（已实现）**：`--apply` 把条目、目录、多对多关系、标签和笔记写入 `.quillore/library.sqlite`，按 `library/<Year>_<Author>_<ShortTitle> [<key>]/` 落 PDF，并投影 `collections/` 软链。原始 Zotero key 原样保留。
3. **第三步（已实现）**：Zotero Web API v3 双向同步、Google Drive `BlobStore`、增量向量索引，以及桌面 App 和 `quillore` CLI。
4. **第四步（待授权）**：真实环境验收。把现有文献库真正迁进去，对真实 Zotero 账户和 Google Drive 做一次同步，然后发布。未授权前不碰真实库、不登录真实账户、不发布。

### 已知限制

这些是当前实现的边界，不是待补的文档笔误：

- **412 不把批注写回合并结果**。推送遇到 412 时，会取回这一条远端对象、做字段合并，没有同字段冲突就重试写入一次。标量、标签、笔记会进入重试体；批注的 `comment` 只参与「两端都改了就不要重试」的判定，`annotationPosition` 等批注字段不会写进重试请求。同字段冲突记成 `sync_outbox.last_error` 以 `conflict:` 开头的行。
- **`notes.md` 不反向解析**。它由数据库投影，用 `<!-- quillore-note: KEY -->` 分块。在 Finder 或别的编辑器里直接改这个文件，下次投影会覆盖。
- **CLI `note set` / `note append` 只改第一条笔记**。App 里每条笔记单独保存。
- **不把 PDF 二进制上传到 Zotero 存储**。Zotero 只同步元数据。浏览器 Connector 留下的 `imported_file` 会下载下来，再交给 BlobStore。
- **凭据明文落盘**。App 与 CLI 共用 `~/.config/quillore/credentials.json`（目录 `0700`、文件 `0600`），不把钥匙串当共享真源。

---

## 1. 当前数据基线（2026-12-09 实测）

- **Zotero 数据库**：`~/Zotero/zotero.sqlite`（5.09 MB，Zotero 10.0.10）
- **规模**：68 篇顶层文献（48 `preprint`、18 `conferencePaper`、1 `journalArticle`、1 `document`）、43 个子 PDF 附件、21 个目录（2 个根目录 + 19 个二级目录）、36 个标签、1 条笔记、0 条批注。
- **历史问题清单（迁移时必须一并清洗）**：
  1. **附件存储割裂**：13 个 `linkMode=0`（`~/Zotero/storage/<8位KEY>/`），30 个 `linkMode=2` 绝对路径链接（混杂 `/Users/nullskymc/Library/CloudStorage/OneDrive-个人/论文/...` 与 `/Volumes/app/.CloudStorage/Data/OneDrive-个人/论文/...`）。
  2. **扁平与脏文件名**：`/Volumes/Data/AcademicService/papers_storage/` 含 49 个 PDF，存在 HTML 实体转义文件名（如 `Data&#x3f;`）和重复文件（如 `DUET` 两份不同命名 PDF）。
  3. **目录名含斜杠**：`Test-Time Intelligence (TTI / TTA / TTT)`、`04 Contrastive / Neighbor Learning`、`07 Medical / Detection / Segmentation 扩展`。
  4. **旧服务待下线**：`http://100.87.67.46:8080/zotero/`（ECS `rclone serve webdav`）、magpie 中的 `zotero` MCP（`ZOTERO_LOCAL=false`）与 `ane_semantic_search` MCP。

---

## 2. 无损迁移流程（`quillore migrate-zotero`）

迁移全程**只读源数据**，绝不破坏 `~/Zotero` 与 `/Volumes/Data/AcademicService/papers_storage`，直到双机验证完全通过后再归档下线旧系统：

1. **Step 1 — Dry-Run 体检报告**：
   - 运行 `quillore migrate-zotero --from ~/Zotero --extra-pdf-dir /Volumes/Data/AcademicService/papers_storage --dry-run`
   - 输出 68 篇文献与 43 个附件的解析匹配表：
     - 自动把 `/Volumes/app/.CloudStorage/Data/OneDrive-个人/论文/<name>` 与 `~/Library/CloudStorage/OneDrive-个人/论文/<name>` 重映射到 `/Volumes/Data/AcademicService/papers_storage/<name>`；
     - 自动解转义 `&#x3f;` 等 HTML 实体进行文件名模糊兜底匹配；
     - 计算 SHA-256 识别重复 PDF（如重复的 `DUET`），列出未关联到 Zotero 条目的孤儿 PDF 供确认。
2. **Step 2 — 构建 QuilloreVault**：
   - 目标路径：Mac Mini 设为 `/Volumes/Data/QuilloreVault`（MacBook Air 设为 `~/QuilloreVault`）。
   - 将所有条目、21 个目录、多对多分类关系、标签与笔记写入 `.quillore/library.sqlite`，**完整保留原始 Zotero `item.key` 与 `collection.key`**（确保与 Zotero Cloud 无缝续接，不产生重复条目）。
   - 按 `library/<Year>_<Author>_<ShortTitle> [<zoteroKey>]/` 复制规范化 PDF、写入 `meta.json` 和 `notes.md`，生成 `collections/` 软链投影树。
3. **Step 3 — 首次同步对齐与 ANE 建库**：
   - 绑定 Zotero API Key，拉取一次最新 `libraryVersion` 对齐游标（确认 0 冲突、0 重复）。
   - 通过 `GoogleDriveBlobStore` 将 `library/` 上传至 Google Drive `QuilloreLibrary/`，回填 `remote_provider_id` 与 `sha256`。
   - 运行 `quillore sync --reindex`，用原生 Swift + CoreML ANE 为全部 PDF 建好向量索引。
4. **Step 4 — 真实环境验收（待授权，尚未执行）**：把真实库迁入、对真实 Zotero 与 Google Drive 同步，并完成发布。下面是验收通过之后才做的双机切换，现在不要跑。
   - **双机（Mini + Air）切换与旧服务下线**：
   - 在 MacBook Air 安装 `quillore` CLI（及后续 `Quillore.app`），配置 Zotero Key + GDrive OAuth（`cachePolicy = "on_demand"`），执行 `quillore sync` 验证 Air 端秒级拉下 68 篇元数据 + 21 个目录树 + 按需打开任意 PDF；
   - 两台机器均把 `skills/quillore/SKILL.md` 注册到 Agent，并在 magpie 中停用旧 `zotero` MCP 和 `ane_semantic_search` MCP；
   - 确认稳定运行 1 周后，停掉 ECS 上的 `rclone serve webdav` 进程并归档旧目录。

---

## 3. 分阶段工程路线图（M0 – M5）

每个里程碑都设计为**独立可验证、可交付**的闭环。M0–M4 的代码已经在仓库里（Vault、同步、检索、CLI、桌面 App）。M5 的 `S3BlobStore` 有实现，但没有 `quillore blob migrate`，也没有 Zotero OAuth。真实库迁移和发布属于上面的第四步，等授权。

### M0：仓库脚手架与构建基线（0.5 天）
- **交付物**：
  - `Packages/QuilloreCore/Package.swift`（Swift 6.4，依赖 `GRDB.swift`、`swift-argument-parser`、`swift-transformers`）
  - `Packages/QuilloreCore` 里的 `quillore` 可执行目标（没有单独的顶层 `CLI/` 目录）
  - `Makefile`（`make test`、`make build-cli`、`make install-cli`）与最小单元测试框架
- **验收标准**：`swift test` 与 `quillore --version` 在本机直接跑通。

### M1：Vault 引擎、SQLite Schema 与 Zotero 无损迁移（2–3 天）
- **交付物**：
  - `DatabaseStore`（完整 DDL、WAL、FTS5、迁移版本管理）
  - `VaultLayout`（安全命名、`/` → `·` 转义、多分类 `collections/` 相对软链原子重投影、`meta.json` / `notes.md` 侧车同步）
  - `quillore migrate-zotero`（含 `--dry-run`、断链重映射、SHA-256 去重报告）
  - `quillore list` / `quillore show` / `quillore organize` / `quillore note` / `quillore bib`
- **验收标准**：
  - 对你现有的 68 篇文献、21 个目录、43 个附件完成无损导入，20 篇多分类论文在 `collections/` 全部正确投影且磁盘零重复；
  - 全部单元测试通过（含非法路径字符、多附件、改目录重投影测试）。

### M2：Zotero Web API v3 双向同步 + 通用 `BlobStore`（`GoogleDriveBlobStore`）（3–4 天）
- **交付物**：
  - `ZoteroAuthProvider`（Personal API Key，写入 `~/.config/quillore/credentials.json`；不做 Zotero OAuth）
  - `ZoteroSyncEngine`（`since={version}` 增量 Pull、Outbox Push、`Zotero-Write-Token` 幂等、412 时取回该对象再合并并重试一次、Connector 临时文件转存到 BlobStore）
  - 通用 `BlobStore` 协议 + `LocalBlobStore`（单测用）+ **`GoogleDriveBlobStore`**（原生 API v3、`drive.file`、OAuth PKCE + 本机 loopback、凭据文件、Resumable Upload、`fileId` 直连、429 指数退避、LRU 按需缓存）
  - `quillore sync`、`quillore ingest`（arXiv / DOI / URL / 本地 PDF）、`quillore doctor`
- **验收标准**：
  - 在 Mini 与 Air 双机实测：Mini 上 `quillore ingest` 新加一篇 arXiv 论文 → 自动归档 + 上传 GDrive + 推 Zotero → Air 上执行 `quillore sync` 看到完整条目与目录并按需拉取 PDF；
  - 模拟双端同时修改标签与笔记，验证三方合并与冲突副本保护无数据丢失。

### M3：原生 CoreML ANE 混合检索 + 完整 CLI + `SKILL.md`（2–3 天）
- **交付物**：
  - `PDFKit` 文本/大纲/页码提取器（`quillore read --outline / --pages`）
  - 原生 Swift `CoreML` + `swift-transformers` 推理封装（加载现有 `qwen3-embedding-0.6b-s128-int8.mlmodelc`，严格对齐左填充 `PAD_ID=151643`、`SEQ_LEN=128`、L2 归一化、零常驻释放）
  - `HybridSearchEngine`（Accelerate SIMD 点积 + FTS5 BM25 + 目录/标签/年份过滤）
  - `quillore search`、`quillore annotate`、以及正式版 `skills/quillore/SKILL.md`
- **验收标准**：
  - 对比原 Python `ane_mcp_server.py`，相同查询的向量相似度误差 `< 1e-3`，检索耗时显著低于 Python 冷启动；
  - 在 Antigravity / Claude Code 中仅凭 `SKILL.md` + `quillore` 完成“概念检索 → 读指定页 → 追加笔记 → 导出 BibTeX”全链路，**正式下线旧两套 MCP 与 ECS WebDAV**。

### M4：macOS Liquid Glass 桌面 App（`Quillore.app` + Preact `WebApp`）（5–7 天）
- **交付物**：
  - Xcode 工程 `Quillore.xcodeproj`（沿用 Aureways 原生壳：隐藏标题栏、Liquid Glass 侧栏、单 `WKWebView`、`quillore://` `WKURLSchemeHandler`、强类型 JS Bridge、`Darwin Notification` 联动刷新）
  - `WebApp/`（Preact + `@preact/signals` + Vite + `pdfjs-dist` + `marked` + `katex`）：三栏阅读界面、`⌘K` 混合检索、PDF 批注层（兼容 Zotero 坐标）、Markdown 笔记编辑器、「在 Aureways 中打开」按钮、拖拽入库与设置页
- **验收标准**：
  - 内存占用远低于 Zotero 桌面端，冷启动秒开；
  - CLI 后台修改笔记或 `sync` 后，打开着的 `Quillore.app` 自动刷新；
  - 可彻底卸载或停用官方 Zotero 桌面客户端。

### M5：`S3BlobStore`（Cloudflare R2 / MinIO）与体验打磨（2 天）
- **交付物**：
  - `S3BlobStore`（纯 Swift AWS SigV4 + Multipart Upload）
  - `quillore blob migrate --from gdrive --to s3` 无缝跨云迁移命令
  - 可选：`OAuth1aAuthProvider`（如需面向公开开源用户直接 Zotero OAuth 登录）
- **验收标准**：一套集成测试同时跑通 `LocalBlobStore`、`GoogleDriveBlobStore` 与 `S3BlobStore`（Cloudflare R2）。
