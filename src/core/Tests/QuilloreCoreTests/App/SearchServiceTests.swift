import Foundation
import Testing
@testable import QuilloreCore

@Suite("App search service")
struct SearchServiceTests {
    @Test func missingModelFallsBackToLexicalAndReusesALoadedModel() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-search-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(vaultRoot: root)
        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES ('AAAAAAAA', 'preprint', 'entropy minimization', 'library/AAAAAAAA', '{}', 1, 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, updated_at
                ) VALUES ('CCCCCCCC', 'AAAAAAAA', 'paper.pdf', 'application/pdf', 'library/AAAAAAAA/paper.pdf', 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO chunks (
                    chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
                ) VALUES ('c1', 'AAAAAAAA', 'CCCCCCCC', 'abc', 2, 0, 'entropy minimization', X'00')
                """
            )
            try db.execute(
                sql: """
                INSERT INTO fts_items (item_key, title, creators, abstract, notes, tags)
                VALUES ('AAAAAAAA', 'entropy minimization', '', '', '', '')
                """
            )
        }

        let loads = LoadCounter()
        let service = QuilloreSearchService(loadEmbedder: {
            await loads.add()
            throw EmbedderError.modelNotFound("/missing")
        }, idle: .milliseconds(20))
        let fallback = try await service.query(vaultRoot: root, query: "entropy", mode: .hybrid, top: 5)
        #expect(fallback.mode == "lexical")
        #expect(fallback.warning == "未安装语义检索模型，已使用关键词检索（可在设置 → 语义检索中按需安装）。")
        #expect(fallback.results.first?.itemKey == "AAAAAAAA")
        #expect(fallback.results.first?.page == 2)
        #expect(fallback.results.first?.attachmentKey == "CCCCCCCC")
        #expect(await loads.count == 1)

        let lexical = QuilloreSearchService(loadEmbedder: {
            await loads.add()
            throw EmbedderError.modelNotFound("/missing")
        })
        let keyword = try await lexical.query(vaultRoot: root, query: "entropy", mode: .lexical)
        #expect(keyword.mode == "lexical")
        #expect(keyword.warning == nil)
        #expect(await loads.count == 1)
    }

    @Test func vectorMatrixCacheHitsInvalidatesOnExternalWriteAndClearsOnIdleAndInvalidate() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-matrix-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let externalStore = try LibraryStore(vaultRoot: root)
        let dim = EmbeddingContract.vectorDimension
        var v1 = [Float](repeating: 0, count: dim)
        v1[0] = 1
        var v2 = [Float](repeating: 0, count: dim)
        v2[0] = 0.99
        v2[1] = sqrt(1 - 0.99 * 0.99)

        try externalStore.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES ('ITEM0001', 'preprint', 'First Paper', 'library/ITEM0001', '{}', 1, 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, updated_at
                ) VALUES ('ATT00001', 'ITEM0001', 'paper.pdf', 'application/pdf', 'library/ITEM0001/paper.pdf', 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO chunks (
                    chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
                ) VALUES ('c1', 'ITEM0001', 'ATT00001', 'abc', 1, 0, 'first paper passage', ?)
                """,
                arguments: [VectorMath.float32Data(v1)]
            )
        }

        let matrixLoads = LoadCounter()
        let embedderLoads = LoadCounter()
        let queryVector = v1
        let service = QuilloreSearchService(
            loadTextEmbedder: {
                await embedderLoads.add()
                return FixedTestEmbedder(vector: queryVector)
            },
            onMatrixLoad: {
                await matrixLoads.add()
            },
            idle: .milliseconds(80)
        )

        // 1st query: cold load
        let first = try await service.query(vaultRoot: root, query: "first", mode: .semantic, top: 5)
        #expect(first.results.map(\.itemKey) == ["ITEM0001"])
        #expect(await matrixLoads.count == 1)
        #expect(await embedderLoads.count == 1)
        #expect(await service.hasCachedMatrix == true)

        // 2nd query with no DB changes: cache hit (matrixLoads stays 1)
        let second = try await service.query(vaultRoot: root, query: "first again", mode: .semantic, top: 5)
        #expect(second.results.map(\.itemKey) == ["ITEM0001"])
        #expect(await matrixLoads.count == 1)
        #expect(await embedderLoads.count == 1)

        // External write via a separate LibraryStore connection bumps PRAGMA data_version
        try externalStore.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES ('ITEM0002', 'preprint', 'Second Paper', 'library/ITEM0002', '{}', 2, 2)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, updated_at
                ) VALUES ('ATT00002', 'ITEM0002', 'paper.pdf', 'application/pdf', 'library/ITEM0002/paper.pdf', 2)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO chunks (
                    chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
                ) VALUES ('c2', 'ITEM0002', 'ATT00002', 'def', 3, 0, 'second paper passage', ?)
                """,
                arguments: [VectorMath.float32Data(v2)]
            )
        }

        // 3rd query sees new data_version -> reloads VectorMatrix and finds ITEM0002
        let third = try await service.query(vaultRoot: root, query: "both", mode: .semantic, top: 5)
        #expect(third.results.map(\.itemKey) == ["ITEM0001", "ITEM0002"])
        #expect(await matrixLoads.count == 2)

        // Filtered query after items.year write reuses cached matrix under chunkGeneration invalidation
        try externalStore.database.write { db in
            try db.execute(sql: "UPDATE items SET year = 2025 WHERE zotero_key = 'ITEM0002'")
            try db.execute(sql: "UPDATE items SET year = 2020 WHERE zotero_key = 'ITEM0001'")
        }
        let filteredAfterYearWrite = try await service.query(vaultRoot: root, query: "both", mode: .semantic, top: 5, year: 2025)
        #expect(filteredAfterYearWrite.results.map(\.itemKey) == ["ITEM0002"])
        #expect(await matrixLoads.count == 2)
        let filteredCacheHit = try await service.query(vaultRoot: root, query: "both again", mode: .semantic, top: 5, year: 2020)
        #expect(filteredCacheHit.results.map(\.itemKey) == ["ITEM0001"])
        #expect(await matrixLoads.count == 2)

        // Explicit invalidateEmbedder() clears cached matrix
        await service.invalidateEmbedder()
        #expect(await service.hasCachedMatrix == false)

        // Reloads after invalidate
        _ = try await service.query(vaultRoot: root, query: "after invalidate", mode: .semantic, top: 5)
        #expect(await matrixLoads.count == 3)
        #expect(await embedderLoads.count == 2)
        #expect(await service.hasCachedMatrix == true)

        // Idle timeout clears cached matrix & embedder (poll up to 2s to avoid CI scheduling flakes)
        var cleared = false
        for _ in 0..<40 {
            if await service.hasCachedMatrix == false {
                cleared = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(cleared)
    }

    @Test func concurrentColdQueriesShareSingleEmbedderLoad() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-concurrent-load-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try LibraryStore(vaultRoot: root)
        let dim = EmbeddingContract.vectorDimension
        var v1 = [Float](repeating: 0, count: dim)
        v1[0] = 1
        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES ('ITEM0001', 'preprint', 'Concurrent Paper', 'library/ITEM0001', '{}', 1, 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, updated_at
                ) VALUES ('ATT00001', 'ITEM0001', 'paper.pdf', 'application/pdf', 'library/ITEM0001/paper.pdf', 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO chunks (
                    chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
                ) VALUES ('c1', 'ITEM0001', 'ATT00001', 'abc', 1, 0, 'concurrent passage', ?)
                """,
                arguments: [VectorMath.float32Data(v1)]
            )
        }

        let loads = LoadCounter()
        let queryVector = v1
        let service = QuilloreSearchService(
            loadTextEmbedder: {
                await loads.add()
                try await Task.sleep(for: .milliseconds(80))
                return ReleasableTestEmbedder(vector: queryVector)
            },
            releaseTextEmbedder: { embedder in
                (embedder as? ReleasableTestEmbedder)?.release()
            },
            idle: .seconds(60)
        )

        let results = try await withThrowingTaskGroup(of: SearchServiceResult.self) { group in
            for idx in 0..<4 {
                group.addTask {
                    try await service.search(vaultRoot: root, query: "query \(idx)", mode: .semantic, top: 3)
                }
            }
            var collected: [SearchServiceResult] = []
            for try await item in group {
                collected.append(item)
            }
            return collected
        }

        #expect(results.count == 4)
        #expect(results.allSatisfy { $0.response.results.first?.itemKey == "ITEM0001" })
        #expect(await loads.count == 1)

        // Follow-up query must still succeed without EmbedderError.released.
        let followUp = try await service.search(vaultRoot: root, query: "follow up", mode: .semantic, top: 3)
        #expect(followUp.response.results.first?.itemKey == "ITEM0001")
        #expect(await loads.count == 1)
    }

    @Test func vectorMatrixInvalidatesOnBothSharedInProcessWriteAndExternalConnectionWrite() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-shared-matrix-invalidation-\(UUID().uuidString)", isDirectory: true)
        defer {
            LibraryStore.evictCached(vaultRoot: root)
            try? FileManager.default.removeItem(at: root)
        }

        let sharedStore = try LibraryStore.shared(vaultRoot: root)
        let dim = EmbeddingContract.vectorDimension
        var v1 = [Float](repeating: 0, count: dim)
        v1[0] = 1
        var v2 = [Float](repeating: 0, count: dim)
        v2[0] = 0.99
        v2[1] = sqrt(1 - 0.99 * 0.99)
        var v3 = [Float](repeating: 0, count: dim)
        v3[0] = 0.98
        v3[1] = sqrt(1 - 0.98 * 0.98)

        try sharedStore.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES ('ITEM0001', 'preprint', 'First Paper', 'library/ITEM0001', '{}', 1, 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, updated_at
                ) VALUES ('ATT00001', 'ITEM0001', 'paper.pdf', 'application/pdf', 'library/ITEM0001/paper.pdf', 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO chunks (
                    chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
                ) VALUES ('c1', 'ITEM0001', 'ATT00001', 'abc', 1, 0, 'first paper passage', ?)
                """,
                arguments: [VectorMath.float32Data(v1)]
            )
        }

        let matrixLoads = LoadCounter()
        let queryVector = v1
        let service = QuilloreSearchService(
            loadTextEmbedder: { FixedTestEmbedder(vector: queryVector) },
            onMatrixLoad: { await matrixLoads.add() },
            idle: .seconds(60)
        )

        // 1st query: cold matrix load
        let first = try await service.query(vaultRoot: root, query: "first", mode: .semantic, top: 5)
        #expect(first.results.map(\.itemKey) == ["ITEM0001"])
        #expect(await matrixLoads.count == 1)

        // 2nd query with no writes: cache hit
        let second = try await service.query(vaultRoot: root, query: "first again", mode: .semantic, top: 5)
        #expect(second.results.map(\.itemKey) == ["ITEM0001"])
        #expect(await matrixLoads.count == 1)

        // In-process write through the same shared LibraryStore (PRAGMA data_version stays unchanged,
        // DatabaseStore.writeGeneration increments)
        let generationBefore = sharedStore.database.writeGeneration
        try sharedStore.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES ('ITEM0002', 'preprint', 'Second Paper', 'library/ITEM0002', '{}', 2, 2)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, updated_at
                ) VALUES ('ATT00002', 'ITEM0002', 'paper.pdf', 'application/pdf', 'library/ITEM0002/paper.pdf', 2)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO chunks (
                    chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
                ) VALUES ('c2', 'ITEM0002', 'ATT00002', 'def', 2, 0, 'second paper passage', ?)
                """,
                arguments: [VectorMath.float32Data(v2)]
            )
        }
        #expect(sharedStore.database.writeGeneration == generationBefore + 1)

        let third = try await service.query(vaultRoot: root, query: "both", mode: .semantic, top: 5)
        #expect(third.results.map(\.itemKey) == ["ITEM0001", "ITEM0002"])
        #expect(await matrixLoads.count == 2)

        // Out-of-process / separate connection write through an uncached LibraryStore (bumps PRAGMA data_version)
        let externalStore = try LibraryStore(vaultRoot: root)
        try externalStore.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES ('ITEM0003', 'preprint', 'Third Paper', 'library/ITEM0003', '{}', 3, 3)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, updated_at
                ) VALUES ('ATT00003', 'ITEM0003', 'paper.pdf', 'application/pdf', 'library/ITEM0003/paper.pdf', 3)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO chunks (
                    chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
                ) VALUES ('c3', 'ITEM0003', 'ATT00003', 'ghi', 3, 0, 'third paper passage', ?)
                """,
                arguments: [VectorMath.float32Data(v3)]
            )
        }

        let fourth = try await service.query(vaultRoot: root, query: "all three", mode: .semantic, top: 5)
        #expect(fourth.results.map(\.itemKey) == ["ITEM0001", "ITEM0002", "ITEM0003"])
        #expect(await matrixLoads.count == 3)
    }

    @Test func routineWritesDoNotInvalidateCachedVectorMatrix() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-routine-writes-cache-\(UUID().uuidString)", isDirectory: true)
        defer {
            LibraryStore.evictCached(vaultRoot: root)
            try? FileManager.default.removeItem(at: root)
        }

        let sharedStore = try LibraryStore.shared(vaultRoot: root)
        let dim = EmbeddingContract.vectorDimension
        var v1 = [Float](repeating: 0, count: dim)
        v1[0] = 1

        try sharedStore.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES ('ITEM0001', 'preprint', 'Warm Matrix Paper', 'library/ITEM0001', '{}', 1, 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, updated_at
                ) VALUES ('ATT00001', 'ITEM0001', 'paper.pdf', 'application/pdf', 'library/ITEM0001/paper.pdf', 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO chunks (
                    chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
                ) VALUES ('c1', 'ITEM0001', 'ATT00001', 'abc', 1, 0, 'warm matrix passage', ?)
                """,
                arguments: [VectorMath.float32Data(v1)]
            )
        }

        let matrixLoads = LoadCounter()
        let queryVector = v1
        let service = QuilloreSearchService(
            loadTextEmbedder: { FixedTestEmbedder(vector: queryVector) },
            onMatrixLoad: { await matrixLoads.add() },
            idle: .seconds(60)
        )

        let first = try await service.query(vaultRoot: root, query: "warm", mode: .semantic, top: 5)
        #expect(first.results.map(\.itemKey) == ["ITEM0001"])
        #expect(await matrixLoads.count == 1)

        let generationBefore = try sharedStore.database.chunkGeneration()

        // Routine in-process writes: notes, annotations, sync_state, items.starred, items.read_status, attachments.last_read_page
        try sharedStore.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO notes (zotero_key, parent_item_key, title, markdown, updated_at)
                VALUES ('NOTE0001', 'ITEM0001', 'Note', 'Reading notes', 10)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO annotations (
                    zotero_key, attachment_key, parent_item_key, annotation_type, page_index, text, comment, position_json, updated_at
                ) VALUES ('ANN00001', 'ATT00001', 'ITEM0001', 'highlight', 1, 'passage', 'interesting', '{}', 10)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO sync_state (key, value, updated_at) VALUES ('cursor', '42', 10)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
                """
            )
            try db.execute(sql: "UPDATE items SET starred = 1, read_status = 'reading', updated_at = 10 WHERE zotero_key = 'ITEM0001'")
            try db.execute(sql: "UPDATE attachments SET last_read_page = 3, updated_at = 10 WHERE zotero_key = 'ATT00001'")
        }

        // Routine writes from a second connection (matching AppLibrarySnapshot.record)
        let externalStore = try LibraryStore(vaultRoot: root)
        try externalStore.database.write { db in
            try db.execute(sql: "UPDATE notes SET markdown = 'Updated note', updated_at = 20 WHERE zotero_key = 'NOTE0001'")
            try db.execute(sql: "UPDATE annotations SET comment = 'Updated comment', updated_at = 20 WHERE zotero_key = 'ANN00001'")
            try db.execute(sql: "UPDATE sync_state SET value = '43', updated_at = 20 WHERE key = 'cursor'")
            try db.execute(sql: "UPDATE items SET starred = 0, read_status = 'read', updated_at = 20 WHERE zotero_key = 'ITEM0001'")
            try db.execute(sql: "UPDATE attachments SET last_read_page = 7, updated_at = 20 WHERE zotero_key = 'ATT00001'")
        }

        #expect(try sharedStore.database.chunkGeneration() == generationBefore)

        let second = try await service.query(vaultRoot: root, query: "warm", mode: .semantic, top: 5)
        #expect(second.results.map(\.itemKey) == ["ITEM0001"])
        let third = try await service.query(vaultRoot: root, query: "warm", mode: .hybrid, top: 5)
        #expect(third.results.map(\.itemKey) == ["ITEM0001"])
        #expect(await matrixLoads.count == 1)
    }

    @Test func chunkDeleteCascadeAndTrashToggleInvalidateCachedVectorMatrix() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-chunk-trash-invalidation-\(UUID().uuidString)", isDirectory: true)
        defer {
            LibraryStore.evictCached(vaultRoot: root)
            try? FileManager.default.removeItem(at: root)
        }

        let sharedStore = try LibraryStore.shared(vaultRoot: root)
        let dim = EmbeddingContract.vectorDimension
        var v1 = [Float](repeating: 0, count: dim)
        v1[0] = 1
        var v2 = [Float](repeating: 0, count: dim)
        v2[0] = 0.99
        v2[1] = sqrt(1 - 0.99 * 0.99)

        try sharedStore.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES
                    ('ITEM0001', 'preprint', 'Paper One', 'library/ITEM0001', '{}', 1, 1),
                    ('ITEM0002', 'preprint', 'Paper Two', 'library/ITEM0002', '{}', 1, 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, updated_at
                ) VALUES
                    ('ATT00001', 'ITEM0001', 'p1.pdf', 'application/pdf', 'library/ITEM0001/p1.pdf', 1),
                    ('ATT00002', 'ITEM0002', 'p2.pdf', 'application/pdf', 'library/ITEM0002/p2.pdf', 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO chunks (
                    chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
                ) VALUES ('c1', 'ITEM0001', 'ATT00001', 'abc', 1, 0, 'first passage', ?)
                """,
                arguments: [VectorMath.float32Data(v1)]
            )
            let rowID1 = db.lastInsertedRowID
            try db.execute(
                sql: "INSERT INTO fts_chunks (rowid, chunk_id, item_key, text_segmented) VALUES (?, 'c1', 'ITEM0001', 'first passage')",
                arguments: [rowID1]
            )
            try db.execute(
                sql: """
                INSERT INTO chunks (
                    chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
                ) VALUES ('c2', 'ITEM0002', 'ATT00002', 'def', 1, 0, 'second passage', ?)
                """,
                arguments: [VectorMath.float32Data(v2)]
            )
            let rowID2 = db.lastInsertedRowID
            try db.execute(
                sql: "INSERT INTO fts_chunks (rowid, chunk_id, item_key, text_segmented) VALUES (?, 'c2', 'ITEM0002', 'second passage')",
                arguments: [rowID2]
            )

            // Regression check: AFTER INSERT trigger must not alter lastInsertedRowID.
            let mismatched = try Int.fetchOne(
                db,
                sql: """
                SELECT COUNT(*) FROM chunks c
                LEFT JOIN fts_chunks f ON f.rowid = c.rowid
                WHERE f.rowid IS NULL OR f.chunk_id != c.chunk_id
                """
            )
            #expect(mismatched == 0)
        }

        let matrixLoads = LoadCounter()
        let queryVector = v1
        let service = QuilloreSearchService(
            loadTextEmbedder: { FixedTestEmbedder(vector: queryVector) },
            onMatrixLoad: { await matrixLoads.add() },
            idle: .seconds(60)
        )

        // 1. Cold load
        _ = try await service.query(vaultRoot: root, query: "passage", mode: .semantic, top: 5)
        #expect(await matrixLoads.count == 1)

        // 2. Trash ITEM0002 -> increments chunkGeneration and reloads matrix
        let genBeforeTrash = try sharedStore.database.chunkGeneration()
        try sharedStore.database.write { db in
            try db.execute(sql: "UPDATE items SET trashed_at = 1000 WHERE zotero_key = 'ITEM0002'")
        }
        #expect(try sharedStore.database.chunkGeneration() > genBeforeTrash)
        _ = try await service.query(vaultRoot: root, query: "passage", mode: .semantic, top: 5)
        #expect(await matrixLoads.count == 2)

        // 3. Restore ITEM0002 -> increments chunkGeneration and reloads matrix
        let genBeforeRestore = try sharedStore.database.chunkGeneration()
        try sharedStore.database.write { db in
            try db.execute(sql: "UPDATE items SET trashed_at = NULL WHERE zotero_key = 'ITEM0002'")
        }
        #expect(try sharedStore.database.chunkGeneration() > genBeforeRestore)
        _ = try await service.query(vaultRoot: root, query: "passage", mode: .semantic, top: 5)
        #expect(await matrixLoads.count == 3)

        // 4. Delete parent ITEM0002 (ON DELETE CASCADE -> chunks) -> increments chunkGeneration and reloads matrix
        let genBeforeCascade = try sharedStore.database.chunkGeneration()
        try sharedStore.database.write { db in
            try db.execute(sql: "DELETE FROM items WHERE zotero_key = 'ITEM0002'")
        }
        #expect(try sharedStore.database.chunkGeneration() > genBeforeCascade)
        let afterCascade = try await service.query(vaultRoot: root, query: "passage", mode: .semantic, top: 5)
        #expect(afterCascade.results.map(\.itemKey) == ["ITEM0001"])
        #expect(await matrixLoads.count == 4)
    }
}

private final class ReleasableTestEmbedder: TextEmbedder, @unchecked Sendable {
    let vector: [Float]
    private let lock = NSLock()
    private var released = false

    init(vector: [Float]) {
        self.vector = vector
    }

    func release() {
        lock.withLock {
            released = true
        }
    }

    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        let isReleased = lock.withLock { released }
        if isReleased {
            throw EmbedderError.released
        }
        return vector
    }
}

private struct FixedTestEmbedder: TextEmbedder {
    let vector: [Float]

    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        vector
    }
}

private actor LoadCounter {
    private(set) var count = 0

    func add() {
        count += 1
    }
}
