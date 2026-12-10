import Foundation
import GRDB
import XCTest
@testable import QuilloreCore

final class SearchEvalTests: XCTestCase {
    func testMetricMathRecallMRRnDCGAndPercentiles() {
        let relevant: Set<String> = ["A", "B"]

        // Hit at rank 1 and rank 3
        let returned = ["A", "X", "B", "Y", "Z", "W"]
        XCTAssertEqual(SearchEval.recall(returned: returned, relevant: relevant, at: 5), 1.0, accuracy: 1e-9)
        XCTAssertEqual(SearchEval.recall(returned: returned, relevant: relevant, at: 10), 1.0, accuracy: 1e-9)
        XCTAssertEqual(SearchEval.firstRelevantRank(returned: returned, relevant: relevant, within: 10), 1)
        XCTAssertEqual(SearchEval.mrr(returned: returned, relevant: relevant, at: 10), 1.0, accuracy: 1e-9)

        let expectedDCG = 1.0 / log2(2.0) + 1.0 / log2(4.0)
        let expectedIDCG = 1.0 / log2(2.0) + 1.0 / log2(3.0)
        XCTAssertEqual(SearchEval.ndcg(returned: returned, relevant: relevant, at: 10), expectedDCG / expectedIDCG, accuracy: 1e-9)

        // Hit only at rank 7 (outside top 5, inside top 10)
        let lateReturned = ["1", "2", "3", "4", "5", "6", "B", "8", "9", "10"]
        XCTAssertEqual(SearchEval.recall(returned: lateReturned, relevant: relevant, at: 5), 0.0, accuracy: 1e-9)
        XCTAssertEqual(SearchEval.recall(returned: lateReturned, relevant: relevant, at: 10), 0.5, accuracy: 1e-9)
        XCTAssertEqual(SearchEval.firstRelevantRank(returned: lateReturned, relevant: relevant, within: 10), 7)
        XCTAssertEqual(SearchEval.mrr(returned: lateReturned, relevant: relevant, at: 10), 1.0 / 7.0, accuracy: 1e-9)
        let lateDCG = 1.0 / log2(8.0)
        XCTAssertEqual(SearchEval.ndcg(returned: lateReturned, relevant: relevant, at: 10), lateDCG / expectedIDCG, accuracy: 1e-9)

        // Relevant item at rank 11 (outside top 10)
        let missed = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "A"]
        XCTAssertEqual(SearchEval.recall(returned: missed, relevant: relevant, at: 5), 0.0, accuracy: 1e-9)
        XCTAssertEqual(SearchEval.recall(returned: missed, relevant: relevant, at: 10), 0.0, accuracy: 1e-9)
        XCTAssertNil(SearchEval.firstRelevantRank(returned: missed, relevant: relevant, within: 10))
        XCTAssertEqual(SearchEval.mrr(returned: missed, relevant: relevant, at: 10), 0.0, accuracy: 1e-9)
        XCTAssertEqual(SearchEval.ndcg(returned: missed, relevant: relevant, at: 10), 0.0, accuracy: 1e-9)

