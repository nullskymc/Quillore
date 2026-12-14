# 存储架构：Vault 目录规范、SQLite Schema 与通用 `BlobStore`

本文定义 Quillore 的三层存储模型：**本地 Vault 文件组织**、**SQLite 数据库结构**，以及**面向 Google Drive 与 S3 协议的通用 `BlobStore` 抽象**。

---

## 1. Vault 目录规范：稳定实体层 + 自动投影视图层

### 为什么不能把实体 PDF 直接放进分类文件夹？
结合现有 Zotero 库的实测特征：
1. **多对多归属**：68 篇论文中有 **20 篇（29%）** 同时属于 2~4 个 Collection。
2. **目录名含路径非法字符**：例如 `Test-Time Intelligence (TTI / TTA / TTT)`、`04 Contrastive / Neighbor Learning`、`07 Medical / Detection / Segmentation 扩展` 均包含 POSIX 分隔符 `/`。
3. **动态变更频繁**：在 Zotero 中改目录名、移分类、或刚抓取尚未归类（`_Unfiled`），不应触发云盘重传或向量索引重建。

### 目录结构定义

```text
<VAULT_ROOT>/
├── .quillore/
│   ├── config.json                  # 本机配置：vaultRoot、cachePolicy、activeBlobBackend 等（不含密钥）
│   ├── library.sqlite               # 单一真源数据库（WAL 模式）
│   ├── library.sqlite-wal
│   ├── library.sqlite-shm
│   ├── models/                      # 可选软链指向 qwen3_ane 模型目录
│   └── cache/
│       └── thumbs/                  # PDF 首页缩略图缓存
│
├── library/                         # 【实体真源层：按论文锚定，同步至 BlobStore】
│   └── 2021_Wang_Tent [8WZPBSM7]/
│       ├── paper.pdf                # 主附件（或规范可读文件名）
│       ├── appendix.pdf             # 同父条目的第二附件（若存在）
│       ├── meta.json                # Zotero 元数据 + CiteKey 快照（人类可读 & 灾难恢复）
│       ├── notes.md                 # 与 Zotero child notes 双向同步的 Markdown
│       └── annotations.json         # 与 Zotero annotations 双向同步的批注快照
│
└── collections/                     # 【自动投影视图层：仅本地维护，纯相对软链接，不上云】
    ├── Test-Time Intelligence (TTI · TTA · TTT)/
    │   ├── 01 Vision TTA/
    │   │   └── 2021_Wang_Tent [8WZPBSM7].pdf -> ../../../library/2021_Wang_Tent [8WZPBSM7]/paper.pdf
    │   └── 90 Presentations & Discussions/
    │       └── 2021_Wang_Tent [8WZPBSM7].pdf -> ../../../library/2021_Wang_Tent [8WZPBSM7]/paper.pdf
    ├── Domain Adaptation/
    │   ├── 02 SFDA/
    │   └── 99 待读/
    └── _Unfiled/                    # collections 数组为空的论文
```

### 命名与投影规则
1. **实体文件夹命名**：`<Year>_<FirstAuthor>_<ShortTitle> [<zoteroItemKey>]`
   - `<Year>`：4 位年份，缺失时填 `0000`。
   - `<FirstAuthor>`：第一作者姓氏，清洗为 ASCII/安全字符，缺失填 `Unknown`。
   - `<ShortTitle>`：清洗 HTML 实体（如 `&#x3f;` → 去除）、移除 `/:*?"<>|`、截断至最多 48 字符。
   - `[<zoteroItemKey>]`：8 位 Zotero Parent Key 作为全局唯一锚点；本地新建尚未推送至 Zotero 时先生成 8 位临时 Key（同步时替换为或直接预分配合法 Zotero 8 位 Base32 Key——**Zotero Web API v3 支持客户端直接生成 8 位 `[23456789ABCDEFGHIJKLMNPQRSTUVWXZ]` Key！** 这样本地创建后永不改名）。
