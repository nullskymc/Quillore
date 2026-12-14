# Zotero Cloud 双向增量同步引擎

Quillore 将 **Zotero Web API v3** 仅作为“免费、无限容量的结构化元数据、目录、标签、笔记与批注同步总线”，本地 SQLite 永远作为即时读写层，同步全部异步进行。

---

## 1. 认证（Personal API Key，不做 Zotero OAuth）

```swift
public struct ZoteroCredentials: Sendable {
    public let userID: String
    public let apiKey: String
}

public protocol ZoteroAuthProvider: Sendable {
    func credentials() async throws -> ZoteroCredentials
}
```

- 只使用 Zotero 网站上创建的 Personal API Key。没有 Zotero OAuth 流程。
- Key 与 `userID` 存在 `~/.config/quillore/credentials.json`（见 [storage-and-vault.md](storage-and-vault.md) 第 4 节），服务名 `com.nullskymc.quillore.zotero`，account 为 `userID` 与 `Zotero-API-Key`。
- CLI 是 `quillore auth zotero login`。Key 从提示符或 `--key-stdin` 读入，**没有 `--key` 参数**，避免进 shell 历史。`status` 会打码；`logout` 只删本机凭据，不在 zotero.org 上撤销。
- 设置页有「去 Zotero 创建 Key」，打开 `https://www.zotero.org/settings/keys/new`。验证后若 `write == false`，页面提示「此 Key 只读，Quillore 的修改无法推回 Zotero」。
- **公共请求头**：`Zotero-API-Version: 3`、`Zotero-API-Key: <key>`。

---

## 2. 增量同步协议与状态机

### 2.1 Pull 流程（远端 → 本地）

以 `sync_state.zotero_library_version`（记为 `V_local`）为游标，严格遵循 Zotero Web API v3 规范：

1. **轻量探测**：
   - `GET /users/{uid}/items?since={V_local}&format=versions`（或直接带 `If-Modified-Since-Version: {V_local}`）。
   - 若返回 `304 Not Modified`，无远端变更，直接结束 Pull（极省流量）。
2. **拉取增量对象**（按依赖顺序：Collections → Items → Deleted）：
   - `GET /users/{uid}/collections?since={V_local}&limit=100&start=...`
   - `GET /users/{uid}/items?since={V_local}&limit=100&start=...`（包含顶层条目、附件、笔记、批注）
   - `GET /users/{uid}/deleted?since={V_local}`（拿到已删除的 `collections`、`items`、`tags` 列表）
   - 若分页过程中响应头 `Last-Modified-Version` 发生变化（说明拉取期间远端有新写入），自动重头拉取本轮保证快照一致。
3. **单事务落库与文件同步**：
   - 在 SQLite 单事务内合并更新 `collections`、`items`、`collection_items`、`item_tags`、`attachments`、`notes`、`annotations`；
   - 更新 `meta.json` 与 `notes.md` 侧车文件；
   - 将 `sync_state.zotero_library_version` 推进至响应头的 `Last-Modified-Version`；
   - 触发 `VaultManager.reprojectCollections()` 更新 `collections/` 软链树。

### 2.2 Push 流程（本地 Outbox → 远端）

UI 与 CLI 写入先落本地 SQLite（毫秒级返回），同时在 `sync_outbox` 记录变更并标记 `sync_state = 'dirty'`：

1. **客户端预分配合法 Key**：
   - 本地新建条目/目录/笔记/批注时，直接按 Zotero 规范生成 8 位 `[23456789ABCDEFGHIJKLMNPQRSTUVWXZ]` 随机 Key。
   - 这样本地文件夹 `library/2026_Author_Title [<KEY>]/` 在创建瞬间就是最终路径，**推上 Zotero 后无需改名或改主键**。
2. **批量推送（≤ 50 条/请求）**：
   - `POST /users/{uid}/collections` / `POST /users/{uid}/items`
   - 携带请求头：`Zotero-Write-Token: <32位随机十六进制>`（网络中断重试时不产生重复条目）；
   - 携带对象级 `version`（更新已有对象时）或 `If-Unmodified-Since-Version`（删除操作时）。
