/**
 * Protocol contract metadata shared with protocol/rpc-schema.json.
 *
 * The identity fingerprint is SHA-256 over the sorted signature lines:
 * "method <name>" for each RPC and "event <name>" for each host event,
 * sorted by code point, joined with LF and terminated with LF, UTF-8.
 */

export const PROTOCOL_SCHEMA_VERSION = 1
export const PROTOCOL_VERSION = 1

export function canonicalIdentityLines(methods: readonly string[], events: readonly string[]): string[] {
  return [...methods.map((m) => "method " + m), ...events.map((e) => "event " + e)].sort()
}

export function canonicalIdentityInput(methods: readonly string[], events: readonly string[]): string {
  const lines = canonicalIdentityLines(methods, events)
  return lines.length ? lines.join("\n") + "\n" : ""
}

export async function computeIdentityFingerprint(
  methods: readonly string[],
  events: readonly string[],
): Promise<string> {
  const bytes = new TextEncoder().encode(canonicalIdentityInput(methods, events))
  const digest = await globalThis.crypto.subtle.digest("SHA-256", bytes)
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("")
}
