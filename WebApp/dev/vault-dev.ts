import fs from "node:fs"
import type { IncomingMessage, ServerResponse } from "node:http"
import path from "node:path"
import { DatabaseSync } from "node:sqlite"
import type { Connect, Plugin } from "vite"

const keyPattern = /^[23456789ABCDEFGHIJKLMNPQRSTUVWXZ]{8}$/

type SqlRow = Record<string, unknown>

/** Dev-only vault reader. Production builds do not include this plugin. */
export function quilloreDevPlugin(): Plugin {
  return {
    name: "quillore-dev-vault",
    apply: "serve",
    configureServer(server) {
      server.middlewares.use(handle)
    },
  }
}

const handle: Connect.NextHandleFunction = (req, res, next) => {
  const requestURL = new URL(req.url ?? "/", "http://quillore.local")
  const url = requestURL.pathname
  if (url !== "/__quillore/snapshot" && url !== "/__quillore/search" && url !== "/__quillore/annotations" && !url.startsWith("/pdf/")) {
    next()
    return
  }
  const vault = process.env.QUILLORE_DEV_VAULT
  if (!vault) {
    sendJSON(res, 404, { category: "vault", message: "开发模式无 PDF" })
    return
  }
  try {
    if (url === "/__quillore/snapshot") {
      sendJSON(res, 200, snapshot(vault))
      return
    }
    if (url === "/__quillore/search") {
      sendJSON(res, 200, searchVault(vault, requestURL.searchParams))
      return
    }
    if (url === "/__quillore/annotations") {
      sendJSON(res, 200, listAnnotations(vault, requestURL.searchParams.get("attachmentKey") ?? ""))
      return
    }
    const key = decodeURIComponent(url.slice("/pdf/".length))
    servePDF(req, res, vault, key)
  } catch {
    sendJSON(res, 404, { category: "missing", local_state: "missing" })
  }
}

function snapshot(vault: string): unknown {
  const database = openDatabase(vault)
  try {
    const attachmentColumns = columnNames(database, "attachments")
    const titleSQL = attachmentColumns.has("title") ? "title" : "NULL AS title"
    const urlSQL = attachmentColumns.has("url") ? "url" : "NULL AS url"
    const readSQL = attachmentColumns.has("last_accessed_at")
      ? "(SELECT MAX(last_accessed_at) FROM attachments WHERE parent_item_key = items.zotero_key)"
      : "NULL"
    const collections = database
      .prepare("SELECT zotero_key, parent_key, name FROM collections ORDER BY name, zotero_key")
      .all() as SqlRow[]
    const known = new Set(collections.map((row) => String(row.zotero_key)))
    const memberships = new Map<string, string[]>()
    for (const row of database.prepare("SELECT item_key, collection_key FROM collection_items ORDER BY item_key, collection_key").all() as SqlRow[]) {
      const collection = String(row.collection_key)
      if (!known.has(collection)) continue
      const list = memberships.get(String(row.item_key)) ?? []
      list.push(collection)
      memberships.set(String(row.item_key), list)
    }
    const tags = new Map<string, string[]>()
    for (const row of database.prepare("SELECT item_key, tag_name FROM item_tags ORDER BY item_key, tag_name").all() as SqlRow[]) {
      const list = tags.get(String(row.item_key)) ?? []
      list.push(String(row.tag_name))
      tags.set(String(row.item_key), list)
    }
    const attachments = new Map<string, unknown[]>()
    const attachmentRows = database
      .prepare(
        `SELECT parent_item_key, zotero_key, filename, content_type, local_state, size_bytes, page_count,
                zotero_link_mode, remote_backend, ${titleSQL}, ${urlSQL},
                (SELECT COUNT(*) FROM annotations an WHERE an.attachment_key = attachments.zotero_key) AS annotation_count
         FROM attachments ORDER BY parent_item_key, zotero_key`,
      )
      .all() as SqlRow[]
    for (const row of attachmentRows) {
      const parent = String(row.parent_item_key)
      const linkMode = String(row.zotero_link_mode ?? "linked_url")
      const filename = text(row.filename)
      const storedTitle = text(row.title)
      const storedURL = text(row.url)
      const list = attachments.get(parent) ?? []
      list.push({
        key: String(row.zotero_key),
        title: storedTitle || filename || "",
        filename: filename || null,
        contentType: String(row.content_type ?? "application/octet-stream"),
        linkMode,
        localState: String(row.local_state ?? "missing"),
        remoteBackend: text(row.remote_backend) || null,
        url: linkMode === "imported_url" || linkMode === "linked_url" ? storedURL || null : null,
        sizeBytes: numberOrNull(row.size_bytes),
        pageCount: numberOrNull(row.page_count),
        annotationCount: Number(row.annotation_count ?? 0),
      })
      attachments.set(parent, list)
    }
    const notes = new Map<string, unknown[]>()
    for (const row of database
      .prepare("SELECT parent_item_key, zotero_key, title, markdown, updated_at FROM notes ORDER BY parent_item_key, updated_at, zotero_key")
      .all() as SqlRow[]) {
      const parent = String(row.parent_item_key)
      const list = notes.get(parent) ?? []
      list.push({
        key: String(row.zotero_key),
        title: text(row.title) || "笔记",
        markdown: typeof row.markdown === "string" ? row.markdown : "",
        updatedAt: isoDate(Number(row.updated_at ?? 0)),
      })
      notes.set(parent, list)
    }
    const items = (database
      .prepare(
        `SELECT zotero_key, item_type, title, creators_json, year, venue, doi, arxiv_id, abstract, ${readSQL} AS last_read_at
         FROM items`,
      )
      .all() as SqlRow[])
      .map((row) => {
        const key = String(row.zotero_key)
        const opened = numberOrNull(row.last_read_at)
        const recentAfter = Math.floor(Date.now() / 1000) - 30 * 24 * 60 * 60
        return {
          key,
          title: String(row.title ?? ""),
          authors: authors(row.creators_json),
          year: numberOrNull(row.year) ?? 0,
          venue: text(row.venue),
          kind: String(row.item_type ?? "document"),
          doi: text(row.doi) || null,
          arxiv: text(row.arxiv_id) || null,
          abstract: typeof row.abstract === "string" ? row.abstract : "",
          tags: tags.get(key) ?? [],
          collectionKeys: memberships.get(key) ?? [],
          attachments: attachments.get(key) ?? [],
          notes: notes.get(key) ?? [],
          recent: opened != null && opened >= recentAfter,
          lastOpenedAt: opened == null ? null : opened * 1000,
          sortYear: numberOrNull(row.year),
        }
      })
      .sort((left, right) => {
        if (left.sortYear == null && right.sortYear != null) return 1
        if (left.sortYear != null && right.sortYear == null) return -1
        if (left.sortYear != null && right.sortYear != null && left.sortYear !== right.sortYear) return right.sortYear - left.sortYear
        if (left.title !== right.title) return left.title < right.title ? -1 : 1
        return left.key < right.key ? -1 : 1
      })
      .map(({ sortYear: _sortYear, ...item }) => item)
    return {
      vaultRoot: path.resolve(vault),
      collections: collections.map((row) => ({
        key: String(row.zotero_key),
        name: String(row.name ?? ""),
        parentKey: row.parent_key == null || row.parent_key === "" ? null : String(row.parent_key),
      })),
      items,
    }
  } finally {
    database.close()
  }
}

