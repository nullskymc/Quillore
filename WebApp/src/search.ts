import { bridgeAvailable, callBridge } from "./bridge"
import { isVirtualCollection } from "./library"
import type { SearchHit, SearchHitSource, SearchMode, SearchPassage, SearchQueryResult } from "./types"

export async function queryLibrarySearch(options: {
  text: string
  mode: SearchMode
  collectionKey?: string
  tag?: string
  yearSpec?: string
  top?: number
}): Promise<SearchQueryResult> {
  const params: Record<string, unknown> = {
    query: options.text,
    mode: options.mode,
    top: options.top ?? 20,
  }
  if (options.collectionKey && !isVirtualCollection(options.collectionKey)) {
    params.collectionKey = options.collectionKey
  }
  if (options.tag) params.tag = options.tag
  if (options.yearSpec) params.yearSpec = options.yearSpec
  const raw = bridgeAvailable()
    ? await callBridge("search.query", params, 30_000)
    : await devSearch(options.text, options.mode, options.collectionKey, options.tag, options.top ?? 20)
  if (!raw) {
    return { results: [], mode: options.mode, elapsedMs: 0, warning: null }
  }
  return parseSearch(raw)
}

async function devSearch(
  text: string,
  mode: string,
  collectionKey?: string,
  tag?: string,
  top = 20,
): Promise<unknown | null> {
  if (!import.meta.env.DEV) return null
  const params = new URLSearchParams({ q: text, mode, top: String(top) })
  if (collectionKey) params.set("collectionKey", collectionKey)
  if (tag) params.set("tag", tag)
  const response = await fetch(`/__quillore/search?${params}`)
  if (!response.ok) return null
  return response.json()
}

function parseSearch(value: unknown): SearchQueryResult {
  const row = value && typeof value === "object" ? (value as Record<string, unknown>) : {}
  const results = Array.isArray(row.results) ? row.results.flatMap(parseHit) : []
  const warning = typeof row.warning === "string" ? row.warning : null
  return {
    results,
    mode: typeof row.mode === "string" ? row.mode : "lexical",
    elapsedMs: typeof row.elapsedMs === "number" ? row.elapsedMs : 0,
    warning,
  }
}

function parsePassage(value: unknown): SearchPassage[] {
  if (!value || typeof value !== "object") return []
  const row = value as Record<string, unknown>
  const text = typeof row.text === "string" ? row.text : ""
  if (!text) return []
  const page = row.page
  return [
    {
      page: typeof page === "number" && Number.isFinite(page) ? page : null,
      text,
      score: typeof row.score === "number" ? row.score : 0,
    },
  ]
}

function parseSource(value: unknown): SearchHitSource | undefined {
  return value === "pdf" || value === "note" || value === "annotation" || value === "meta" ? value : undefined
}

function parseHit(value: unknown): SearchHit[] {
  if (!value || typeof value !== "object") return []
  const row = value as Record<string, unknown>
  const itemKey = typeof row.itemKey === "string" ? row.itemKey : ""
  if (!itemKey) return []
  const page = row.page
  const passages = Array.isArray(row.passages) ? row.passages.flatMap(parsePassage) : undefined
  return [
    {
      itemKey,
      score: typeof row.score === "number" ? row.score : 0,
      page: typeof page === "number" && Number.isFinite(page) ? page : null,
      snippet: typeof row.snippet === "string" ? row.snippet : "",
      attachmentKey: typeof row.attachmentKey === "string" ? row.attachmentKey : null,
      passages,
      source: parseSource(row.source),
    },
  ]
}
