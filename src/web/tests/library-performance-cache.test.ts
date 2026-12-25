import assert from "node:assert/strict"
import test from "node:test"
import type { Attachment, LibraryItem } from "../src/types.ts"
import type { SortBy, SortDir } from "../src/library.ts"

const g = globalThis as Record<string, unknown>
g.__QUILLORE_DEV_PDF__ = false
if (typeof g.window === "undefined") {
  g.window = {
    localStorage: {
      getItem: () => null,
      setItem: () => {},
    },
  }
}

const { intlLocale, languagePref } = await import("../src/i18n.ts")
const { collectionsSignal, itemsSignal } = await import("../src/library-data.ts")
const {
  findItem,
  getCollator,
  includeSubcollections,
  itemsFor,
  matchesDeskFilter,
  sortLibraryItems,
  tagsInScope,
} = await import("../src/library.ts")

function makeAttachment(overrides: Partial<Attachment> = {}): Attachment {
  return {
    key: "att-1",
    title: "paper.pdf",
    filename: "paper.pdf",
    contentType: "application/pdf",
    linkMode: "imported_file",
    localState: "present",
    remoteBackend: null,
    url: null,
    sizeBytes: 1024,
    pageCount: 10,
    annotationCount: 0,
    lastReadPage: null,
    ...overrides,
  }
}

function makeItem(key: string, overrides: Partial<LibraryItem> = {}): LibraryItem {
  return {
    key,
    title: `Paper ${key}`,
    authors: ["Author A"],
    year: 2025,
    venue: "ICML",
    kind: "conferencePaper",
    doi: null,
    arxiv: null,
    abstract: "",
    tags: [],
    collectionKeys: [],
    attachments: [],
    notes: [],
    recent: false,
    starred: false,
    trashedAt: null,
    createdAt: 1700000000000,
    updatedAt: 1700000000000,
    ...overrides,
  }
}

function referenceSortLibraryItems(
  items: LibraryItem[],
  sortBy: SortBy,
  sortDir: SortDir,
  collectionKey: string,
): LibraryItem[] {
  const factor = sortDir === "asc" ? 1 : -1
  const loc = intlLocale()
  const addedTimestamp = (item: LibraryItem): number =>
    collectionKey === "recent"
      ? (item.lastOpenedAt ?? item.createdAt ?? item.updatedAt ?? 0)
      : (item.createdAt ?? item.updatedAt ?? 0)

  return [...items].sort((left, right) => {
    if (sortBy === "added") {
      const leftTs = addedTimestamp(left)
      const rightTs = addedTimestamp(right)
      if (leftTs !== rightTs) return (leftTs - rightTs) * factor
      if (left.year !== right.year) return (left.year - right.year) * factor
      return left.key.localeCompare(right.key) * factor
    }
    if (sortBy === "year") {
      const leftMissing = left.year <= 0
      const rightMissing = right.year <= 0
      if (leftMissing !== rightMissing) return leftMissing ? 1 : -1
      if (left.year !== right.year) return (left.year - right.year) * factor
      return left.title.localeCompare(right.title, loc)
    }
    if (sortBy === "title") {
      const cmp = left.title.localeCompare(right.title, loc, { sensitivity: "base" })
      if (cmp !== 0) return cmp * factor
      return left.key.localeCompare(right.key)
    }
    const leftAuthor = left.authors[0] ?? ""
    const rightAuthor = right.authors[0] ?? ""
    if (!leftAuthor && rightAuthor) return 1
    if (leftAuthor && !rightAuthor) return -1
    const cmp = leftAuthor.localeCompare(rightAuthor, loc, { sensitivity: "base" })
    if (cmp !== 0) return cmp * factor
    return (left.year - right.year) * -1 || left.title.localeCompare(right.title, loc)
  })
}

