# Quillore

**Local-First、原生 macOS 体验的学术文献库与 CLI 检索系统。**

> **核心理念**：只把 Zotero Cloud 当作免费的跨端元数据同步总线，其余一切——极速界面、人类可读目录、通用化云端大文件存储、Apple Neural Engine (ANE) 混合语义检索与 Agent CLI——全部由 Quillore 接管。

---

## 为什么做 Quillore？

传统 Zotero 桌面端建立在 Gecko/Firefox 壳之上，在现代科研与 AI Agent 工作流中存在四个结构性痛点：

1. **客户端笨重卡顿**：Firefox/XUL 架构内存占用高、切目录与渲染 PDF 迟缓。
2. **WebDAV 同步脆弱**：Zotero 强迫将附件打包成 `KEY.zip` + `.prop`，缺少断点续传，经自建 `rclone serve webdav` 中转极易断连且网盘内容不可读。
3. **目录与文件管理混乱**：`storage/8位哈希` 不可读、linked files 跨机绝对路径断链，且无法优雅映射 Zotero 的多分类（多对多）模型。
4. **Agent 接入笨重割裂**：Zotero MCP 依赖 Web API 或残缺本地端口，工具 schema 庞大且与自建语义检索割裂。

**Quillore 的解法：**
- **元数据同步**：直接对接 Zotero Web API v3（双向增量 `since={version}` 同步，兼容官方浏览器 Connector 与移动端）。
- **文件与目录**：**稳定实体层（`library/`）+ 自动投影分类软链树（`collections/`）**，支持多分类、多附件且永不因改目录搬家。
- **通用化附件存储**：抽象统一 `BlobStore` 协议，一期实现 **Google Drive 原生 API v3**（直连、可读目录、断点续传），二期无缝插拔 **S3 兼容协议（Cloudflare R2 / MinIO / AWS S3）**。
- **原生 Swift 内核 + 双端出口**：共享 `QuilloreCore` Swift Package，同时驱动 **Liquid Glass + `WKWebView` (Preact) 桌面阅读器** 与 **原生 `quillore` CLI + `SKILL.md`**（内置 `PDFKit` + `CoreML` ANE Qwen3-Embedding 混合检索），彻底取代笨重的 MCP Server。

---

## 文档导航

所有架构设计与落地计划位于 [`docs/`](docs/README.md)：

| 文档 | 内容 |
| :--- | :--- |
| [docs/architecture.md](docs/architecture.md) | 总体架构、`QuilloreCore` 共享内核、双 Mac 对等模型与非目标边界 |
| [docs/storage-and-vault.md](docs/storage-and-vault.md) | Vault 目录规范、SQLite Schema、通用 `BlobStore` 协议（GDrive / S3） |
| [docs/zotero-sync.md](docs/zotero-sync.md) | Zotero API Key 双向同步、`quillore sync` 流水线、412 合并；PDF 不进 Zotero 存储 |
| [docs/search-and-cli.md](docs/search-and-cli.md) | 混合检索、云端 PDF 索引、CLI 命令与 `--json` |
| [docs/app-and-ui.md](docs/app-and-ui.md) | Liquid Glass 壳、`WKWebView` 桥、批注与内置 CLI |
| [docs/oauth-relay.md](docs/oauth-relay.md) | 内置 Google Drive 客户端的无状态 OAuth 令牌中转 |
| [docs/migration-and-plan.md](docs/migration-and-plan.md) | 迁移基线与进度：前三步已实现，真实环境验收待授权 |

---

## 预期仓库结构

```text
Quillore/
├── Packages/QuilloreCore/     # 共享 Swift Package；CLI 在 Sources/QuilloreCLI/
├── Quillore/                  # macOS 壳。构建时把 quillore 放进 Contents/Helpers/
├── Quillore.xcodeproj/
├── WebApp/                    # Preact + signals + Vite
├── Services/oauth-broker/     # Google token 中转（无状态）
├── skills/quillore/SKILL.md
└── docs/
```

凭据不进钥匙串：App 和 CLI 共用 `~/.config/quillore/credentials.json`。Zotero 只用 API Key。Google Drive 只申请 `drive.file`，内置客户端经中转补 secret。
