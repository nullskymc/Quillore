import Foundation
import GRDB
import XCTest
@testable import QuilloreCore

final class ChunkerAndTokenizerTests: XCTestCase {
    // MARK: - Chunker v2

    func testChunkerSentencePackingAndOverlap() {
        let sentences = (1...18).map { index in
            "Sentence \(index) investigates source-free domain adaptation with entropy minimization and calibration."
        }
        let page = sentences.joined(separator: " ")
        let chunker = Chunker(title: "Domain Adaptation Study")
        let chunks = chunker.chunk(pages: [page], attachmentKey: "ATT")

        XCTAssertGreaterThanOrEqual(chunks.count, 3)
        for index in 1..<chunks.count {
            let previousWords = Set(chunks[index - 1].text.split(whereSeparator: \.isWhitespace).map(String.init))
            let currentWords = Set(chunks[index].text.split(whereSeparator: \.isWhitespace).map(String.init))
            XCTAssertFalse(
                previousWords.intersection(currentWords).isEmpty,
                "Adjacent chunks \(index - 1) and \(index) should share overlap tokens"
            )
        }
        for chunk in chunks {
            XCTAssertLessThanOrEqual(
                Chunker.estimateTokenCount(chunk.embedText),
                EmbeddingContract.sequenceLength - 1
            )
        }
    }

    func testChunkerOversizedSentenceHardSplitNeverExceeds128Tokens() {
        // 1. Long English sentence without sentence terminators (like a table or equation dump).
        let longTableSentence = (1...140).map { "col\($0)_val" }.joined(separator: " ")
        // 2. Long spaceless string.
        let spacelessWall = String(repeating: "x", count: 1200)
        // 3. Long continuous Chinese text without periods.
        let longChinese = String(repeating: "无源域自适应伪标签去噪网络训练过程", count: 25)

        let chunker = Chunker(title: "A Very Long Research Paper Title About Oversized Tables Equations And Continuous Multilingual Text")
        let chunks = chunker.chunk(pages: [longTableSentence, spacelessWall, longChinese], attachmentKey: "OVER")

        XCTAssertEqual(Set(chunks.map(\.pageNumber)), Set([1, 2, 3]))
        XCTAssertGreaterThanOrEqual(chunks.filter { $0.pageNumber == 1 }.count, 3)
        XCTAssertGreaterThanOrEqual(chunks.filter { $0.pageNumber == 2 }.count, 3)
        XCTAssertGreaterThanOrEqual(chunks.filter { $0.pageNumber == 3 }.count, 4)

        for chunk in chunks {
            let estimated = Chunker.estimateTokenCount(EmbeddingContract.sanitizePassage(chunk.embedText))
            XCTAssertLessThanOrEqual(
                estimated,
                EmbeddingContract.sequenceLength - 1,
                "Chunk p\(chunk.pageNumber)#\(chunk.chunkIndex) exceeded 127 content tokens: \(estimated)"
            )
        }
    }

    func testChunkerOversizedSentenceWithRealTokenizerNeverTruncatesContent() async throws {
        let tokenizerURL = EmbeddingContract.defaultTokenizerURL
        guard FileManager.default.fileExists(atPath: tokenizerURL.path) else {
            throw XCTSkip("tokenizer.json is not available at \(tokenizerURL.path)")
        }
        let tokenizer = try await EmbeddingTokenizer.load(tokenizerURL: tokenizerURL)

        let longTitle = "A Comprehensive Empirical Study of Source-Free Domain Adaptation, Test-Time Entropy Minimization, Pseudo-Label Denoising, and Contrastive Feature Alignment Across Multi-Center Medical Imaging Benchmarks"
        let tableLine = (1...120).map { "Metric\($0)=0.9\($0 % 10)\($0 % 7)" }.joined(separator: " | ")
        let chinesePage = String(repeating: "在无源域自适应场景中，我们通过熵最小化与伪标签去噪来缓解源域与目标域之间的分布偏移。", count: 10)

        let chunker = Chunker(
            title: longTitle,
            tokenCounter: { text in tokenizer.tokenCount(for: text) }
        )
        let chunks = chunker.chunk(pages: [tableLine, chinesePage], attachmentKey: "REAL")
        XCTAssertGreaterThanOrEqual(chunks.count, 4)

        for chunk in chunks {
            let contentCount = tokenizer.tokenCount(for: EmbeddingContract.sanitizePassage(chunk.embedText))
            XCTAssertLessThanOrEqual(
                contentCount,
                EmbeddingContract.sequenceLength - 1,
                "Real tokenizer content tokens (\(contentCount)) exceeded 127 on p\(chunk.pageNumber)#\(chunk.chunkIndex)"
            )
            let prepared = tokenizer.prepare(text: chunk.embedText, purpose: .passage)
            XCTAssertEqual(prepared.inputIDs.last, Int32(EmbeddingContract.eosTokenID))
            XCTAssertEqual(prepared.contentTokenIDs.count, contentCount + 1)
        }
    }

