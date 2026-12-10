# 原生 ANE 混合检索、`quillore` CLI 与 Agent Skill 设计

本文定义 Quillore 取代原有 `zotero` MCP 与 `ane_semantic_search` MCP 的统一方案：**原生 Swift 混合检索引擎 + 极简 CLI + `SKILL.md`**。

---

## 1. 原生 Swift + CoreML ANE 混合检索引擎

### 1.1 复用现有 ANE 模型（零 Python 依赖）
直接复用已验证的 Apple Neural Engine 编译模型（位于 `/Volumes/Data/AcademicService/models/qwen3_ane/`）：
- **模型**：`qwen3-embedding-0.6b-s128-int8.mlmodelc`
- **分词器**：`tokenizer.json`（通过 `huggingface/swift-transformers` 原生加载，无需 Python）
- **推理约束**（严格对齐现有 [build_vector_index.py](file:///Volumes/Data/AcademicService/build_vector_index.py) 与 [ane_mcp_server.py](file:///Volumes/Data/AcademicService/tools/ane_mcp_server.py)）：
  - `computeUnits = .cpuAndNeuralEngine`
  - `SEQ_LEN = 128`，`PAD_ID = 151643`（`<|endoftext|>`），**左填充（Left-Padding）**
  - 查询指令前缀：`Instruct: Given a web search query, retrieve relevant passages that answer the query\nQuery:`
  - 输出向量做 **L2 归一化**，以 `Float32` 二进制 `BLOB` 存入 `.quillore/library.sqlite` 的 `chunks` 表
- **零常驻内存策略**：模型仅在执行 `search`（semantic/hybrid）或增量建索引时按需加载，调用结束立即释放实例，平时 **0 MB 常驻内存**。

### 1.2 PDF 提取与切块（`PDFKit`）
- 使用 macOS 原生 `PDFKit` 提取正文。块写入 `library.sqlite` 的 `chunks`。
- **块 ID** = SHA-256(UTF-8 `attachmentKey|page|chunk`)，小写十六进制。`page` 为 1-based 页码，`chunk` 为该页窗口序号。
- **切块参数**（`Chunker` 默认值，对齐现有 Python 索引器，而不是「前 20 页」）：
  - 只取前 **12** 页（`defaultMaxPages`）
  - 窗口 **400** 字符，步长 **260**
  - 每页最多 **2400** 字符；短于 50 字符的页、短于 40 字符的窗口丢掉
  - 除第 1 页第 1 个窗口外，嵌入文本前加清洗后的标题
- 是否跳过由 `attachment_index` 决定：`attachment_key`、`content_sha256`、`embedder_id`、`indexed_at`。这张表出现之前的行，仍用 `chunks.attachment_sha256` 比对。

### 1.3 混合检索打分
实现在 `Search/SearchService.swift` 调用的 `Search/HybridSearch.swift`（`VaultSearch`）。

1. **过滤**：`--col`（含子分类）、`--tag`、`--year` 先缩小条目集合。
2. **候选**是两路的并集：有 `chunks` 的条目，以及 `fts_items` 命中的条目。`fts_items` 索引的是题名、作者、摘要、笔记、标签，不是块正文。
3. **混合分** = 该条目最佳块的 cosine + `0.02 × min(关键词命中数, 4)`。关键词是查询里长度大于 2 的 ASCII token，去掉停用词；命中看这块正文、摘要和题名里有没有这个词。没有块、但 FTS 命中的条目只拿关键词加分。
4. **词法模式**（`--mode lexical`）的分数是 **`-bm25`**。语义模式只用 cosine。

前端搜索栏默认混合，可切「混合 / 语义 / 关键词」，走桥 `search.query`（`query`、`mode`、`top`、`collectionKey`）。没有 chunks 或嵌入模型加载失败时，这次查询退回词法，并在 `warning` 里说明。

### 1.4 云端 PDF 的增量索引
`quillore index` 与 `quillore sync` 末尾的索引都走 `LibraryIndex`：

1. 先索引本地已有文件（`present` / `dirty`，文件确实在盘上）。
2. 再处理远端：本地没有这份 PDF、且配置了 BlobStore 时，临时下载到 `.quillore/tmp/index-fetch/`，切块嵌入后删除临时文件。这次下载**不改** `local_state`，**不写** `library/`，**不建**软链，**不计** LRU 缓存。
3. 远端并发为 **2**。`--local-only` 或没有 BlobStore 时跳过远端，`remote_skip_reason` 为 `local-only` 或 `未配置 BlobStore`。
4. `--rebuild` 按篇替换。读不到或下不来的附件保留旧向量。
5. `--json` 在原有计数字段之外还有：`local_indexed`、`local_skipped`、`local_failed`、`remote_indexed`、`remote_skipped`、`remote_failed`、`remote_skip_reason`。失败项带 `phase`（`local` 或 `remote`）。

---

## 2. `quillore` CLI 命令契约

### 2.1 全局约定
- 二进制名：`quillore`（软链安装至 `~/.local/bin/quillore`）
- 全局参数：
  - `--json`：输出稳定、无 ANSI 色彩的纯 JSON（Agent 默认使用此模式）
  - `--vault <path>`：覆盖默认 Vault 路径（默认读 `~/.config/quillore/config.json`）
  - `--quiet`：抑制进度日志，仅输出结果
- 退出码约定：`0` 成功；`1` 一般错误；`2` 参数错误；`3` 鉴权失效（需重新登录 Zotero / GDrive）；`4` 目标未找到；`5` 离线/网络错误。

### 2.2 子命令

| 命令 | 核心参数 | 功能说明 |
| :--- | :--- | :--- |
| **`quillore search <query>`** | `--col`, `--tag`, `--year 2022-2026`, `--mode hybrid\|semantic\|lexical`, `--top 5`, `--json` | 混合检索。默认 `hybrid` |
| **`quillore list`** | `--col`, `--tree`, `--unfiled`, `--tag`, `--recent 10`, `--json` | 分类树或按条件列条目 |
| **`quillore show <id>`** | Zotero key、cite key 或 arXiv id，`--json` | 单篇元数据、路径、分类、标签、笔记与批注统计 |
| **`quillore read <id>`** | `--outline`, `--pages 1-3`, `--annotations`, `--notes`, `--max-chars 12000`, `--json` | 用 `PDFKit` 读大纲、指定页、批注或笔记 |
| **`quillore index`** | `--item`（可重复）, `--rebuild`, `--local-only`, `--json` | 切块并写入向量。云端 PDF 见 1.4 |
| **`quillore ingest <source>`** | arXiv / DOI / URL / PDF 路径，`--col`, `--tag`, `--offline`, `--no-index`, `--dry-run`, `--no-sync`, `--json` | 见 2.3 |
| **`quillore organize <id>`** | `--add-col`, `--rm-col`, `--add-tag`, `--rm-tag`, `--json` | 改分类与标签，重投影软链并标脏 |
| **`quillore note <id>`** | `get`，`set --stdin`，`append --text` | 读写笔记。`set` / `append` **只改第一条** |
| **`quillore annotate <id>`** | `list`，`add --page --text [--comment]`，`delete <annKey>` | 高亮与批注。未同步的删除只删本地 |
| **`quillore bib`** | `--col`, `--keys K1,K2`, `-o refs.bib`, `--stdout` | 导出 BibTeX |
| **`quillore sync`** | `--meta-only`, `--files`, `--reindex`, `--dry-run`, `--json` | pull → 附件 → push → 增量索引。另有 `sync zotero`、`sync local` |
| **`quillore auth`** | `zotero login\|status\|logout`，`gdrive login` | Zotero 用 API Key（无 `--key`）。Drive 走 PKCE |
| **`quillore doctor`** | `--fix`, `--json` | 第 2.4 节。有 error 时退出码 1 |
| **`quillore migrate-zotero`** | `--from`, `--extra-pdf-dir`, `--vault`, `--dry-run`, `--apply` | 从现有 Zotero 库迁移。不存在的分类不会被 ingest 自动创建；迁移命令按源库写入目录 |

退出码仍是：`0` 成功；`1` 一般错误（`doctor` 有 error 也是 1）；`2` 参数错误（含不存在的分类、认不出的输入）；`3` 鉴权失效；`4` 目标未找到；`5` 离线或网络错误。`ingest` 的网络/解析失败走 5，文件不存在走 4，分类不存在走 2。

### 2.3 `ingest` 链路
一条命令按这个顺序做完：

1. 解析来源并拉元数据（`--offline` 只读本地 PDF，不访问 Crossref、arXiv 或网页）。
2. 用归一化后的 DOI / arXiv id 对已有条目去重（DOI 去掉 `https://doi.org/` 等前缀后小写比较；arXiv 走 `ArxivIdentifier.normalize`）。
3. 在一个事务里写库并入 `sync_outbox`。`--col` 指向的分类必须已存在，否则报错，不自动建目录。Cite key 写入条目 `extra` 的 `Citation Key:` 行。
4. 投影 `meta.json`、`notes.md` 和 `collections/` 软链。
5. 增量索引新 PDF（`--no-index` 跳过）。
6. 发出库变更通知。
7. 若已配置 Zotero 且没有 `--no-sync`，再跑一遍 `quillore sync`。`--dry-run` 只解析元数据并打印将要创建的条目，不下载、不写库。

### 2.4 `doctor`
检查项与退出码见 [storage-and-vault.md](storage-and-vault.md) 第 5 节。`--fix` 只重建软链。

### 2.5 `--json` 输出契约示例（`quillore search --json`）

```json
{
  "query": "entropy minimization test-time adaptation",
  "mode": "hybrid",
  "took_ms": 142,
  "results": [
    {
      "item_key": "8WZPBSM7",
      "cite_key": "Wang2021Tent",
      "title": "Tent: Fully Test-Time Adaptation by Entropy Minimization",
      "year": 2021,
      "folder_path": "/Volumes/Data/QuilloreVault/library/2021_Wang_Tent [8WZPBSM7]",
      "page_num": 2,
      "score": 0.8412,
      "dense_score": 0.8012,
      "lexical_score": 0.04,
      "text": "We propose test-time entropy minimization (Tent) to reduce generalization error..."
    }
  ]
}
```

字段名以 CLI 的 `jsonObject()` 为准：`folder_path`、`page_num`、`text`、`lexical_score`。App 桥 `search.query` 的形状不同，是 `itemKey`、`page`、`snippet`、`attachmentKey`、`elapsedMs`、`warning`。

---

## 3. Agent `SKILL.md` 草案（`skills/quillore/SKILL.md`）

上线后直接注册为全局 skill，替代原来 36 个 Zotero MCP 工具和独立 Python ANE MCP：

```markdown
---
name: quillore
description: Search, read, annotate, organize, ingest, and export BibTeX from the user's local academic paper library via the native `quillore` CLI (powered by ANE hybrid semantic search and Zotero Cloud sync).
---

# Quillore Academic Library Skill

Use the `quillore` CLI (always pass `--json` when parsing results) instead of legacy Zotero MCP tools.

## Common Workflows
1. **Find papers by concept or keyword**:
   `quillore search "<query>" --top 8 --json` (optional: `--col "<name>"`, `--year 2023-2026`, `--mode hybrid|semantic|lexical`)
2. **Browse collections or recent items**:
   `quillore list --tree --json` or `quillore list --col "<name>" --json`
3. **Read a paper without flooding context**:
   - First inspect metadata & outline: `quillore show <key> --json` and `quillore read <key> --outline --json`
   - Then read only relevant pages: `quillore read <key> --pages 1-3 --json`
4. **Read/write notes & annotations**:
   - `quillore note <key> get --json`
   - `quillore note <key> append --text "<markdown>"`
   - `quillore annotate <key> list --json`
5. **Add a new paper & organize**:
   - `quillore ingest <arxiv_id_or_doi_or_pdf> --col "<collection>" --tag "<tag>" --json`
   - `quillore organize <key> --add-col "<collection>" --add-tag "<tag>"`
6. **Export citations for LaTeX/Pandoc**:
   - `quillore bib --col "<collection>" -o refs.bib` or `quillore bib --keys <k1>,<k2> --stdout`
7. **Sync with Zotero Cloud & cloud PDF storage**:
   - `quillore sync --json`
```
