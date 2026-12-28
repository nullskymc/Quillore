import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"
import { registerDeskScrollHandler, scrollDeskToKey } from "../src/lib/desk-navigation.ts"
import { getItemDerivations } from "../src/lib/item-derivations.ts"
import {
  buildOffsets,
  computeGridColumns,
  computeScrollTargetForIndex,
  computeVirtualWindow,
  findIndexAtOffset,
  flattenGridEntries,
  flattenListEntries,
  resolveNextKeyboardKey,
  updateOffsetsFrom,
  type VirtualGroup,
} from "../src/lib/virtual-list.ts"
import type { LibraryItem } from "../src/types.ts"

const webRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")

function makeSyntheticItem(index: number): LibraryItem {
  const year = 2020 + (index % 7)
  return {
    key: `PAPER${String(index).padStart(5, "0")}`,
    kind: index % 5 === 0 ? "preprint" : "conferencePaper",
    title: `MODEL-${index}: Scalable Virtualization Study #${index}`,
    authors: ["Ada Lovelace", "Alan Turing"],
    year,
    venue: index % 5 === 0 ? "" : "Advances in Neural Information Processing Systems",
    doi: null,
    arxiv: index % 5 === 0 ? `2501.${String(index).padStart(5, "0")}` : null,
    abstract: `Abstract for paper ${index}`,
    tags: ["systems", `topic-${index % 12}`, "ai-read"],
    collectionKeys: ["all"],
    attachments: [
      {
        key: `ATT${index}`,
        title: "Full Text PDF",
        filename: "paper.pdf",
        contentType: "application/pdf",
        linkMode: "imported_file",
        localState: "present",
        remoteBackend: null,
        url: null,
        sizeBytes: 1024,
        pageCount: 16,
        annotationCount: 0,
        lastReadPage: index % 3 === 0 ? 4 : 0,
      },
    ],
    notes: [],
    addedAt: "2026-01-01T00:00:00Z",
    status: "reading",
    starred: false,
  }
}

function makeGroupedItems(count: number): VirtualGroup<LibraryItem>[] {
  const byYear = new Map<number, LibraryItem[]>()
  for (let i = 0; i < count; i += 1) {
    const item = makeSyntheticItem(i)
    const bucket = byYear.get(item.year) ?? []
    bucket.push(item)
    byYear.set(item.year, bucket)
  }
  return [...byYear.entries()]
    .sort((a, b) => b[0] - a[0])
    .map(([yr, items]) => ({ id: `year-${yr}`, label: String(yr), items }))
}

test("computeGridColumns matches CSS repeat(auto-fill, minmax(300px, 1fr)) with 14px gap", () => {
  assert.equal(computeGridColumns(0), 1)
  assert.equal(computeGridColumns(299), 1)
  assert.equal(computeGridColumns(613), 1)
  assert.equal(computeGridColumns(614), 2)
  assert.equal(computeGridColumns(927), 2)
  assert.equal(computeGridColumns(928), 3)
  assert.equal(computeGridColumns(1242), 4)
})

test("virtualized PaperRowList window stays bounded at 5,000 grouped items", () => {
  const groups = makeGroupedItems(5000)
  const { entries, keyToEntryIndex } = flattenListEntries(groups, {}, true)

  assert.equal(entries.length, 5000 + groups.length)
  assert.equal(keyToEntryIndex.size, 5000)

  const sizes = new Float64Array(entries.length)
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!
    sizes[i] = entry.type === "header" ? (entry.isFirstGroup ? 38 : 58) : 36
  }
  const offsets = buildOffsets(sizes)

  const topWindow = computeVirtualWindow(offsets, entries.length, 0, 800, 6)
  const mountedTop = topWindow.endIndex - topWindow.startIndex + 1
  assert.ok(mountedTop <= 40, `Expected <= 40 mounted rows at top, got ${mountedTop}`)

  const midScroll = offsets[2500]!
  const midWindow = computeVirtualWindow(offsets, entries.length, midScroll, 800, 6)
  const mountedMid = midWindow.endIndex - midWindow.startIndex + 1
  assert.ok(mountedMid <= 45, `Expected <= 45 mounted rows mid-list, got ${mountedMid}`)
  assert.ok(midWindow.startIndex > 2400 && midWindow.endIndex < 2600)

  // Collapsing a group omits its items from entries while preserving keyToGroupId.
  const firstGroupId = groups[0]!.id
  const collapsedResult = flattenListEntries(groups, { [firstGroupId]: true }, true)
  assert.equal(collapsedResult.entries.length, 5000 - groups[0]!.items.length + groups.length)
  assert.equal(collapsedResult.keyToGroupId.get(groups[0]!.items[0]!.key), firstGroupId)
})