function searchVault(vault: string, params: URLSearchParams): unknown {
  const started = Date.now()
  const query = (params.get("q") ?? "").trim()
  const requested = params.get("mode") ?? "hybrid"
  const top = Math.min(50, Math.max(1, Number(params.get("top")) || 20))
  const collectionKey = params.get("collectionKey")?.trim() || ""
  if (!query) return { results: [], mode: "lexical", elapsedMs: 0 }
  const database = openDatabase(vault)
  try {
    const like = `%${query.replace(/[%_]/g, "")}%`
    const tables = new Set(
      (database.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").all() as SqlRow[]).map((row) => String(row.name)),
    )
    const hits = new Map<string, { score: number; page: number | null; snippet: string; attachmentKey: string | null }>()
    if (tables.has("chunks")) {
      const chunkRows = database
        .prepare(
          `SELECT item_key, page_num, text_content, attachment_key FROM chunks
           WHERE text_content LIKE ? ORDER BY page_num, chunk_index LIMIT 80`,
        )
        .all(like) as SqlRow[]
      for (const row of chunkRows) {
        const key = String(row.item_key)
        if (hits.has(key)) continue
        hits.set(key, {
          score: 1,
          page: numberOrNull(row.page_num),
          snippet: text(row.text_content).slice(0, 280),
          attachmentKey: text(row.attachment_key) || null,
        })
      }
    }
    const itemRows = database
      .prepare("SELECT zotero_key, title, IFNULL(abstract, '') AS abstract FROM items WHERE title LIKE ? OR abstract LIKE ? LIMIT 40")
      .all(like, like) as SqlRow[]
    for (const row of itemRows) {
      const key = String(row.zotero_key)
      if (hits.has(key)) continue
      hits.set(key, { score: 0.5, page: null, snippet: text(row.abstract) || text(row.title), attachmentKey: null })
    }
    let results = [...hits.entries()].map(([itemKey, hit]) => ({ itemKey, ...hit }))
    if (collectionKey) {
      const members = new Set(
        (database.prepare("SELECT item_key FROM collection_items WHERE collection_key = ?").all(collectionKey) as SqlRow[]).map((row) => String(row.item_key)),
      )
      results = results.filter((hit) => members.has(hit.itemKey))
    }
    results.sort((left, right) => right.score - left.score || left.itemKey.localeCompare(right.itemKey))
    return {
      results: results.slice(0, top),
      mode: "lexical",
      elapsedMs: Date.now() - started,
      warning: requested === "lexical" ? undefined : "开发模式只有关键词检索。",
    }
  } finally {
    database.close()
  }
}

function listAnnotations(vault: string, attachmentKey: string): { annotations: unknown[] } {
  if (!attachmentKey) return { annotations: [] }
  const database = openDatabase(vault)
  try {
    const rows = database
      .prepare(
        `SELECT zotero_key, annotation_type, color, page_index, text, comment, position_json, sort_index, sync_state, updated_at
         FROM annotations WHERE attachment_key = ?
         ORDER BY COALESCE(sort_index, '99999|999999|99999'), page_index, zotero_key`,
      )
      .all(attachmentKey) as SqlRow[]
    return {
      annotations: rows.map((row) => {
        const position = parsePosition(text(row.position_json))
        const pageIndex = Number(row.page_index ?? position.pageIndex ?? 0)
        return {
          key: String(row.zotero_key),
          type: text(row.annotation_type) || "highlight",
          color: text(row.color) || "#ffd400",
          pageIndex,
          rects: position.rects,
          text: text(row.text),
          comment: text(row.comment),
          pageLabel: position.pageLabel || String(pageIndex + 1),
          syncState: text(row.sync_state) || "synced",
          updatedAt: Number(row.updated_at ?? 0),
          sortIndex: text(row.sort_index),
        }
      }),
    }
  } finally {
    database.close()
  }
}

function parsePosition(raw: string): { pageIndex: number | null; rects: number[][]; pageLabel: string } {
  if (!raw) return { pageIndex: null, rects: [], pageLabel: "" }
  try {
    const parsed = JSON.parse(raw) as unknown
    const object = typeof parsed === "string" ? (JSON.parse(parsed) as Record<string, unknown>) : (parsed as Record<string, unknown>)
    const rects = Array.isArray(object.rects)
      ? object.rects
          .map((row) => (Array.isArray(row) ? row.map((value) => Number(value)).slice(0, 4) : []))
          .filter((row) => row.length === 4 && row.every((value) => Number.isFinite(value)))
      : []
    return {
      pageIndex: typeof object.pageIndex === "number" ? object.pageIndex : null,
      rects,
      pageLabel: typeof object.pageLabel === "string" ? object.pageLabel : "",
    }
  } catch {
    return { pageIndex: null, rects: [], pageLabel: "" }
  }
}

function servePDF(req: IncomingMessage, res: ServerResponse, vault: string, key: string): void {
  if (!keyPattern.test(key)) {
    sendJSON(res, 400, { category: "invalid_key", local_state: "missing" })
    return
  }
  const database = openDatabase(vault)
  let relative = ""
  let localState = "missing"
  let downloadable = false
  try {
    const row = database.prepare("SELECT rel_path, local_state, remote_backend FROM attachments WHERE zotero_key = ?").get(key) as SqlRow | undefined
    if (!row) {
      sendJSON(res, 404, { category: "missing", local_state: "missing", downloadable: false })
      return
    }
    relative = text(row.rel_path)
    localState = text(row.local_state) || "missing"
    downloadable = text(row.remote_backend).length > 0
  } finally {
    database.close()
  }
  const located = containedFile(vault, relative)
  if (located.kind !== "file") {
    sendJSON(res, located.kind === "forbidden" ? 403 : 404, {
      category: located.kind === "forbidden" ? "forbidden" : "missing",
      local_state: localState,
      downloadable: located.kind === "forbidden" ? false : downloadable,
    })
    return
  }
  const file = located.file
  const stat = fs.statSync(file)
  if (!stat.isFile()) {
    sendJSON(res, 404, { category: "missing", local_state: localState, downloadable })
    return
  }
  const total = stat.size
  if (total <= 0) {
    res.writeHead(req.headers.range ? 416 : 200, {
      "Content-Type": "application/pdf",
      "Accept-Ranges": "bytes",
      "Content-Length": 0,
      ...(req.headers.range ? { "Content-Range": "bytes */0" } : {}),
    })
    res.end()
    return
  }
  const decision = parseRange(req.headers.range, total)
  if (decision.kind === "unsatisfiable") {
    res.writeHead(416, {
      "Content-Type": "application/pdf",
      "Accept-Ranges": "bytes",
      "Content-Range": `bytes */${total}`,
      "Content-Length": 0,
    })
    res.end()
    return
  }
  const start = decision.start
  const end = decision.end
  const headers: Record<string, string | number> = {
    "Content-Type": "application/pdf",
    "Accept-Ranges": "bytes",
    "Content-Length": end - start + 1,
    "Cache-Control": "no-store",
  }
  if (decision.kind === "partial") headers["Content-Range"] = `bytes ${start}-${end}/${total}`
  res.writeHead(decision.kind === "partial" ? 206 : 200, headers)
  fs.createReadStream(file, { start, end }).pipe(res)
}

function openDatabase(vault: string): DatabaseSync {
  const databasePath = path.join(path.resolve(vault), ".quillore", "library.sqlite")
  return new DatabaseSync(databasePath, { readOnly: true })
}

function columnNames(database: DatabaseSync, table: string): Set<string> {
  const rows = database.prepare(`PRAGMA table_info(${table})`).all() as SqlRow[]
  return new Set(rows.map((row) => String(row.name)))
}

function containedFile(vault: string, relativePath: string): { kind: "file"; file: string } | { kind: "missing" | "forbidden" } {
  const relative = relativePath.trim()
  if (!relative || relative.includes("\0") || relative.startsWith("/") || relative.startsWith("~")) return { kind: "forbidden" }
  const root = path.resolve(vault)
  const library = path.join(root, "library")
  const candidate = path.resolve(root, relative)
  const libraryPrefix = library.endsWith(path.sep) ? library : library + path.sep
  if (!candidate.startsWith(libraryPrefix)) return { kind: "forbidden" }
  if (!fs.existsSync(candidate) || !fs.existsSync(library)) return { kind: "missing" }
  const resolved = fs.realpathSync(candidate)
  const libraryReal = fs.realpathSync(library)
  const realPrefix = libraryReal.endsWith(path.sep) ? libraryReal : libraryReal + path.sep
  if (!resolved.startsWith(realPrefix)) return { kind: "forbidden" }
  return { kind: "file", file: resolved }
}

function parseRange(header: string | undefined, length: number): { kind: "complete" | "partial" | "unsatisfiable"; start: number; end: number } {
  const full = { kind: "complete" as const, start: 0, end: Math.max(0, length - 1) }
  if (!header || length <= 0) return header ? { kind: "unsatisfiable", start: 0, end: 0 } : full
  const trimmed = header.trim()
  if (!trimmed.toLowerCase().startsWith("bytes=")) return full
  const spec = trimmed.slice(6).trim()
  if (!spec || spec.includes(",")) return full
  const dash = spec.indexOf("-")
  if (dash < 0) return full
  const startText = spec.slice(0, dash).trim()
  const endText = spec.slice(dash + 1).trim()
  if (!startText) {
    const suffix = Number(endText)
    if (!Number.isInteger(suffix) || suffix <= 0) return { kind: "unsatisfiable", start: 0, end: 0 }
    return { kind: "partial", start: Math.max(0, length - suffix), end: length - 1 }
  }
  const start = Number(startText)
  if (!Number.isInteger(start) || start < 0 || start >= length) return { kind: "unsatisfiable", start: 0, end: 0 }
  if (!endText) return { kind: "partial", start, end: length - 1 }
  const end = Number(endText)
  if (!Number.isInteger(end) || end < start) return { kind: "unsatisfiable", start: 0, end: 0 }
  return { kind: "partial", start, end: Math.min(end, length - 1) }
}

function authors(value: unknown): string[] {
  if (typeof value !== "string" || !value) return []
  try {
    const rows = JSON.parse(value) as Array<Record<string, string>>
    return rows
      .map((row) => {
        if (row.name?.trim()) return row.name.trim()
        return [row.firstName, row.lastName].filter((part) => part && part.trim()).join(" ")
      })
      .filter((name) => name.length > 0)
  } catch {
    return []
  }
}

function text(value: unknown): string {
  return typeof value === "string" ? value.trim() : ""
}

function numberOrNull(value: unknown): number | null {
  if (typeof value === "number" && Number.isFinite(value)) return value
  if (typeof value === "bigint") return Number(value)
  return null
}

function isoDate(unix: number): string {
  if (!Number.isFinite(unix)) return ""
  return new Date(unix * 1000).toISOString().slice(0, 10)
}

function sendJSON(res: ServerResponse, status: number, body: unknown): void {
  const json = JSON.stringify(body)
  res.writeHead(status, { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(json), "Cache-Control": "no-store" })
  res.end(json)
}
