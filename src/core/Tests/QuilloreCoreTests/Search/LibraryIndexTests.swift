import AppKit
import CoreGraphics
import CryptoKit
import GRDB
import XCTest
@testable import QuilloreCore

final class LibraryIndexTests: XCTestCase {
    func testFirstIndexWritesChunksAndSkipsUnchanged() async throws {
        let fixture = try makeVault()
        let pdf = try addPDFItem(
            fixture,
            itemKey: "ITEM1",
            attachmentKey: "ATT1",
            title: "Entropy Paper",
            text: pageText("QUILLORETOKEN"),
            sha256: nil,
            localState: "dirty"
        )
        try addAttachment(
            fixture,
            itemKey: "ITEM1",
            attachmentKey: "HTML1",
            relativePath: "library/ITEM1/notes.html",
            contentType: "text/html",
            sha256: "abc",
            localState: "present"
        )
        let digest = try ContentHash.sha256Hex(file: pdf)
        let notifier = RecordingNotifier()
        let first = try await LibraryIndex(store: fixture.store).run(
            embedder: HashEmbedder(),
            notifier: notifier
        )
        XCTAssertEqual(notifier.count, 1)
        XCTAssertEqual(first.indexedAttachments, 1)
        XCTAssertEqual(first.skippedUnchanged, 0)
        XCTAssertEqual(first.skippedMissing, 0)
        XCTAssertEqual(first.failed, [])
        XCTAssertGreaterThan(first.chunksWritten, 0)

        let rows = try chunkRows(fixture.store)
        XCTAssertEqual(rows.count, first.chunksWritten)
        for row in rows {
            XCTAssertEqual(row.attachmentKey, "ATT1")
            XCTAssertEqual(row.itemKey, "ITEM1")
            XCTAssertEqual(row.sha256, digest)
            XCTAssertEqual(
                row.chunkID,
                ChunkIdentifier.make(attachmentKey: "ATT1", pageNumber: row.page, chunkIndex: row.index)
            )
            XCTAssertEqual(row.embedding.count % MemoryLayout<Float>.size, 0)
            XCTAssertEqual(VectorMath.l2Norm(VectorMath.floats(from: row.embedding)), 1, accuracy: 0.001)
            XCTAssertTrue(row.text.contains("QUILLORETOKEN"))
        }

        let second = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder())
        XCTAssertEqual(second.indexedAttachments, 0)
        XCTAssertEqual(second.skippedUnchanged, 1)
        XCTAssertEqual(second.chunksWritten, 0)
        XCTAssertEqual(try chunkRows(fixture.store).map(\.chunkID), rows.map(\.chunkID))

