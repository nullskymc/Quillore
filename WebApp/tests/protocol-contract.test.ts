import assert from "node:assert/strict"
import test from "node:test"
import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"
import {
  PROTOCOL_SCHEMA_VERSION,
  PROTOCOL_VERSION,
  canonicalIdentityLines,
  computeIdentityFingerprint,
} from "../src/lib/protocol.ts"

const here = path.dirname(fileURLToPath(import.meta.url))
const webapp = path.resolve(here, "..")
const repo = path.resolve(webapp, "..")

type MethodEntry = { method: string; owner: string; calledByWebApp: boolean }
type Schema = {
  schemaVersion: number
  protocolVersion: number
  identity: { algorithm: string; fingerprint: string; canonicalLines: string[] }
  methods: Record<string, MethodEntry[]>
  events: { event: string; handledByWebApp: boolean }[]
  errorCategories: { category: string }[]
}

const schema = JSON.parse(fs.readFileSync(path.join(repo, "protocol", "rpc-schema.json"), "utf8")) as Schema
const schemaMethods = Object.values(schema.methods).flat()
const methodNames = schemaMethods.map((m) => m.method)
const eventNames = schema.events.map((e) => e.event)

function sourceFiles(dir: string): string[] {
  const out: string[] = []
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name)
    if (entry.isDirectory()) out.push(...sourceFiles(full))
    else if (/\.(ts|tsx)$/.test(entry.name)) out.push(full)
  }
  return out
}

function calledMethods(): Set<string> {
  const found = new Set<string>()
  for (const file of sourceFiles(path.join(webapp, "src"))) {
    const text = fs.readFileSync(file, "utf8")
    for (const m of text.matchAll(/callBridge(?:<[^>]*>)?\(\s*"([^"]+)"/g)) found.add(m[1])
    // Ternary calls such as callBridge(direction === "next" ? "pdf.findNext" : "pdf.findPrevious")
    for (const m of text.matchAll(/callBridge(?:<[^>]*>)?\(\s*[^"\s)][^)]*?\?\s*"([^"]+)"\s*:\s*"([^"]+)"/g)) {
      found.add(m[1])
      found.add(m[2])
    }
  }
  return found
}

function bridgeMethodUnion(): Set<string> {
  const text = fs.readFileSync(path.join(webapp, "src", "types.ts"), "utf8")
  const start = text.indexOf("export type BridgeMethod")
  const block = text.slice(start, text.indexOf("\n\n", start))
  return new Set([...block.matchAll(/\|\s*"([^"]+)"/g)].map((m) => m[1]))
}

test("schema declares its versions", () => {
  assert.equal(schema.schemaVersion, PROTOCOL_SCHEMA_VERSION)
  assert.equal(schema.protocolVersion, PROTOCOL_VERSION)
  assert.equal(schema.identity.algorithm, "sha256")
})

test("every callBridge method in WebApp/src exists in protocol/rpc-schema.json", () => {
  const called = calledMethods()
  assert.ok(called.size > 80, "expected to find the bridge calls, found " + called.size)
  const known = new Set(methodNames)
  const missing = [...called].filter((m) => !known.has(m)).sort()
  assert.deepEqual(missing, [])
})

test("schema methods match the BridgeMethod union exactly", () => {
  assert.equal(new Set(methodNames).size, methodNames.length, "duplicate method in schema")
  assert.deepEqual([...methodNames].sort(), [...bridgeMethodUnion()].sort())
})

test("calledByWebApp flags match the source scan", () => {
  const called = calledMethods()
  for (const entry of schemaMethods) {
    assert.equal(entry.calledByWebApp, called.has(entry.method), entry.method)
    assert.ok(entry.owner === "app-server" || entry.owner === "shell", entry.method)
  }
})

test("every host event emitted by the macOS shell is listed", () => {
  const shellDir = path.join(repo, "Quillore")
  const emitted = new Set<string>()
  const walk = (dir: string) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name)
      if (entry.isDirectory()) walk(full)
      else if (entry.name.endsWith(".swift")) {
        const text = fs.readFileSync(full, "utf8")
        for (const m of text.matchAll(/emit\(\s*name:\s*"([^"]+)"/g)) emitted.add(m[1])
        for (const m of text.matchAll(/__event\(\{type:\\"([^"\\]+)\\"/g)) emitted.add(m[1])
      }
    }
  }
  walk(shellDir)
  assert.ok(emitted.size >= 13, "expected shell events, found " + emitted.size)
  const known = new Set(eventNames)
  assert.deepEqual([...emitted].filter((e) => !known.has(e)).sort(), [])
})

test("identity fingerprint matches the canonical signature list", async () => {
  const lines = canonicalIdentityLines(methodNames, eventNames)
  assert.deepEqual(schema.identity.canonicalLines, lines)
  const fingerprint = await computeIdentityFingerprint(methodNames, eventNames)
  assert.match(fingerprint, /^[0-9a-f]{64}$/)
  assert.equal(schema.identity.fingerprint, fingerprint)
})
