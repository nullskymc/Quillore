import assert from "node:assert/strict"
import test from "node:test"
import fs from "node:fs"
import path from "node:path"
import crypto from "node:crypto"
import { fileURLToPath } from "node:url"

const here = path.dirname(fileURLToPath(import.meta.url))
const fixturesDir = path.resolve(here, "..", "..", "protocol", "fixtures")

type ManifestEntry = { file: string; sha256: string; bytes: number }
type Manifest = { manifestVersion: number; fixtures: ManifestEntry[] }

const manifest = JSON.parse(fs.readFileSync(path.join(fixturesDir, "manifest.json"), "utf8")) as Manifest

const expectedFiles = [
  "annotations-normalized.json",
  "bibtex-export.json",
  "blobstore-sync.json",
  "search-chunker.json",
  "storage-vault.json",
]

function load(file: string): Record<string, unknown> {
  return JSON.parse(fs.readFileSync(path.join(fixturesDir, file), "utf8")) as Record<string, unknown>
}

test("manifest lists every golden fixture", () => {
  assert.equal(manifest.manifestVersion, 1)
  assert.deepEqual(manifest.fixtures.map((f) => f.file).sort(), expectedFiles)
  const onDisk = fs.readdirSync(fixturesDir).filter((f) => f.endsWith(".json") && f !== "manifest.json").sort()
  assert.deepEqual(onDisk, expectedFiles)
})

test("manifest SHA-256 hashes and byte sizes match fixture files", () => {
  for (const entry of manifest.fixtures) {
    const bytes = fs.readFileSync(path.join(fixturesDir, entry.file))
    const hash = crypto.createHash("sha256").update(bytes).digest("hex")
    assert.equal(hash, entry.sha256, entry.file + " hash mismatch")
    assert.equal(bytes.length, entry.bytes, entry.file + " size mismatch")
  }
})

test("each fixture declares its name and schema version", () => {
  for (const file of expectedFiles) {
    const doc = load(file)
    assert.equal(doc.fixture, file.replace(/\.json$/, ""))
    assert.equal(doc.schemaVersion, 1)
    assert.equal(typeof doc.provenance, "string")
  }
})

test("storage vault fixture has items, collections, folder names and FTS expectations", () => {
  const doc = load("storage-vault.json") as {
    items: { itemKey: string }[]
    collections: unknown[]
    folderNameCases: { expected: string }[]
    fts: { cases: { expectedItemKeys: string[] }[] }
  }
  assert.ok(doc.items.length > 0 && doc.collections.length > 0)
  assert.equal(doc.folderNameCases[0].expected, "library/2021_Wang_Tent [8WZPBSM7]")
  for (const c of doc.folderNameCases) assert.match(c.expected, /^library\/.+ \[[A-Z0-9]{8}\]$/)
  assert.ok(doc.fts.cases.length > 0)
  const keys = new Set(doc.items.map((i) => i.itemKey))
  for (const c of doc.fts.cases) for (const k of c.expectedItemKeys) assert.ok(keys.has(k), k)
})

test("blobstore sync fixture covers HLC ordering, apply, tombstone and manifest diff", () => {
  const doc = load("blobstore-sync.json") as {
    hlc: { compareCases: unknown[] }
    applyCases: { expectedApplyRemote: boolean }[]
    tombstoneCases: unknown[]
    manifestDiff: { expected: { pull: unknown[]; push: unknown[] } }
  }
  assert.ok(doc.hlc.compareCases.length > 0)
  assert.ok(doc.applyCases.some((c) => c.expectedApplyRemote) && doc.applyCases.some((c) => !c.expectedApplyRemote))
  assert.ok(doc.tombstoneCases.length > 0)
  assert.ok(doc.manifestDiff.expected.pull.length > 0 && doc.manifestDiff.expected.push.length > 0)
})

test("bibtex fixture entries are well formed", () => {
  const doc = load("bibtex-export.json") as { cases: { citeKey: string; expectedBibtex: string }[] }
  assert.ok(doc.cases.length > 0)
  for (const c of doc.cases) {
    assert.match(c.expectedBibtex, new RegExp("^@[a-z]+\\{" + c.citeKey + ",\\n"))
    assert.ok(c.expectedBibtex.endsWith("}\n"))
  }
})

test("search chunker fixture has English and Chinese chunks within the embed budget", () => {
  const doc = load("search-chunker.json") as {
    chunker: { cases: { expectedChunks: { chunkID: string; estimatedTokens: number; text: string }[]; expectedContains?: { text: string; present: boolean }[] }[] }
    hybridRRF: { cases: { expectedRanking: { score: number }[] }[] }
  }
  const all = doc.chunker.cases.flatMap((c) => c.expectedChunks)
  assert.ok(all.some((c) => /[\u4e00-\u9fff]/.test(c.text)))
  assert.ok(all.some((c) => /^[\x00-\x7f]+$/.test(c.text)))
  for (const c of all) {
    assert.match(c.chunkID, /^[0-9a-f]{64}$/)
    assert.ok(c.estimatedTokens <= 127)
  }
  const ref = doc.chunker.cases.find((c) => c.expectedContains)
  assert.ok(ref && ref.expectedContains && ref.expectedContains.length > 0)
  for (const check of ref!.expectedContains!) {
    const present = ref!.expectedChunks.some((c) => c.text.includes(check.text))
    assert.equal(present, check.present, check.text)
  }
  for (const c of doc.hybridRRF.cases) {
    for (let i = 1; i < c.expectedRanking.length; i++) assert.ok(c.expectedRanking[i - 1].score >= c.expectedRanking[i].score)
  }
})

test("annotation fixture keeps stored PDF points and round-trips the unit view with zero drift", () => {
  const doc = load("annotations-normalized.json") as {
    cases: {
      pageWidth: number
      pageHeight: number
      expectedStoredRects: number[][]
      derivedUnitRectsTopLeft: number[][]
      roundTripStoredRects: number[][]
      maxRoundTripDriftPoints: number
      expectedSortIndex: string
    }[]
  }
  for (const c of doc.cases) {
    assert.match(c.expectedSortIndex, /^\d{5}\|\d{6}\|\d{5}$/)
    assert.equal(c.maxRoundTripDriftPoints, 0)
    c.expectedStoredRects.forEach((r, i) => {
      assert.ok(r[0] <= r[2] && r[1] <= r[3])
      const u = c.derivedUnitRectsTopLeft[i]
      for (const v of u) assert.ok(v >= 0 && v <= 1)
      const back = [u[0] * c.pageWidth, c.pageHeight - u[3] * c.pageHeight, u[2] * c.pageWidth, c.pageHeight - u[1] * c.pageHeight]
      back.forEach((v, j) => assert.ok(Math.abs(v - r[j]) < 0.001, "drift"))
      c.roundTripStoredRects[i].forEach((v, j) => assert.ok(Math.abs(v - r[j]) < 1e-9))
    })
  }
})
