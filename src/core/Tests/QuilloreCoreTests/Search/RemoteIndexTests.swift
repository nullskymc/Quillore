import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import GRDB
import XCTest
@testable import QuilloreCore

final class RemoteIndexTests: XCTestCase {
    func testRemotePDFIsIndexedWithoutTouchingTheVaultCopy() async throws {
        let fixture = try makeVault()
        let blob = MemoryBlobStore()
        let seeded = try seedRemotePDF(fixture, blob: blob, item: "ITEMR", attachment: "ATTR", token: "QUILLORETOKEN")
        let libraryBefore = files(under: fixture.root.appendingPathComponent("library"))
        try FileManager.default.createDirectory(at: fetchDirectory(fixture), withIntermediateDirectories: true)
        try Data("leftover".utf8).write(to: fetchDirectory(fixture).appendingPathComponent(".stale.partial"))
        let before = try attachmentSnapshot(fixture, key: "ATTR")

        let report = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder(), blobStore: blob)
        XCTAssertEqual(report.remoteIndexed, 1)
        XCTAssertEqual(report.localIndexed, 0)
        XCTAssertEqual(report.indexedAttachments, 1)
        XCTAssertGreaterThan(report.chunksWritten, 0)
        XCTAssertEqual(report.remoteFailed, 0)
        XCTAssertNil(report.remoteSkipReason)
        XCTAssertEqual(blob.downloadCount(seeded.objectKey), 1)
        XCTAssertTrue(blob.destinations.allSatisfy { $0.contains("index-fetch") })
        XCTAssertTrue(blob.destinations.allSatisfy { !FileManager.default.fileExists(atPath: $0) })
        XCTAssertEqual(files(under: fetchDirectory(fixture)), [])
        XCTAssertEqual(files(under: fixture.root.appendingPathComponent("library")), libraryBefore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: seeded.libraryFile.storagePath))
        XCTAssertEqual(symlinks(under: fixture.root), [])
        let after = try attachmentSnapshot(fixture, key: "ATTR")
        XCTAssertEqual(after, before)
        let text = try chunkText(fixture, attachment: "ATTR")
        XCTAssertTrue(text.contains("QUILLORETOKEN"))
        let json = try StableJSON.string(from: report.jsonObject(), pretty: false)
        XCTAssertTrue(json.contains("\"remote_indexed\":1"))
        XCTAssertTrue(json.contains("\"local_indexed\":0"))
        XCTAssertTrue(json.contains("\"remote_failed\":0"))

        let second = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder(), blobStore: blob)
        XCTAssertEqual(second.remoteSkipped, 1)
        XCTAssertEqual(second.remoteIndexed, 0)
        XCTAssertEqual(second.chunksWritten, 0)
        XCTAssertEqual(blob.downloadCount(seeded.objectKey), 1)
        XCTAssertEqual(blob.statCount(seeded.objectKey), 1)

        let changed = try replaceRemotePDF(fixture, blob: blob, seeded: seeded, token: "QUILLORESECOND")
        let third = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder(), blobStore: blob)
        XCTAssertEqual(third.remoteIndexed, 1)
        XCTAssertEqual(blob.downloadCount(seeded.objectKey), 2)
        let replaced = try chunkText(fixture, attachment: "ATTR")
        XCTAssertTrue(replaced.contains("QUILLORESECOND"))
        XCTAssertFalse(replaced.contains("QUILLORETOKEN"))
        XCTAssertEqual(try attachmentSnapshot(fixture, key: "ATTR").localState, "missing")
        XCTAssertNotEqual(changed, seeded.sha256)
    }

    func testOneRemoteFailureDoesNotBlockTheOtherAndRetries() async throws {
        let fixture = try makeVault()
        let blob = MemoryBlobStore()
        let good = try seedRemotePDF(fixture, blob: blob, item: "GOODITEM", attachment: "GOODATT", token: "QUILLOREGOOD")
        let bad = try seedRemotePDF(fixture, blob: blob, item: "BADITEM", attachment: "BADATT", token: "QUILLOREBAD")
        blob.failKeys = [bad.objectKey]

        let first = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder(), blobStore: blob)
        XCTAssertEqual(first.remoteIndexed, 1)
        XCTAssertEqual(first.remoteFailed, 1)
        XCTAssertEqual(Set(first.failed.map(\.attachmentKey)), ["BADATT"])
        XCTAssertEqual(first.failed.map(\.phase), ["remote"])
        XCTAssertTrue(try chunkText(fixture, attachment: "GOODATT").contains("QUILLOREGOOD"))
        XCTAssertEqual(try chunkText(fixture, attachment: "BADATT"), "")
        XCTAssertEqual(try attachmentSnapshot(fixture, key: "GOODATT").localState, "missing")
        XCTAssertEqual(try attachmentSnapshot(fixture, key: "BADATT").localState, "missing")

        blob.failKeys = []
        let second = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder(), blobStore: blob)
        XCTAssertEqual(second.remoteFailed, 0)
        XCTAssertEqual(second.remoteIndexed, 1)
        XCTAssertEqual(second.remoteSkipped, 1)
        XCTAssertEqual(blob.downloadCount(good.objectKey), 1)
        XCTAssertEqual(blob.downloadCount(bad.objectKey), 2)
        XCTAssertTrue(try chunkText(fixture, attachment: "BADATT").contains("QUILLOREBAD"))
        XCTAssertEqual(files(under: fetchDirectory(fixture)), [])
    }

    func testLocalOnlyDoesNotDownload() async throws {
        let fixture = try makeVault()
        let blob = MemoryBlobStore()
        let seeded = try seedRemotePDF(fixture, blob: blob, item: "ITEML", attachment: "ATTL", token: "QUILLORETOKEN")
        let report = try await LibraryIndex(store: fixture.store).run(
            localOnly: true,
            embedder: HashEmbedder(),
            blobStore: blob
        )
        XCTAssertEqual(report.remoteIndexed, 0)
        XCTAssertEqual(report.remoteSkipped, 0)
        XCTAssertEqual(report.indexedAttachments, 0)
        XCTAssertEqual(report.remoteSkipReason, "local-only")
        XCTAssertEqual(blob.downloads, [])
        XCTAssertEqual(blob.stats, [])
        XCTAssertEqual(try chunkText(fixture, attachment: "ATTL"), "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: seeded.libraryFile.storagePath))
        let json = try StableJSON.string(from: report.jsonObject(), pretty: false)
        XCTAssertTrue(json.contains("\"remote_skip_reason\":\"local-only\""))
    }

    func testRebuildKeepsUnfetchableVectorsAndRefetchesAvailableOnes() async throws {
        let fixture = try makeVault()
        let blob = MemoryBlobStore()
        let kept = try seedRemotePDF(fixture, blob: blob, item: "KEEPITEM", attachment: "KEEPATT", token: "QUILLOREKEEP")
        let live = try seedRemotePDF(fixture, blob: blob, item: "LIVEITEM", attachment: "LIVEATT", token: "QUILLORELIVE")
        _ = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder(), blobStore: blob)
        let keptBefore = try chunkIDs(fixture, attachment: "KEEPATT")
        XCTAssertFalse(keptBefore.isEmpty)

        blob.failKeys = [kept.objectKey]
        let blocked = try await LibraryIndex(store: fixture.store).run(
            rebuild: true,
            embedder: HashEmbedder(),
            blobStore: blob
        )
        XCTAssertEqual(blocked.remoteIndexed, 1)
        XCTAssertEqual(blocked.remoteFailed, 1)
        XCTAssertEqual(try chunkIDs(fixture, attachment: "KEEPATT"), keptBefore)
        XCTAssertTrue(try chunkText(fixture, attachment: "KEEPATT").contains("QUILLOREKEEP"))
        XCTAssertTrue(try chunkText(fixture, attachment: "LIVEATT").contains("QUILLORELIVE"))
        XCTAssertGreaterThan(blob.downloadCount(live.objectKey), 1)

        let offline = try await LibraryIndex(store: fixture.store).run(
            rebuild: true,
            localOnly: true,
            embedder: HashEmbedder(),
            blobStore: blob
        )
        XCTAssertEqual(offline.remoteSkipReason, "local-only")
        XCTAssertEqual(offline.remoteIndexed, 0)
        XCTAssertEqual(try chunkIDs(fixture, attachment: "KEEPATT"), keptBefore)
        XCTAssertTrue(try chunkText(fixture, attachment: "LIVEATT").contains("QUILLORELIVE"))

        blob.failKeys = []
        _ = try replaceRemotePDF(fixture, blob: blob, seeded: live, token: "QUILLOREFETCH")
        let refreshed = try await LibraryIndex(store: fixture.store).run(
            rebuild: true,
            embedder: HashEmbedder(),
            blobStore: blob
        )
        XCTAssertEqual(refreshed.remoteIndexed, 2)
        XCTAssertEqual(refreshed.remoteFailed, 0)
        XCTAssertTrue(try chunkText(fixture, attachment: "LIVEATT").contains("QUILLOREFETCH"))
        XCTAssertFalse(try chunkText(fixture, attachment: "LIVEATT").contains("QUILLORELIVE"))
        XCTAssertTrue(try chunkText(fixture, attachment: "KEEPATT").contains("QUILLOREKEEP"))
    }

    func testOrphansAndDeletedItemsAreRemoved() async throws {
        let fixture = try makeVault()
        try insertBareItem(fixture, item: "ORPHITEM", attachment: "ORPHATT", folder: "library/ORPHITEM")
        try insertBareItem(fixture, item: "GONEITEM", attachment: "GONEATT", folder: "library/GONEITEM")
        try fixture.store.database.write { database in
            try insertChunk(database, item: "ORPHITEM", attachment: "ORPHATT", text: "orphan body")
            try insertChunk(database, item: "GONEITEM", attachment: "GONEATT", text: "gone body")
            try insertIndexRow(database, attachment: "ORPHATT")
            try insertIndexRow(database, attachment: "GONEATT")
        }
        let path = fixture.root.appendingPathComponent(".quillore/library.sqlite")
        var configuration = Configuration()
        configuration.foreignKeysEnabled = false
        let raw = try DatabaseQueue(path: path.storagePath, configuration: configuration)
        try await raw.write { database in
            try database.execute(sql: "PRAGMA foreign_keys = OFF")
            try database.execute(sql: "DELETE FROM attachments WHERE zotero_key = 'ORPHATT'")
            try database.execute(sql: "DELETE FROM items WHERE zotero_key = 'GONEITEM'")
        }
        XCTAssertEqual(try chunkText(fixture, attachment: "ORPHATT"), "orphan body")
        XCTAssertEqual(try chunkText(fixture, attachment: "GONEATT"), "gone body")

        _ = try await LibraryIndex(store: fixture.store).run(embedder: ExplodingEmbedder())
        XCTAssertEqual(try chunkText(fixture, attachment: "ORPHATT"), "")
        XCTAssertEqual(try chunkText(fixture, attachment: "GONEATT"), "")
        let indexRows = try fixture.store.database.read { database in
            try Int.fetchOne(
                database,
                sql: "SELECT COUNT(*) FROM attachment_index WHERE attachment_key IN ('ORPHATT', 'GONEATT')"
            ) ?? 0
        }
        XCTAssertEqual(indexRows, 0)
    }

    func testSearchStillFindsEvictedPDF() async throws {
        let fixture = try makeVault()
        let relative = "library/EVICT/paper.pdf"
        let file = fixture.root.appendingPathComponent(relative)
        try writePDF(at: file, pages: [pageText("QUILLOREEVICT")])
        try insertBareItem(fixture, item: "EVICT", attachment: "EVICTATT", folder: "library/EVICT", sha256: nil, localState: "present")
        let embedder = FixedEmbedder(vector: [1, 0])
        let indexed = try await LibraryIndex(store: fixture.store).run(embedder: embedder)
        XCTAssertGreaterThan(indexed.chunksWritten, 0)
        let before = try QuilloreSearch.search(query: "evict", in: fixture.store, embedder: embedder, mode: .semantic, top: 5)
        XCTAssertEqual(before.results.map(\.itemKey), ["EVICT"])

        try FileManager.default.removeItem(at: file)
        try fixture.store.database.write { database in
            try database.execute(sql: "UPDATE attachments SET local_state = 'missing' WHERE zotero_key = 'EVICTATT'")
        }
        let rebuilt = try await LibraryIndex(store: fixture.store).run(rebuild: true, localOnly: true, embedder: embedder)
        XCTAssertEqual(rebuilt.localIndexed, 0)
        XCTAssertEqual(rebuilt.remoteIndexed, 0)
        XCTAssertGreaterThan(try chunkIDs(fixture, attachment: "EVICTATT").count, 0)
        let after = try QuilloreSearch.search(query: "evict", in: fixture.store, embedder: embedder, mode: .semantic, top: 5)
        XCTAssertEqual(after.results.map(\.itemKey), ["EVICT"])
    }

    func testOldLibraryGainsAttachmentIndexWithoutReembedding() async throws {
        let fixture = try makeVault()
        let relative = "library/OLD/paper.pdf"
        let file = fixture.root.appendingPathComponent(relative)
        try writePDF(at: file, pages: [pageText("QUILLOREOLD")])
        try insertBareItem(fixture, item: "OLD", attachment: "OLDATT", folder: "library/OLD", sha256: "legacy-sha", localState: "present")
        try fixture.store.database.write { database in
            try insertChunk(database, item: "OLD", attachment: "OLDATT", text: "kept legacy chunk", sha: "legacy-sha")
            try database.execute(sql: "DROP TABLE attachment_index")
            try database.execute(sql: "PRAGMA user_version = 0")
        }
        let missing = try fixture.store.database.read { database in
            try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'attachment_index'") ?? 0
        }
        XCTAssertEqual(missing, 0)

        let reopened = try LibraryStore(vaultRoot: fixture.root)
        let created = try reopened.database.read { database in
            try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'attachment_index'") ?? 0
        }
        XCTAssertEqual(created, 1)
        let report = try await LibraryIndex(store: reopened).run(embedder: ExplodingEmbedder())
        XCTAssertEqual(report.indexedAttachments, 0)
        XCTAssertEqual(report.localSkipped, 1)
        XCTAssertEqual(report.chunksWritten, 0)
        XCTAssertEqual(try chunkText(reopenedStore: reopened, attachment: "OLDATT"), "kept legacy chunk")
        let recorded = try reopened.database.read { database in
            try Row.fetchOne(database, sql: "SELECT content_sha256, embedder_id FROM attachment_index WHERE attachment_key = 'OLDATT'")
        }
        let sha: String = try XCTUnwrap(recorded?["content_sha256"])
        let model: String = try XCTUnwrap(recorded?["embedder_id"])
        XCTAssertEqual(sha, "legacy-sha")
        XCTAssertEqual(model, ExplodingEmbedder().embedderID)
    }

    func testMultipleLegacyAttachmentsBackfillInSingleWriteTransaction() async throws {
        let fixture = try makeVault()
        let blob = MemoryBlobStore()

        for index in 1...2 {
            let itemKey = "OLDL\(index)"
            let attKey = "OLDLATT\(index)"
            let sha = "legacy-local-sha-\(index)"
            let file = fixture.root.appendingPathComponent("library/\(itemKey)/paper.pdf")
            try writePDF(at: file, pages: [pageText("QUILLOREOLDLOCAL\(index)")])
            try insertBareItem(
                fixture,
                item: itemKey,
                attachment: attKey,
                folder: "library/\(itemKey)",
                sha256: sha,
                localState: "present"
            )
            try fixture.store.database.write { database in
                try insertChunk(database, item: itemKey, attachment: attKey, text: "kept local legacy \(index)", sha: sha)
            }
        }

        var remoteSHAs: [String: String] = [:]
        for index in 1...2 {
            let itemKey = "OLDR\(index)"
            let attKey = "OLDRATT\(index)"
            let seeded = try seedRemotePDF(fixture, blob: blob, item: itemKey, attachment: attKey, token: "QUILLOREOLDREMOTE\(index)")
            remoteSHAs[attKey] = seeded.sha256
            try fixture.store.database.write { database in
                try insertChunk(database, item: itemKey, attachment: attKey, text: "kept remote legacy \(index)", sha: seeded.sha256)
            }
        }

        try fixture.store.database.write { database in
            try database.execute(sql: "DROP TABLE attachment_index")
            try database.execute(sql: "PRAGMA user_version = 0")
        }

        let recorder = RemoteIndexSQLRecorder()
        let reopened = try LibraryStore(vaultRoot: fixture.root, sqlObserver: { sql in
            recorder.record(sql)
        })
        recorder.reset()

        let writeGenerationBefore = reopened.database.writeGeneration
        let report = try await LibraryIndex(store: reopened).run(embedder: ExplodingEmbedder(), blobStore: blob)

        XCTAssertEqual(report.indexedAttachments, 0)
        XCTAssertEqual(report.localSkipped, 2)
        XCTAssertEqual(report.remoteSkipped, 2)
        XCTAssertEqual(report.skippedUnchanged, 4)
        XCTAssertEqual(report.chunksWritten, 0)
        XCTAssertTrue(blob.downloads.isEmpty)
        XCTAssertTrue(blob.stats.isEmpty)
        XCTAssertEqual(
            reopened.database.writeGeneration,
            writeGenerationBefore + 2,
            "Expected exactly 2 write transactions (deleteOrphans + 1 batched backfill flush)"
        )

        let statements = recorder.snapshot()
        let attachmentIndexInserts = statements.filter {
            $0.localizedCaseInsensitiveContains("INSERT INTO attachment_index")
        }
        let beginImmediateStatements = statements.filter {
            $0.localizedCaseInsensitiveContains("BEGIN IMMEDIATE")
        }
        XCTAssertEqual(attachmentIndexInserts.count, 4, "Expected 4 backfilled attachment_index rows, got: \(statements)")
        XCTAssertEqual(beginImmediateStatements.count, 2, "Expected 2 write transactions (deleteOrphans + single backfill batch), got: \(statements)")

        let expectedHashes: [String: String] = [
            "OLDLATT1": "legacy-local-sha-1",
            "OLDLATT2": "legacy-local-sha-2",
            "OLDRATT1": try XCTUnwrap(remoteSHAs["OLDRATT1"]),
            "OLDRATT2": try XCTUnwrap(remoteSHAs["OLDRATT2"]),
        ]
        for (attKey, expectedSHA) in expectedHashes {
            let recorded = try reopened.database.read { database in
                try Row.fetchOne(
                    database,
                    sql: "SELECT content_sha256, embedder_id FROM attachment_index WHERE attachment_key = ?",
                    arguments: [attKey]
                )
            }
            let sha: String = try XCTUnwrap(recorded?["content_sha256"])
            let model: String = try XCTUnwrap(recorded?["embedder_id"])
            XCTAssertEqual(sha, expectedSHA)
            XCTAssertEqual(model, ExplodingEmbedder().embedderID)
        }

        let writeGenerationAfterFirst = reopened.database.writeGeneration
        let second = try await LibraryIndex(store: reopened).run(embedder: ExplodingEmbedder(), blobStore: blob)
        XCTAssertEqual(second.skippedUnchanged, 4)
        XCTAssertEqual(
            reopened.database.writeGeneration,
            writeGenerationAfterFirst + 1,
            "Expected second pass to skip backfill write transaction when pending buffer is empty"
        )
    }

    func testLegacyAttachmentWithMultipleDistinctHashesReindexesInsteadOfBackfilling() async throws {
        let fixture = try makeVault()
        let file = fixture.root.appendingPathComponent("library/AMBIG/paper.pdf")
        try writePDF(at: file, pages: [pageText("QUILLOREAMBIG")])
        try insertBareItem(
            fixture,
            item: "AMBIG",
            attachment: "AMBIGATT",
            folder: "library/AMBIG",
            sha256: "legacy-a",
            localState: "present"
        )
        try fixture.store.database.write { database in
            try insertChunk(database, item: "AMBIG", attachment: "AMBIGATT", text: "chunk one", sha: "legacy-a")
            let blob = VectorMath.float32Data(VectorMath.l2Normalize([1, 0]))
            try database.execute(
                sql: """
                INSERT INTO chunks (
                    chunk_id, item_key, attachment_key, attachment_sha256,
                    page_num, chunk_index, text_content, embedding
                ) VALUES ('chunk-AMBIGATT-2', 'AMBIG', 'AMBIGATT', 'legacy-b', 1, 1, 'chunk two', ?)
                """,
                arguments: [blob]
            )
        }

        let report = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder())
        XCTAssertEqual(report.indexedAttachments, 1)
        XCTAssertEqual(report.skippedUnchanged, 0)
        XCTAssertGreaterThan(report.chunksWritten, 0)
        let recorded = try fixture.store.database.read { database in
            try Row.fetchOne(
                database,
                sql: "SELECT content_sha256, embedder_id FROM attachment_index WHERE attachment_key = 'AMBIGATT'"
            )
        }
        let sha: String = try XCTUnwrap(recorded?["content_sha256"])
        let model: String = try XCTUnwrap(recorded?["embedder_id"])
        XCTAssertEqual(sha, "legacy-a")
        XCTAssertEqual(model, HashEmbedder().embedderID)
    }

    func testRemoteDownloadsStayWithinTwo() async throws {
        let fixture = try makeVault()
        let blob = MemoryBlobStore()
        blob.delayNanoseconds = 150_000_000
        _ = try seedRemotePDF(fixture, blob: blob, item: "C1", attachment: "A1", token: "QUILLOREONE")
        _ = try seedRemotePDF(fixture, blob: blob, item: "C2", attachment: "A2", token: "QUILLORETWO")
        _ = try seedRemotePDF(fixture, blob: blob, item: "C3", attachment: "A3", token: "QUILLORETHREE")
        let report = try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder(), blobStore: blob)
        XCTAssertEqual(report.remoteIndexed, 3)
        XCTAssertLessThanOrEqual(blob.maxInFlight, 2)
        XCTAssertGreaterThanOrEqual(blob.maxInFlight, 2)
        XCTAssertEqual(files(under: fetchDirectory(fixture)), [])
    }

    func testCancellationStopsRemoteDownloads() async throws {
        let fixture = try makeVault()
        let blob = HangingBlobStore()
        _ = try seedRemotePDF(fixture, blob: blob, item: "SLOW", attachment: "SLOWATT", token: "QUILLORESLOW")
        let task = Task {
            try await LibraryIndex(store: fixture.store).run(embedder: HashEmbedder(), blobStore: blob)
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
        }
        XCTAssertEqual(files(under: fetchDirectory(fixture)), [])
        XCTAssertEqual(try attachmentSnapshot(fixture, key: "SLOWATT").localState, "missing")
    }

    func testMaterializerPeekDoesNotPromoteOrTouchAccessTime() async throws {
        let fixture = try makeVault()
        let relative = "library/PEEK/paper.pdf"
        let file = fixture.root.appendingPathComponent(relative)
        try writePDF(at: file, pages: [pageText("QUILLOREPEEK")])
        try insertBareItem(fixture, item: "PEEK", attachment: "PEEKATT", folder: "library/PEEK", sha256: "peek", localState: "missing")
        let materializer = AttachmentMaterializer(
            vaultRoot: fixture.root,
            store: MemoryBlobStore()
        )
        let found = await materializer.localFileIfPresentOrInflight(attachmentKey: "PEEKATT")
        XCTAssertEqual(found?.storagePath, file.storagePath)
        let row = try attachmentSnapshot(fixture, key: "PEEKATT")
        XCTAssertEqual(row.localState, "missing")
        XCTAssertNil(row.lastAccessed)
    }

    private struct Fixture {
        var root: URL
        var store: LibraryStore
    }

    private struct Seeded {
        var objectKey: String
        var sha256: String
        var libraryFile: URL
        var itemKey: String
        var attachmentKey: String
    }

    private struct AttachmentSnapshot: Equatable {
        var localState: String
        var relativePath: String
        var sha256: String?
        var lastAccessed: Int64?
        var remoteBackend: String?
    }

    private func makeVault() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-remote-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return Fixture(root: root, store: try LibraryStore(vaultRoot: root))
    }

    private func fetchDirectory(_ fixture: Fixture) -> URL {
        fixture.root
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("tmp", isDirectory: true)
            .appendingPathComponent("index-fetch", isDirectory: true)
    }

    @discardableResult
    private func seedRemotePDF(
        _ fixture: Fixture,
        blob: any ObjectSeeding,
        item: String,
        attachment: String,
        token: String
    ) throws -> Seeded {
        let relative = "library/\(item)/paper.pdf"
        let scratch = fixture.root.appendingPathComponent(".scratch-\(UUID().uuidString).pdf")
        try writePDF(at: scratch, pages: [pageText(token)])
        let data = try Data(contentsOf: scratch)
        let sha = try ContentHash.sha256Hex(file: scratch)
        try FileManager.default.removeItem(at: scratch)
        blob.put(objectKey: relative, data: data, sha256: sha)
        try insertBareItem(
            fixture,
            item: item,
            attachment: attachment,
            folder: "library/\(item)",
            sha256: nil,
            localState: "missing",
            extra: "quillore_sha256: \(sha)",
            remoteObjectKey: relative
        )
        return Seeded(
            objectKey: relative,
            sha256: sha,
            libraryFile: fixture.root.appendingPathComponent(relative),
            itemKey: item,
            attachmentKey: attachment
        )
    }

    @discardableResult
    private func replaceRemotePDF(
        _ fixture: Fixture,
        blob: MemoryBlobStore,
        seeded: Seeded,
        token: String
    ) throws -> String {
        let scratch = fixture.root.appendingPathComponent(".scratch-\(UUID().uuidString).pdf")
        try writePDF(at: scratch, pages: [pageText(token)])
        let data = try Data(contentsOf: scratch)
        let sha = try ContentHash.sha256Hex(file: scratch)
        try FileManager.default.removeItem(at: scratch)
        blob.put(objectKey: seeded.objectKey, data: data, sha256: sha)
        try fixture.store.database.write { database in
            try database.execute(
                sql: "UPDATE items SET extra = ? WHERE zotero_key = ?",
                arguments: ["quillore_sha256: \(sha)", seeded.itemKey]
            )
        }
        return sha
    }

    private func insertBareItem(
        _ fixture: Fixture,
        item: String,
        attachment: String,
        folder: String,
        sha256: String? = nil,
        localState: String = "missing",
        extra: String? = nil,
        remoteObjectKey: String? = nil
    ) throws {
        try fixture.store.database.write { database in
            try database.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year, folder_rel_path, extra,
                    raw_zotero_json, created_at, updated_at
                ) VALUES (?, 'conferencePaper', ?, '[]', 2024, ?, ?, '{}', 1, 1)
                """,
                arguments: [item, item, folder, extra]
            )
            try database.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, sha256, local_state,
                    remote_backend, remote_object_key, updated_at
                ) VALUES (?, ?, 'paper.pdf', 'application/pdf', ?, ?, ?, ?, ?, 1)
                """,
                arguments: [
                    attachment,
                    item,
                    folder + "/paper.pdf",
                    sha256,
                    localState,
                    remoteObjectKey == nil ? nil : "memory",
                    remoteObjectKey,
                ]
            )
        }
    }

    private func insertChunk(_ database: Database, item: String, attachment: String, text: String, sha: String = "stored") throws {
        let blob = VectorMath.float32Data(VectorMath.l2Normalize([1, 0]))
        try database.execute(
            sql: """
            INSERT INTO chunks (
                chunk_id, item_key, attachment_key, attachment_sha256,
                page_num, chunk_index, text_content, embedding
            ) VALUES (?, ?, ?, ?, 1, 0, ?, ?)
            """,
            arguments: ["chunk-\(attachment)", item, attachment, sha, text, blob]
        )
    }

    private func insertIndexRow(_ database: Database, attachment: String) throws {
        try database.execute(
            sql: """
            INSERT INTO attachment_index (attachment_key, content_sha256, embedder_id, indexed_at)
            VALUES (?, 'stored', 'test', 1)
            """,
            arguments: [attachment]
        )
    }

    private func attachmentSnapshot(_ fixture: Fixture, key: String) throws -> AttachmentSnapshot {
        try fixture.store.database.read { database in
            let row = try XCTUnwrap(Row.fetchOne(database, sql: "SELECT local_state, rel_path, sha256, last_accessed_at, remote_backend FROM attachments WHERE zotero_key = ?", arguments: [key]))
            let sha: String? = row["sha256"]
            let accessed: Int64? = row["last_accessed_at"]
            let backend: String? = row["remote_backend"]
            return AttachmentSnapshot(
                localState: row["local_state"],
                relativePath: row["rel_path"],
                sha256: sha,
                lastAccessed: accessed,
                remoteBackend: backend
            )
        }
    }

    private func chunkText(_ fixture: Fixture, attachment: String) throws -> String {
        try chunkText(reopenedStore: fixture.store, attachment: attachment)
    }

    private func chunkText(reopenedStore store: LibraryStore, attachment: String) throws -> String {
        try store.database.read { database in
            try String.fetchAll(
                database,
                sql: "SELECT text_content FROM chunks WHERE attachment_key = ? ORDER BY page_num, chunk_index",
                arguments: [attachment]
            ).joined(separator: "\n")
        }
    }

    private func chunkIDs(_ fixture: Fixture, attachment: String) throws -> [String] {
        try fixture.store.database.read { database in
            try String.fetchAll(
                database,
                sql: "SELECT chunk_id FROM chunks WHERE attachment_key = ? ORDER BY chunk_id",
                arguments: [attachment]
            )
        }
    }

    private func files(under root: URL) -> [String] {
        guard FileManager.default.fileExists(atPath: root.storagePath) else { return [] }
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return []
        }
        var found: [String] = []
        for case let url as URL in enumerator {
            var isDirectory = ObjCBool(false)
            if FileManager.default.fileExists(atPath: url.storagePath, isDirectory: &isDirectory), !isDirectory.boolValue {
                found.append(url.storagePath)
            }
        }
        return found.sorted()
    }

    private func symlinks(under root: URL) -> [String] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) else {
            return []
        }
        var found: [String] = []
        for case let url as URL in enumerator {
            if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
                found.append(url.storagePath)
            }
        }
        return found.sorted()
    }

    private func pageText(_ token: String) -> String {
        token + " " + String(repeating: "entropy minimization ", count: 8)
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

private final class RefusingTransport: HTTPTransport, @unchecked Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        throw BlobStoreError.io("refusing network")
    }
}

