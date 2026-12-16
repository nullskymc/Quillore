import { bridgeAvailable, callBridge } from "./bridge"
import { query, searchError, searchHits, searchLoading, searchMode, searchWarning, selectedCollectionKey, selectedTags } from "./state"
import type { SearchHit, SearchMode, SearchQueryResult } from "./types"

const virtual = new Set(["all", "recent", "unfiled"])

export async function queryLibrarySearch(options: {
  text: string
  mode: SearchMode
  collectionKey?: string
  tag?: string
  top?: number
}): Promise<SearchQueryResult> {
  const params: Record<string, unknown> = {
    query: options.text,
    mode: options.mode,
    top: options.top ?? 20,
  }
  if (options.collectionKey) params.collectionKey = options.collectionKey
  if (options.tag) params.tag = options.tag
  const raw = bridgeAvailable()
    ? await callBridge("search.query", params, 30_000)
    : await devSearch(options.text, options.mode, options.collectionKey, options.tag, options.top ?? 20)
  if (!raw) {
    return { results: [], mode: options.mode, elapsedMs: 0, warning: null }
  }
  return parseSearch(raw)
}

export async function runLibrarySearch(): Promise<void> {
  const text = query.value.trim()
  const mode = searchMode.value
  const tagsSnapshot = selectedTags.value
  const tagKey = tagsSnapshot.join("\u0000")
  if (!text) {
    searchHits.value = null
    searchWarning.value = null
    searchError.value = null
    searchLoading.value = false
    return
  }
  const collection = selectedCollectionKey.value
  const collectionKey = virtual.has(collection) ? undefined : collection
  const firstTag = tagsSnapshot.length > 0 ? tagsSnapshot[0] : undefined
  searchLoading.value = true
  searchError.value = null
  try {
    const parsed = await queryLibrarySearch({
      text,
      mode,
      collectionKey,
      tag: firstTag,
      top: 20,
    })
    if (query.value.trim() !== text || searchMode.value !== mode || selectedTags.value.join("\u0000") !== tagKey) {
      return
    }
    searchHits.value = parsed.results
    searchWarning.value = parsed.warning?.trim() || null
    searchError.value = null
  } catch (error) {
    if (query.value.trim() !== text || searchMode.value !== mode) return
    searchHits.value = null
    searchWarning.value = null
    searchError.value = error instanceof Error ? error.message : String(error)
  } finally {
    if (query.value.trim() === text && searchMode.value === mode) {
      searchLoading.value = false
    }
  }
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
