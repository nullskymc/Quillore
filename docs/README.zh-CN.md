<p align="center">
  <img src="../assets/AppIcon.iconset/icon_128x128@2x.png" width="96" height="96" alt="Quillore Icon" />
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

Quillore 是一套专为 macOS 打造的本地优先（Local-First）学术文献库。你可以用它管理、阅读和批注论文，可选与 Zotero 双向同步，并借助 Apple Neural Engine 实现完全离线的语义检索，或通过内置命令行工具让 AI 助手直接协助科研工作流。

> **让 AI Agent 帮你安装并自签名**（Claude Code、Cursor、Codex、Antigravity 等）：
> ```text
> 请阅读 https://raw.githubusercontent.com/nullskymc/Quillore/main/docs/install-with-agent.md，帮我在当前 Mac 上下载、安装并完成 Quillore 的本机自签名。
> ```
> 完整提示词：[`docs/install-with-agent.md`](install-with-agent.md)

## 核心特性

- **原生 PDF 阅读与工作台**：基于原生 PDFKit 渲染，支持多色高亮与批注、多标签对照阅读、专注阅读模式（`⌘\`）、Markdown + KaTeX 笔记，以及一键复制/导出 BibTeX。
- **快速收录论文**：支持通过 DOI、arXiv ID、论文链接或导入本地 PDF 自动识别并补全元数据。
- **Zotero 同步与自选存储**：支持可选与 Zotero 双向同步（也可纯本地独立使用），附件可通过 Google Drive、S3 兼容存储或本地目录同步。
- **人类可读本地 Vault**：文献库采用清晰普通的本地目录（`library/` 存放文献与 PDF + `collections/` 符号链接分类树），可直接用 Finder 浏览和备份。
- **离线语义检索**：开箱即用全文关键词检索（`⌘K`），并支持按需下载本地 `Qwen3-Embedding`（约 512 MiB），通过 Apple Neural Engine 实现离线混合检索。
- **内置 CLI 与 AI Agent 支持**：内置支持 `--json` 结构化输出的 `quillore` CLI，并附带标准 Agent Skill（[`skills/quillore/SKILL.md`](../skills/quillore/SKILL.md)），适配 Claude Code、Cursor、Codex 与 Antigravity。

## 安装使用

1. 前往 [GitHub Releases](https://github.com/nullskymc/Quillore/releases) 下载最新的 `Quillore-*.dmg`，将 **Quillore.app** 拖入「应用程序」文件夹。
2. > **首次打开提示**：由于目前没有 Apple 开发者签名证书与公证（Notarization），首次打开时 macOS 可能会提示“无法验证开发者”或“文件已损坏”。请在终端清除隔离属性并在本机自签名后重新打开：
   > ```bash
   > xattr -cr /Applications/Quillore.app
   > codesign --force --deep --sign - /Applications/Quillore.app
   > ```
3. **可选增强**：可在 **设置（`⌘,`）→ 语义检索** 中按需安装本地语义模型（或运行 `quillore model install`），并在 **设置 → 命令行工具** 中一键安装 `quillore` CLI。

## CLI 常用命令

在任意子命令后加上 `--json` 即可输出结构化 JSON：

```bash
quillore search "test-time adaptation entropy minimization" --top 8
quillore ingest 2602.15927 --col "LLM" --tag "精读"
quillore read <id> --pages 1-3 --outline
quillore note <id> append --text "核心贡献：..."
quillore annotate <id> add --page 2 --text "exact quote" --comment "方法对比"
quillore bib --col "LLM" -o refs.bib
```

## 隐私与源码构建

- **隐私安全**：文献元数据、PDF、笔记与检索索引全部保存在 Mac 本地，语义检索完全离线运行；Google Drive 同步仅申请最小权限 `drive.file`（详见[隐私政策](https://quillore.nullskymc.site/privacy)）。
- **从源码构建**（需 Xcode / macOS 26 SDK / Swift 6、Node.js 22+）：
  ```bash
  cd src/web && npm ci && npm run build && cd ../..
  make test && make install-cli
  open src/macos/Quillore.xcodeproj
  ```
- 完整架构与同步设计文档：[`docs/README.md`](README.md)。