3. **回写版本与清理队列**：
   - 解析响应中的 `successful` / `unchanged` / `failed` 三个字典：
     - `successful`：更新本地 `version`、`last_synced_json`、`sync_state = 'synced'`，删除对应 outbox 行；
     - `failed` 且错误码 `412 Precondition Failed`：触发下方冲突解决流程。
4. **限流与退避**：
   - 严格遵守 Zotero 响应头 `Backoff`（暂停对应秒数）与 `Retry-After`（遇 429/503 按指定时间重试）。

---

## 3. 412 时取回、合并、重试一次

推送返回 `412` 时，同步器对该对象再 `GET` 一次，用 `base = last_synced_json`、本地快照和远端字段做三方合并。标量、标签、笔记都没有同字段冲突，且批注 `comment` 没有双方同时改动时，用合并结果**重试写入一次**。这次重试若再 412，记成 `conflict:retry`，不再合并第二轮。

同字段冲突写入 `sync_outbox.last_error`，前缀 `conflict:`，行留在队列里，不静默丢掉任一侧。

| 字段类型 | 合并策略 |
| :--- | :--- |
| **标量**（`title`、`year`、`doi`、`venue`） | 只一端相对 `base` 改了，取改动端。两端改了同一字段，按修改时间留较新的一侧，另一侧记进冲突，**不重试** |
| **标签** | 集合三方合并。公式会丢掉、但某一侧还留着的标签记为冲突并保留 |
| **笔记** | 只一端改了就取那一端。两端都改了则保留本地正文，并写 `notes.conflict-<timestamp>.md`，不重试 |
| **批注** | `comment` 两端都改了就拦住重试（本地与远端文本拼在冲突记录里）。**重试请求体不写回任何批注字段**（`comment`、`annotationPosition`、颜色、类型都不进合并后的 JSON）。这是已知限制 |

重试体实际写回的是 `title`、`date`、`DOI`、`publicationTitle`、`tags`、笔记的 `note`，再带上远端 version。

App 侧栏有同步状态点：同步中、空闲、出错、有冲突。冲突数大于 0 时打开冲突界面（桥 `sync.conflicts` / `sync.resolveConflict`）。后台同步在启动约 5 秒后跑第一轮，之后每 15 分钟一轮，App 回到前台也会再试。流水线与 CLI 的 `quillore sync` 相同。

---

## 4. 附件与 Zotero 存储解耦

Zotero 只当元数据总线。Quillore 自己的 PDF 不上传到 Zotero，因此不占那 300MB。Connector 已经放进 Zotero 的 `imported_file` 会被下载出来再交给 BlobStore；当前没有自动删掉 Zotero 上那份二进制的步骤。

```mermaid
sequenceDiagram
    participant Conn as 浏览器 Zotero Connector
    participant ZC as Zotero Cloud (300MB)
    participant Sync as Quillore Sync Worker
    participant FS as 本地 library/
    participant Blob as BlobStore (GDrive / S3)

    Note over Conn,ZC: 场景 A: 浏览器 Connector 抓取带 PDF 论文
    Conn->>ZC: 保存 Item + imported_file PDF
    Sync->>ZC: Pull 增量元数据，发现新 imported_file
    Sync->>ZC: 下载 PDF 二进制 (/items/{key}/file)
    Sync->>FS: 校验 SHA-256 并落盘 library/.../paper.pdf
    Sync->>Blob: BlobStore.put() 上传至 Google Drive / S3
    Note over Sync,Blob: 场景 B: 通过 Quillore App / CLI 直接入库
    Sync->>FS: 直接下载 arXiv/本地 PDF 落盘 library/.../paper.pdf
    Sync->>Blob: BlobStore.put() 上传至 Google Drive / S3
    Sync->>ZC: 仅推送 Item 与附件元数据，不上传 PDF 二进制
```