test("sortLibraryItems and tagsInScope match localeCompare exactly in en-US and zh-CN across all modes", () => {
  const sampleItems: LibraryItem[] = [
    makeItem("K05", {
      title: "éclair: Efficient Attention",
      authors: ["Émile Zola"],
      year: 2024,
      tags: ["视觉", "alignment", "Alignment"],
      createdAt: 1000,
    }),
    makeItem("K02", {
      title: "Eclair: Another Study",
      authors: ["emile zola"],
      year: 2023,
      tags: ["检索", "alignment"],
      createdAt: 1000,
    }),
    makeItem("K01", {
      title: "注意力机制研究",
      authors: ["张伟"],
      year: 2024,
      tags: ["大模型", "视觉"],
      createdAt: 2000,
    }),
    makeItem("K04", {
      title: "检索增强生成",
      authors: ["陈明"],
      year: 0,
      tags: ["检索"],
      createdAt: 2000,
    }),
    makeItem("K03", {
      title: "Alpha Paper",
      authors: [],
      year: 2022,
      tags: ["beta", "alpha"],
      createdAt: 1500,
    }),
    makeItem("K06", {
      title: "alpha paper",
      authors: ["Alice Smith"],
      year: 2022,
      tags: ["alpha"],
      createdAt: 1500,
    }),
    makeItem("K07", {
      title: "模型压缩综述",
      authors: ["王芳"],
      year: 2025,
      tags: ["大模型"],
      createdAt: 3000,
    }),
  ]

  const originalPref = languagePref.value
  try {
    collectionsSignal.value = []
    itemsSignal.value = sampleItems
    includeSubcollections.value = true

    const sortModes: SortBy[] = ["added", "year", "title", "author"]
    const sortDirs: SortDir[] = ["asc", "desc"]

    for (const pref of ["en", "zh-Hans"] as const) {
      languagePref.value = pref
      for (const sortBy of sortModes) {
        for (const sortDir of sortDirs) {
          const actual = sortLibraryItems(sampleItems, sortBy, sortDir, "all").map((i) => i.key)
          const expected = referenceSortLibraryItems(sampleItems, sortBy, sortDir, "all").map((i) => i.key)
          assert.deepEqual(
            actual,
            expected,
            `Mismatch for pref=${pref} sortBy=${sortBy} sortDir=${sortDir}`,
          )
        }
      }

      const loc = intlLocale()
      const expectedTags = [...new Map<string, number>(
        sampleItems.flatMap((it) => it.tags).reduce((acc, tag) => {
          acc.set(tag, (acc.get(tag) ?? 0) + 1)
          return acc
        }, new Map<string, number>()),
      ).entries()]
        .map(([tag, count]) => ({ tag, count }))
        .sort((left, right) => right.count - left.count || left.tag.localeCompare(right.tag, loc))
      assert.deepEqual(tagsInScope("all"), expectedTags)
    }
  } finally {
    languagePref.value = originalPref
  }
})

test("sortLibraryItems reuses cached Intl.Collator instances across repeated calls", () => {
  const sampleItems = [
    makeItem("A", { title: "Beta", authors: ["Bob"] }),
    makeItem("B", { title: "Alpha", authors: ["Alice"] }),
    makeItem("C", { title: "Gamma", authors: ["Carol"] }),
  ]

  const originalPref = languagePref.value
  const OriginalCollator = Intl.Collator
  let constructedCount = 0

  try {
    // Prime cache for both en and zh first, then verify zero new collators are created on repeated sorts.
    languagePref.value = "en"
    sortLibraryItems(sampleItems, "title", "asc", "all")
    sortLibraryItems(sampleItems, "author", "asc", "all")
    sortLibraryItems(sampleItems, "year", "desc", "all")
    sortLibraryItems(sampleItems, "added", "desc", "all")

    languagePref.value = "zh-Hans"
    sortLibraryItems(sampleItems, "title", "asc", "all")
    sortLibraryItems(sampleItems, "author", "asc", "all")

    const enTitleCollator = getCollator("en-US", "base")
    const zhTitleCollator = getCollator("zh-CN", "base")
    assert.notEqual(enTitleCollator, zhTitleCollator)
    assert.equal(getCollator("en-US", "base"), enTitleCollator)
    assert.equal(getCollator("zh-CN", "base"), zhTitleCollator)

    const SpyCollator = function (
      this: unknown,
      locales?: Intl.LocalesArgument,
      options?: Intl.CollatorOptions,
    ) {
      constructedCount += 1
      return new OriginalCollator(locales, options)
    } as unknown as typeof Intl.Collator
    SpyCollator.supportedLocalesOf = OriginalCollator.supportedLocalesOf
    Object.defineProperty(Intl, "Collator", { value: SpyCollator, configurable: true, writable: true })

    languagePref.value = "en"
    for (let i = 0; i < 10; i += 1) {
      sortLibraryItems(sampleItems, "title", "asc", "all")
      sortLibraryItems(sampleItems, "author", "desc", "all")
      sortLibraryItems(sampleItems, "year", "asc", "all")
      sortLibraryItems(sampleItems, "added", "desc", "all")
    }
    languagePref.value = "zh-Hans"
    for (let i = 0; i < 10; i += 1) {
      sortLibraryItems(sampleItems, "title", "asc", "all")
      sortLibraryItems(sampleItems, "author", "desc", "all")
    }

    assert.equal(constructedCount, 0, "Expected zero new Intl.Collator allocations once cached")
  } finally {
    Object.defineProperty(Intl, "Collator", { value: OriginalCollator, configurable: true, writable: true })
    languagePref.value = originalPref
  }
})