private final class MemoryBlobStore: BlobStore, @unchecked Sendable {
    struct Object {
        var data: Data
        var sha256: String
    }

    var backendKind: String { "memory" }
    var delayNanoseconds: UInt64 = 0
    var failKeys: Set<String> = []
    private(set) var downloads: [String] = []
    private(set) var stats: [String] = []
    private(set) var destinations: [String] = []
    private(set) var maxInFlight = 0
    private var objects: [String: Object] = [:]
    private var inFlight = 0
    private let lock = NSLock()

    func put(objectKey: String, data: Data, sha256: String) {
        lock.lock()
        objects[objectKey] = Object(data: data, sha256: sha256.lowercased())
        lock.unlock()
    }

    func downloadCount(_ key: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return downloads.filter { $0 == key }.count
    }

    func statCount(_ key: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return stats.filter { $0 == key }.count
    }

    func healthCheck() async throws {}

    func stat(objectKey: String, providerId: String?) async throws -> BlobDescriptor? {
        let object = lookup(objectKey)
        guard let object else { return nil }
        return BlobDescriptor(
            objectKey: objectKey,
            sizeBytes: Int64(object.data.count),
            etag: nil,
            sha256: object.sha256,
            providerId: providerId,
            modifiedAt: nil
        )
    }

    func put(localURL: URL, objectKey: String, contentType: String, sha256: String, onProgress: (@Sendable (BlobTransferProgress) -> Void)?) async throws -> BlobDescriptor {
        let data = try Data(contentsOf: localURL)
        put(objectKey: objectKey, data: data, sha256: sha256)
        return BlobDescriptor(objectKey: objectKey, sizeBytes: Int64(data.count), etag: nil, sha256: sha256, providerId: nil, modifiedAt: nil)
    }