test("virtualized MinimalPaperGrid window stays bounded at 5,000 grouped items across columns", () => {
  const groups = makeGroupedItems(5000)
  const columns = computeGridColumns(960)
  assert.equal(columns, 3)

  const { entries, keyToEntryIndex } = flattenGridEntries(groups, {}, true, columns)
  assert.equal(keyToEntryIndex.size, 5000)

  const sizes = new Float64Array(entries.length)
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!
    sizes[i] = entry.type === "header" ? (entry.isFirstGroup ? 38 : 58) : 182
  }
  const offsets = buildOffsets(sizes)

  const win = computeVirtualWindow(offsets, entries.length, 50000, 800, 2)
  let mountedCards = 0
  for (let i = win.startIndex; i <= win.endIndex; i += 1) {
    const entry = entries[i]!
    if (entry.type === "card-row") mountedCards += entry.items.length
  }
  assert.ok(mountedCards > 0 && mountedCards <= 36, `Expected <= 36 mounted cards, got ${mountedCards}`)
})

test("dynamic height measurement updates prefix offsets and nearest-alignment scroll target", () => {
  const sizes = new Float64Array(100).fill(36)
  const offsets = buildOffsets(sizes)
  assert.equal(offsets[100], 3600)

  // Simulate row 10 expanding to 84px due to a search snippet.
  sizes[10] = 84
  updateOffsetsFrom(offsets, sizes, 10)
  assert.equal(offsets[10], 360)
  assert.equal(offsets[11], 444)
  assert.equal(offsets[100], 3648)
  assert.equal(findIndexAtOffset(offsets, 100, 440), 10)
  assert.equal(findIndexAtOffset(offsets, 100, 445), 11)

  // Already-visible item returns null (no jump).
  assert.equal(computeScrollTargetForIndex(offsets, 5, 0, 800, 14), null)
  // Off-screen item below viewport scrolls to bottom edge.
  const belowTarget = computeScrollTargetForIndex(offsets, 50, 0, 800, 14)
  assert.ok(belowTarget !== null && belowTarget > 0)
  // Off-screen item above viewport scrolls to top edge.
  const aboveTarget = computeScrollTargetForIndex(offsets, 2, 1000, 800, 14)
  assert.equal(aboveTarget, offsets[2])
})

test("computeScrollTargetForIndex accounts for bottomInset without negative usable height", () => {
  const sizes = new Float64Array(20).fill(40)
  const offsets = buildOffsets(sizes)

  // Viewport 400px, paddingTop 14px, bottomInset 0: row 9 (top 374, bottom 414) needs scrollTop 14
  assert.equal(computeScrollTargetForIndex(offsets, 9, 0, 400, 14, 0), 14)
  // Row 8 (top 334, bottom 374) is visible with bottomInset 0 -> null
  assert.equal(computeScrollTargetForIndex(offsets, 8, 0, 400, 14, 0), null)

  // With bottomInset 92px (usableHeight = 308): row 8 (bottom 374) is obscured and scrolls to 374 - 308 = 66
  assert.equal(computeScrollTargetForIndex(offsets, 8, 0, 400, 14, 92), 66)
  // Row 7 (top 294, bottom 334) is also obscured by bottomInset 92 -> scrolls to 334 - 308 = 26
  assert.equal(computeScrollTargetForIndex(offsets, 7, 0, 400, 14, 92), 26)
  // Row 6 (top 254, bottom 294) is fully above viewBottom (308) -> null
  assert.equal(computeScrollTargetForIndex(offsets, 6, 0, 400, 14, 92), null)

  // Inset equal to or larger than viewportHeight clamps usableHeight to 1 without NaN or negative results
  const nearViewportTarget = computeScrollTargetForIndex(offsets, 5, 0, 400, 14, 400)
  assert.equal(nearViewportTarget, 253)
  const largerThanViewportTarget = computeScrollTargetForIndex(offsets, 5, 0, 400, 14, 650)
  assert.equal(largerThanViewportTarget, 253)
  assert.ok(Number.isFinite(largerThanViewportTarget))
})

test("resolveNextKeyboardKey uses O(1) index map for ArrowDown/ArrowUp across 5,000 keys", () => {
  const keys = Array.from({ length: 5000 }, (_, i) => `K${i}`)
  const keyIndex = new Map<string, number>(keys.map((k, i) => [k, i]))

  assert.equal(resolveNextKeyboardKey(keys, keyIndex, null, [], "down"), "K0")
  assert.equal(resolveNextKeyboardKey(keys, keyIndex, null, [], "up"), "K4999")
  assert.equal(resolveNextKeyboardKey(keys, keyIndex, "K0", [], "up"), "K0")
  assert.equal(resolveNextKeyboardKey(keys, keyIndex, "K4999", [], "down"), "K4999")
  assert.equal(resolveNextKeyboardKey(keys, keyIndex, "K2499", [], "down"), "K2500")
  assert.equal(resolveNextKeyboardKey(keys, keyIndex, "K2500", [], "up"), "K2499")

  // Falls back to last valid selected key if activeKey is absent.
  assert.equal(resolveNextKeyboardKey(keys, keyIndex, "MISSING", ["K10", "K42"], "down"), "K43")
})