test("WeakMap search index refreshes on immutable item updates and preserves desk vs palette field separation", () => {
  const original = makeItem("P1", {
    title: "FlashAttn: Fast Attention",
    authors: ["Tri Dao"],
    year: 2023,
    venue: "NeurIPS",
    tags: ["gpu"],
    abstract: "Unique abstract token xyz_abstract_only.",
    attachments: [makeAttachment({ title: "Supplemental", filename: "appendix_file_only.pdf" })],
    notes: [{ key: "n1", title: "My Note", preview: "Secret note token xyz_note_only" }],
  })

  itemsSignal.value = [original]

  // Field separation: desk filter includes abstract, excludes notes/attachments/year
  assert.equal(matchesDeskFilter(original, "flashattn"), true)
  assert.equal(matchesDeskFilter(original, "xyz_abstract_only"), true)
  assert.equal(matchesDeskFilter(original, "xyz_note_only"), false)
  assert.equal(matchesDeskFilter(original, "appendix_file_only"), false)
  assert.equal(matchesDeskFilter(original, "2023"), false)

  // Command Palette haystack includes notes, attachments, year; excludes abstract
  assert.equal(itemsFor("all", "xyz_note_only").length, 1)
  assert.equal(itemsFor("all", "appendix_file_only").length, 1)
  assert.equal(itemsFor("all", "2023").length, 1)
  assert.equal(itemsFor("all", "xyz_abstract_only").length, 0)

  // Immutable update replaces object reference -> WeakMap cache refreshes automatically
  const updated: LibraryItem = {
    ...original,
    title: "Mamba2: State Space Duality",
    tags: ["ssm"],
    abstract: "Updated abstract token abc_new_abstract.",
    notes: [{ key: "n1", title: "Updated Note", preview: "Updated note token abc_new_note" }],
  }
  itemsSignal.value = [updated]

  assert.equal(matchesDeskFilter(updated, "flashattn"), false)
  assert.equal(matchesDeskFilter(updated, "mamba2"), true)
  assert.equal(matchesDeskFilter(updated, "abc_new_abstract"), true)
  assert.equal(matchesDeskFilter(updated, "xyz_abstract_only"), false)

  assert.equal(itemsFor("all", "xyz_note_only").length, 0)
  assert.equal(itemsFor("all", "abc_new_note").length, 1)
})

test("findItem performs O(1) lookups accurately across additions, updates, and deletions", () => {
  const itemA = makeItem("A1", { title: "First" })
  const itemB = makeItem("B2", { title: "Second" })
  itemsSignal.value = [itemA, itemB]

  assert.equal(findItem("A1"), itemA)
  assert.equal(findItem("B2"), itemB)
  assert.equal(findItem("MISSING"), null)

  // Addition
  const itemC = makeItem("C3", { title: "Third" })
  itemsSignal.value = [...itemsSignal.value, itemC]
  assert.equal(findItem("C3"), itemC)

  // Immutable update
  const itemBUpdated = { ...itemB, title: "Second Updated" }
  itemsSignal.value = itemsSignal.value.map((it) => (it.key === "B2" ? itemBUpdated : it))
  assert.equal(findItem("B2")?.title, "Second Updated")

  // Deletion
  itemsSignal.value = itemsSignal.value.filter((it) => it.key !== "A1")
  assert.equal(findItem("A1"), null)
  assert.equal(findItem("B2"), itemBUpdated)
  assert.equal(findItem("C3"), itemC)
})

test("itemsFor with limit and predicate stops scanning early and supports year-only directives", () => {
  const total = 500
  const items: LibraryItem[] = Array.from({ length: total }, (_, i) =>
    makeItem(`ITEM-${i}`, {
      title: i % 2 === 0 ? `Attention Paper ${i}` : `Vision Paper ${i}`,
      year: 2018 + (i % 8),
      trashedAt: i === 0 ? 1700000000000 : null,
    }),
  )
  itemsSignal.value = items

  // 1. Early exit with text query + limit
  let visited = 0
  const limited = itemsFor("all", "attention", {
    limit: 12,
    predicate: (item) => {
      visited += 1
      return item.trashedAt == null
    },
  })
  assert.equal(limited.length, 12)
  assert.ok(visited < 50, `Expected early-exit scan (< 50 items visited), got ${visited}`)
  assert.deepEqual(
    limited.map((i) => i.key),
    itemsFor("all", "attention").slice(0, 12).map((i) => i.key),
  )

  // 2. Year-only directive (empty queryText + year range predicate) applies predicate before limit
  let yearVisited = 0
  const yearOnly = itemsFor("all", "", {
    limit: 12,
    predicate: (item) => {
      yearVisited += 1
      return item.year >= 2023 && item.year <= 2024
    },
  })
  assert.equal(yearOnly.length, 12)
  assert.ok(yearOnly.every((item) => item.year >= 2023 && item.year <= 2024 && item.trashedAt == null))
  assert.ok(yearVisited < 80, `Expected early-exit year scan (< 80 items visited), got ${yearVisited}`)

  // 3. Zero limit returns empty immediately without scanning
  let zeroVisited = 0
  assert.deepEqual(
    itemsFor("all", "attention", {
      limit: 0,
      predicate: () => {
        zeroVisited += 1
        return true
      },
    }),
    [],
  )
  assert.equal(zeroVisited, 0)
})