    func get(objectKey: String, providerId: String?, to localURL: URL, onProgress: (@Sendable (BlobTransferProgress) -> Void)?) async throws -> BlobDescriptor {
        let object = beginGet(objectKey: objectKey, destination: localURL)
        defer { endGet() }
        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        try Task.checkCancellation()
        guard !failKeys.contains(objectKey) else {
            throw BlobStoreError.io("download failed")
        }
        guard let object else {
            throw BlobStoreError.objectNotFound(objectKey: objectKey)
        }
        try object.data.write(to: localURL)
        onProgress?(BlobTransferProgress(bytesCompleted: Int64(object.data.count), totalBytes: Int64(object.data.count)))
        return BlobDescriptor(
            objectKey: objectKey,
            sizeBytes: Int64(object.data.count),
            etag: nil,
            sha256: object.sha256,
            providerId: providerId,
            modifiedAt: nil
        )
    }

    func move(from oldKey: String, providerId: String?, to newKey: String) async throws -> BlobDescriptor {
        throw BlobStoreError.io("move unused")
    }

    func delete(objectKey: String, providerId: String?) async throws {}

    func list(prefix: String) async throws -> [BlobDescriptor] { [] }

    private func lookup(_ objectKey: String) -> Object? {
        lock.lock()
        defer { lock.unlock() }
        stats.append(objectKey)
        return objects[objectKey]
    }

