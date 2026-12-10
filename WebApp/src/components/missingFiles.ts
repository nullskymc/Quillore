import type { LinkedAttachmentBacklog } from "../types"

export function explainMissing(backlog: LinkedAttachmentBacklog): string {
  const stored = backlog.stored ?? 0
  const linked = backlog.missing - stored
  if (stored === 0) {
    return "这些附件在 Zotero 里是链接文件，Zotero 云端只记录了原来的路径，没有文件本身。选择它们所在的文件夹，Quillore 会按文件名找到并复制进文献库，原文件不动。"
  }
  if (linked === 0) {
    return "这些附件当初用 WebDAV 同步，Zotero 云端没有文件本身，文件在 WebDAV 的 zotero 目录里，每个附件一个 KEY.zip。把这个目录下载到本地再选择它，Quillore 会解压、按 Zotero 记录的校验值核对后放进文献库。"
  }
  return `其中 ${linked} 个是链接文件，Zotero 云端只记录了原来的路径；另外 ${stored} 个当初用 WebDAV 同步，文件在 WebDAV 的 zotero 目录里（每个附件一个 KEY.zip）。选择放着这些 PDF 或 zotero 目录的文件夹，Quillore 会找到、核对并复制进文献库，原文件不动。可以分几次选不同的文件夹。`
}