2. **投影目录名清洗**：
   - 将 Zotero Collection 名称中的 `/` 统一替换为 `·`（带两侧空格时规整为 ` · `），`:` 替换为 `-`，去除首尾空白。
   - 仅同步 `library/` 到云端，**永远不同步 `collections/`**；每次 `sync` 或 `organize` 完成后，原子重算 `collections/` 下的相对符号链接，自动清理失效链接与空目录。
   - 软链只指向 `local_state` 为 `present` 或 `dirty` 的 PDF。`missing` 的附件不进 `collections/`。一篇文献有多份 PDF 时，优先 `paper.pdf`，否则取 key 最小的那一份。
3. **绝对路径禁令**：
   - SQLite 中任何路径字段一律存相对路径（如 `library/2021_Wang_Tent [8WZPBSM7]/paper.pdf`），运行时拼接 `vaultRoot`。

---

## 2. SQLite Schema 设计（`.quillore/library.sqlite`）

启用 `PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 5000;`。

```sql
-- 1. 同步全局游标与元数据
CREATE TABLE sync_state (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);
-- 关键 key: zotero_library_version, zotero_user_id, last_full_sync_at, schema_version

-- 2. 分类目录（镜像 Zotero Collections）
CREATE TABLE collections (
    zotero_key TEXT PRIMARY KEY,
    parent_key TEXT REFERENCES collections(zotero_key) ON DELETE SET NULL,
    name TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 0,
    sync_state TEXT NOT NULL DEFAULT 'synced',   -- synced | dirty | deleted | conflict
    last_synced_json TEXT,
    updated_at INTEGER NOT NULL
);

-- 3. 顶层文献条目（镜像 Zotero Top-level Items）
CREATE TABLE items (
    zotero_key TEXT PRIMARY KEY,
    item_type TEXT NOT NULL,                      -- preprint, conferencePaper, journalArticle, etc.
    title TEXT NOT NULL,
    creators_json TEXT NOT NULL DEFAULT '[]',     -- [{firstName, lastName, creatorType}]
    year INTEGER,
    date_raw TEXT,
    venue TEXT,                                   -- publicationTitle / proceedingsTitle / arXiv
    doi TEXT,
    arxiv_id TEXT,
    url TEXT,
    abstract TEXT,
    cite_key TEXT,                                -- 如 Wang2021Tent
    folder_rel_path TEXT NOT NULL,                -- 如 library/2021_Wang_Tent [8WZPBSM7]
    extra TEXT,
    raw_zotero_json TEXT NOT NULL,                -- 保留 Zotero 全部未知字段，确保往返无损
    version INTEGER NOT NULL DEFAULT 0,
    sync_state TEXT NOT NULL DEFAULT 'synced',
    last_synced_json TEXT,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE INDEX idx_items_year ON items(year);
CREATE INDEX idx_items_cite_key ON items(cite_key);
CREATE INDEX idx_items_arxiv ON items(arxiv_id);

-- 4. 多对多分类映射
CREATE TABLE collection_items (
    collection_key TEXT NOT NULL REFERENCES collections(zotero_key) ON DELETE CASCADE,
    item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
    PRIMARY KEY (collection_key, item_key)
);

-- 5. 标签与多对多映射
CREATE TABLE tags (
    name TEXT PRIMARY KEY
);
CREATE TABLE item_tags (
    item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
    tag_name TEXT NOT NULL REFERENCES tags(name) ON DELETE CASCADE,
    tag_type INTEGER NOT NULL DEFAULT 0,          -- 0=manual, 1=automatic
    PRIMARY KEY (item_key, tag_name)
);

-- 6. 附件与通用 BlobStore 映射
CREATE TABLE attachments (
    zotero_key TEXT PRIMARY KEY,
    parent_item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
    filename TEXT NOT NULL,                       -- 逻辑文件名，如 paper.pdf
    content_type TEXT NOT NULL DEFAULT 'application/pdf',
    rel_path TEXT NOT NULL,                       -- 相对于 VAULT_ROOT
    sha256 TEXT,                                  -- 内容哈希（去重与完整性校验）
    size_bytes INTEGER,
    page_count INTEGER,
    local_state TEXT NOT NULL DEFAULT 'missing',  -- present | missing | downloading | dirty
    remote_backend TEXT,                          -- gdrive | s3 | local
    remote_object_key TEXT,                       -- 通用逻辑路径，如 library/.../paper.pdf
    remote_provider_id TEXT,                      -- Provider 私有 ID（如 GDrive File ID；S3 可为空）
    remote_etag TEXT,                             -- 远端校验值（GDrive md5 / S3 ETag）
    zotero_link_mode TEXT NOT NULL DEFAULT 'linked_url',
    version INTEGER NOT NULL DEFAULT 0,
    sync_state TEXT NOT NULL DEFAULT 'synced',
    last_accessed_at INTEGER,                     -- 用于 Air 端 LRU 缓存淘汰
    updated_at INTEGER NOT NULL
);
CREATE INDEX idx_attachments_parent ON attachments(parent_item_key);
CREATE INDEX idx_attachments_sha256 ON attachments(sha256);

-- 7. 笔记（与 library/.../notes.md 及 Zotero child note 双向同步）
CREATE TABLE notes (
    zotero_key TEXT PRIMARY KEY,
    parent_item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
    title TEXT,
    markdown TEXT NOT NULL DEFAULT '',
    html_raw TEXT,
    version INTEGER NOT NULL DEFAULT 0,
    sync_state TEXT NOT NULL DEFAULT 'synced',
    last_synced_json TEXT,
    updated_at INTEGER NOT NULL
);

-- 8. PDF 批注（兼容 Zotero annotation 格式）
CREATE TABLE annotations (
    zotero_key TEXT PRIMARY KEY,
    attachment_key TEXT NOT NULL REFERENCES attachments(zotero_key) ON DELETE CASCADE,
    parent_item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
    annotation_type TEXT NOT NULL,                -- highlight | underline | note | image
    color TEXT NOT NULL DEFAULT '#ffd400',
    page_index INTEGER NOT NULL,                  -- 0-based，与 Zotero 一致
    text TEXT,
    comment TEXT,
    position_json TEXT NOT NULL,                  -- Zotero 标准 {pageIndex, rects: [[x1,y1,x2,y2], ...]}
    sort_index TEXT,
    version INTEGER NOT NULL DEFAULT 0,
    sync_state TEXT NOT NULL DEFAULT 'synced',
    last_synced_json TEXT,
    updated_at INTEGER NOT NULL
);
CREATE INDEX idx_annotations_attachment ON annotations(attachment_key, page_index);

-- 9. 语义检索切片与 ANE 向量（直接整合原 papers_embeddings.sqlite）
CREATE TABLE chunks (
    chunk_id TEXT PRIMARY KEY,                    -- SHA-256(UTF-8 "attachmentKey|page|chunk")，小写十六进制；page 为 1-based
    item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
    attachment_key TEXT NOT NULL REFERENCES attachments(zotero_key) ON DELETE CASCADE,
    attachment_sha256 TEXT NOT NULL,              -- 文件变化时自动触发增量重建
    page_num INTEGER NOT NULL,                    -- 1-based
    chunk_index INTEGER NOT NULL,
    text_content TEXT NOT NULL,
    embedding BLOB NOT NULL                       -- Float32 L2-normalized vector (1024-dim for Qwen3-0.6B)
);
CREATE INDEX idx_chunks_item ON chunks(item_key);
CREATE INDEX idx_chunks_attachment ON chunks(attachment_key);

-- 9b. 已索引附件（决定增量索引是否跳过）
CREATE TABLE attachment_index (
    attachment_key TEXT PRIMARY KEY REFERENCES attachments(zotero_key) ON DELETE CASCADE,
    content_sha256 TEXT NOT NULL,
    embedder_id TEXT NOT NULL,
    indexed_at INTEGER NOT NULL
);

-- 10. 全文检索虚拟表（SQLite FTS5）
CREATE VIRTUAL TABLE fts_items USING fts5(
    item_key UNINDEXED,
    title,
    creators,
    abstract,
    notes,
    tags,
    tokenize = 'unicode61'
);

-- 11. 本地修改出站队列（Outbox）
CREATE TABLE sync_outbox (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    entity_type TEXT NOT NULL,                    -- item | collection | attachment | note | annotation
    entity_key TEXT NOT NULL,
    operation TEXT NOT NULL,                      -- upsert | delete
    write_token TEXT NOT NULL,                    -- Zotero-Write-Token 幂等键
    payload_json TEXT,
    attempts INTEGER NOT NULL DEFAULT 0,
    last_error TEXT,
    created_at INTEGER NOT NULL
);
```