test("getItemDerivations caches per LibraryItem object reference and invalidates on locale or snapshot change", () => {
  const item = makeSyntheticItem(1)
  const first = getItemDerivations(item)
  const second = getItemDerivations(item)
  assert.strictEqual(first, second, "Expected identical cached derivation object for same LibraryItem ref")
  assert.equal(first.titleParts.shortName, "MODEL-1")
  assert.equal(first.venueBadge, "NeurIPS '21")
  assert.equal(first.firstAuthor, "Lovelace et al.")
  assert.deepEqual(
    first.cardTags.map((entry) => entry.tag),
    ["systems", "topic-1"],
  )

  const zhLocale = {
    localeKey: "zh",
    preprintLabel: "预印本",
    anonymousLabel: "匿名",
    formatEtAl: (family: string) => `${family} 等`,
  }
  const third = getItemDerivations(item, zhLocale)
  assert.notStrictEqual(third, first)
  assert.equal(third.firstAuthor, "Lovelace 等")

  const cloned = { ...item, title: "NEW-1: Updated Title" }
  const fourth = getItemDerivations(cloned)
  assert.equal(fourth.titleParts.shortName, "NEW-1")
})

test("desk-navigation scroll bridge dispatches to active registered handler and cleans up", () => {
  const calls: Array<{ key: string; focus?: boolean }> = []
  const unregister = registerDeskScrollHandler((key, options) => {
    calls.push({ key, focus: options?.focus })
  })
  assert.equal(scrollDeskToKey("PAPER04200", { focus: true }), true)
  assert.deepEqual(calls, [{ key: "PAPER04200", focus: true }])
  unregister()
  assert.equal(scrollDeskToKey("PAPER04201", { focus: true }), false)
})

test("regression guard: DigestCardGrid, TopicDesk, and app.tsx preserve virtualization, memoization, and scoped signals", () => {
  const gridSrc = readFileSync(path.join(webRoot, "src/components/DigestCardGrid.tsx"), "utf8")
  const deskSrc = readFileSync(path.join(webRoot, "src/components/TopicDesk.tsx"), "utf8")
  const appSrc = readFileSync(path.join(webRoot, "src/app.tsx"), "utf8")

  assert.ok(gridSrc.includes("const PaperRow = memo("), "PaperRow must be wrapped in memo")
  assert.ok(gridSrc.includes("const MinimalCard = memo("), "MinimalCard must be wrapped in memo")
  assert.ok(gridSrc.includes("computeVirtualWindow("), "DigestCardGrid must virtualize visible window")
  assert.ok(gridSrc.includes("getItemDerivations("), "DigestCardGrid must use cached per-item derivations")
  assert.equal(
    gridSrc.includes("group.items.map("),
    false,
    "DigestCardGrid must not directly map all group.items without virtualization",
  )

  const dragHookSrc = readFileSync(path.join(webRoot, "src/components/a11y/usePaneResizeDrag.ts"), "utf8")

  assert.equal(
    deskSrc.includes("filteredItems.find("),
    false,
    "TopicDesk must not run O(N) filteredItems.find on active selection",
  )
  assert.ok(dragHookSrc.includes("requestAnimationFrame"), "usePaneResizeDrag must be rAF-throttled")
  assert.ok(
    dragHookSrc.includes("container.style.setProperty(cssVar"),
    "usePaneResizeDrag must update container CSS custom property directly for live 60fps drag resize",
  )
  assert.ok(deskSrc.includes("usePaneResizeDrag("), "TopicDesk inspector resize must use rAF-throttled usePaneResizeDrag")
  assert.ok(
    deskSrc.includes('cssVar: "--desk-inspector-w"'),
    "TopicDesk must target --desk-inspector-w for live 60fps drag resize",
  )
  assert.equal(
    /<DeskInspector[\s\S]*?style=\{[\s\S]*?width:/.test(deskSrc),
    false,
    "DeskInspector must not receive an inline width style that overrides --desk-inspector-w during drag",
  )

  assert.ok(appSrc.includes("deskOrderedKeyIndex"), "app.tsx must use O(1) deskOrderedKeyIndex")
  assert.ok(appSrc.includes("scrollDeskToKey"), "app.tsx must bridge ArrowDown/ArrowUp via scrollDeskToKey")
  assert.ok(appSrc.includes("usePaneResizeDrag("), "app.tsx sidebar resize must use rAF-throttled usePaneResizeDrag")
})