- **不上传 PDF 二进制到 Zotero**。对 Zotero 的 `/items/{key}/file` 只有下载（把 Connector 留下的 `imported_file` 转存到本地再交给 BlobStore）。Quillore 自己入库的 PDF 不占 Zotero 存储额度。
- 附件 SHA-256 仅保存在本地 SQLite `attachments.sha256` 与 BlobStore 元数据（不写入 Zotero 附件元数据）；另一台 Mac Pull 到元数据后，按 BlobStore `objectKey` 对账并取回真实 PDF。

---

## 4.1 `quillore sync` 流水线

不带子命令的 `quillore sync` 就是完整流水线（默认子命令 `run`）：

1. **Zotero pull**（`--files` 时跳过）
2. **附件文件**：按 `config.json` 的 `activeBlobBackend` / `cachePolicy` / `maxCacheGB` 上传、发现、中转、下载、LRU（`--meta-only` 时跳过；未配置 BlobStore 则记一条警告并跳过）
3. **Zotero push**（`--files` 时跳过）
4. **增量索引**：默认只索引本轮文件阶段标脏的附件；`--reindex` 扫全部本地 PDF，仍按哈希跳过未变的。远端索引见 [search-and-cli.md](search-and-cli.md)

| 参数 | 作用 |
| :--- | :--- |
| `--meta-only` | 只做 Zotero pull/push，不传附件 |
| `--files` | 只传附件，不碰 Zotero。不能和 `--meta-only` 同时用 |
| `--reindex` | 索引阶段覆盖全部本地 PDF，而不是只索引本次变更 |
| `--dry-run` | 打印计划，不写库、不上传 |
| `--json` / `--vault` / `--quiet` | 与其他命令相同 |

`quillore sync zotero` 只做元数据（`--pull-only` / `--push-only`）。原来的本地目录检查改名为 **`quillore sync local <目录>`**：只看一个已有本地 Blob 目录的对象数量，不联系 Zotero。

---

## 5. 笔记与批注的双向格式兼容

### 5.1 笔记（数据库投影 `notes.md`）
- 真源是 `notes` 表。`library/<folder>/notes.md` 由投影写出，一块一条 child note：

  ```markdown
  <!-- quillore-note: KEY -->
  正文
  ```

- **不会反向解析**。在外部直接改 `notes.md`，下次投影会覆盖。App 用桥 `notes.save` / `notes.delete` 按单条笔记写入；多条笔记各存各的。
- 推到 Zotero 时把 Markdown 转成 HTML；拉回来再转回 Markdown 并重写 `notes.md`。
- CLI `quillore note set --stdin` 和 `note append --text` 只改第一条（`notes` 查询结果的第一行）。这是已知限制。

### 5.2 PDF 批注
- 本地 `annotations` 表，变更进 `sync_outbox`（`entity_type = annotation`）。
- 推给 Zotero 的 `annotationPosition` 是**字符串**，内容为 `{"pageIndex":2,"rects":[[72.1,412.5,298.4,424.0]]}`。坐标是 PDF 点，原点在左下。
- 阅读器里的选区是视口坐标（原点左上，y 向下）。换成 PDF 矩形时：`x' = x / scale`，`y1 = pageHeight - bottom / scale`，`y2 = pageHeight - top / scale`，再保证 `x1 < x2`、`y1 < y2`，坐标保留 3 位小数。`pageHeight` 是未缩放的页高（点），`scale` 是 pdf.js 的 viewport scale。
- `sortIndex` 为 `PPPPP|OOOOOO|TTTTT`：页码（0-based）5 位、文本偏移 6 位、距页顶的距离 5 位。距页顶 = `round(pageHeight - max(y2))`。
- `pageLabel` 存在本地 `position_json` 里。发给 Zotero 的 position 字符串不含它，另外用字段 `annotationPageLabel`。
- 桥：`annotations.list` / `create` / `update` / `delete`。`version == 0`（还没同步过）的删除只删本地行和未发出的 upsert，不入队远端删除。已同步的删除会入队 `operation = delete`。
