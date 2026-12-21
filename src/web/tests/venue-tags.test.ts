import assert from "node:assert/strict"
import test from "node:test"
import { abbreviateVenue, splitPaperTitle, visibleCardTags } from "../src/venue-tags.ts"

test("splitPaperTitle extracts concise shortName and excludes preposition openers", () => {
  assert.deepEqual(splitPaperTitle("Meta-TTL: Meta-Learned Test-Time Learning for Agents"), {
    shortName: "Meta-TTL",
    subtitle: "Meta-Learned Test-Time Learning for Agents",
  })

  assert.deepEqual(splitPaperTitle("Dream-RSI：自我改进推理框架"), {
    shortName: "Dream-RSI",
    subtitle: "自我改进推理框架",
  })

  assert.deepEqual(splitPaperTitle("On the Calibration of Language Models: A Survey"), {
    shortName: null,
    subtitle: "On the Calibration of Language Models: A Survey",
  })

  assert.deepEqual(splitPaperTitle("Towards Robust Tool Use: A Benchmark"), {
    shortName: null,
    subtitle: "Towards Robust Tool Use: A Benchmark",
  })
})

test("abbreviateVenue normalizes long conference names without duplicating years", () => {
  assert.equal(
    abbreviateVenue({ venue: "International Conference on Machine Learning (ICML)", kind: "conferencePaper", year: 2026 }),
    "ICML '26",
  )
  assert.equal(
    abbreviateVenue({
      venue: "Proceedings of the Thirty-Fifth International Joint Conference on Artificial Intelligence (IJCAI-26)",
      kind: "conferencePaper",
      year: 2026,
    }),
    "IJCAI '26",
  )
  assert.equal(
    abbreviateVenue({
      venue: "Findings of the Association for Computational Linguistics: EMNLP 2026",
      kind: "conferencePaper",
      year: 2026,
    }),
    "Findings EMNLP '26",
  )
  assert.equal(
    abbreviateVenue({
      venue: "",
      kind: "preprint",
      year: 2026,
      url: "https://arxiv.org/abs/2609.11393",
    }),
    "arXiv '26",
  )
  assert.equal(
    abbreviateVenue({
      venue: "",
      kind: "journalArticle",
      year: 2026,
      doi: "10.48550/arXiv.2601.00001",
    }),
    "arXiv '26",
  )
})

test("visibleCardTags filters workflow noise, identifier tags, and duplicate venue tags", () => {
  assert.deepEqual(
    visibleCardTags(["ai-read", "arXiv:2609.11393", "ACL 2026", "PA-Tool"], "ACL '26"),
    ["PA-Tool"],
  )
})
