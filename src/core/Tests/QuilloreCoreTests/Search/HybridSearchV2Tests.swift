import Foundation
import GRDB
import Testing
@testable import QuilloreCore

@Suite("Hybrid Search v2 & VectorMatrix")
struct HybridSearchV2Tests {

    // MARK: - VectorMatrix Tests

    @Test func vectorMatrixMatchesNaiveDotProductAndMatryoshkaPrefix() throws {
        let dim = 1024
        let rowCount = 32
        var chunkIDs: [String] = []
        var itemKeys: [String] = []
        var rows: [[Float]] = []
        var flat: [Float] = []
        flat.reserveCapacity(rowCount * dim)

        for r in 0..<rowCount {
            chunkIDs.append(String(format: "c%03d", r))
            itemKeys.append(r % 2 == 0 ? "EVEN" : "ODD")
            var vec = [Float](repeating: 0, count: dim)
            for d in 0..<dim {
                vec[d] = sin(Float(r * 13 + d * 7) * 0.01)
            }
            let normalized = VectorMath.l2Normalize(vec)
            rows.append(normalized)
            flat.append(contentsOf: normalized)
        }

        var query = [Float](repeating: 0, count: dim)
        for d in 0..<dim {
            query[d] = cos(Float(d * 11) * 0.013)
        }
        query = VectorMath.l2Normalize(query)

        let matrix = try VectorMatrix(chunkIDs: chunkIDs, itemKeys: itemKeys, dimension: dim, storage: flat)
        let top = try matrix.topChunks(query: query, limit: 10)
        #expect(top.count == 10)

        let expectedFull = rows.enumerated().map { idx, row in
            ScoredChunkID(
                chunkID: chunkIDs[idx],
                itemKey: itemKeys[idx],
                score: zip(row, query).reduce(0) { $0 + $1.0 * $1.1 }
            )
        }.sorted { lhs, rhs in
            lhs.score != rhs.score ? lhs.score > rhs.score : lhs.chunkID < rhs.chunkID
        }

        for i in 0..<10 {
            #expect(top[i].chunkID == expectedFull[i].chunkID)
            #expect(abs(top[i].score - expectedFull[i].score) < 1e-4)
        }

        // Allowed item keys masking
        let masked = try matrix.topChunks(query: query, allowedItemKeys: ["ODD"], limit: 5)
        #expect(masked.count == 5)
        #expect(masked.allSatisfy { $0.itemKey == "ODD" })
        let expectedOdd = expectedFull.filter { $0.itemKey == "ODD" }
        for i in 0..<5 {
            #expect(masked[i].chunkID == expectedOdd[i].chunkID)
            #expect(abs(masked[i].score - expectedOdd[i].score) < 1e-4)
        }

        // Empty allowedItemKeys returns empty
        let emptyMasked = try matrix.topChunks(query: query, allowedItemKeys: [], limit: 5)
        #expect(emptyMasked.isEmpty)

        // Active dimension (Matryoshka 256-dim prefix)
        let prefix = try matrix.topChunks(query: query, limit: 8, activeDimension: 256)
        #expect(prefix.count == 8)
        let expectedPrefix = rows.enumerated().map { idx, row in
            ScoredChunkID(
                chunkID: chunkIDs[idx],
                itemKey: itemKeys[idx],
                score: zip(row.prefix(256), query.prefix(256)).reduce(0) { $0 + $1.0 * $1.1 }
            )
        }.sorted { lhs, rhs in
            lhs.score != rhs.score ? lhs.score > rhs.score : lhs.chunkID < rhs.chunkID
        }
        for i in 0..<8 {
            #expect(prefix[i].chunkID == expectedPrefix[i].chunkID)
            #expect(abs(prefix[i].score - expectedPrefix[i].score) < 1e-4)
        }
    }

    @Test func vectorMatrixDimensionValidationAndSQLiteLoad() throws {
        let fixture = try makeVault(withFTSChunks: true)
        defer { fixture.cleanup() }

        let v1 = VectorMath.l2Normalize([1, 0, 0, 0])
        let v2 = VectorMath.l2Normalize([0, 1, 0, 0])
        try fixture.store.database.write { db in
            try insertItem(db, key: "P1", title: "Paper 1")
            try insertItem(db, key: "P2", title: "Paper 2")
            try insertAttachment(db, key: "A1", item: "P1")
            try insertAttachment(db, key: "A2", item: "P2")
            try insertChunk(db, id: "c1", item: "P1", attachment: "A1", page: 1, index: 0, text: "alpha", vector: v1, insertFTS: true)
            try insertChunk(db, id: "c2", item: "P2", attachment: "A2", page: 1, index: 0, text: "beta", vector: v2, insertFTS: true)
        }

        let matrix = try fixture.store.database.read { db in
            try VectorMatrix.load(from: db, dimension: 4)
        }
        #expect(matrix.rowCount == 2)
        #expect(matrix.dimension == 4)

        // Wrong query dimension throws dimensionMismatch
        #expect(throws: SearchError.dimensionMismatch(expected: 4, actual: 3)) {
            _ = try matrix.topChunks(query: [1, 0, 0], limit: 5)
        }