        try fixture.store.database.write { database in
            try database.execute(sql: "DELETE FROM attachments WHERE zotero_key = ?", arguments: ["ATT1"])
        }
        XCTAssertEqual(try chunkRows(fixture.store).count, 0)
    }

    func testChangedSha256ReplacesChunks() async throws {
        let fixture = try makeVault()
        let pdf = try addPDFItem(
            fixture,
            itemKey: "ITEM1",
            attachmentKey: "ATT1",
            title: "Entropy Paper",
            text: pageText("QUILLORETOKEN"),
            sha256: nil,
            localState: "present"
        )
        let firstDigest = try ContentHash.sha256Hex(file: pdf)
        try fixture.store.database.write { database in
            try database.execute(
                sql: "UPDATE attachments SET sha256 = ? WHERE zotero_key = ?",
                arguments: [firstDigest, "ATT1"]
            )
        }
        _ = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder())
        XCTAssertTrue(try chunkRows(fixture.store).contains { $0.text.contains("QUILLORETOKEN") })

        try writePDF(at: pdf, pages: [pageText("QUILLORESECOND")])
        let stale = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder())
        XCTAssertEqual(stale.skippedUnchanged, 1)
        XCTAssertEqual(stale.chunksWritten, 0)
        XCTAssertTrue(try chunkRows(fixture.store).contains { $0.text.contains("QUILLORETOKEN") })

        let secondDigest = try ContentHash.sha256Hex(file: pdf)
        XCTAssertNotEqual(firstDigest, secondDigest)
        try fixture.store.database.write { database in
            try database.execute(
                sql: "UPDATE attachments SET sha256 = ? WHERE zotero_key = ?",
                arguments: [secondDigest, "ATT1"]
            )
        }
        let replaced = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder())
        XCTAssertEqual(replaced.indexedAttachments, 1)
        XCTAssertGreaterThan(replaced.chunksWritten, 0)
        XCTAssertEqual(replaced.skippedUnchanged, 0)
        let rows = try chunkRows(fixture.store)
        XCTAssertEqual(rows.count, replaced.chunksWritten)
        XCTAssertTrue(rows.allSatisfy { $0.sha256 == secondDigest && $0.text.contains("QUILLORESECOND") })
        XCTAssertFalse(rows.contains { $0.text.contains("QUILLORETOKEN") })
    }

    func testRebuildClearsChunksThenRewrites() async throws {
        let fixture = try makeVault()
        _ = try addPDFItem(
            fixture,
            itemKey: "ITEM1",
            attachmentKey: "ATT1",
            title: "One",
            text: pageText("QUILLORETOKEN"),
            sha256: "same-hash",
            localState: "present"
        )
        _ = try addPDFItem(
            fixture,
            itemKey: "ITEM2",
            attachmentKey: "ATT2",
            title: "Two",
            text: pageText("QUILLORETOKEN"),
            sha256: "same-hash-2",
            localState: "present"
        )
        let indexed = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder())
        XCTAssertEqual(indexed.indexedAttachments, 2)
        let again = try await LibraryIndex(store: fixture.store).run(rebuild: true, embedder: HashEmbedder())
        XCTAssertEqual(again.skippedUnchanged, 0)
        XCTAssertEqual(again.indexedAttachments, 2)
        XCTAssertGreaterThan(again.chunksWritten, 0)
        XCTAssertEqual(Set(try chunkRows(fixture.store).map(\.attachmentKey)), ["ATT1", "ATT2"])

        let selected = try await LibraryIndex(store: fixture.store).run(
            itemKeys: ["ITEM1"],
            rebuild: true,
            embedder: HashEmbedder()
        )
        XCTAssertEqual(selected.indexedAttachments, 1)
        XCTAssertEqual(Set(try chunkRows(fixture.store).map(\.itemKey)), ["ITEM1", "ITEM2"])

        let notifier = RecordingNotifier()
        do {
            _ = try await LibraryIndex(store: fixture.store).run(
                itemKeys: ["NO-SUCH"],
                embedder: HashEmbedder(),
                notifier: notifier
            )
            XCTFail("expected itemNotFound")
        } catch let error as LibraryError {
            guard case .itemNotFound("NO-SUCH") = error else {
                return XCTFail("expected itemNotFound, got \(error)")
            }
        }
        XCTAssertEqual(notifier.count, 0)
    }

    func testMissingAttachmentIsCountedAndUnreadableFails() async throws {
        let fixture = try makeVault()
        _ = try addPDFItem(
            fixture,
            itemKey: "ITEM1",
            attachmentKey: "ATT1",
            title: "One",
            text: pageText("QUILLORETOKEN"),
            sha256: "hash-1",
            localState: "present"
        )
        try addAttachment(
            fixture,
            itemKey: "ITEM1",
            attachmentKey: "ATTMISS",
            relativePath: "library/ITEM1/missing.pdf",
            contentType: "application/pdf",
            sha256: "missing-hash",
            localState: "present"
        )
        let bad = fixture.root.appendingPathComponent("library/ITEM1/bad.pdf")
        try FileManager.default.createDirectory(at: bad.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a pdf".utf8).write(to: bad)
        try addAttachment(
            fixture,
            itemKey: "ITEM1",
            attachmentKey: "ATTBAD",
            relativePath: "library/ITEM1/bad.pdf",
            contentType: "application/pdf",
            sha256: "bad-hash",
            localState: "present"
        )
        try addAttachment(
            fixture,
            itemKey: "ITEM1",
            attachmentKey: "ATTSTATE",
            relativePath: "library/ITEM1/absent.pdf",
            contentType: "application/pdf",
            sha256: nil,
            localState: "missing"
        )

        let report = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder())
        XCTAssertEqual(report.indexedAttachments, 1)
        XCTAssertEqual(report.skippedMissing, 1)
        XCTAssertEqual(report.failed.map(\.attachmentKey), ["ATTBAD"])
        XCTAssertEqual(Set(try chunkRows(fixture.store).map(\.attachmentKey)), ["ATT1"])
        let json = try StableJSON.string(from: report.jsonObject(), pretty: false)
        XCTAssertTrue(json.contains("\"indexed_attachments\":1"))
        XCTAssertTrue(json.contains("\"skipped_missing\":1"))
        XCTAssertTrue(json.contains("\"attachment_key\":\"ATTBAD\""))
    }

    func testSearchAggregatesByItemWithStableOrder() throws {
        let fixture = try makeVault()
        try fixture.store.database.write { database in
            try insertItem(database, key: "Z", title: "Paper Z", year: 2020, cite: "Zed2020", folder: "library/Z", abstract: "")
            try insertItem(database, key: "A", title: "Paper A", year: 2020, cite: "Ada2020", folder: "library/A", abstract: "")
            try insertItem(database, key: "B", title: "Paper B", year: 2024, cite: "Bee2024", folder: "library/B", abstract: "")
            try insertItem(database, key: "M", title: "Paper M", year: 2024, cite: "Em2024", folder: "library/M", abstract: "")
            try insertAttachment(database, key: "AZ", item: "Z")
            try insertAttachment(database, key: "AA", item: "A")
            try insertAttachment(database, key: "AB", item: "B")
            try insertAttachment(database, key: "AM", item: "M")
            try insertChunk(database, item: "Z", attachment: "AZ", page: 1, index: 0, text: "qqq signal", vector: [1, 0])
            try insertChunk(database, item: "A", attachment: "AA", page: 1, index: 0, text: "plain signal", vector: [1, 0])
            try insertChunk(database, item: "B", attachment: "AB", page: 1, index: 0, text: "plain signal", vector: [1, 0])
            try insertChunk(database, item: "M", attachment: "AM", page: 1, index: 0, text: "weak signal", vector: [0, 1])
            try insertChunk(database, item: "M", attachment: "AM", page: 2, index: 0, text: "BESTSNIPPET plain", vector: [1, 0])
            try database.execute(
                sql: "INSERT INTO collections (zotero_key, name, updated_at) VALUES ('COLV', 'Vision', 1)"
            )
            try database.execute(
                sql: "INSERT INTO collection_items (collection_key, item_key) VALUES ('COLV', 'B')"
            )
            try database.execute(sql: "INSERT INTO tags (name) VALUES ('tta')")
            try database.execute(
                sql: "INSERT INTO item_tags (item_key, tag_name) VALUES ('B', 'tta')"
            )
        }

        let response = try QuilloreSearch.search(
            query: "qqq",
            in: fixture.store,
            embedder: FixedEmbedder(vector: [1, 0]),
            mode: .hybrid,
            top: 10
        )
        XCTAssertEqual(response.results.map(\.itemKey), ["Z", "A", "B", "M"])
        XCTAssertEqual(response.results.map(\.pageNum), [1, 1, 1, 2])
        let cfg = RRFConfig()
        let expectedZLexical = ((cfg.bodyBM25Weight / (cfg.k + 1.0)) * 10_000).rounded() / 10_000
        let expectedZScore = (((cfg.denseWeight / (cfg.k + 1.0)) + (cfg.bodyBM25Weight / (cfg.k + 1.0))) * 10_000).rounded() / 10_000
        let expectedAScore = ((cfg.denseWeight / (cfg.k + 1.0)) * 10_000).rounded() / 10_000
        XCTAssertEqual(response.results[0].score, expectedZScore, accuracy: 0.0001)
        XCTAssertEqual(response.results[0].denseScore, 1, accuracy: 0.0001)
        XCTAssertEqual(response.results[0].lexicalScore, expectedZLexical, accuracy: 0.0001)
        XCTAssertEqual(response.results[0].passages.count, 1)
        XCTAssertEqual(response.results[0].passages[0].pageNum, 1)
        XCTAssertEqual(response.results[1].score, expectedAScore, accuracy: 0.0001)
        XCTAssertEqual(response.results[1].denseScore, 1, accuracy: 0.0001)
        XCTAssertEqual(response.results[1].lexicalScore, 0, accuracy: 0.0001)
        XCTAssertEqual(response.results.filter { $0.itemKey == "M" }.count, 1)
        XCTAssertTrue(response.results[3].text.contains("BESTSNIPPET"))
        XCTAssertEqual(response.results[3].passages.count, 2)
        XCTAssertEqual(response.results[3].passages[0].pageNum, 2)
        XCTAssertTrue(response.results[3].passages[0].text.contains("BESTSNIPPET"))
        XCTAssertTrue(response.results[0].folderPath.hasSuffix("library/Z"))
        XCTAssertEqual(response.results[0].citeKey, "Zed2020")
        XCTAssertEqual(response.mode, "hybrid")

        let json = try StableJSON.string(from: response.jsonObject(), pretty: false)
        XCTAssertTrue(json.hasPrefix("{\"mode\":\"hybrid\",\"query\":\"qqq\",\"results\":"))
        XCTAssertFalse(json.contains("pdf_path"))
        XCTAssertTrue(json.contains("\"folder_path\""))
        XCTAssertTrue(json.contains("\"page_num\""))
        XCTAssertTrue(json.contains("\"passages\""))

        let byYear = try QuilloreSearch.search(
            query: "qqq",
            in: fixture.store,
            embedder: FixedEmbedder(vector: [1, 0]),
            top: 10,
            year: "2024-2026"
        )
        XCTAssertEqual(byYear.results.map(\.itemKey), ["B", "M"])

        let byCollection = try QuilloreSearch.search(
            query: "qqq",
            in: fixture.store,
            embedder: FixedEmbedder(vector: [1, 0]),
            top: 10,
            collection: "Vision"
        )
        XCTAssertEqual(byCollection.results.map(\.itemKey), ["B"])

        let byTag = try QuilloreSearch.search(
            query: "qqq",
            in: fixture.store,
            embedder: FixedEmbedder(vector: [1, 0]),
            top: 10,
            tag: "TTA"
        )
        XCTAssertEqual(byTag.results.map(\.itemKey), ["B"])
    }

    func testLexicalHitWithoutChunks() throws {
        let fixture = try makeVault()
        try fixture.store.database.write { database in
            try insertItem(
                database,
                key: "META",
                title: "Metadata Only",
                year: 2023,
                cite: "Meta2023",
                folder: "library/META",
                abstract: "uniquelexicaltokenzzz is the only clue"
            )
            try LibraryStore.refreshSearchIndex(database, itemKey: "META")
            for index in 0..<30 {
                let key = String(format: "D%02d", index)
                try insertItem(
                    database,
                    key: key,
                    title: "Unrelated Note \(index)",
                    year: 2020,
                    cite: nil,
                    folder: "library/\(key)",
                    abstract: "gardening notes without the lexical token"
                )
                try LibraryStore.refreshSearchIndex(database, itemKey: key)
            }
        }
        let lexical = try QuilloreSearch.search(
            query: "uniquelexicaltokenzzz",
            in: fixture.store,
            embedder: ExplodingEmbedder(),
            mode: .lexical,
            top: 5
        )
        XCTAssertEqual(lexical.results.map(\.itemKey), ["META"])
        XCTAssertNil(lexical.results[0].pageNum)
        XCTAssertTrue(lexical.results[0].text.contains("uniquelexicaltokenzzz"))
        XCTAssertGreaterThan(lexical.results[0].score, 0)
        XCTAssertEqual(lexical.results[0].denseScore, 0, accuracy: 0.0001)
        XCTAssertEqual(lexical.results[0].lexicalScore, lexical.results[0].score, accuracy: 0.0001)

        let hybrid = try QuilloreSearch.search(
            query: "uniquelexicaltokenzzz",
            in: fixture.store,
            embedder: ExplodingEmbedder(),
            mode: .hybrid,
            top: 5
        )
        XCTAssertEqual(hybrid.results.map(\.itemKey), ["META"])

        let semantic = try QuilloreSearch.search(
            query: "uniquelexicaltokenzzz",
            in: fixture.store,
            embedder: ExplodingEmbedder(),
            mode: .semantic,
            top: 5
        )
        XCTAssertTrue(semantic.results.isEmpty)
    }

    func testCollectionFilterIncludesDescendants() throws {
        let fixture = try makeVault()
        try fixture.store.database.write { database in
            try insertItem(database, key: "PARENT", title: "Parent Paper", year: 2021, cite: nil, folder: "library/PARENT", abstract: "")
            try insertItem(database, key: "CHILD", title: "Child Paper", year: 2022, cite: nil, folder: "library/CHILD", abstract: "")
            try insertAttachment(database, key: "AP", item: "PARENT")
            try insertAttachment(database, key: "AC", item: "CHILD")
            try insertChunk(database, item: "PARENT", attachment: "AP", page: 1, index: 0, text: "parent body", vector: [1, 0])
            try insertChunk(database, item: "CHILD", attachment: "AC", page: 1, index: 0, text: "child body", vector: [1, 0])
            try database.execute(
                sql: "INSERT INTO collections (zotero_key, parent_key, name, updated_at) VALUES ('COLP', NULL, 'Domain', 1)"
            )
            try database.execute(
                sql: "INSERT INTO collections (zotero_key, parent_key, name, updated_at) VALUES ('COLC', 'COLP', 'SFDA', 1)"
            )
            try database.execute(sql: "INSERT INTO collection_items (collection_key, item_key) VALUES ('COLP', 'PARENT')")
            try database.execute(sql: "INSERT INTO collection_items (collection_key, item_key) VALUES ('COLC', 'CHILD')")
        }
        let parent = try QuilloreSearch.search(
            query: "qqq",
            in: fixture.store,
            embedder: FixedEmbedder(vector: [1, 0]),
            mode: .semantic,
            top: 10,
            collection: "Domain"
        )
        XCTAssertEqual(parent.results.map(\.itemKey), ["CHILD", "PARENT"])
        let child = try QuilloreSearch.search(
            query: "qqq",
            in: fixture.store,
            embedder: FixedEmbedder(vector: [1, 0]),
            mode: .semantic,
            top: 10,
            collection: "SFDA"
        )
        XCTAssertEqual(child.results.map(\.itemKey), ["CHILD"])
    }

    func testWriteCommandsNotifyAndReadCommandsDoNot() async throws {
        let notifier = RecordingNotifier()
        let writes: [VaultCommandKind] = [.organize, .noteSet, .noteAppend, .migrateApply, .index]
        for kind in writes {
            VaultWriteNotice.finish(kind, notifier: notifier)
        }
        XCTAssertEqual(notifier.count, writes.count)
        let before = notifier.count
        let reads: [VaultCommandKind] = [.noteGet, .migrateDryRun, .list, .show, .bib, .search]
        for kind in reads {
            VaultWriteNotice.finish(kind, notifier: notifier)
        }
        XCTAssertEqual(notifier.count, before)

        let fixture = try makeVault()
        _ = try addPDFItem(
            fixture,
            itemKey: "ITEM1",
            attachmentKey: "ATT1",
            title: "One",
            text: pageText("QUILLORETOKEN"),
            sha256: "hash-1",
            localState: "present"
        )
        let recorder = RecordingNotifier()
        let report = try await LibraryIndex(store: fixture.store).run(
            embedder: HashEmbedder(),
            notifier: recorder
        )
        XCTAssertGreaterThan(report.chunksWritten, 0)
        XCTAssertEqual(recorder.count, 1)
        _ = try QuilloreSearch.search(
            query: "uniquelexicaltokenzzz",
            in: fixture.store,
            embedder: ExplodingEmbedder(),
            mode: .lexical
        )
        XCTAssertEqual(recorder.count, 1)
    }

    func testCoreMLIndexAndSearchWhenModelExists() async throws {
        guard FileManager.default.fileExists(atPath: EmbeddingContract.defaultModelDirectory.path) else {
            throw XCTSkip("Core ML model directory is not available")
        }
        let fixture = try makeVault()
        let sentence = "entropy minimization test-time adaptation source-free domain adaptation "
        _ = try addPDFItem(
            fixture,
            itemKey: "ITEM1",
            attachmentKey: "ATT1",
            title: "Tent Entropy",
            text: String(repeating: sentence, count: 6),
            sha256: nil,
            localState: "present"
        )
        let embedder = try await CoreMLEmbedder.load()
        defer { embedder.release() }
        let report = try await LibraryIndex(store: fixture.store).run(embedder: embedder)
        XCTAssertGreaterThan(report.chunksWritten, 0)
        XCTAssertEqual(report.failed, [])
        let response = try QuilloreSearch.search(
            query: "entropy minimization",
            in: fixture.store,
            embedder: embedder,
            mode: .semantic,
            top: 5
        )
        XCTAssertEqual(response.results.map(\.itemKey), ["ITEM1"])
        XCTAssertGreaterThan(response.results[0].score, 0)
        XCTAssertNotNil(response.results[0].pageNum)
    }

    func testFTSChunksWrittenAndCleanedUpOnCascadeDelete() async throws {
        let fixture = try makeVault()
        _ = try addPDFItem(
            fixture,
            itemKey: "ITEM1",
            attachmentKey: "ATT1",
            title: "Domain Adaptation",
            text: "SFDA pseudo-labeling for medical image segmentation. "
                + "Test-time entropy minimization improves target generalization significantly across domains.",
            sha256: "sha-fts-1",
            localState: "present"
        )
        _ = try addPDFItem(
            fixture,
            itemKey: "ITEM2",
            attachmentKey: "ATT2",
            title: "Second Paper",
            text: "Contrastive learning with momentum encoders improves representation quality across visual tasks.",
            sha256: "sha-fts-2",
            localState: "present"
        )

        let report = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder())
        XCTAssertEqual(report.indexedAttachments, 2)
        XCTAssertGreaterThan(report.chunksWritten, 0)

        let (chunkCount, ftsCount, matchingItems) = try fixture.store.database.read { db -> (Int, Int, [String]) in
            let chunks = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM chunks") ?? 0
            let fts = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fts_chunks") ?? 0
            let query = try XCTUnwrap(SearchTextTokenizer.ftsMatchQuery(from: "SFDA entropy minimization"))
            let hits = try String.fetchAll(
                db,
                sql: "SELECT DISTINCT item_key FROM fts_chunks WHERE fts_chunks MATCH ?",
                arguments: [query]
            )
            return (chunks, fts, hits)
        }
        XCTAssertEqual(chunkCount, ftsCount)
        XCTAssertEqual(matchingItems, ["ITEM1"])

        // Delete attachment -> ON DELETE CASCADE on chunks -> trg_chunks_after_delete removes fts_chunks rows.
        try fixture.store.database.write { db in
            try db.execute(sql: "DELETE FROM attachments WHERE zotero_key = ?", arguments: ["ATT1"])
        }
        let afterAttachmentDelete = try fixture.store.database.read { db -> (Int, Int) in
            let item1FTS = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fts_chunks WHERE item_key = 'ITEM1'") ?? -1
            let item2FTS = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fts_chunks WHERE item_key = 'ITEM2'") ?? -1
            return (item1FTS, item2FTS)
        }
        XCTAssertEqual(afterAttachmentDelete.0, 0)
        XCTAssertGreaterThan(afterAttachmentDelete.1, 0)

        // Delete parent item -> cascades through attachments -> chunks -> trg_chunks_after_delete cleans fts_chunks.
        try fixture.store.database.write { db in
            try db.execute(sql: "DELETE FROM items WHERE zotero_key = ?", arguments: ["ITEM2"])
        }
        let remainingFTS = try fixture.store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fts_chunks") ?? -1
        }
        XCTAssertEqual(remainingFTS, 0)
    }

    func testRebuildRefreshesFTSItemsAndCleansOrphanFTSChunks() async throws {
        let fixture = try makeVault()
        _ = try addPDFItem(
            fixture,
            itemKey: "ITEM_ZH",
            attachmentKey: "ATT_ZH",
            title: "无源域自适应中的伪标签去噪",
            text: pageText("QUILLORECHINESE"),
            sha256: "sha-zh-1",
            localState: "present"
        )
        // Simulate a stale/unsegmented fts_items entry and an orphan fts_chunks row.
        try fixture.store.database.write { db in
            try db.execute(
                sql: "INSERT INTO fts_items (item_key, title, creators, abstract, notes, tags) VALUES ('ITEM_ZH', 'stale', '', '', '', '')"
            )
            try db.execute(
                sql: "INSERT INTO fts_chunks (rowid, chunk_id, item_key, text_segmented) VALUES (999999, 'orphan', 'ITEM_ZH', 'orphantoken')"
            )
        }

        let report = try await LibraryIndex(store: fixture.store).run(
            rebuild: true,
            embedder: HashEmbedder()
        )
        XCTAssertEqual(report.indexedAttachments, 1)

        let (zhHits, orphanCount, chunkCount, ftsCount) = try fixture.store.database.read { db -> ([String], Int, Int, Int) in
            let query = try XCTUnwrap(SearchTextTokenizer.ftsMatchQuery(from: "伪标签"))
            let hits = try String.fetchAll(
                db,
                sql: "SELECT item_key FROM fts_items WHERE fts_items MATCH ?",
                arguments: [query]
            )
            let orphans = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM fts_chunks WHERE chunk_id = 'orphan'"
            ) ?? -1
            let chunks = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM chunks") ?? -1
            let fts = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fts_chunks") ?? -1
            return (hits, orphans, chunks, fts)
        }
        XCTAssertEqual(zhHits, ["ITEM_ZH"])
        XCTAssertEqual(orphanCount, 0)
        XCTAssertEqual(chunkCount, ftsCount)
    }

    func testIndexWiresEmbedderTokenCounter() async throws {
        let fixture = try makeVault()
        _ = try addPDFItem(
            fixture,
            itemKey: "ITEM_CNT",
            attachmentKey: "ATT_CNT",
            title: "Token Counter Paper",
            text: pageText("TOKENCOUNTPROBE"),
            sha256: "sha-cnt-1",
            localState: "present"
        )
        let countingEmbedder = CountingEmbedder()
        let report = try await LibraryIndex(store: fixture.store).run(embedder: countingEmbedder)
        XCTAssertEqual(report.indexedAttachments, 1)
        XCTAssertGreaterThan(countingEmbedder.tokenCountCalls, 0)
    }

    func testNoOpIncrementalPassUsesConstantQueriesAndReadTransactions() async throws {
        let fixture = try makeVault()
        let pdfCount = 8
        for index in 1...pdfCount {
            _ = try addPDFItem(
                fixture,
                itemKey: "ITEM\(index)",
                attachmentKey: "ATT\(index)",
                title: "Paper \(index)",
                text: pageText("QUILLORETOKEN\(index)"),
                sha256: "sha-\(index)",
                localState: "present"
            )
        }

        let initial = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder())
        XCTAssertEqual(initial.indexedAttachments, pdfCount)
        XCTAssertEqual(initial.skippedUnchanged, 0)

        let recorder = IndexSQLRecorder()
        let tracedStore = try LibraryStore(vaultRoot: fixture.root, sqlObserver: { sql in
            recorder.record(sql)
        })
        recorder.reset()

        let readCounter = IndexReadCounter()
        let targetDBPath = tracedStore.database.path.standardizedFileURL
        DatabaseStore.setReadObserver { url in
            if url.standardizedFileURL == targetDBPath {
                readCounter.increment()
            }
        }
        defer { DatabaseStore.setReadObserver(nil) }

        let writeGenerationBefore = tracedStore.database.writeGeneration
        let report = try await LibraryIndex(store: tracedStore).run(
            embedderID: HashEmbedder().embedderID,
            embedderFactory: { ExplodingEmbedder() }
        )

        XCTAssertEqual(report.indexedAttachments, 0)
        XCTAssertEqual(report.skippedUnchanged, pdfCount)
        XCTAssertEqual(report.localSkipped, pdfCount)
        XCTAssertEqual(report.chunksWritten, 0)

        let statements = recorder.snapshot()
        let preloadQueries = statements.filter {
            $0.localizedCaseInsensitiveContains("SELECT attachment_key, content_sha256, embedder_id FROM attachment_index")
        }
        let perAttachmentIndexQueries = statements.filter {
            $0.localizedCaseInsensitiveContains("FROM attachment_index WHERE attachment_key")
        }
        let perAttachmentChunkQueries = statements.filter {
            $0.localizedCaseInsensitiveContains("FROM chunks WHERE attachment_key")
        }

        XCTAssertEqual(preloadQueries.count, 1, "Expected a single attachment_index preload query, got: \(statements)")
        XCTAssertEqual(perAttachmentIndexQueries.count, 0, "Expected zero per-PDF attachment_index queries, got: \(perAttachmentIndexQueries)")
        XCTAssertEqual(perAttachmentChunkQueries.count, 0, "Expected zero per-PDF chunks queries, got: \(perAttachmentChunkQueries)")
        XCTAssertEqual(readCounter.value, 2, "Expected constant read transactions (1 preload + 1 attachment listing) for \(pdfCount) PDFs")
        XCTAssertEqual(tracedStore.database.writeGeneration, writeGenerationBefore + 1, "Expected only deleteOrphans() write transaction on no-op pass")
    }

    func testRebuildSkipsAttachmentIndexPreload() async throws {
        let fixture = try makeVault()
        for index in 1...3 {
            _ = try addPDFItem(
                fixture,
                itemKey: "REBUILD\(index)",
                attachmentKey: "RATT\(index)",
                title: "Rebuild Paper \(index)",
                text: pageText("REBUILDTOKEN\(index)"),
                sha256: "rsha-\(index)",
                localState: "present"
            )
        }
        _ = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder())

        let recorder = IndexSQLRecorder()
        let tracedStore = try LibraryStore(vaultRoot: fixture.root, sqlObserver: { sql in
            recorder.record(sql)
        })
        recorder.reset()

        let report = try await LibraryIndex(store: tracedStore).run(rebuild: true, embedder: HashEmbedder())
        XCTAssertEqual(report.indexedAttachments, 3)
        XCTAssertEqual(report.skippedUnchanged, 0)

        let preloadQueries = recorder.snapshot().filter {
            $0.localizedCaseInsensitiveContains("SELECT attachment_key, content_sha256, embedder_id FROM attachment_index")
        }
        XCTAssertTrue(preloadQueries.isEmpty, "Expected rebuild to skip preloading attachment_index, got: \(preloadQueries)")
    }

    private struct Fixture {
        var root: URL
        var store: LibraryStore
    }

    private func makeVault() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return Fixture(root: root, store: try LibraryStore(vaultRoot: root))
    }

    private func pageText(_ token: String) -> String {
        token + " " + String(repeating: "entropy minimization ", count: 8)
    }

    @discardableResult
    private func addPDFItem(
        _ fixture: Fixture,
        itemKey: String,
        attachmentKey: String,
        title: String,
        text: String,
        sha256: String?,
        localState: String
    ) throws -> URL {
        let relative = "library/\(itemKey)/paper.pdf"
        let url = fixture.root.appendingPathComponent("library/\(itemKey)/paper.pdf")
        try writePDF(at: url, pages: [text])
        try fixture.store.database.write { database in
            try insertItem(
                database,
                key: itemKey,
                title: title,
                year: 2024,
                cite: nil,
                folder: "library/\(itemKey)",
                abstract: ""
            )
            try self.addAttachment(
                database,
                itemKey: itemKey,
                attachmentKey: attachmentKey,
                relativePath: relative,
                contentType: "application/pdf",
                sha256: sha256,
                localState: localState
            )
        }
        return url
    }

    private func addAttachment(
        _ fixture: Fixture,
        itemKey: String,
        attachmentKey: String,
        relativePath: String,
        contentType: String,
        sha256: String?,
        localState: String
    ) throws {
        try fixture.store.database.write { database in
            try self.addAttachment(
                database,
                itemKey: itemKey,
                attachmentKey: attachmentKey,
                relativePath: relativePath,
                contentType: contentType,
                sha256: sha256,
                localState: localState
            )
        }
    }

    private func addAttachment(
        _ database: Database,
        itemKey: String,
        attachmentKey: String,
        relativePath: String,
        contentType: String,
        sha256: String?,
        localState: String
    ) throws {
        try database.execute(
            sql: """
            INSERT INTO attachments (
                zotero_key, parent_item_key, filename, content_type, rel_path, sha256, local_state, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, 1)
            """,
            arguments: [
                attachmentKey,
                itemKey,
                (relativePath as NSString).lastPathComponent,
                contentType,
                relativePath,
                sha256,
                localState,
            ]
        )
    }

    private func insertItem(
        _ database: Database,
        key: String,
        title: String,
        year: Int?,
        cite: String?,
        folder: String,
        abstract: String
    ) throws {
        try database.execute(
            sql: """
            INSERT INTO items (
                zotero_key, item_type, title, creators_json, year, abstract, cite_key,
                folder_rel_path, raw_zotero_json, created_at, updated_at
            ) VALUES (?, 'conferencePaper', ?, '[]', ?, ?, ?, ?, '{}', 1, 1)
            """,
            arguments: [key, title, year, abstract, cite, folder]
        )
    }

    private func insertAttachment(_ database: Database, key: String, item: String) throws {
        try addAttachment(
            database,
            itemKey: item,
            attachmentKey: key,
            relativePath: "library/\(item)/paper.pdf",
            contentType: "application/pdf",
            sha256: "stored",
            localState: "present"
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
        let chunkID = ChunkIdentifier.make(attachmentKey: attachment, pageNumber: page, chunkIndex: index)
        try database.execute(
            sql: """
            INSERT INTO chunks (
                chunk_id, item_key, attachment_key, attachment_sha256,
                page_num, chunk_index, text_content, embedding
            ) VALUES (?, ?, ?, 'stored', ?, ?, ?, ?)
            """,
            arguments: [
                chunkID,
                item,
                attachment,
                page,
                index,
                text,
                blob,
            ]
        )
        let rowID = database.lastInsertedRowID
        try database.execute(
            sql: """
            INSERT INTO fts_chunks (rowid, chunk_id, item_key, text_segmented)
            VALUES (?, ?, ?, ?)
            """,
            arguments: [rowID, chunkID, item, SearchTextTokenizer.tokenizeForIndex(text)]
        )
    }

    private struct ChunkRow {
        var chunkID: String
        var itemKey: String
        var attachmentKey: String
        var sha256: String
        var page: Int
        var index: Int
        var text: String
        var embedding: Data
    }

    private func chunkRows(_ store: LibraryStore) throws -> [ChunkRow] {
        try store.database.read { database in
            try Row.fetchAll(
                database,
                sql: """
                SELECT chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
                FROM chunks
                ORDER BY attachment_key, page_num, chunk_index
                """
            ).map { row in
                ChunkRow(
                    chunkID: row["chunk_id"],
                    itemKey: row["item_key"],
                    attachmentKey: row["attachment_key"],
                    sha256: row["attachment_sha256"],
                    page: row["page_num"],
                    index: row["chunk_index"],
                    text: row["text_content"],
                    embedding: row["embedding"]
                )
            }
        }
    }

    private func writePDF(at url: URL, pages: [String]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            XCTFail("could not create a PDF context")
            throw SearchError.unreadableDocument(url.path)
        }
        for page in pages {
            context.beginPDFPage(nil)
            let line = NSAttributedString(
                string: page,
                attributes: [.font: NSFont.systemFont(ofSize: 12)]
            )
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            line.draw(in: CGRect(x: 36, y: 36, width: 540, height: 720))
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
        try (data as Data).write(to: url)
    }
}

private struct HashEmbedder: TextEmbedder {
    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.prefix(8).map { Float($0) / 255 }
    }
}

private struct FixedEmbedder: TextEmbedder {
    var vector: [Float]

    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        vector
    }
}

private struct ExplodingEmbedder: TextEmbedder {
    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        throw EmbedderError.predictionFailed("embedder should not be called")
    }
}

private final class CountingEmbedder: TextEmbedder, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    var tokenCountCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.prefix(8).map { Float($0) / 255 }
    }

    func tokenCount(for text: String) -> Int? {
        lock.lock()
        calls += 1
        lock.unlock()
        return max(1, text.split(whereSeparator: \.isWhitespace).count)
    }
}

private final class RecordingNotifier: VaultChangeNotifying, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func vaultDidChange() {
        lock.lock()
        calls += 1
        lock.unlock()
    }
}

private final class IndexSQLRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var statements: [String] = []

    func record(_ sql: String) {
        lock.lock()
        statements.append(sql)
        lock.unlock()
    }

    func reset() {
        lock.lock()
        statements.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return statements
    }
}

private final class IndexReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}