---

## 3. 通用化 `BlobStore` 协议设计（Google Drive 先行，S3 即插即用）

### 3.1 核心设计思想
所有上层业务（同步器、CLI、UI）**只面对统一的逻辑对象键（`objectKey`）**，例如：
`library/2021_Wang_Tent [8WZPBSM7]/paper.pdf`

不暴露 Google Drive 的 `fileId` 树，也不暴露 S3 的 bucket/region 细节。Provider 私有信息（如 GDrive File ID）由各自实现维护在 `attachments.remote_provider_id` 或轻量元数据缓存中。

### 3.2 Swift 协议定义

```swift
public struct BlobDescriptor: Sendable, Codable {
    public let objectKey: String       // 逻辑路径：library/<folder>/<file>
    public let sizeBytes: Int64
    public let etag: String?           // S3 ETag 或 GDrive md5Checksum
    public let sha256: String?         // 存在自定义元数据 / appProperties 中
    public let providerId: String?     // GDrive fileId；S3 为 nil
    public let modifiedAt: Date?
}

public struct BlobTransferProgress: Sendable {
    public let bytesCompleted: Int64
    public let totalBytes: Int64
}

public protocol BlobStore: Sendable {
    var backendKind: String { get }    // "gdrive" | "s3" | "local"

    /// 校验连通性与认证状态
    func healthCheck() async throws

    /// 检查远端对象元信息（不存在返回 nil）
    func stat(objectKey: String, providerId: String?) async throws -> BlobDescriptor?

    /// 上传本地文件（支持大文件分片/断点续传，携带 sha256 元数据）
    func put(
        localURL: URL,
        objectKey: String,
        contentType: String,
        sha256: String,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> BlobDescriptor

    /// 下载远端文件到临时路径后原子移入目标路径
    func get(
        objectKey: String,
        providerId: String?,
        to localURL: URL,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> BlobDescriptor

    /// 逻辑移动/重命名（GDrive 仅改父目录/name 零流量；S3 执行 CopyObject + DeleteObject）
    func move(from oldKey: String, providerId: String?, to newKey: String) async throws -> BlobDescriptor

    /// 删除远端对象
    func delete(objectKey: String, providerId: String?) async throws

    /// 列举某前缀下对象（用于冷启动对账/修复）
    func list(prefix: String) async throws -> [BlobDescriptor]
}
```