    private func beginGet(objectKey: String, destination: URL) -> Object? {
        lock.lock()
        defer { lock.unlock() }
        downloads.append(objectKey)
        destinations.append(destination.storagePath)
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        return objects[objectKey]
    }

    private func endGet() {
        lock.lock()
        inFlight -= 1
        lock.unlock()
    }
}

private protocol ObjectSeeding: BlobStore {
    func put(objectKey: String, data: Data, sha256: String)
}

extension MemoryBlobStore: ObjectSeeding {}

private final class HangingBlobStore: BlobStore, @unchecked Sendable {
    struct Object {
        var data: Data
        var sha256: String
    }

    var backendKind: String { "hanging" }
    private var objects: [String: Object] = [:]
    private let lock = NSLock()

    func put(objectKey: String, data: Data, sha256: String) {
        lock.lock()
        objects[objectKey] = Object(data: data, sha256: sha256.lowercased())
        lock.unlock()
    }

    private func lookup(_ objectKey: String) -> Object? {
        lock.lock()
        defer { lock.unlock() }
        return objects[objectKey]
    }

    func healthCheck() async throws {}

    func stat(objectKey: String, providerId: String?) async throws -> BlobDescriptor? {
        let object = lookup(objectKey)
        guard let object else { return nil }
        return BlobDescriptor(
            objectKey: objectKey,
            sizeBytes: Int64(object.data.count),
            etag: nil,
            sha256: object.sha256,
            providerId: providerId,
            modifiedAt: nil
        )
    }

    func put(localURL: URL, objectKey: String, contentType: String, sha256: String, onProgress: (@Sendable (BlobTransferProgress) -> Void)?) async throws -> BlobDescriptor {
        throw BlobStoreError.io("put unused")
    }

    func get(objectKey: String, providerId: String?, to localURL: URL, onProgress: (@Sendable (BlobTransferProgress) -> Void)?) async throws -> BlobDescriptor {
        try await Task.sleep(nanoseconds: 2_000_000_000)
        throw BlobStoreError.io("should have cancelled")
    }

    func move(from oldKey: String, providerId: String?, to newKey: String) async throws -> BlobDescriptor {
        throw BlobStoreError.io("move unused")
    }

    func delete(objectKey: String, providerId: String?) async throws {}

    func list(prefix: String) async throws -> [BlobDescriptor] { [] }
}

extension HangingBlobStore: ObjectSeeding {}

private final class RemoteIndexSQLRecorder: @unchecked Sendable {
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