    func testChunkerTitleTruncatedTo24Tokens() {
        let longTitle = (1...60).map { "TitleWord\($0)" }.joined(separator: " ")
        let wordCounter: @Sendable (String) -> Int = { text in
            text.split(whereSeparator: \.isWhitespace).count
        }
        let chunker = Chunker(title: longTitle, tokenCounter: wordCounter)
        let page = "First body sentence has enough characters to pass the minimum length threshold easily."
        let chunks = chunker.chunk(pages: [page], attachmentKey: "TITLE")

        XCTAssertEqual(chunks.count, 1)
        let lines = chunks[0].embedText.split(separator: "\n", maxSplits: 1)
        XCTAssertEqual(lines.count, 2)
        let prefixWordCount = wordCounter(String(lines[0]))
        XCTAssertLessThanOrEqual(prefixWordCount, Chunker.defaultMaxTitleTokens)
        XCTAssertGreaterThan(prefixWordCount, 0)
    }

    func testChunkerSkipsReferencesInSecondHalfAndResumesOnAppendix() {
        let pages: [String] = [
            // Page 1 (early): standalone "References" heading in early pages must NOT trigger skipping.
            "Introduction to our framework.\nReferences\nEarly discussion of related literature and baseline comparisons in detail.",
            // Page 2
            "Method section describing test-time adaptation and entropy minimization in depth across batches.",
            // Page 3
            "Experiments section reporting accuracy improvements on CIFAR-10-C and ImageNet-C benchmarks.",
            // Page 4 (second half starts at index max(1, Int(8 * 0.4)) = 3): Conclusion then References
            "Conclusion summarizes key findings from our empirical study across medical imaging datasets.\n7. References\n[1] D. Wang et al. Tent: Fully Test-Time Adaptation by Entropy Minimization, ICLR 2021.\nA. Smith, B. Jones, Unrelated Bibliography Entry, CVPR 2023.",
            // Page 5: still inside references, including an author-initial line "A. Krizhevsky..."
            "[2] J. Liang et al. Do we really need to access the source data? ICML 2020.\nA. Krizhevsky, I. Sutskever, and G. Hinton, ImageNet classification with deep CNNs, NeurIPS 2012.",
            // Page 6: Appendix A resumes indexing!
            "A. Additional Experiments\nAblation results in the appendix demonstrate robustness to severe corruption levels and small batch sizes.",
            // Page 7: More appendix text
            "Supplementary hyperparameter tables and convergence proofs for our adaptive normalization layers.",
            // Page 8: Chinese references then Chinese appendix
            "Summary of appendix findings for all benchmarks evaluated in this work.\n参考文献\n[3] 某参考文献条目不应被索引到正文中。\n附录 A：实现细节\n本附录详细介绍了超参数设置和实验复现步骤，确保读者能够完整复现本文结果。",
        ]

        let chunks = Chunker(title: "Test Paper").chunk(pages: pages, attachmentKey: "REF")
        let allText = chunks.map(\.text).joined(separator: "\n")

        // Page 1 early mention is kept.
        XCTAssertTrue(allText.contains("Early discussion of related literature"))
        // Page 4 conclusion before References is kept.
        XCTAssertTrue(allText.contains("Conclusion summarizes key findings"))
        // Bibliography entries on pages 4 and 5 (including "A. Smith..." and "A. Krizhevsky...") are skipped!
        XCTAssertFalse(allText.contains("Unrelated Bibliography Entry"))
        XCTAssertFalse(allText.contains("Krizhevsky"))
        XCTAssertFalse(allText.contains("Do we really need to access"))
        // Page 6 lettered appendix resumes indexing!
        XCTAssertTrue(allText.contains("Ablation results in the appendix"))
        // Page 7 continues indexing.
        XCTAssertTrue(allText.contains("Supplementary hyperparameter tables"))
        // Page 8 skips Chinese references and resumes on Chinese appendix.
        XCTAssertFalse(allText.contains("某参考文献条目不应被索引"))
        XCTAssertTrue(allText.contains("超参数设置和实验复现步骤"))
    }