### 3.3 一期实现：`GoogleDriveBlobStore`
- **认证**：只申请 `https://www.googleapis.com/auth/drive.file`。OAuth 2.0 PKCE，回调走本机 loopback。Refresh Token 与 access token 写入 `~/.config/quillore/credentials.json`（见第 4 节），不进钥匙串。
  - **默认内置客户端**（Desktop）。token 交换和刷新走 `https://quillore.nullskymc.site/oauth/google/token`，由无状态中转补 `client_secret`。中转不存、不记令牌。契约见 [oauth-relay.md](oauth-relay.md)。
  - **自定义客户端**直连 Google 的 token 端点，并使用本机保存的 client secret。刷新时按已存的 `clientId` 选择路线：不是内置 id 就走自定义，否则走中转。
  - `QUILLORE_GDRIVE_TOKEN_ENDPOINT` 只覆盖内置模式的中转地址。自定义客户端仍直连 Google。
  - 中转返回 429、502，或网络不可达时，保留 refresh token。只有 `invalid_grant` 会清掉已存 token，并要求重新登录。
  - **`drive.file` 的限制**：只能看到 Quillore 创建的文件，以及用户用 Quillore 打开的文件。别人丢进同一个网盘目录的文件，这里看不见。网页上的 `QuilloreLibrary/` 仍可浏览。
  - CLI：`quillore auth gdrive login`。