        // Percentiles (linear interpolation)
        XCTAssertEqual(SearchEval.percentile([], 0.50), 0.0, accuracy: 1e-9)
        XCTAssertEqual(SearchEval.percentile([42.0], 0.95), 42.0, accuracy: 1e-9)
        let samples = [10.0, 20.0, 30.0, 40.0, 50.0]
        XCTAssertEqual(SearchEval.percentile(samples, 0.50), 30.0, accuracy: 1e-9)
        XCTAssertEqual(SearchEval.percentile(samples, 0.95), 48.0, accuracy: 1e-9)
        let evenSamples = [100.0, 10.0, 30.0, 20.0]
        XCTAssertEqual(SearchEval.percentile(evenSamples, 0.50), 25.0, accuracy: 1e-9)
        XCTAssertEqual(SearchEval.percentile(evenSamples, 0.95), 89.5, accuracy: 1e-9)
    }

    func testJSONLParsingAndValidation() throws {
        let jsonl = """
        {"id": "q01", "query": "test-time adaptation", "category": "concept", "lang": "en", "relevant": ["ITEM1"], "collection": null, "tag": null, "year": null}

        {"id": "q02", "query": "测试时训练", "category": "title", "lang": "zh", "relevant": ["ITEM2", "ITEM3"], "collection": "TTI", "tag": "TTT", "year": "2024-2026"}
        {"id": "q03", "query": "ablation table", "category": "detail", "lang": "en", "relevant": ["ITEM3"], "collection": null, "tag": null, "year": 2025}
        """
        let parsed = try SearchEval.parseQueries(from: Data(jsonl.utf8))
        XCTAssertEqual(parsed.count, 3)
        XCTAssertEqual(parsed[0], EvalQuery(id: "q01", query: "test-time adaptation", category: "concept", lang: "en", relevant: ["ITEM1"]))
        XCTAssertEqual(parsed[1].collection, "TTI")
        XCTAssertEqual(parsed[1].tag, "TTT")
        XCTAssertEqual(parsed[1].year, "2024-2026")
        XCTAssertEqual(parsed[2].year, "2025")

        let badLine = """
        {"id": "q01", "query": "ok", "category": "title", "lang": "en", "relevant": ["ITEM1"]}
        {"id": "q02", "query": "empty relevant", "category": "title", "lang": "en", "relevant": []}
        """
        XCTAssertThrowsError(try SearchEval.parseQueries(from: Data(badLine.utf8))) { error in
            guard case SearchEvalError.invalidJSONL(let line, _) = error else {
                return XCTFail("expected invalidJSONL, got \(error)")
            }
            XCTAssertEqual(line, 2)
        }

        XCTAssertThrowsError(try SearchEval.parseQueries(from: Data("  \n\n ".utf8))) { error in
            XCTAssertEqual(error as? SearchEvalError, .emptyQueries)
        }

        XCTAssertEqual(try SearchEval.parseModes("hybrid, semantic, lexical, hybrid"), [.hybrid, .semantic, .lexical])
        XCTAssertThrowsError(try SearchEval.parseModes("hybrid,bogus")) { error in
            guard case SearchEvalError.invalidModes = error else {
                return XCTFail("expected invalidModes, got \(error)")
            }
        }
    }

    func testEndToEndEvalOnSyntheticStore() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-eval-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try LibraryStore(vaultRoot: root)
        try store.database.write { db in
            try insertItem(
                db,
                key: "ITEM_ALPHA",
                title: "Null-Space Constrained Sequential Model Editing",
                year: 2026,
                cite: "Alpha2026",
                abstract: "BetaEdit enforces null-space constraints for sequential knowledge editing."
            )
            try insertItem(
                db,
                key: "ITEM_BETA",
                title: "In-Place Test-Time Training for Long Context Memory",
                year: 2025,
                cite: "Beta2025",
                abstract: "Fast weight updates inside MLP blocks enable test-time memory."
            )
            try insertItem(
                db,
                key: "ITEM_GAMMA",
                title: "Calibration Diagnostic of Multi-Turn Tool Calling",
                year: 2026,
                cite: "Gamma2026",
                abstract: "Action-class calibration reveals failure modes in tool agents."
            )

            try insertAttachment(db, key: "ATT_A", item: "ITEM_ALPHA")
            try insertAttachment(db, key: "ATT_B", item: "ITEM_BETA")
            try insertAttachment(db, key: "ATT_C", item: "ITEM_GAMMA")

            try insertChunk(
                db,
                item: "ITEM_ALPHA",
                attachment: "ATT_A",
                page: 1,
                index: 0,
                text: "BetaEdit preserves prior knowledge via null-space projection.",
                vector: [1, 0, 0, 0]
            )
            try insertChunk(
                db,
                item: "ITEM_BETA",
                attachment: "ATT_B",
                page: 14,
                index: 2,
                text: "Appendix Table 7 shows chunk-size sensitivity for in-place test-time training.",
                vector: [0, 1, 0, 0]
            )
            try insertChunk(
                db,
                item: "ITEM_GAMMA",
                attachment: "ATT_C",
                page: 5,
                index: 1,
                text: "Multi-turn tool calling calibration diagnostic across action classes.",
                vector: [0, 0, 1, 0]
            )
            try LibraryStore.refreshSearchIndex(db, itemKey: "ITEM_ALPHA")
            try LibraryStore.refreshSearchIndex(db, itemKey: "ITEM_BETA")
            try LibraryStore.refreshSearchIndex(db, itemKey: "ITEM_GAMMA")
        }

        let embedder = CountingMockEmbedder(mapping: [
            "BetaEdit null-space model editing": [1, 0, 0, 0],
            "测试时训练 附录 消融实验": [0, 1, 0, 0],
            "multi-turn tool calling calibration": [0, 0, 1, 0],
        ])

        let queries = [
            EvalQuery(
                id: "q01",
                query: "BetaEdit null-space model editing",
                category: "title",
                lang: "en",
                relevant: ["ITEM_ALPHA"]
            ),
            EvalQuery(
                id: "q02",
                query: "测试时训练 附录 消融实验",
                category: "detail",
                lang: "zh",
                relevant: ["ITEM_BETA"]
            ),
            EvalQuery(
                id: "q03",
                query: "multi-turn tool calling calibration",
                category: "concept",
                lang: "en",
                relevant: ["ITEM_GAMMA"],
                year: "2026"
            ),
        ]

        let report = try SearchEval.evaluate(
            queries: queries,
            in: store,
            embedder: embedder,
            modes: [.hybrid, .semantic, .lexical],
            top: 10,
            warmup: true,
            queriesPath: "/tmp/queries.jsonl"
        )

        // 1 warmup + 3 hybrid + 3 semantic = 7 embedder calls (lexical should not call embedder)
        XCTAssertEqual(embedder.callCount, 7)
        XCTAssertEqual(report.queryCount, 3)
        XCTAssertEqual(Set(report.modes.keys), ["hybrid", "semantic", "lexical"])

        let hybrid = try XCTUnwrap(report.modes["hybrid"])
        XCTAssertEqual(hybrid.overall.queryCount, 3)
        XCTAssertEqual(hybrid.overall.recallAt5, 1.0, accuracy: 1e-9)
        XCTAssertEqual(hybrid.overall.recallAt10, 1.0, accuracy: 1e-9)
        XCTAssertEqual(hybrid.overall.mrrAt10, 1.0, accuracy: 1e-9)
        XCTAssertEqual(hybrid.overall.ndcgAt10, 1.0, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(hybrid.overall.latencyP50Ms, 0)
        XCTAssertGreaterThanOrEqual(hybrid.overall.latencyP95Ms, hybrid.overall.latencyP50Ms)

        XCTAssertEqual(hybrid.byCategory["title"]?.queryCount, 1)
        XCTAssertEqual(hybrid.byCategory["detail"]?.queryCount, 1)
        XCTAssertEqual(hybrid.byCategory["concept"]?.queryCount, 1)
        XCTAssertEqual(hybrid.byLang["en"]?.queryCount, 2)
        XCTAssertEqual(hybrid.byLang["zh"]?.queryCount, 1)

        let q1 = try XCTUnwrap(hybrid.queries.first { $0.id == "q01" })
        XCTAssertEqual(q1.firstRelevantRank, 1)
        XCTAssertEqual(q1.returned.first, "ITEM_ALPHA")
        XCTAssertNotNil(q1.top1DenseScore)
        XCTAssertNotNil(q1.top1LexicalScore)

        let semantic = try XCTUnwrap(report.modes["semantic"])
        XCTAssertEqual(semantic.overall.mrrAt10, 1.0, accuracy: 1e-9)

        let lexical = try XCTUnwrap(report.modes["lexical"])
        // English queries q01 and q03 hit fts_items; Chinese query q02 has no matching Chinese tokens in English metadata.
        XCTAssertEqual(lexical.overall.queryCount, 3)
        let lexicalEn = try XCTUnwrap(lexical.byLang["en"])
        XCTAssertEqual(lexicalEn.recallAt5, 1.0, accuracy: 1e-9)

        // Verify JSON encoding round-trips cleanly with snake_case keys and explicit nulls
        let data = try JSONEncoder().encode(report)
        let decoded = try JSONDecoder().decode(EvalReport.self, from: data)
        XCTAssertEqual(decoded, report)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rawModes = try XCTUnwrap(raw["modes"] as? [String: Any])
        let rawLexical = try XCTUnwrap(rawModes["lexical"] as? [String: Any])
        let rawQueries = try XCTUnwrap(rawLexical["queries"] as? [[String: Any]])
        let rawQ2 = try XCTUnwrap(rawQueries.first { ($0["id"] as? String) == "q02" })
        XCTAssertTrue(rawQ2.keys.contains("first_relevant_rank"))
        XCTAssertTrue(rawQ2["first_relevant_rank"] is NSNull)
    }

    private func insertItem(
        _ database: Database,
        key: String,
        title: String,
        year: Int?,
        cite: String?,
        abstract: String
    ) throws {
        try database.execute(
            sql: """
            INSERT INTO items (
                zotero_key, item_type, title, creators_json, year, abstract, cite_key,
                folder_rel_path, raw_zotero_json, created_at, updated_at
            ) VALUES (?, 'conferencePaper', ?, '[]', ?, ?, ?, ?, '{}', 1, 1)
            """,
            arguments: [key, title, year, abstract, cite, "library/\(key)"]
        )
    }

    private func insertAttachment(_ database: Database, key: String, item: String) throws {
        try database.execute(
            sql: """
            INSERT INTO attachments (
                zotero_key, parent_item_key, filename, content_type, rel_path, sha256, local_state, updated_at
            ) VALUES (?, ?, 'paper.pdf', 'application/pdf', ?, 'stored', 'present', 1)
            """,
            arguments: [key, item, "library/\(item)/paper.pdf"]
        )
    }

    private func insertChunk(
        _ database: Database,
        item: String,
        attachment: String,
        page: Int,
        index: Int,
        text: String,
        vector: [Float]
    ) throws {
        let blob = VectorMath.float32Data(VectorMath.l2Normalize(vector))
        try database.execute(
            sql: """
            INSERT INTO chunks (
                chunk_id, item_key, attachment_key, attachment_sha256,
                page_num, chunk_index, text_content, embedding
            ) VALUES (?, ?, ?, 'stored', ?, ?, ?, ?)
            """,
            arguments: [
                ChunkIdentifier.make(attachmentKey: attachment, pageNumber: page, chunkIndex: index),
                item,
                attachment,
                page,
                index,
                text,
                blob,
            ]
        )
    }
}

private final class CountingMockEmbedder: TextEmbedder, @unchecked Sendable {
    private let mapping: [String: [Float]]
    private let lock = NSLock()
    private var calls = 0

    init(mapping: [String: [Float]]) {
        self.mapping = mapping
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        lock.lock()
        calls += 1
        lock.unlock()
        return mapping[text] ?? [0, 0, 0, 1]
    }
}