        // Invalid activeDimension throws dimensionMismatch
        #expect(throws: SearchError.dimensionMismatch(expected: 4, actual: 5)) {
            _ = try matrix.topChunks(query: v1, limit: 5, activeDimension: 5)
        }

        // Loading with wrong expected dimension throws dimensionMismatch
        #expect(throws: SearchError.dimensionMismatch(expected: 8, actual: 4)) {
            _ = try fixture.store.database.read { db in
                try VectorMatrix.load(from: db, dimension: 8)
            }
        }
    }

    // MARK: - 3-Way RRF & Paper-Level Deduplication

    @Test func paperLevelDeduplicationPreventsLongPaperBiasInThreeWayRRF() throws {
        let fixture = try makeVault(withFTSChunks: true)
        defer { fixture.cleanup() }

        let queryVec = VectorMath.l2Normalize([1, 0, 0, 0])
        // Paper LONG has 50 chunks, all with slightly higher dense cosine (0.90) than SHORT (0.85),
        // but Paper SHORT matches both body BM25 and meta BM25.
        let longVec = VectorMath.l2Normalize([0.90, 0.43589, 0, 0])
        let shortVec = VectorMath.l2Normalize([0.85, 0.52678, 0, 0])

        try fixture.store.database.write { db in
            try insertItem(db, key: "LONG", title: "Long Unrelated Survey", abstract: "broad overview")
            try insertItem(db, key: "SHORT", title: "Entropy Minimization at Test Time", abstract: "test-time entropy adaptation")
            try insertAttachment(db, key: "ALONG", item: "LONG")
            try insertAttachment(db, key: "ASHORT", item: "SHORT")

            for idx in 0..<50 {
                try insertChunk(
                    db,
                    id: String(format: "long-%02d", idx),
                    item: "LONG",
                    attachment: "ALONG",
                    page: idx / 5 + 1,
                    index: idx % 5,
                    text: "generic survey content paragraph \(idx)",
                    vector: longVec,
                    insertFTS: true
                )
            }
            try insertChunk(
                db,
                id: "short-00",
                item: "SHORT",
                attachment: "ASHORT",
                page: 3,
                index: 0,
                text: "entropy minimization improves test-time adaptation",
                vector: shortVec,
                insertFTS: true
            )
            try insertFTSItem(db, itemKey: "LONG", title: "Long Unrelated Survey", abstract: "broad overview")
            try insertFTSItem(db, itemKey: "SHORT", title: "Entropy Minimization at Test Time", abstract: "test-time entropy adaptation")
        }

        let response = try VaultSearch(store: fixture.store).search(
            query: "entropy minimization",
            embedder: MockEmbedder(vector: queryVec),
            mode: .hybrid,
            top: 5,
            collection: nil,
            tag: nil,
            year: nil
        )

        #expect(response.results.map(\.itemKey) == ["SHORT", "LONG"])
        let shortHit = response.results[0]
        let longHit = response.results[1]

        // SHORT: dense rank 2 + body rank 1 + meta rank 1
        let cfg = RRFConfig()
        let expectedShortScore = (cfg.denseWeight / (cfg.k + 2.0))
            + (cfg.bodyBM25Weight / (cfg.k + 1.0))
            + (cfg.metaBM25Weight / (cfg.k + 1.0))
        // LONG: dense rank 1 only — NOT 50x!
        let expectedLongScore = cfg.denseWeight / (cfg.k + 1.0)

        #expect(abs(shortHit.score - round4(expectedShortScore)) < 1e-4)
        #expect(abs(longHit.score - round4(expectedLongScore)) < 1e-4)
        #expect(shortHit.denseScore > 0.84)
        #expect(shortHit.lexicalScore > 0.02)
        #expect(longHit.lexicalScore == 0)
        #expect(longHit.passages.count == 3)
        #expect(shortHit.passages.count == 1)
        #expect(shortHit.pageNum == 3)
    }

    // MARK: - Lexical Mode & Body BM25

    @Test func lexicalModeCombinesBodyBM25AndMetaBM25() throws {
        let fixture = try makeVault(withFTSChunks: true)
        defer { fixture.cleanup() }

        let dummyVec = VectorMath.l2Normalize([1, 0, 0, 0])
        try fixture.store.database.write { db in
            // BODYONLY matches only in fts_chunks (page 14 body detail, not in title/abstract)
            try insertItem(db, key: "BODYONLY", title: "Generic Neural Paper", abstract: "standard benchmark")
            try insertAttachment(db, key: "ABODY", item: "BODYONLY")
            try insertChunk(
                db,
                id: "body-p14",
                item: "BODYONLY",
                attachment: "ABODY",
                page: 14,
                index: 2,
                text: "Appendix Table 9 reports spectral hypergraph calibration gain",
                vector: dummyVec,
                insertFTS: true
            )
            try insertFTSItem(db, itemKey: "BODYONLY", title: "Generic Neural Paper", abstract: "standard benchmark")

            // METAONLY matches only in fts_items (no chunks)
            try insertItem(db, key: "METAONLY", title: "Spectral Hypergraph Calibration", abstract: "metadata summary")
            try insertFTSItem(db, itemKey: "METAONLY", title: "Spectral Hypergraph Calibration", abstract: "metadata summary")
        }

        let response = try VaultSearch(store: fixture.store).search(
            query: "spectral hypergraph calibration",
            embedder: FailingEmbedder(),
            mode: .lexical,
            top: 5,
            collection: nil,
            tag: nil,
            year: nil
        )

        // Body BM25 weight (1.0/61) > Meta BM25 weight (0.7/61)
        #expect(response.results.map(\.itemKey) == ["BODYONLY", "METAONLY"])
        #expect(response.results[0].pageNum == 14)
        #expect(response.results[0].denseScore == 0)
        #expect(response.results[0].lexicalScore == response.results[0].score)
        #expect(response.results[0].passages.count == 1)
        #expect(response.results[0].passages[0].pageNum == 14)

        #expect(response.results[1].pageNum == nil)
        #expect(response.results[1].passages.isEmpty)
        #expect(response.results[1].text.contains("metadata summary"))
    }

    // MARK: - Chinese Query Support

    @Test func chineseQueriesProducePositiveLexicalScoreAndRankAccurately() throws {
        let fixture = try makeVault(withFTSChunks: true)
        defer { fixture.cleanup() }

        let vMatch = VectorMath.l2Normalize([0.8, 0.6, 0, 0])
        let vOther = VectorMath.l2Normalize([0.8, 0.6, 0, 0])

        try fixture.store.database.write { db in
            try insertItem(db, key: "ZH1", title: "无监督域适应与测试时熵最小化", abstract: "研究测试阶段的熵最小化方法")
            try insertItem(db, key: "ZH2", title: "图像分类基础数据集综述", abstract: "介绍常见视觉数据集")
            try insertAttachment(db, key: "AZH1", item: "ZH1")
            try insertAttachment(db, key: "AZH2", item: "ZH2")
            try insertChunk(
                db,
                id: "zh1-c1",
                item: "ZH1",
                attachment: "AZH1",
                page: 5,
                index: 0,
                text: "通过测试时熵最小化可以显著提升源域无关域适应的鲁棒性",
                vector: vMatch,
                insertFTS: true
            )
            try insertChunk(
                db,
                id: "zh2-c1",
                item: "ZH2",
                attachment: "AZH2",
                page: 1,
                index: 0,
                text: "本文回顾了经典卷积神经网络架构的发展历程",
                vector: vOther,
                insertFTS: true
            )
            try insertFTSItem(db, itemKey: "ZH1", title: "无监督域适应与测试时熵最小化", abstract: "研究测试阶段的熵最小化方法")
            try insertFTSItem(db, itemKey: "ZH2", title: "图像分类基础数据集综述", abstract: "介绍常见视觉数据集")
        }

        let hybrid = try VaultSearch(store: fixture.store).search(
            query: "测试时熵最小化",
            embedder: MockEmbedder(vector: vMatch),
            mode: .hybrid,
            top: 5,
            collection: nil,
            tag: nil,
            year: nil
        )
        #expect(hybrid.results.first?.itemKey == "ZH1")
        #expect((hybrid.results.first?.lexicalScore ?? 0) > 0)

        let lexical = try VaultSearch(store: fixture.store).search(
            query: "熵最小化",
            embedder: FailingEmbedder(),
            mode: .lexical,
            top: 5,
            collection: nil,
            tag: nil,
            year: nil
        )
        #expect(lexical.results.map(\.itemKey) == ["ZH1"])
        #expect(lexical.results[0].lexicalScore > 0)
        #expect(lexical.results[0].pageNum == 5)
    }

    // MARK: - Special Character FTS5 Safety

    @Test func specialCharacterQueriesNeverCrashOrSilentlyReturnEmpty() throws {
        let fixture = try makeVault(withFTSChunks: true)
        defer { fixture.cleanup() }

        let v = VectorMath.l2Normalize([1, 0, 0, 0])
        try fixture.store.database.write { db in
            try insertItem(db, key: "SPEC", title: "C++ foo-bar \"quotes\" NOT AND operators", abstract: "Covers C++ templates, foo-bar pipelines, quotes handling, NOT and AND logic.")
            try insertAttachment(db, key: "ASPEC", item: "SPEC")
            try insertChunk(
                db,
                id: "spec-c1",
                item: "SPEC",
                attachment: "ASPEC",
                page: 2,
                index: 0,
                text: "We benchmark C++ kernels with foo-bar configs, literal quotes, NOT gates, and AND gates.",
                vector: v,
                insertFTS: true
            )
            try insertFTSItem(
                db,
                itemKey: "SPEC",
                title: "C++ foo-bar \"quotes\" NOT AND operators",
                abstract: "Covers C++ templates, foo-bar pipelines, quotes handling, NOT and AND logic."
            )
        }

        let trickyQueries = [
            "C++",
            "foo-bar",
            "\"quotes\"",
            "NOT",
            "AND",
            "foo-bar NOT \"quotes\"",
            "C++ AND foo-bar*",
            "^title:quotes (NOT)",
            "NEAR(foo, bar)",
            "foo-bar's \"AND\" OR NOT",
        ]

        for query in trickyQueries {
            let result = try VaultSearch(store: fixture.store).search(
                query: query,
                embedder: FailingEmbedder(),
                mode: .lexical,
                top: 5,
                collection: nil,
                tag: nil,
                year: nil
            )
            #expect(result.results.map(\.itemKey) == ["SPEC"], "Query failed or returned empty: \(query)")
            #expect(result.results[0].lexicalScore > 0, "Expected positive lexical score for: \(query)")
        }
    }

    // MARK: - Multi-Passage Output, JSON Contract & Semantic Mode

    @Test func multiPassageOutputAndLegacyJSONCompatibility() throws {
        let fixture = try makeVault(withFTSChunks: true)
        defer { fixture.cleanup() }

        let q = VectorMath.l2Normalize([1, 0, 0, 0])
        try fixture.store.database.write { db in
            try insertItem(db, key: "MULTI", title: "Multi Passage Paper", year: 2025, cite: "Multi2025", abstract: "abstract")
            try insertAttachment(db, key: "AMULTI", item: "MULTI")
            // 5 chunks with distinct dense cosines
            let scores: [(Int, Float, String)] = [
                (1, 0.50, "page one intro"),
                (4, 0.95, "page four strongest evidence"),
                (7, 0.85, "page seven second evidence"),
                (11, 0.75, "page eleven third evidence"),
                (15, 0.60, "page fifteen fourth evidence"),
            ]
            for (idx, entry) in scores.enumerated() {
                let y = sqrt(max(0, 1 - entry.1 * entry.1))
                try insertChunk(
                    db,
                    id: "m-\(idx)",
                    item: "MULTI",
                    attachment: "AMULTI",
                    page: entry.0,
                    index: 0,
                    text: entry.2,
                    vector: [entry.1, y, 0, 0],
                    insertFTS: true
                )
            }
        }

        // Semantic mode: score == denseScore, lexicalScore == 0, top 3 passages in descending order
        let semantic = try VaultSearch(store: fixture.store).search(
            query: "evidence",
            embedder: MockEmbedder(vector: [5, 0, 0, 0]), // intentionally unnormalized to test safe normalization
            mode: .semantic,
            top: 5,
            collection: nil,
            tag: nil,
            year: nil
        )
        #expect(semantic.results.count == 1)
        let hit = semantic.results[0]
        #expect(hit.score == hit.denseScore)
        #expect(hit.lexicalScore == 0)
        #expect(abs(hit.score - 0.95) < 1e-4)
        #expect(hit.passages.count == 3)
        #expect(hit.passages.map(\.pageNum) == [4, 7, 11])
        #expect(hit.pageNum == 4)
        #expect(hit.text == "page four strongest evidence")

        // Verify JSON keeps all legacy keys plus `passages`
        let jsonObject = hit.jsonObject()
        let requiredKeys = [
            "item_key", "cite_key", "title", "year", "score", "dense_score",
            "lexical_score", "folder_path", "page_num", "text", "passages",
        ]
        for key in requiredKeys {
            #expect(jsonObject[key] != nil, "Missing JSON key: \(key)")
        }
        let passagesJSON = try #require(jsonObject["passages"] as? [[String: Any]])
        #expect(passagesJSON.count == 3)
        #expect(passagesJSON[0]["page_num"] as? Int == 4)
        #expect(passagesJSON[0]["text"] as? String == "page four strongest evidence")

        // Verify unit-norm query matches unnormalized query identically
        let semanticUnit = try VaultSearch(store: fixture.store).search(
            query: "evidence",
            embedder: MockEmbedder(vector: q),
            mode: .semantic,
            top: 5,
            collection: nil,
            tag: nil,
            year: nil
        )
        #expect(semanticUnit.results == semantic.results)
    }

    // MARK: - Metadata-Only Items & Legacy Vault Fallback

    @Test func metadataOnlyItemSurfacesInHybridAndLegacyVaultWithoutFTSChunksWorks() throws {
        let fixture = try makeVault(withFTSChunks: false) // simulates legacy vault without fts_chunks
        defer { fixture.cleanup() }

        let v = VectorMath.l2Normalize([0, 1, 0, 0])
        try fixture.store.database.write { db in
            try insertItem(db, key: "CHUNKED", title: "Chunked Paper", abstract: "other topic")
            try insertAttachment(db, key: "ACH", item: "CHUNKED")
            try insertChunk(db, id: "ch-1", item: "CHUNKED", attachment: "ACH", page: 1, index: 0, text: "unrelated body", vector: v, insertFTS: false)

            try insertItem(db, key: "METAONLY", title: "Rare Metadata Discovery", abstract: "uniqueabstractkeyword is described here")
            try insertFTSItem(db, itemKey: "METAONLY", title: "Rare Metadata Discovery", abstract: "uniqueabstractkeyword is described here")
        }

        let hybrid = try VaultSearch(store: fixture.store).search(
            query: "uniqueabstractkeyword",
            embedder: MockEmbedder(vector: VectorMath.l2Normalize([1, 0, 0, 0])),
            mode: .hybrid,
            top: 5,
            collection: nil,
            tag: nil,
            year: nil
        )

        #expect(hybrid.results.contains { $0.itemKey == "METAONLY" })
        let metaHit = try #require(hybrid.results.first { $0.itemKey == "METAONLY" })
        #expect(metaHit.pageNum == nil)
        #expect(metaHit.passages.isEmpty)
        #expect(metaHit.text.contains("uniqueabstractkeyword"))
        #expect(metaHit.denseScore == 0)
        #expect(metaHit.lexicalScore > 0)
    }

    @Test func filteredThreeWaySearchAppliesCollectionTagAndYearToBodyBM25AndMatrix() throws {
        let fixture = try makeVault(withFTSChunks: true)
        defer { fixture.cleanup() }

        let v = VectorMath.l2Normalize([1, 0, 0, 0])
        try fixture.store.database.write { db in
            try insertItem(db, key: "P2020", title: "Alpha 2020", year: 2020, abstract: "calibrated attention")
            try insertItem(db, key: "P2025", title: "Beta 2025", year: 2025, abstract: "calibrated attention")
            try insertAttachment(db, key: "A2020", item: "P2020")
            try insertAttachment(db, key: "A2025", item: "P2025")
            try insertChunk(db, id: "c-2020", item: "P2020", attachment: "A2020", page: 1, index: 0, text: "calibrated attention mechanism", vector: v, insertFTS: true)
            try insertChunk(db, id: "c-2025", item: "P2025", attachment: "A2025", page: 2, index: 0, text: "calibrated attention mechanism", vector: v, insertFTS: true)
            try insertFTSItem(db, itemKey: "P2020", title: "Alpha 2020", abstract: "calibrated attention")
            try insertFTSItem(db, itemKey: "P2025", title: "Beta 2025", abstract: "calibrated attention")
            try db.execute(sql: "INSERT INTO collections (zotero_key, name, updated_at) VALUES ('COL1', 'Recent', 1)")
            try db.execute(sql: "INSERT INTO collection_items (collection_key, item_key) VALUES ('COL1', 'P2025')")
            try db.execute(sql: "INSERT INTO tags (name) VALUES ('focus')")
            try db.execute(sql: "INSERT INTO item_tags (item_key, tag_name) VALUES ('P2025', 'focus')")
        }

        let preloaded = try fixture.store.database.read { db in
            try VectorMatrix.load(from: db, dimension: 4)
        }
        let filtered = try VaultSearch(store: fixture.store).search(
            query: "calibrated attention",
            embedder: MockEmbedder(vector: v),
            mode: .hybrid,
            top: 5,
            collection: "Recent",
            tag: "FOCUS",
            year: YearRange(range: 2024...2026),
            matrix: preloaded
        )
        #expect(filtered.results.map(\.itemKey) == ["P2025"])
        #expect(filtered.results[0].pageNum == 2)
        #expect(filtered.results[0].lexicalScore > 0)
        #expect(filtered.results[0].denseScore > 0.99)
    }

    @Test func topPapersAndPerPaperAggregationPreventDenseAndBM25Starvation() throws {
        let fixture = try makeVault(withFTSChunks: true)
        defer { fixture.cleanup() }

        let queryVec = VectorMath.l2Normalize([1, 0, 0, 0])
        let dom1 = VectorMath.l2Normalize([0.95, 0.3122, 0, 0])
        let dom2 = VectorMath.l2Normalize([0.90, 0.4359, 0, 0])
        let dom3 = VectorMath.l2Normalize([0.85, 0.5268, 0, 0])
        let fourth = VectorMath.l2Normalize([0.70, 0.7141, 0, 0])

        try fixture.store.database.write { db in
            for (idx, item) in [("D1", dom1), ("D2", dom2), ("D3", dom3)] {
                try insertItem(db, key: idx, title: "Dominant Paper \(idx)", abstract: "null space projection")
                try insertAttachment(db, key: "A\(idx)", item: idx)
                for c in 0..<100 {
                    try insertChunk(
                        db,
                        id: "\(idx)-c\(String(format: "%03d", c))",
                        item: idx,
                        attachment: "A\(idx)",
                        page: c / 10 + 1,
                        index: c % 10,
                        text: "null space projection editing chunk \(c)",
                        vector: item,
                        insertFTS: true
                    )
                }
                try insertFTSItem(db, itemKey: idx, title: "Dominant Paper \(idx)", abstract: "null space projection")
            }

            try insertItem(db, key: "FOURTH", title: "Fourth Related Paper", abstract: "model editing")
            try insertAttachment(db, key: "AFOURTH", item: "FOURTH")
            try insertChunk(
                db,
                id: "fourth-c000",
                item: "FOURTH",
                attachment: "AFOURTH",
                page: 1,
                index: 0,
                text: "null space projection editing baseline",
                vector: fourth,
                insertFTS: true
            )
            try insertFTSItem(db, itemKey: "FOURTH", title: "Fourth Related Paper", abstract: "model editing")
        }

        // Verify VectorMatrix.topPapers directly (with activeDimension & masking)
        let matrix = try fixture.store.database.read { db in
            try VectorMatrix.load(from: db, dimension: 4)
        }
        let topPapers = try matrix.topPapers(query: queryVec, paperLimit: 10, maxPassagesPerPaper: 2)
        #expect(topPapers.map(\.itemKey) == ["D1", "D2", "D3", "FOURTH"])
        #expect(topPapers[0].passages.count == 2)
        #expect(topPapers[3].passages.count == 1)
        #expect(abs(topPapers[3].bestScore - 0.70) < 1e-4)

        let masked = try matrix.topPapers(query: queryVec, allowedItemKeys: ["D2", "FOURTH"], paperLimit: 5, maxPassagesPerPaper: 3, activeDimension: 2)
        #expect(masked.map(\.itemKey) == ["D2", "FOURTH"])

        // Even with denseCandidateLimit = 200 and bodyCandidateLimit = 200 (< 300 dominant chunks),
        // FOURTH must retain its true denseScore and lexicalScore instead of dropping to dense_score = 0.
        let cfg = RRFConfig(denseCandidateLimit: 200, bodyCandidateLimit: 200, maxPassagesPerPaper: 3)
        let response = try VaultSearch(store: fixture.store).search(
            query: "null space projection editing",
            embedder: MockEmbedder(vector: queryVec),
            mode: .hybrid,
            top: 5,
            collection: nil,
            tag: nil,
            year: nil,
            matrix: matrix,
            config: cfg
        )

        #expect(response.results.map(\.itemKey) == ["D1", "D2", "D3", "FOURTH"])
        let fourthHit = try #require(response.results.first { $0.itemKey == "FOURTH" })
        #expect(fourthHit.denseScore > 0.69)
        #expect(fourthHit.lexicalScore > 0)
        #expect(fourthHit.passages.count == 1)
    }

    @Test func passageQualityDemotesBoilerplateAndLexicalFindsCiteKey() throws {
        let fixture = try makeVault(withFTSChunks: true)
        defer { fixture.cleanup() }

        let q = VectorMath.l2Normalize([1, 0, 0, 0])
        let highVec = VectorMath.l2Normalize([0.92, 0.3919, 0, 0])
        let bodyVec = VectorMath.l2Normalize([0.85, 0.5268, 0, 0])

        try fixture.store.database.write { db in
            try insertItem(
                db,
                key: "F64NM8TZ",
                title: "Test-Time Adaptation for Tool Agents",
                year: 2025,
                cite: "Chen2025Test",
                abstract: "Syntactic alignment and dynamics grounding."
            )
            try insertAttachment(db, key: "AF64", item: "F64NM8TZ")

            // Slightly higher dense cosine boilerplate chunks (author emails, bibliography, numeric table, NUL garbage)
            try insertChunk(
                db,
                id: "c-email",
                item: "F64NM8TZ",
                attachment: "AF64",
                page: 1,
                index: 0,
                text: "Author One1*, Author Two2† first@university.edu; second@lab.org South University1 ABSTRACT ...",
                vector: highVec,
                insertFTS: true
            )
            try insertChunk(
                db,
                id: "c-spaced",
                item: "F64NM8TZ",
                attachment: "AF64",
                page: 21,
                index: 0,
                text: "w e r e n o t p r e v i o u s l y a c c e s s i b l e",
                vector: highVec,
                insertFTS: true
            )
            try insertChunk(
                db,
                id: "c-bib",
                item: "F64NM8TZ",
                attachment: "AF64",
                page: 11,
                index: 0,
                text: "Ross Taylor, Ruan Silva, Rui Hou, Saghar Hosseini, Sahana Chennabasappa, Sanjay Singh, Sean Bell, Sergey Edunov. 2024. https://arxiv.org/abs/2401.00001",
                vector: highVec,
                insertFTS: true
            )
            try insertChunk(
                db,
                id: "c-table",
                item: "F64NM8TZ",
                attachment: "AF64",
                page: 6,
                index: 0,
                text: "41.7 30.7 26.7 41.6 41.6 30.8 26.6 38.6 58.0 39.4 42.8 34.3 49.4 34.7 38.3",
                vector: highVec,
                insertFTS: true
            )
            try insertChunk(
                db,
                id: "c-nul",
                item: "F64NM8TZ",
                attachment: "AF64",
                page: 12,
                index: 0,
                text: "\u{0000}2\u{0000}I\u{0000}I\u{0000}F\u{0000}H",
                vector: highVec,
                insertFTS: true
            )
            // Substantive body passages with slightly lower cosine (0.85 vs 0.92)
            try insertChunk(
                db,
                id: "c-body-1",
                item: "F64NM8TZ",
                attachment: "AF64",
                page: 2,
                index: 0,
                text: "We propose test-time adaptation via syntactic alignment and dynamics grounding to improve agent tool use.",
                vector: bodyVec,
                insertFTS: true
            )
            try insertChunk(
                db,
                id: "c-body-2",
                item: "F64NM8TZ",
                attachment: "AF64",
                page: 4,
                index: 1,
                text: "Dynamics grounding proactively constructs a causal world model of tool execution transitions during deployment.",
                vector: bodyVec,
                insertFTS: true
            )
            try insertFTSItem(
                db,
                itemKey: "F64NM8TZ",
                title: "Test-Time Adaptation for Tool Agents",
                abstract: "Syntactic alignment and dynamics grounding."
            )
        }

        let semantic = try VaultSearch(store: fixture.store).search(
            query: "test-time adaptation agent tool use",
            embedder: MockEmbedder(vector: q),
            mode: .semantic,
            top: 5,
            collection: nil,
            tag: nil,
            year: nil
        )
        #expect(semantic.results.count == 1)
        let hit = semantic.results[0]
        #expect(hit.passages.count == 3)
        #expect(hit.passages[0].pageNum == 2 || hit.passages[0].pageNum == 4)
        #expect(hit.passages[1].pageNum == 2 || hit.passages[1].pageNum == 4)
        #expect(!hit.passages[0].text.contains("Ross Taylor"))
        #expect(!hit.passages[0].text.contains("@university.edu"))
        #expect(!hit.passages[0].text.contains("\u{0000}"))

        // Lexical search by cite_key and zotero_key must hit F64NM8TZ!
        for idQuery in ["Chen2025Test", "chen2025test", "F64NM8TZ", "Chen2025"] {
            let lex = try VaultSearch(store: fixture.store).search(
                query: idQuery,
                embedder: FailingEmbedder(),
                mode: .lexical,
                top: 5,
                collection: nil,
                tag: nil,
                year: nil
            )
            #expect(lex.results.map(\.itemKey) == ["F64NM8TZ"], "Failed cite/key lexical lookup for \(idQuery)")
            #expect(lex.results[0].lexicalScore > 0)
        }
    }

    @Test func relevanceThresholdFiltersWeakDenseHitsAndKeepsMetaMatches() throws {
        let fixture = try makeVault(withFTSChunks: true)
        defer { fixture.cleanup() }

        let queryVec = VectorMath.l2Normalize([1, 0, 0, 0])
        let strongVec = VectorMath.l2Normalize([0.85, 0.52678, 0, 0])
        let weakVec = VectorMath.l2Normalize([0.25, 0.96824, 0, 0])

        try fixture.store.database.write { db in
            try insertItem(db, key: "STRONG", title: "Test-Time Entropy Adaptation", cite: "Strong2024", abstract: "adaptation")
            try insertItem(db, key: "WEAK", title: "Unrelated Memory Architecture", cite: "Weak2024", abstract: "unrelated survey")
            try insertItem(db, key: "METAONLY", title: "Test-Time Adaptation Meta Paper", cite: "Meta2024", abstract: "test-time adaptation")
            try insertAttachment(db, key: "AS", item: "STRONG")
            try insertAttachment(db, key: "AW", item: "WEAK")
            try insertAttachment(db, key: "AM", item: "METAONLY")

            try insertChunk(
                db,
                id: "s1",
                item: "STRONG",
                attachment: "AS",
                page: 1,
                index: 0,
                text: "Clean adaptation snippet <latexit sha1_base64=\"abc\">AAAB7XicbVBNS8NAEJ3Ur1q/qh69LBbBU0lE1GPRi8cK9gOa</latexit> for entropy.",
                vector: strongVec,
                insertFTS: true
            )
            try insertChunk(
                db,
                id: "w1",
                item: "WEAK",
                attachment: "AW",
                page: 1,
                index: 0,
                text: "adaptation mentioned once in passing",
                vector: weakVec,
                insertFTS: true
            )
            try insertChunk(
                db,
                id: "m1",
                item: "METAONLY",
                attachment: "AM",
                page: 1,
                index: 0,
                text: "orthogonal body passage",
                vector: weakVec,
                insertFTS: true
            )
            try insertFTSItem(db, itemKey: "STRONG", title: "Test-Time Entropy Adaptation", abstract: "adaptation")
            try insertFTSItem(db, itemKey: "WEAK", title: "Unrelated Memory Architecture", abstract: "unrelated survey")
            try insertFTSItem(db, itemKey: "METAONLY", title: "Test-Time Adaptation Meta Paper", abstract: "test-time adaptation")
        }

        let hybrid = try VaultSearch(store: fixture.store).search(
            query: "test-time adaptation",
            embedder: MockEmbedder(vector: queryVec),
            mode: .hybrid,
            top: 10,
            collection: nil,
            tag: nil,
            year: nil
        )
        let hybridKeys = Set(hybrid.results.map(\.itemKey))
        #expect(hybridKeys.contains("STRONG"))
        #expect(hybridKeys.contains("METAONLY"))
        #expect(!hybridKeys.contains("WEAK"))

        let strongHit = try #require(hybrid.results.first { $0.itemKey == "STRONG" })
        #expect(!strongHit.text.contains("<latexit"))

        let semantic = try VaultSearch(store: fixture.store).search(
            query: "test-time adaptation",
            embedder: MockEmbedder(vector: queryVec),
            mode: .semantic,
            top: 10,
            collection: nil,
            tag: nil,
            year: nil
        )
        #expect(semantic.results.map(\.itemKey) == ["STRONG"])
    }

    // MARK: - Search Concurrency & Offloaded Compute

    @Test func concurrentWriteCompletesBeforeSlowEmbedderReturns() throws {
        for usePreloadedMatrix in [true, false] {
            let fixture = try makeVault(withFTSChunks: true)
            defer { fixture.cleanup() }

            let queryVec = VectorMath.l2Normalize([1, 0, 0, 0])
            try fixture.store.database.write { db in
                try insertItem(db, key: "P1", title: "Entropy Adaptation", abstract: "test-time entropy adaptation")
                try insertAttachment(db, key: "A1", item: "P1")
                try insertChunk(
                    db,
                    id: "c1",
                    item: "P1",
                    attachment: "A1",
                    page: 1,
                    index: 0,
                    text: "entropy minimization improves robustness",
                    vector: queryVec,
                    insertFTS: true
                )
                try insertFTSItem(db, itemKey: "P1", title: "Entropy Adaptation", abstract: "test-time entropy adaptation")
            }

            let preloadedMatrix: VectorMatrix?
            if usePreloadedMatrix {
                preloadedMatrix = try fixture.store.database.read { db in
                    try VectorMatrix.load(from: db, dimension: 4)
                }
            } else {
                preloadedMatrix = nil
            }

            let embedEntered = DispatchSemaphore(value: 0)
            let allowEmbedReturn = DispatchSemaphore(value: 0)
            let searchFinished = DispatchSemaphore(value: 0)
            let embedder = BlockingEmbedder(
                vector: queryVec,
                onEnter: { embedEntered.signal() },
                waitToReturn: { _ = allowEmbedReturn.wait(timeout: .now() + 5) }
            )

            let store = fixture.store
            let searchResultBox = SearchLockedBox<Result<SearchResponse, Error>?>(nil)
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result {
                    try VaultSearch(store: store).search(
                        query: "entropy minimization",
                        embedder: embedder,
                        mode: .hybrid,
                        top: 5,
                        collection: nil,
                        tag: nil,
                        year: nil,
                        matrix: preloadedMatrix
                    )
                }
                searchResultBox.set(result)
                searchFinished.signal()
            }

            #expect(embedEntered.wait(timeout: .now() + 5) == .success)

            // Perform a write while VaultSearch.search is blocked inside embedder.embed.
            // Because embedder.embed runs outside SQLite reads on a DatabasePool-backed store,
            // this write must complete immediately before we release the embedder.
            let generationBefore = store.database.writeGeneration
            try store.database.write { db in
                try db.execute(
                    sql: """
                    INSERT INTO items (
                        zotero_key, item_type, title, year, folder_rel_path, raw_zotero_json, created_at, updated_at
                    ) VALUES ('CONC_WRITE', 'journalArticle', 'Saved While Searching', 2026, 'library/CONC_WRITE', '{}', 2, 2)
                    """
                )
            }
            let writeCompletedBeforeEmbedderReturned = store.database.writeGeneration == generationBefore + 1
            #expect(writeCompletedBeforeEmbedderReturned)
            #expect(!embedder.hasReturned)

            allowEmbedReturn.signal()
            #expect(searchFinished.wait(timeout: .now() + 5) == .success)

            let response = try #require(searchResultBox.get()).get()
            #expect(response.results.map(\.itemKey) == ["P1"])
        }
    }

    @Test func concurrentDeletionBetweenFilterReadAndHydrationIsHandledGracefully() throws {
        let fixture = try makeVault(withFTSChunks: true)
        defer { fixture.cleanup() }

        let queryVec = VectorMath.l2Normalize([1, 0, 0, 0])
        try fixture.store.database.write { db in
            try insertItem(db, key: "KEEP", title: "Surviving Paper", abstract: "fallback metadata summary")
            try insertItem(db, key: "DROP", title: "Deleted Paper", abstract: "about to be deleted")
            try insertAttachment(db, key: "AKEEP", item: "KEEP")
            try insertAttachment(db, key: "ADROP", item: "DROP")
            try insertChunk(
                db,
                id: "keep-c1",
                item: "KEEP",
                attachment: "AKEEP",
                page: 2,
                index: 0,
                text: "entropy adaptation surviving chunk",
                vector: queryVec,
                insertFTS: true
            )
            try insertChunk(
                db,
                id: "drop-c1",
                item: "DROP",
                attachment: "ADROP",
                page: 1,
                index: 0,
                text: "entropy adaptation deleted chunk",
                vector: queryVec,
                insertFTS: true
            )
            try insertFTSItem(db, itemKey: "KEEP", title: "Surviving Paper", abstract: "fallback metadata summary")
            try insertFTSItem(db, itemKey: "DROP", title: "Deleted Paper", abstract: "about to be deleted")
        }

        let matrix = try fixture.store.database.read { db in
            try VectorMatrix.load(from: db, dimension: 4)
        }

        let embedEntered = DispatchSemaphore(value: 0)
        let allowEmbedReturn = DispatchSemaphore(value: 0)
        let searchFinished = DispatchSemaphore(value: 0)
        let embedder = BlockingEmbedder(
            vector: queryVec,
            onEnter: { embedEntered.signal() },
            waitToReturn: { _ = allowEmbedReturn.wait(timeout: .now() + 5) }
        )

        let store = fixture.store
        let searchResultBox = SearchLockedBox<Result<SearchResponse, Error>?>(nil)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try VaultSearch(store: store).search(
                    query: "entropy adaptation",
                    embedder: embedder,
                    mode: .hybrid,
                    top: 10,
                    collection: nil,
                    tag: nil,
                    year: nil,
                    matrix: matrix
                )
            }
            searchResultBox.set(result)
            searchFinished.signal()
        }

        #expect(embedEntered.wait(timeout: .now() + 5) == .success)

        // Delete DROP completely and delete KEEP's chunks while search is between filter read and hydration.
        try store.database.write { db in
            try db.execute(sql: "DELETE FROM items WHERE zotero_key = 'DROP'")
            try db.execute(sql: "DELETE FROM chunks WHERE item_key = 'KEEP'")
        }

        allowEmbedReturn.signal()
        #expect(searchFinished.wait(timeout: .now() + 5) == .success)

        let response = try #require(searchResultBox.get()).get()
        #expect(response.results.map(\.itemKey) == ["KEEP"])
        let keepHit = try #require(response.results.first)
        #expect(keepHit.passages.isEmpty)
        #expect(keepHit.text == "fallback metadata summary")
    }

    @Test func beforeAndAfterConcurrentSearchWriteWaitBenchmark() throws {
        let fixture = try makeVault(withFTSChunks: true)
        defer { fixture.cleanup() }

        let paperCount = 40
        let chunksPerPaper = 50 // 2,000 chunks total at 1024-dim
        let dim = EmbeddingContract.vectorDimension
        var queryVec = [Float](repeating: 0, count: dim)
        queryVec[0] = 1.0

        try fixture.store.database.write { db in
            for p in 0..<paperCount {
                let itemKey = String(format: "BENCH%03d", p)
                let attKey = String(format: "BATT%03d", p)
                let title = p == 0
                    ? "Test-Time Entropy Minimization Benchmark Paper"
                    : "Benchmark Paper \(p)"
                try insertItem(db, key: itemKey, title: title, abstract: "abstract for paper \(p)")
                try insertAttachment(db, key: attKey, item: itemKey)
                try insertFTSItem(db, itemKey: itemKey, title: title, abstract: "abstract for paper \(p)")

                for c in 0..<chunksPerPaper {
                    var vec = [Float](repeating: 0, count: dim)
                    let primary = max(0.05, 1.0 - Float(p) * 0.02 - Float(c) * 0.001)
                    vec[0] = primary
                    vec[(p + c + 1) % dim] = 0.25
                    let normalized = VectorMath.l2Normalize(vec)
                    let text = p == 0 && c == 0
                        ? "entropy minimization improves test-time adaptation accuracy"
                        : "benchmark passage \(c) for paper \(p) with generic experimental details"
                    try insertChunk(
                        db,
                        id: String(format: "b-%03d-%02d", p, c),
                        item: itemKey,
                        attachment: attKey,
                        page: c / 5 + 1,
                        index: c % 5,
                        text: text,
                        vector: normalized,
                        insertFTS: true
                    )
                }
            }
        }

        let matrix = try fixture.store.database.read { db in
            try VectorMatrix.load(from: db, dimension: dim)
        }
        #expect(matrix.rowCount == paperCount * chunksPerPaper)

        let simulatedEmbedDelay: TimeInterval = 0.08 // 80ms CoreML inference latency
        let clock = ContinuousClock()

        // --- Before (baseline): single DatabaseQueue holding read across embedder.embed + VectorMatrix.topPapers ---
        var legacyConfig = Configuration()
        legacyConfig.foreignKeysEnabled = true
        legacyConfig.busyMode = .timeout(5)
        let legacyQueue = try DatabaseQueue(path: fixture.store.database.path.storagePath, configuration: legacyConfig)

        let beforeEmbedEntered = DispatchSemaphore(value: 0)
        let beforeSearchDone = DispatchSemaphore(value: 0)
        let beforeEmbedder = DelayedEmbedder(
            vector: queryVec,
            delaySeconds: simulatedEmbedDelay,
            onEnter: { beforeEmbedEntered.signal() }
        )

        let beforeSearchError = SearchLockedBox<Error?>(nil)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                _ = try legacyQueue.read { _ in
                    let qVec = try beforeEmbedder.embed(text: "entropy minimization", purpose: .query)
                    return try matrix.topPapers(query: qVec, paperLimit: 200, maxPassagesPerPaper: 12)
                }
            } catch {
                beforeSearchError.set(error)
            }
            beforeSearchDone.signal()
        }

        #expect(beforeEmbedEntered.wait(timeout: .now() + 5) == .success)
        let beforeWriteStart = clock.now
        try legacyQueue.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO sync_state (key, value, updated_at) VALUES ('bench_before', '1', 1)"
            )
        }
        let beforeWriteWait = clock.now - beforeWriteStart
        #expect(beforeSearchDone.wait(timeout: .now() + 5) == .success)
        #expect(beforeSearchError.get() == nil)
        try legacyQueue.close()

        // --- After (refactored): DatabasePool + compute offloaded outside SQLite read closures ---
        let afterEmbedEntered = DispatchSemaphore(value: 0)
        let afterSearchDone = DispatchSemaphore(value: 0)
        let afterEmbedder = DelayedEmbedder(
            vector: queryVec,
            delaySeconds: simulatedEmbedDelay,
            onEnter: { afterEmbedEntered.signal() }
        )

        let store = fixture.store
        let afterResponseBox = SearchLockedBox<Result<SearchResponse, Error>?>(nil)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try VaultSearch(store: store).search(
                    query: "entropy minimization",
                    embedder: afterEmbedder,
                    mode: .hybrid,
                    top: 8,
                    collection: nil,
                    tag: nil,
                    year: nil,
                    matrix: matrix
                )
            }
            afterResponseBox.set(result)
            afterSearchDone.signal()
        }

        #expect(afterEmbedEntered.wait(timeout: .now() + 5) == .success)
        let afterWriteStart = clock.now
        try store.database.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO sync_state (key, value, updated_at) VALUES ('bench_after', '1', 2)"
            )
        }
        let afterWriteWait = clock.now - afterWriteStart
        #expect(afterSearchDone.wait(timeout: .now() + 5) == .success)

        let afterResponse = try #require(afterResponseBox.get()).get()
        let referenceResponse = try VaultSearch(store: store).search(
            query: "entropy minimization",
            embedder: MockEmbedder(vector: queryVec),
            mode: .hybrid,
            top: 8,
            collection: nil,
            tag: nil,
            year: nil,
            matrix: matrix
        )
        #expect(afterResponse.results == referenceResponse.results)
        #expect(afterResponse.results.first?.itemKey == "BENCH000")

        let beforeMs = durationMilliseconds(beforeWriteWait)
        let afterMs = durationMilliseconds(afterWriteWait)
        let speedup = afterMs > 0 ? beforeMs / afterMs : beforeMs
        print(
            String(
                format: "[SearchConcurrencyBenchmark] chunks=%d before_write_wait_ms=%.2f after_write_wait_ms=%.2f speedup=%.1fx",
                matrix.rowCount,
                beforeMs,
                afterMs,
                speedup
            )
        )
        #expect(beforeMs >= 50.0, "Expected baseline DatabaseQueue write to stall behind embedder+scan, got \(beforeMs)ms")
        #expect(afterMs < beforeMs * 0.5, "Expected DatabasePool + offloaded compute write wait (\(afterMs)ms) to be much lower than baseline (\(beforeMs)ms)")
    }

    // MARK: - SQLite Collection Filtering & Lazy Abstract Fallback

    @Test func collectionSubtreeFilteringUsesSQLiteInClausesAndSkipsEmptySubtree() throws {
        let fixture = try makeVaultWithSQLRecorder(withFTSChunks: true)
        defer { fixture.cleanup() }

        try fixture.store.database.write { db in
            try insertCollection(db, key: "COLROOT", parentKey: nil, name: "Root")
            try insertCollection(db, key: "COLCHILD", parentKey: "COLROOT", name: "Child")
            try insertCollection(db, key: "COLGRAND", parentKey: "COLCHILD", name: "Grandchild")
            try insertCollection(db, key: "COLOTHER", parentKey: nil, name: "Other")
            try insertCollection(db, key: "COLEMPTY", parentKey: nil, name: "Empty")

            for key in ["INROOT", "INCHILD", "INGRAND", "INOTHER"] {
                try insertItem(db, key: key, title: "Quantum Calibration \(key)", abstract: "quantum calibration study")
                try insertFTSItem(db, itemKey: key, title: "Quantum Calibration \(key)", abstract: "quantum calibration study")
            }

            try insertCollectionItem(db, collectionKey: "COLROOT", itemKey: "INROOT")
            try insertCollectionItem(db, collectionKey: "COLCHILD", itemKey: "INCHILD")
            try insertCollectionItem(db, collectionKey: "COLGRAND", itemKey: "INGRAND")
            try insertCollectionItem(db, collectionKey: "COLOTHER", itemKey: "INOTHER")
        }

        // 1. Subtree search returns root + descendants only, using WHERE collection_key IN (...)
        fixture.recorder.reset()
        let subtreeResponse = try VaultSearch(store: fixture.store).search(
            query: "quantum calibration",
            embedder: FailingEmbedder(),
            mode: .lexical,
            top: 10,
            collection: "COLROOT",
            tag: nil,
            year: nil
        )
        #expect(Set(subtreeResponse.results.map(\.itemKey)) == Set(["INROOT", "INCHILD", "INGRAND"]))

        let subtreeSQL = fixture.recorder.snapshot()
        let filteredCollectionQueries = subtreeSQL.filter {
            $0.contains("FROM collection_items") && $0.contains("WHERE collection_key IN (")
        }
        let unfilteredCollectionQueries = subtreeSQL.filter {
            $0.contains("SELECT collection_key, item_key FROM collection_items")
        }
        #expect(filteredCollectionQueries.count == 1)
        #expect(unfilteredCollectionQueries.isEmpty)

        // 2. Empty collection subtree exits early without reading the items table
        fixture.recorder.reset()
        let emptyResponse = try VaultSearch(store: fixture.store).search(
            query: "quantum calibration",
            embedder: FailingEmbedder(),
            mode: .lexical,
            top: 10,
            collection: "COLEMPTY",
            tag: nil,
            year: nil
        )
        #expect(emptyResponse.results.isEmpty)

        let emptySQL = fixture.recorder.snapshot()
        let emptyCollectionQueries = emptySQL.filter {
            $0.contains("FROM collection_items") && $0.contains("WHERE collection_key IN (")
        }
        let itemTableQueries = emptySQL.filter { $0.contains("FROM items") }
        #expect(emptyCollectionQueries.count == 1)
        #expect(itemTableQueries.isEmpty, "Empty collection filter should skip querying items table")
    }

    @Test func collectionSubtreeFilteringBatchesOver500KeysInSQLite() throws {
        let fixture = try makeVaultWithSQLRecorder(withFTSChunks: true)
        defer { fixture.cleanup() }

        try fixture.store.database.write { db in
            try insertCollection(db, key: "ROOT500", parentKey: nil, name: "LargeRoot")
            try insertCollection(db, key: "UNREL", parentKey: nil, name: "Unrelated")
            for idx in 0..<520 {
                let childKey = String(format: "SUB%04d", idx)
                try insertCollection(db, key: childKey, parentKey: "ROOT500", name: "Child \(idx)")
            }

            try insertItem(db, key: "BATCH1", title: "Batched Subtree Paper One", abstract: "batched subtree")
            try insertItem(db, key: "BATCH2", title: "Batched Subtree Paper Two", abstract: "batched subtree")
            try insertItem(db, key: "OUTSIDE", title: "Batched Subtree Outside", abstract: "batched subtree")
            try insertFTSItem(db, itemKey: "BATCH1", title: "Batched Subtree Paper One", abstract: "batched subtree")
            try insertFTSItem(db, itemKey: "BATCH2", title: "Batched Subtree Paper Two", abstract: "batched subtree")
            try insertFTSItem(db, itemKey: "OUTSIDE", title: "Batched Subtree Outside", abstract: "batched subtree")

            // Sorted keys: ROOT500 + SUB0000..SUB0519 => 521 keys (500 in batch 1, 21 in batch 2)
            try insertCollectionItem(db, collectionKey: "SUB0005", itemKey: "BATCH1")
            try insertCollectionItem(db, collectionKey: "SUB0515", itemKey: "BATCH2")
            try insertCollectionItem(db, collectionKey: "UNREL", itemKey: "OUTSIDE")
        }

        fixture.recorder.reset()
        let response = try VaultSearch(store: fixture.store).search(
            query: "batched subtree",
            embedder: FailingEmbedder(),
            mode: .lexical,
            top: 10,
            collection: "ROOT500",
            tag: nil,
            year: nil
        )
        #expect(Set(response.results.map(\.itemKey)) == Set(["BATCH1", "BATCH2"]))

        let sql = fixture.recorder.snapshot()
        let collectionQueries = sql.filter {
            $0.contains("FROM collection_items") && $0.contains("WHERE collection_key IN (")
        }
        #expect(collectionQueries.count == 2, "Expected 2 SQLite batches for 521 collection keys, got \(collectionQueries.count)")
        for query in collectionQueries {
            let placeholderCount = query.filter { $0 == "?" }.count
            #expect(placeholderCount > 0 && placeholderCount <= 500)
        }
        #expect(sql.filter { $0.contains("SELECT collection_key, item_key FROM collection_items") }.isEmpty)
    }

    @Test func lazyAbstractFetchSkipsPassageHitsAndFallsBackToAbstractOrTitle() throws {
        let fixture = try makeVaultWithSQLRecorder(withFTSChunks: true)
        defer { fixture.cleanup() }

        let queryVec = VectorMath.l2Normalize([1, 0, 0, 0])
        try fixture.store.database.write { db in
            try insertItem(
                db,
                key: "WITHPDF",
                title: "Spectral Manifold With PDF",
                abstract: "Unused abstract because PDF passage exists"
            )
            try insertAttachment(db, key: "APDF", item: "WITHPDF")
            try insertChunk(
                db,
                id: "pdf-c1",
                item: "WITHPDF",
                attachment: "APDF",
                page: 2,
                index: 0,
                text: "Spectral manifold geometry yields tighter generalization bounds.",
                vector: queryVec,
                insertFTS: true
            )
            try insertFTSItem(
                db,
                itemKey: "WITHPDF",
                title: "Spectral Manifold With PDF",
                abstract: "Unused abstract because PDF passage exists"
            )

            try insertItem(
                db,
                key: "NOCHUNK_ABS",
                title: "Spectral Manifold Abstract Fallback",
                abstract: "  Lazy abstract <latexit sha1_base64=\"abc\">AAAB7Xic</latexit> for spectral manifold.  "
            )
            try insertFTSItem(
                db,
                itemKey: "NOCHUNK_ABS",
                title: "Spectral Manifold Abstract Fallback",
                abstract: "Lazy abstract for spectral manifold."
            )

            try insertItem(
                db,
                key: "NOCHUNK_BLANK",
                title: "Spectral Manifold Title Fallback",
                abstract: "   \n\t  "
            )
            try insertFTSItem(
                db,
                itemKey: "NOCHUNK_BLANK",
                title: "Spectral Manifold Title Fallback",
                abstract: ""
            )

            try insertItem(
                db,
                key: "UNRELATED",
                title: "Unrelated Baseline Paper",
                abstract: String(repeating: "large unrelated abstract ", count: 200)
            )
            try insertFTSItem(
                db,
                itemKey: "UNRELATED",
                title: "Unrelated Baseline Paper",
                abstract: "unrelated baseline"
            )
        }

        // 1. Semantic search where every final hit has PDF passages reads zero abstracts
        fixture.recorder.reset()
        let semantic = try VaultSearch(store: fixture.store).search(
            query: "spectral manifold",
            embedder: MockEmbedder(vector: queryVec),
            mode: .semantic,
            top: 10,
            collection: nil,
            tag: nil,
            year: nil
        )
        #expect(semantic.results.map(\.itemKey) == ["WITHPDF"])
        #expect(!semantic.results[0].passages.isEmpty)

        let semanticSQL = fixture.recorder.snapshot()
        let semanticAbstractQueries = semanticSQL.filter { $0.localizedCaseInsensitiveContains("abstract") }
        #expect(semanticAbstractQueries.isEmpty, "Expected zero abstract SQL queries when all final hits have passages")

        // 2. Lexical search with mixed passage + fallback hits lazily fetches only the 2 fallback abstracts
        fixture.recorder.reset()
        let lexical = try VaultSearch(store: fixture.store).search(
            query: "spectral manifold",
            embedder: FailingEmbedder(),
            mode: .lexical,
            top: 10,
            collection: nil,
            tag: nil,
            year: nil
        )
        #expect(Set(lexical.results.map(\.itemKey)) == Set(["WITHPDF", "NOCHUNK_ABS", "NOCHUNK_BLANK"]))

        let absHit = try #require(lexical.results.first { $0.itemKey == "NOCHUNK_ABS" })
        #expect(absHit.passages.isEmpty)
        #expect(absHit.pageNum == nil)
        #expect(absHit.text.contains("Lazy abstract"))
        #expect(!absHit.text.contains("<latexit"))
        #expect(absHit.text == absHit.text.trimmingCharacters(in: .whitespacesAndNewlines))

        let titleHit = try #require(lexical.results.first { $0.itemKey == "NOCHUNK_BLANK" })
        #expect(titleHit.passages.isEmpty)
        #expect(titleHit.pageNum == nil)
        #expect(titleHit.text == "Spectral Manifold Title Fallback")

        let lexicalSQL = fixture.recorder.snapshot()
        let initialItemScans = lexicalSQL.filter {
            $0.contains("FROM items")
                && $0.contains("WHERE trashed_at IS NULL")
                && !$0.contains("zotero_key IN (")
        }
        #expect(initialItemScans.count == 1)
        #expect(initialItemScans.allSatisfy { !$0.localizedCaseInsensitiveContains("abstract") })

        let lazyAbstractQueries = lexicalSQL.filter {
            $0.contains("FROM items")
                && $0.contains("IFNULL(abstract, '') AS abstract")
                && $0.contains("WHERE zotero_key IN (")
        }
        #expect(lazyAbstractQueries.count == 1)
        let fetchedAbstractKeyCount = lazyAbstractQueries[0].filter { $0 == "?" }.count
        #expect(fetchedAbstractKeyCount == 2, "Expected fetchAbstracts to request only the 2 hits lacking passages")
    }

    @Test func fallbackChunkHydrationBatchesIntoSingleQueryAndRespectsLimitAndTieBreaking() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-fallback-batch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dbURL = root.appendingPathComponent(".quillore/library.sqlite")
        let recorder = FallbackSQLRecorder()
        defer {
            DatabaseStore.unregisterSQLObserver(for: dbURL)
            try? FileManager.default.removeItem(at: root)
        }

        DatabaseStore.registerSQLObserver(for: dbURL) { recorder.record($0) }
        let store = try LibraryStore(vaultRoot: root)
        try store.database.write { db in
            try db.execute(sql: "DROP TRIGGER IF EXISTS trg_chunks_after_delete")
            try db.execute(sql: "DROP TABLE IF EXISTS fts_chunks")

            let vec = VectorMath.l2Normalize([1, 0, 0, 0])
            for i in 1...12 {
                let itemKey = String(format: "FB%04d", i)
                let attKey = String(format: "FA%04d", i)
                try insertItem(db, key: itemKey, title: "Quantum Lattice Paper \(i)", abstract: "quantum lattice")
                try insertAttachment(db, key: attKey, item: itemKey)
                try insertFTSItem(db, itemKey: itemKey, title: "Quantum Lattice Paper \(i)", abstract: "quantum lattice")

                if i == 1 {
                    // Insert 25 chunks: chunks 1..20 have no keyword hit except chunk 5 (page 2, idx 0),
                    // while chunk 25 (beyond rn <= 20) has 2 keyword hits and must NOT be selected.
                    for c in 0..<25 {
                        let page = (c / 5) + 1
                        let idx = c % 5
                        let text: String
                        if c == 5 {
                            text = "Section 2 discusses quantum lattice calibration across layers in detail."
                        } else if c == 24 {
                            text = "quantum lattice quantum lattice beyond row limit twenty."
                        } else {
                            text = "Standard background paragraph \(c) describing baseline experimental setup."
                        }
                        try insertChunk(
                            db,
                            id: String(format: "fb1-c%02d", c),
                            item: itemKey,
                            attachment: attKey,
                            page: page,
                            index: idx,
                            text: text,
                            vector: vec,
                            insertFTS: false
                        )
                    }
                } else {
                    // Two chunks with equal keyword hits and quality -> tie-break by lowest (page_num, chunk_index, chunk_id).
                    try insertChunk(
                        db,
                        id: "fb\(i)-b",
                        item: itemKey,
                        attachment: attKey,
                        page: 3,
                        index: 1,
                        text: "Quantum lattice measurements on benchmark datasets.",
                        vector: vec,
                        insertFTS: false
                    )
                    try insertChunk(
                        db,
                        id: "fb\(i)-a",
                        item: itemKey,
                        attachment: attKey,
                        page: 3,
                        index: 0,
                        text: "Quantum lattice measurements on benchmark datasets.",
                        vector: vec,
                        insertFTS: false
                    )
                }
            }
        }

        recorder.reset()
        let response = try VaultSearch(store: store).search(
            query: "quantum lattice",
            embedder: FailingEmbedder(),
            mode: .lexical,
            top: 20,
            collection: nil,
            tag: nil,
            year: nil
        )
        let executedSQL = recorder.snapshot()

        #expect(response.results.count == 12)
        let byKey = Dictionary(uniqueKeysWithValues: response.results.map { ($0.itemKey, $0) })
        let hit1 = try #require(byKey["FB0001"])
        #expect(hit1.pageNum == 2)
        #expect(hit1.text.contains("calibration"))
        #expect(!hit1.text.contains("beyond row limit twenty"))

        let hit2 = try #require(byKey["FB0002"])
        #expect(hit2.pageNum == 3)
        #expect(hit2.passages.count == 1)

        let chunkQueries = executedSQL.filter { $0.contains("FROM chunks") }.count
        #expect(chunkQueries == 1, "Expected 1 batched fallback chunks query for 12 hits, got \(chunkQueries)")
    }

    // MARK: - Test Helpers

    private final class SearchSQLRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var statements: [String] = []

        func record(_ sql: String) {
            lock.withLock { statements.append(sql) }
        }

        func reset() {
            lock.withLock { statements.removeAll() }
        }

        func snapshot() -> [String] {
            lock.withLock { statements }
        }
    }

    private struct ObservedVaultFixture {
        var root: URL
        var databaseURL: URL
        var store: LibraryStore
        var recorder: SearchSQLRecorder

        func cleanup() {
            DatabaseStore.unregisterSQLObserver(for: databaseURL)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private struct VaultFixture {
        var root: URL
        var store: LibraryStore

        func cleanup() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeVaultWithSQLRecorder(withFTSChunks: Bool) throws -> ObservedVaultFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-v2-sql-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let databaseURL = root.appendingPathComponent(".quillore/library.sqlite")
        let recorder = SearchSQLRecorder()
        DatabaseStore.registerSQLObserver(for: databaseURL) { recorder.record($0) }
        let store: LibraryStore
        do {
            store = try LibraryStore(vaultRoot: root)
        } catch {
            DatabaseStore.unregisterSQLObserver(for: databaseURL)
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        if !withFTSChunks {
            try store.database.write { db in
                try db.execute(sql: "DROP TRIGGER IF EXISTS trg_chunks_after_delete")
                try db.execute(sql: "DROP TABLE IF EXISTS fts_chunks")
            }
        }
        return ObservedVaultFixture(root: root, databaseURL: databaseURL, store: store, recorder: recorder)
    }

    private func insertCollection(
        _ db: Database,
        key: String,
        parentKey: String?,
        name: String
    ) throws {
        try db.execute(
            sql: "INSERT INTO collections (zotero_key, parent_key, name, updated_at) VALUES (?, ?, ?, 1)",
            arguments: [key, parentKey, name]
        )
    }

    private func insertCollectionItem(
        _ db: Database,
        collectionKey: String,
        itemKey: String
    ) throws {
        try db.execute(
            sql: "INSERT INTO collection_items (collection_key, item_key) VALUES (?, ?)",
            arguments: [collectionKey, itemKey]
        )
    }

    private func makeVault(withFTSChunks: Bool) throws -> VaultFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-v2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try LibraryStore(vaultRoot: root)
        if !withFTSChunks {
            try store.database.write { db in
                try db.execute(sql: "DROP TRIGGER IF EXISTS trg_chunks_after_delete")
                try db.execute(sql: "DROP TABLE IF EXISTS fts_chunks")
            }
        }
        return VaultFixture(root: root, store: store)
    }

    private func insertItem(
        _ db: Database,
        key: String,
        title: String,
        year: Int? = 2024,
        cite: String? = nil,
        abstract: String = ""
    ) throws {
        try db.execute(
            sql: """
            INSERT INTO items (
                zotero_key, item_type, title, year, cite_key, abstract, folder_rel_path, raw_zotero_json, created_at, updated_at
            ) VALUES (?, 'journalArticle', ?, ?, ?, ?, ?, '{}', 1, 1)
            """,
            arguments: [key, title, year, cite, abstract, "library/\(key)"]
        )
    }

    private func insertAttachment(_ db: Database, key: String, item: String) throws {
        try db.execute(
            sql: """
            INSERT INTO attachments (
                zotero_key, parent_item_key, filename, content_type, rel_path, local_state, updated_at
            ) VALUES (?, ?, 'paper.pdf', 'application/pdf', ?, 'present', 1)
            """,
            arguments: [key, item, "library/\(item)/paper.pdf"]
        )
    }

    private func insertChunk(
        _ db: Database,
        id: String,
        item: String,
        attachment: String,
        page: Int,
        index: Int,
        text: String,
        vector: [Float],
        insertFTS: Bool
    ) throws {
        try db.execute(
            sql: """
            INSERT INTO chunks (
                chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
            ) VALUES (?, ?, ?, 'sha', ?, ?, ?, ?)
            """,
            arguments: [id, item, attachment, page, index, text, VectorMath.float32Data(vector)]
        )
        if insertFTS {
            let rowID = db.lastInsertedRowID
            try db.execute(
                sql: "INSERT INTO fts_chunks (rowid, chunk_id, item_key, text_segmented) VALUES (?, ?, ?, ?)",
                arguments: [rowID, id, item, SearchTextTokenizer.tokenizeForIndex(text)]
            )
        }
    }

    private func insertFTSItem(_ db: Database, itemKey: String, title: String, abstract: String) throws {
        try db.execute(
            sql: "INSERT INTO fts_items (item_key, title, creators, abstract, notes, tags) VALUES (?, ?, '', ?, '', '')",
            arguments: [itemKey, SearchTextTokenizer.tokenizeForIndex(title), SearchTextTokenizer.tokenizeForIndex(abstract)]
        )
    }

    private func round4(_ value: Double) -> Double {
        (value * 10_000).rounded() / 10_000
    }

    private func durationMilliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
    }
}

