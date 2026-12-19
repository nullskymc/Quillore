import assert from "node:assert/strict"
import test from "node:test"
import { MarkdownNoteDocument } from "../src/markdown/note-document.ts"
import { unicodeMathToLatex } from "../src/markdown/unicode-math.ts"

test("MarkdownNoteDocument parses and recombines title and body", () => {
  const doc = MarkdownNoteDocument.parse("# Reading Note\n\nBody paragraph.")
  assert.equal(doc.hasFrontMatter, false)
  assert.equal(doc.title, "Reading Note")
  assert.equal(doc.body, "Body paragraph.")
  assert.equal(MarkdownNoteDocument.combine("Updated Title", doc.body, false), "# Updated Title\n\nBody paragraph.")
  assert.equal(MarkdownNoteDocument.combine("Only Title", "", false), "# Only Title\n")
  assert.equal(MarkdownNoteDocument.combine("", "No heading", false), "No heading")
})

test("MarkdownNoteDocument preserves YAML front matter untouched", () => {
  const raw = "---\ntitle: Paper\ntags: [llm]\n---\n\n# Heading\nContent"
  const doc = MarkdownNoteDocument.parse(raw)
  assert.equal(doc.hasFrontMatter, true)
  assert.equal(doc.title, "")
  assert.equal(doc.body, raw)
  assert.equal(MarkdownNoteDocument.combine("Ignored", raw, true), raw)
})

test("MarkdownNoteDocument extracts outline ignoring fenced code and front matter", () => {
  const raw = [
    "---",
    "title: Test",
    "---",
    "# Intro",
    "## Method with *emphasis* and [link](https://example.com)",
    "```markdown",
    "# Not a heading",
    "```",
    "### Results",
  ].join("\n")
  const headings = MarkdownNoteDocument.parse(raw).outline()
  assert.deepEqual(
    headings.map((h) => ({ level: h.level, text: h.text })),
    [
      { level: 1, text: "Intro" },
      { level: 2, text: "Method with emphasis and link" },
      { level: 3, text: "Results" },
    ],
  )
})

test("MarkdownNoteDocument counts CJK and Latin words", () => {
  const raw = "# 精读笔记\n\nThis note compares α and 方法."
  const stats = MarkdownNoteDocument.parse(raw).stats()
  assert.equal(stats.words, 10)
  assert.equal(stats.minutes, 1)
  assert.deepEqual(MarkdownNoteDocument.parse("").stats(), { words: 0, minutes: 0 })
})

test("unicodeMathToLatex converts Greek, operators, blackboard bold, and ligatures", () => {
  assert.equal(
    unicodeMathToLatex("𝔼[ℓ(θ)]\n≤ ∑ α · x + fi\uFB01"),
    "\\mathbb{E}[\\ell (\\theta)] \\leq \\sum \\alpha \\cdot x + fifi",
  )
  assert.equal(unicodeMathToLatex("   "), "")
})