    func testChunkerFiltersLongAppendixPaperReferencesAndStripsGarbledNULNoise() {
        var pages: [String] = [
            "1 Introduction\nTest-time adaptation adapts language agents to unfamiliar tool environments without full retraining.",
            "2 Method\nWe introduce syntactic alignment and dynamics grounding for robust multi-turn tool use.",
            "3 Experiments\nEvaluations across WebArena and AppWorld confirm consistent gains over zero-shot baselines.",
            "4 Analysis\nAblation studies demonstrate low computational overhead per trajectory.",
            "5 Related Work\nPrior work explored entropy minimization and pseudo-labeling.",
            "6 Conclusion\nCombining lightweight alignment with world modeling improves generalization.",
            "7 Discussion\nFuture work includes adaptive meta-controllers for dynamic environments.",
            "8 Limitations\nDynamics extraction incurs extra environment rollouts during initialization.",
            // Page 9 of 28 (32% of total pages, earlier than 40%): must still skip References!
            "REFERENCES\nRoss Taylor, Ruan Silva, Rui Hou, Saghar Hosseini, Sahana Chennabasappa, Sanjay Singh, Sean Bell, Sergey Edunov.\n[1] Someone et al. Preprint 2025. https://arxiv.org/abs/2501.00001",
            "Aaron Grattafiori, Abhimanyu Dubey, Abhinav Jauhri, Abhinav Pandey, Abhishek Kadian, Ahmad Al-Dahle.",
        ]
        // 18 appendix pages (pages 11-28)
        pages.append("A. Additional Details\nAppendix A details the prompt templates and clean projection equations.\n\u{0000}2\u{0000}I\u{0000}I\u{0000}\u{0000}F\u{0000}H\u{0000}\u{0010}\nClean prose after garbled figure axis text.")
        for i in 12...28 {
            pages.append("Appendix Section \(i) reports extended per-task results on benchmark split \(i).")
        }

        let chunks = Chunker(title: "Test-Time Agent Paper").chunk(pages: pages, attachmentKey: "LONG28")
        let allText = chunks.map(\.text).joined(separator: "\n")
        XCTAssertFalse(allText.contains("Ross Taylor"))
        XCTAssertFalse(allText.contains("Aaron Grattafiori"))
        XCTAssertFalse(allText.contains("\u{0000}"))
        XCTAssertFalse(allText.contains("2IIFH"))
        XCTAssertTrue(allText.contains("Clean prose after garbled figure axis text"))
        XCTAssertTrue(allText.contains("Appendix Section 28"))
    }

    // MARK: - SearchTextTokenizer

    func testTokenizeForIndexPreservesASCIIAndSegmentsCJK() {
        let ascii = "SFDA with test-time adaptation on ResNet-50 (v2)"
        XCTAssertEqual(SearchTextTokenizer.tokenizeForIndex(ascii), ascii)

        let mixed = "基于SFDA的无源域自适应伪标签去噪ResNet-50方法"
        let segmented = SearchTextTokenizer.tokenizeForIndex(mixed)
        XCTAssertTrue(segmented.contains("SFDA"))
        XCTAssertTrue(segmented.contains("ResNet-50"))
        // CJK run must be segmented into multiple whitespace-separated words, not one monolithic blob.
        XCTAssertGreaterThan(segmented.split(whereSeparator: \.isWhitespace).count, 4)
        XCTAssertFalse(segmented.contains("的无源域自适应伪标签去噪"))
    }

