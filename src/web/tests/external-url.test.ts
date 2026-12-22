import assert from "node:assert/strict"
import test from "node:test"
import { safeExternalUrl } from "../src/external-url.ts"

test("safeExternalUrl accepts valid http and https URLs", () => {
  assert.equal(safeExternalUrl("https://arxiv.org/abs/2401.00001"), "https://arxiv.org/abs/2401.00001")
  assert.equal(safeExternalUrl("  http://example.invalid/paper?id=1  "), "http://example.invalid/paper?id=1")
  assert.equal(safeExternalUrl("HTTPS://DOI.ORG/10.1000/xyz123"), "HTTPS://DOI.ORG/10.1000/xyz123")
})

test("safeExternalUrl rejects non-HTTP schemes and malformed URLs", () => {
  assert.equal(safeExternalUrl("javascript:alert(1)"), null)
  assert.equal(safeExternalUrl("file:///C:/Windows/win.ini"), null)
  assert.equal(safeExternalUrl("data:text/html,<script>alert(1)</script>"), null)
  assert.equal(safeExternalUrl("mailto:user@example.invalid"), null)
  assert.equal(safeExternalUrl("about:blank"), null)
  assert.equal(safeExternalUrl("quillore://open?item=123"), null)
  assert.equal(safeExternalUrl("https://"), null)
  assert.equal(safeExternalUrl("not a url"), null)
  assert.equal(safeExternalUrl(""), null)
  assert.equal(safeExternalUrl(null), null)
  assert.equal(safeExternalUrl(undefined), null)
})
