import { bridgeAvailable, callBridge } from "./bridge"
import { query, searchHits, searchMode, searchWarning, selectedCollectionKey } from "./state"
import type { SearchHit, SearchQueryResult } from "./types"

const virtual = new Set(["all", "recent", "unfiled"])

export async function runLibrarySearch(): Promise<void> {
  const text = query.value.trim()
  const mode = searchMode.value
  if (!text) {
    searchHits.value = null
    searchWarning.value = null
    return
  }
  const collection = selectedCollectionKey.value
  const collectionKey = virtual.has(collection) ? undefined : collection
  const params: Record<string, unknown> = { query: text, mode, top: 20 }
  if (collectionKey) params.collectionKey = collectionKey
  try {
    const raw = bridgeAvailable() ? await callBridge("search.query", params, 30_000) : await devSearch(text, mode, collectionKey)
    if (query.value.trim() !== text || searchMode.value !== mode) return
    if (!raw) return
    const parsed = parseSearch(raw)
    searchHits.value = parsed.results
    searchWarning.value = parsed.warning?.trim() || null
  } catch {
    if (query.value.trim() !== text) return
    searchHits.value = null
    searchWarning.value = null
  }
}

async function devSearch(text: string, mode: string, collectionKey?: string): Promise<unknown | null> {
  if (!import.meta.env.DEV) return null
  const params = new URLSearchParams({ q: text, mode, top: "20" })
  if (collectionKey) params.set("collectionKey", collectionKey)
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

function parseHit(value: unknown): SearchHit[] {
  if (!value || typeof value !== "object") return []
  const row = value as Record<string, unknown>
  const itemKey = typeof row.itemKey === "string" ? row.itemKey : ""
  if (!itemKey) return []
  const page = row.page
  return [
    {
      itemKey,
      score: typeof row.score === "number" ? row.score : 0,
      page: typeof page === "number" && Number.isFinite(page) ? page : null,
      snippet: typeof row.snippet === "string" ? row.snippet : "",
      attachmentKey: typeof row.attachmentKey === "string" ? row.attachmentKey : null,
    },
  ]
}
