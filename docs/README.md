# Quillore 工程文档索引

本目录包含 Quillore 从底层数据模型到桌面端 UI 与迁移实施的完整技术设计。

## 阅读顺序建议

1. **[architecture.md](architecture.md)** — 先看整体边界：为什么是共享 `QuilloreCore` + 桌面 App + 原生 CLI（不内嵌 ACP、不走 MCP、不走 WebDAV）。
2. **[storage-and-vault.md](storage-and-vault.md)** — 核心数据底座：Vault 文件组织、SQLite 全表 Schema、通用 `BlobStore` 接口（Google Drive 先行，S3 即插即用）。
3. **[zotero-sync.md](zotero-sync.md)** — 同步核心：Zotero 只作元数据总线（API Key，不做 OAuth）、`quillore sync` 流水线、412 合并，以及 PDF 不上传到 Zotero。
4. **[search-and-cli.md](search-and-cli.md)** — 混合检索、云端 PDF 增量索引、`quillore` CLI 与 `--json`。
5. **[app-and-ui.md](app-and-ui.md)** — Liquid Glass + 单 `WKWebView`、桥方法、批注坐标、内置 CLI。
6. **[oauth-relay.md](oauth-relay.md)** — 内置 Google 客户端的无状态 token 中转：接口契约、部署和换密钥。
7. **[migration-and-plan.md](migration-and-plan.md)** — 迁移基线、前三步已实现、第四步真实环境验收待授权，以及已知限制。

## 设计原则（贯穿全部文档）

- **Local-First**：UI 与 CLI 的所有常规读写只碰本地 SQLite 与本地文件，网络同步永远异步在后台完成。
- **Single Source of Truth**：App 与 CLI 共享同一份 `QuilloreCore`、同一份 SQLite（WAL）和同一份 `~/.config/quillore/credentials.json`，不做双份实现。
- **Storage Agnostic**：所有大文件 I/O 通过 `BlobStore` 协议隔离，禁止在业务逻辑里硬编码 Google Drive 或 S3 细节。
- **Zero-Resident AI**：ANE 向量模型仅在检索或增量建库时按需加载，用完立即释放内存。