- **根目录锚定**：在用户 Google Drive 下创建一个专属根文件夹（如 `QuilloreLibrary/`，记录其 `rootFolderId`），其下直接映射 `library/<PaperFolder>/<file>`，手机/网页打开 Google Drive 即可直接浏览阅读。
- **文件定位优化**：
  - 优先用 `attachments.remote_provider_id`（即 `fileId`）直接 `GET /drive/v3/files/{fileId}?alt=media`，**跳过目录路径解析，仅需 1 次 HTTP 请求**。
  - 上传时采用 **Resumable Upload**（`/upload/drive/v3/files?uploadType=resumable`），并在 `appProperties` 写入 `quillore_sha256` 与 `quillore_zotero_key` 以便冷启动精确对账。
- **文件夹缓存**：内存缓存 `relativeDir -> folderId` 映射，避免频繁 `files.list` 查询触发限流；遇到 HTTP 429/5xx 自动指数退避。
- **代理兼容**：直接使用系统代理设置（`URLSessionConfiguration.default` 自动尊重本机 Mihomo 代理）。

### 3.4 二期即插即用：`S3BlobStore`（Cloudflare R2 / MinIO / AWS S3）
由于 `BlobStore` 协议天然以 `objectKey` 为主键，接入任何 S3 兼容存储只需要实现一个约 300 行的 `S3BlobStore`：
- **配置项**：`endpoint`、`region`（R2 为 `auto`）、`bucket`、`keyPrefix`、`accessKeyId`、`secretAccessKey`（写入凭据文件，服务名走 `S3BlobStore` 的 keychain service 字段）。`S3BlobStore` 已有实现；没有 `quillore blob migrate`。
- **协议实现**：纯 Swift AWS Signature V4（无需引入庞大的 AWS SDK）：
  - `stat` → `HEAD /{bucket}/{prefix}{objectKey}`
  - `put` → 小于 16MB 单次 `PUT`（带 `x-amz-meta-sha256`）；大于 16MB 走 S3 Multipart Upload
  - `get` → `GET` 流式下载 + SHA-256 校验
  - `move` → `PUT`（`x-amz-copy-source`）+ `DELETE`
  - `list` → `GET ?list-type=2&prefix=...`
- **跨云搬运**：协议允许以后按 `sha256` 从 Google Drive 搬到 S3 并改 `attachments.remote_backend`。当前 CLI 没有 `quillore blob migrate`。

### 3.5 `.quillore/config.json` 与本地缓存

这份文件不含密钥。和附件相关的字段：

| 字段 | 含义 | 缺省 |
| :--- | :--- | :--- |
| `activeBlobBackend` | `gdrive`、`s3`、`local`，或省略 | 未配置时跳过文件同步 |
| `cachePolicy` | `full` 或 `on_demand` | `full` |
| `maxCacheGB` | 按需模式下的本地上限（十进制 GB，`× 1_000_000_000`） | `10` |
| `localBlobPath` | `activeBlobBackend = local` 时的目录 | `local` 后端必填 |