    func testFTSMatchQueryHandlesMixedLanguageStopwordsAndSpecialChars() throws {
        // Basic English with stopwords removed and acronyms preserved.
        let english = try XCTUnwrap(SearchTextTokenizer.ftsMatchQuery(from: "SFDA for 3D test-time adaptation in ResNet-50"))
        XCTAssertTrue(english.contains("\"SFDA\""))
        XCTAssertTrue(english.contains("\"3D\""))
        XCTAssertTrue(english.contains("\"test-time\""))
        XCTAssertTrue(english.contains("\"ResNet-50\""))
        XCTAssertFalse(english.contains("\"for\""))
        XCTAssertFalse(english.contains("\"in\""))
        XCTAssertTrue(english.contains(" OR "))

        // Pure punctuation / operators -> nil.
        XCTAssertNil(SearchTextTokenizer.ftsMatchQuery(from: "   "))
        XCTAssertNil(SearchTextTokenizer.ftsMatchQuery(from: "*** --- \"\" () ^ : +"))

        // Stopword-only query still falls back to safe quoted terms rather than nil.
        let stopwordOnly = try XCTUnwrap(SearchTextTokenizer.ftsMatchQuery(from: "to be or not"))
        XCTAssertTrue(stopwordOnly.contains("\"to\""))

        // Verify dangerous FTS5 syntax strings never cause SQLite errors and Chinese queries match!
        let dbQueue = try DatabaseQueue()
        try dbQueue.write { db in
            try db.execute(sql: """
                CREATE VIRTUAL TABLE fts_test USING fts5(
                    doc_id UNINDEXED,
                    body,
                    tokenize = 'unicode61'
                )
                """)
            let doc1 = SearchTextTokenizer.tokenizeForIndex("无源域自适应中的伪标签去噪与SFDA熵最小化 test-time ResNet-50")
            try db.execute(sql: "INSERT INTO fts_test (doc_id, body) VALUES ('d1', ?)", arguments: [doc1])
        }

        let matchingAdversarialQueries = [
            "SFDA AND NOT \"unclosed",
            "test-time* ^2 NEAR/3 (entropy)",
            "title:SFDA OR body:ResNet-50",
            "\"\"\"SFDA\"\"\" -negated +plus",
            "无源域自适应中的伪标签去噪",
            "基于SFDA的伪标签方法",
        ]

        try dbQueue.read { db in
            for raw in matchingAdversarialQueries {
                let match = try XCTUnwrap(SearchTextTokenizer.ftsMatchQuery(from: raw), "Expected match query for \(raw)")
                let hits = try String.fetchAll(
                    db,
                    sql: "SELECT doc_id FROM fts_test WHERE fts_test MATCH ?",
                    arguments: [match]
                )
                XCTAssertEqual(hits, ["d1"], "Expected d1 hit for query: \(raw) -> \(match)")
            }

            let nonMatching = try XCTUnwrap(SearchTextTokenizer.ftsMatchQuery(from: "\"\"\"quote\"\"\" -negated +plus"))
            let emptyHits = try String.fetchAll(
                db,
                sql: "SELECT doc_id FROM fts_test WHERE fts_test MATCH ?",
                arguments: [nonMatching]
            )
            XCTAssertEqual(emptyHits, [])
        }
    }

    func testStripPDFNoiseRemovesLatexitTagsAndBase64Blobs() {
        let noisy = """
        Tent minimizes entropy <latexit sha1_base64="AbCdEf1234567890+/=">AAAB7XicbVBNS8NAEJ3Ur1q/qh69LBbBU0lE1GPRi8cK9gOaUDbbSbt2s7u7E6GE/ggvHhTx6u/x5r9x2+agrQ8GHu/NMDMvSKQw6LrfTmltfaNza3u3vLe/c3BYOTpu6jhTDJoslrFqB9RwwSWaKFA46CSFUigQnATju7nfekSlRSzv4TTBvkRDEoWcUjTS/cPD99vVitNz5yCrxMtJBXJodCtfvcEMM4USmKJadT03Qb+gCgXjnJX7mWKK8jEdYtdQSSXofjG/ekbPjDIgYayMkpTm6u+JgkqtJzIwncP6kV705uJ/XjfD8LpfcJlkCCVdfhRmkkJM5v+RAVeYoZoYQlSJcFdCR1RQhiazsokh+r+/vEraF3Xvsn7/+KrWvsnjKKFTckbOiUeuSJ3ckwZpEkoeyTN5JW/Ok/PivDsfy9aSk88ckz9wPn8AZuWRUA==
        </latexit> during adaptation.
        Truncated <latexit sha1_base64="xyz">tag without close and normal text https://arxiv.org/abs/2006.10726v3 remains intact.
        """
        let cleaned = EmbeddingContract.stripPDFNoise(noisy)
        XCTAssertFalse(cleaned.contains("<latexit"))
        XCTAssertFalse(cleaned.contains("</latexit"))
        XCTAssertFalse(cleaned.contains("AAAB7Xicb"))
        XCTAssertTrue(cleaned.contains("Tent minimizes entropy"))
        XCTAssertTrue(cleaned.contains("during adaptation."))
        XCTAssertTrue(cleaned.contains("https://arxiv.org/abs/2006.10726v3"))
        XCTAssertTrue(EmbeddingContract.containsPDFNoise(noisy))
        XCTAssertFalse(EmbeddingContract.containsPDFNoise(cleaned))
    }
}