private struct MockEmbedder: TextEmbedder {
    let vector: [Float]

    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        vector
    }
}

private struct FailingEmbedder: TextEmbedder {
    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        throw EmbedderError.predictionFailed("should not be called")
    }
}

private final class BlockingEmbedder: TextEmbedder, @unchecked Sendable {
    private let vector: [Float]
    private let onEnter: @Sendable () -> Void
    private let waitToReturn: @Sendable () -> Void
    private let lock = NSLock()
    private var returned = false

    var hasReturned: Bool {
        lock.withLock { returned }
    }

    init(
        vector: [Float],
        onEnter: @escaping @Sendable () -> Void,
        waitToReturn: @escaping @Sendable () -> Void
    ) {
        self.vector = vector
        self.onEnter = onEnter
        self.waitToReturn = waitToReturn
    }

    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        onEnter()
        waitToReturn()
        lock.withLock { returned = true }
        return vector
    }
}

private struct DelayedEmbedder: TextEmbedder {
    let vector: [Float]
    let delaySeconds: TimeInterval
    let onEnter: @Sendable () -> Void

    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        onEnter()
        Thread.sleep(forTimeInterval: delaySeconds)
        return vector
    }
}

private final class SearchLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.withLock { value }
    }

    func set(_ newValue: Value) {
        lock.withLock { value = newValue }
    }
}

private final class FallbackSQLRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var statements: [String] = []

    func record(_ sql: String) {
        lock.withLock {
            statements.append(sql)
        }
    }

    func reset() {
        lock.withLock {
            statements.removeAll()
        }
    }

    func snapshot() -> [String] {
        lock.withLock {
            statements
        }
    }
}