- **`full`**：同步时把远端 PDF 拉到本地 `library/`。
- **`on_demand`**：打开或 CLI 读取时，若 `local_state == 'missing'` 且远端可取，通过 `BlobStore.get` 落到本地，并把 `local_state` 改成 `present`、更新 `last_accessed_at`。
- **LRU**：本地 PDF 总字节超过 `maxCacheGB` 时，按 `last_accessed_at` 从旧到新删本地副本并标 `missing`。候选必须同时满足：`local_state == 'present'`、已有远端 backend 与 object key、库里的 `sha256` 与文件一致。`dirty`、还没备份到远端、或哈希对不上的文件不会被清掉。
- 附件 SHA-256 仅记在本地 SQLite `attachments.sha256`（不写入 Zotero 附件的 `extra` 字段，因为 Zotero API 的 `attachment` 类型没有 `extra`）。Google Drive 的 `appProperties.quillore_sha256` 是同一份哈希，给冷启动对账用。

打开 PDF 时若本地没有文件，`quillore://pdf/<attachmentKey>` 立刻返回 **404**，JSON 为 `{"category":"missing","local_state":"...","downloadable":true|false}`，不在 scheme handler 里阻塞下载。前端再调桥 `attachments.materialize`，进度用事件 `attachment.download`。

---

## 4. 凭据文件（App 与 CLI 共用）

Zotero API Key 和 Google Drive / S3 令牌都写在 **`~/.config/quillore/credentials.json`**，实现是 `Sync/FileCredentialStore.swift`。App 与 CLI 读同一份文件。

```json
{"version": 1, "services": {"<service>": {"<account>": "<value>"}}}
```

- 目录 `0700`，文件 `0600`。每次访问都会把更松的权限收紧。
- 写入先对旁边的 `.credentials.lock` 做 `flock`，再写临时文件并 `rename` 原子替换。
- 旧登录钥匙串里的项，在文件里还没有这条 account 时会导入一次。删除会把文件和旧钥匙串项都清掉，避免下次读取又把旧值导回来。

不用钥匙串做共享真源：当前是 ad-hoc 签名，登录钥匙串的 ACL 绑的是创建者的 cdhash。CLI 和 App 的 cdhash 不同，互读会弹窗或失败；重新编译后 cdhash 再变，自己上次写入的项也会失效。取舍是令牌明文落盘，只靠文件权限挡住其他用户。

`~/.config/quillore/config.json` 只放 `vaultRoot` 等非秘密配置，和这份凭据文件分开。

---

## 5. `quillore doctor`

只读检查。有任意 `error` 时退出码 **1**；`warn` 不失败。`--fix` 只调用 `VaultProjector.project` 重建 `collections/` 软链，不改数据库、不改 PDF。

| 检查名 | 看什么 |
| :--- | :--- |
| `database.integrity` | `PRAGMA integrity_check` |
| `database.schema` | 核心表和列是否齐全 |
| `database.journal` | `journal_mode` 是否为 WAL |
| `directories.folders` | 条目目录是否还在 |
| `directories.files` | 标成 present/dirty 的附件文件是否还在 |
| `directories.unknown` | `library/` 下对不上条目的目录（warn） |
| `symlinks` | 现有软链是否与投影一致；`--fix` 时先重建再查 |
| `index.coverage` | 本地 PDF 有没有 `chunks` |
| `index.freshness` | `chunks.attachment_sha256` 是否还对得上附件哈希 |
| `sync.outbox` | 待推送、`conflict:`、`last_error`、library version |
| `index.model` | 嵌入模型目录里有没有 `mlmodelc` 和 `tokenizer.json` |
| `credentials.zotero` | 凭据文件里有没有 userID 和 API Key |
| `credentials.gdrive` | 有没有 refresh token，以及内置/自定义模式 |
| `config.file` | `config.json` 能否解析，`cachePolicy` 是否为 `full` 或 `on_demand` |
| `config.backend` | `activeBlobBackend` 与对应凭据是否匹配；`local` 缺 `localBlobPath`、`gdrive` 没有 refresh token 记为 error |
