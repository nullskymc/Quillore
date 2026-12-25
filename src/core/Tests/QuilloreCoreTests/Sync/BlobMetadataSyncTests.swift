import Foundation
import GRDB
import Testing
@testable import QuilloreCore

@Suite("BlobMetadataSync")
struct BlobMetadataSyncTests {
    private func makeVault(_ name: String) throws -> (root: URL, store: LibraryStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-meta-sync-\(name)-\(UUID().uuidString)", isDirectory: true)
        try EmptyLibrary.create(at: dir)
        let store = try LibraryStore(vaultRoot: dir)
        return (dir, store)
    }

    private func makeBlobStore() throws -> (dir: URL, store: LocalBlobStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-meta-blob-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, try LocalBlobStore(directory: dir))
    }

    private final class StepClock: SyncClock, @unchecked Sendable {
        private var current: Date
        init(start: TimeInterval = 1_765_850_000) {
            self.current = Date(timeIntervalSince1970: start)
        }
        func advance(_ seconds: TimeInterval) {
            current = current.addingTimeInterval(seconds)
        }
        func now() -> Date { current }
    }

    @Test("HLC ticks monotonically and advances on remote observation")
    func hlcOrdering() {
        let t0 = Date(timeIntervalSince1970: 1_765_850_000)
        let a1 = HybridLogicalClock.tick(last: nil, now: t0, deviceID: "devA")
        let a2 = HybridLogicalClock.tick(last: a1, now: t0, deviceID: "devA")
        #expect(a1 < a2)

        let future = Date(timeIntervalSince1970: 1_765_850_100)
        let b1 = HybridLogicalClock.tick(last: nil, now: future, deviceID: "devB")
        let a3 = HybridLogicalClock.observe(last: a2, remote: b1, now: t0, deviceID: "devA")
        #expect(b1 < a3)
    }

    @Test("Bootstrap snapshot on Device A syncs full metadata, collections, attachments, and annotations to cold Device B")
    func bootstrapAndColdPull() async throws {
        let (dirA, storeA) = try makeVault("A")
        let (dirB, storeB) = try makeVault("B")
        let (blobDir, blob) = try makeBlobStore()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
            try? FileManager.default.removeItem(at: blobDir)
        }

        let clock = StepClock()
        let rootCol = try storeA.createCollection(name: "Vision", parentKey: nil)
        let childCol = try storeA.createCollection(name: "TTA", parentKey: rootCol.key)
        let itemKey = try storeA.createItem(CreateItemInput(
            itemType: "conferencePaper",
            title: "Tent: Fully Test-Time Adaptation",
            authors: ["Dequan Wang", "Evan Shelhamer"],
            year: 2021,
            venue: "ICLR",
            doi: "10.48550/arXiv.2006.10726",
            arxivID: "2006.10726",
            abstract: "Test-time entropy minimization.",
            collectionKeys: [childCol.key],
            tags: ["tta", "vision"]
        ))

        // Add a local PDF attachment and an annotation
        let pdfFile = dirA.appendingPathComponent("sample.pdf")
        try Data("%PDF-1.4\n%%EOF\n".utf8).write(to: pdfFile)
        let attachmentKey = try storeA.attachLocalPDF(itemKey: itemKey, sourceURL: pdfFile)
        let annStoreA = AnnotationStore(library: storeA)
        let ann = try annStoreA.create(
            attachmentKey: attachmentKey,
            type: "highlight",
            color: "#ffd400",
            pageIndex: 0,
            rects: [[10, 20, 100, 35]],
            text: "entropy minimization",
            comment: "Key insight",
            pageLabel: "1"
        )

        // Device A pushes initial snapshot
        let reportA = try await BlobMetadataSync.sync(vaultRoot: dirA, store: blob, clock: clock)
        #expect(reportA.snapshotUploaded)
        #expect(reportA.pushed >= 5)

        // Device B cold-starts and pulls
        clock.advance(5)
        let reportB = try await BlobMetadataSync.sync(vaultRoot: dirB, store: blob, clock: clock)
        #expect(reportB.snapshotDownloaded)
        #expect(reportB.pulled.collections == 2)
        #expect(reportB.pulled.items == 1)
        #expect(reportB.pulled.attachments == 1)
        #expect(reportB.pulled.annotations == 1)

        // Verify Device B state
        let detailB = try storeB.show(id: itemKey)
        #expect(detailB.title == "Tent: Fully Test-Time Adaptation")
        #expect(detailB.tags == ["tta", "vision"])
        #expect(detailB.collections.contains("Vision/TTA"))
        #expect(detailB.attachments.count == 1)
        #expect(detailB.attachments[0].localState == "missing")

        let annsB = try AnnotationStore(library: storeB).list(attachmentKey: attachmentKey)
        #expect(annsB.count == 1)
        #expect(annsB[0].key == ann.key)
        #expect(annsB[0].comment == "Key insight")
        #expect(annsB[0].text == "entropy minimization")
    }

    @Test("Incremental ops, updates, and tombstones propagate without resurrection")
    func incrementalAndDeletes() async throws {
        let (dirA, storeA) = try makeVault("A")
        let (dirB, storeB) = try makeVault("B")
        let (blobDir, blob) = try makeBlobStore()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
            try? FileManager.default.removeItem(at: blobDir)
        }

        let clock = StepClock()
        let itemKey = try storeA.createItem(CreateItemInput(
            itemType: "preprint",
            title: "Original Title",
            authors: ["Alice Smith"],
            year: 2025,
            tags: ["draft"]
        ))
        _ = try await BlobMetadataSync.sync(vaultRoot: dirA, store: blob, clock: clock)
        clock.advance(10)
        _ = try await BlobMetadataSync.sync(vaultRoot: dirB, store: blob, clock: clock)

        // Device B updates title and tags
        clock.advance(10)
        try storeB.updateItem(key: itemKey, patch: UpdateItemInput(title: "Revised Title"))
        _ = try storeB.organize(id: itemKey, addCollections: [], removeCollections: [], addTags: ["final"], removeTags: ["draft"])
        let pushB = try await BlobMetadataSync.sync(vaultRoot: dirB, store: blob, clock: clock)
        #expect(pushB.pushed == 1)
        #expect(pushB.localSeq == 1)

        // Device A pulls the op batch
        clock.advance(10)
        let pullA = try await BlobMetadataSync.sync(vaultRoot: dirA, store: blob, clock: clock)
        #expect(pullA.opsBatchesDownloaded == 1)
        let detailA = try storeA.show(id: itemKey)
        #expect(detailA.title == "Revised Title")
        #expect(detailA.tags == ["final"])

        // Device A deletes the item -> propagates to Device B and stays deleted
        clock.advance(10)
        try storeA.deleteItem(key: itemKey)
        _ = try await BlobMetadataSync.sync(vaultRoot: dirA, store: blob, clock: clock)

        clock.advance(10)
        let pullB = try await BlobMetadataSync.sync(vaultRoot: dirB, store: blob, clock: clock)
        #expect(pullB.pulled.deleted == 1)
        #expect(throws: LibraryError.self) {
            _ = try storeB.show(id: itemKey)
        }

        // Another round-trip sync does not resurrect the deleted item
        clock.advance(10)
        _ = try await BlobMetadataSync.sync(vaultRoot: dirA, store: blob, clock: clock)
        _ = try await BlobMetadataSync.sync(vaultRoot: dirB, store: blob, clock: clock)
        #expect(throws: LibraryError.self) {
            _ = try storeA.show(id: itemKey)
        }
    }

    @Test("Compaction folds ops into snapshot and prunes old op batches")
    func compactionAndColdDeviceC() async throws {
        let (dirA, storeA) = try makeVault("A")
        let (dirC, storeC) = try makeVault("C")
        let (blobDir, blob) = try makeBlobStore()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirC)
            try? FileManager.default.removeItem(at: blobDir)
        }

        let clock = StepClock()
        let k1 = try storeA.createItem(CreateItemInput(itemType: "preprint", title: "Paper 1", authors: ["Author A"], year: 2024))
        _ = try await BlobMetadataSync.sync(vaultRoot: dirA, store: blob, compactionThreshold: 3, clock: clock)

        // Push 3 incremental batches -> triggers compaction on batch 3
        for idx in 2...4 {
            clock.advance(5)
            _ = try storeA.createItem(CreateItemInput(itemType: "preprint", title: "Paper \(idx)", authors: ["Author \(idx)"], year: 2024))
            let rep = try await BlobMetadataSync.sync(vaultRoot: dirA, store: blob, compactionThreshold: 3, clock: clock)
            if idx == 4 {
                #expect(rep.snapshotUploaded)
                #expect(rep.opsBatchesCompacted == 3)
            }
        }

        let remainingOps = try await blob.list(prefix: BlobMetadataSync.opsPrefix)
        #expect(remainingOps.isEmpty)

        // Brand-new Device C cold-starts and gets all 4 items from the compacted snapshot alone
        clock.advance(5)
        let repC = try await BlobMetadataSync.sync(vaultRoot: dirC, store: blob, clock: clock)
        #expect(repC.snapshotDownloaded)
        #expect(repC.opsBatchesDownloaded == 0)
        #expect(repC.pulled.items == 4)
        #expect(try storeC.show(id: k1).title == "Paper 1")
    }

    @Test("Pull projects only affected items on single-item sync and zero items on collection-only sync")
    func pullProjectsOnlyAffectedItemsAndSkipsItemsOnCollectionOnlySync() async throws {
        let (dirA, storeA) = try makeVault("A")
        let (dirB, storeB) = try makeVault("B")
        let (blobDir, blob) = try makeBlobStore()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
            try? FileManager.default.removeItem(at: blobDir)
        }

        let clock = StepClock()
        let col = try storeA.createCollection(name: "Vision", parentKey: nil)
        let k1 = try storeA.createItem(CreateItemInput(
            itemType: "preprint",
            title: "First Paper",
            authors: ["Alice Smith"],
            year: 2024,
            collectionKeys: [col.key]
        ))
        let k2 = try storeA.createItem(CreateItemInput(
            itemType: "preprint",
            title: "Second Paper",
            authors: ["Bob Jones"],
            year: 2024,
            collectionKeys: [col.key]
        ))

        _ = try await BlobMetadataSync.sync(vaultRoot: dirA, store: blob, clock: clock)
        clock.advance(5)
        _ = try await BlobMetadataSync.sync(vaultRoot: dirB, store: blob, clock: clock)

        // Attach a local PDF on Device B for k1 so collection symlinks exist on disk.
        let k1Folder = try #require(try storeB.database.read { db in
            try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [k1])
        })
        let k2Folder = try #require(try storeB.database.read { db in
            try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [k2])
        })
        let pdfPath = dirB.appendingPathComponent(k1Folder).appendingPathComponent("paper.pdf")
        try Data("%PDF-1.4\n%%EOF\n".utf8).write(to: pdfPath)
        try storeB.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, local_state, updated_at
                ) VALUES ('ATTLOC01', ?, 'paper.pdf', 'application/pdf', ?, 'present', 1)
                """,
                arguments: [k1, k1Folder + "/paper.pdf"]
            )
        }
        _ = try VaultProjector(vaultRoot: dirB).project(store: storeB)

        // 1. Single-item mutation on Device A -> Device B pulls and only projects k1 (k2 meta.json stays untouched).
        let k2MetaURL = try VaultLayout(root: dirB).url(relativePath: k2Folder + "/meta.json")
        let sentinelSingle = "UNTOUCHED_SINGLE_ITEM_PULL"
        try Data(sentinelSingle.utf8).write(to: k2MetaURL)

        clock.advance(5)
        try storeA.updateItem(key: k1, patch: UpdateItemInput(title: "First Paper Revised"))
        _ = try await BlobMetadataSync.push(vaultRoot: dirA, store: blob, clock: clock)
        clock.advance(5)
        let singlePull = try await BlobMetadataSync.pull(vaultRoot: dirB, store: blob, clock: clock)
        #expect(singlePull.pulled.items == 1)
        #expect(try String(contentsOf: k2MetaURL, encoding: .utf8) == sentinelSingle)

        // 2. Collection-only mutation on Device A -> Device B pulls, updates collection symlink, touches zero item meta.json files.
        let k1FolderAfter = try #require(try storeB.database.read { db in
            try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [k1])
        })
        let k1MetaURL = try VaultLayout(root: dirB).url(relativePath: k1FolderAfter + "/meta.json")
        let sentinelColOnly = "UNTOUCHED_COLLECTION_ONLY_PULL"
        try Data(sentinelColOnly.utf8).write(to: k1MetaURL)
        try Data(sentinelColOnly.utf8).write(to: k2MetaURL)

        clock.advance(5)
        try storeA.renameCollection(key: col.key, name: "Vision Renamed")
        _ = try await BlobMetadataSync.push(vaultRoot: dirA, store: blob, clock: clock)
        clock.advance(5)
        let colPull = try await BlobMetadataSync.pull(vaultRoot: dirB, store: blob, clock: clock)
        #expect(colPull.pulled.collections == 1)
        #expect(colPull.pulled.items == 0)
        #expect(try String(contentsOf: k1MetaURL, encoding: .utf8) == sentinelColOnly)
        #expect(try String(contentsOf: k2MetaURL, encoding: .utf8) == sentinelColOnly)
        let renamedColDir = VaultLayout(root: dirB).collectionsDirectoryURL.appendingPathComponent("Vision Renamed", isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: renamedColDir.storagePath))
    }

    @Test("Pull downloads pending op batches concurrently within concurrency bound and applies deterministically")
    func boundedConcurrentOpBatchPullAndDeterministicOrder() async throws {
        let (dirA, storeA) = try makeVault("A")
        let (dirB, storeB) = try makeVault("B")
        let (blobDir, baseBlob) = try makeBlobStore()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
            try? FileManager.default.removeItem(at: blobDir)
        }

        let clock = StepClock()
        // Bootstrap initial item and sync both devices so B is initialized.
        let itemKey = try storeA.createItem(CreateItemInput(itemType: "preprint", title: "Title 0", authors: ["Author"], year: 2025))
        _ = try await BlobMetadataSync.sync(vaultRoot: dirA, store: baseBlob, compactionThreshold: 100, clock: clock)
        clock.advance(5)
        _ = try await BlobMetadataSync.sync(vaultRoot: dirB, store: baseBlob, compactionThreshold: 100, clock: clock)

        // Push 8 sequential op batches from A updating the same item title in order 1...8.
        for seq in 1...8 {
            clock.advance(5)
            try storeA.updateItem(key: itemKey, patch: UpdateItemInput(title: "Title \(seq)"))
            _ = try await BlobMetadataSync.push(vaultRoot: dirA, store: baseBlob, compactionThreshold: 100, clock: clock)
        }

        // Pull on B through a concurrency-tracking store with jittered delays (earlier seq slower than later seq)
        // to prove deterministic ordering despite out-of-order network completion.
        let tracked = ConcurrentOpTrackingBlobStore(base: baseBlob)
        let pulled = try await BlobMetadataSync.pull(vaultRoot: dirB, store: tracked, clock: clock)

        #expect(pulled.opsBatchesDownloaded == 8)
        #expect(tracked.peakConcurrency > 1)
        #expect(tracked.peakConcurrency <= BlobMetadataSync.maxConcurrentTransfers)
        // Final state must reflect batch 8 (latest HLC/seq applied in deterministic order).
        #expect(try storeB.show(id: itemKey).title == "Title 8")
    }

    @Test("BlobMetadataSync 1,000-item snapshot, incremental ops, SQL batching, orphan skips, deleted FTS cleanup, and local_state preservation")
    func thousandItemBatchingOrphansAndLocalState() async throws {
        final class BlobSQLRecorder: @unchecked Sendable {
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

        let (dirA, _) = try makeVault("blob-1k-a")
        let (dirB, _) = try makeVault("blob-1k-b")
        let (blobDir, blob) = try makeBlobStore()
        let dbURLA = dirA.appendingPathComponent(".quillore/library.sqlite")
        let dbURLB = dirB.appendingPathComponent(".quillore/library.sqlite")
        let recorderA = BlobSQLRecorder()
        let recorderB = BlobSQLRecorder()
        defer {
            DatabaseStore.unregisterSQLObserver(for: dbURLA)
            DatabaseStore.unregisterSQLObserver(for: dbURLB)
            LibraryStore.evictCached(vaultRoot: dirA)
            LibraryStore.evictCached(vaultRoot: dirB)
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
            try? FileManager.default.removeItem(at: blobDir)
        }

        DatabaseStore.registerSQLObserver(for: dbURLA) { recorderA.record($0) }
        DatabaseStore.registerSQLObserver(for: dbURLB) { recorderB.record($0) }
        LibraryStore.evictCached(vaultRoot: dirA)
        LibraryStore.evictCached(vaultRoot: dirB)

        let clock = StepClock()
        let itemCount = 1_000
        let storeA = try LibraryStore.shared(vaultRoot: dirA)
        try storeA.database.write { db in
            try db.execute(
                sql: "INSERT INTO collections (zotero_key, name, version, sync_state, updated_at) VALUES ('COL00001', 'RootCol', 1, 'dirty', 1000)"
            )
            try db.execute(sql: "INSERT INTO tags (name) VALUES ('blobtag')")
            for i in 1...itemCount {
                let itemKey = String(format: "BITM%04d", i)
                let attKey = String(format: "BATT%04d", i)
                let annKey = String(format: "BANN%04d", i)
                let folder = "library/\(itemKey)"
                let relPath = "\(folder)/paper.pdf"
                try db.execute(
                    sql: """
                    INSERT INTO items (
                        zotero_key, item_type, title, creators_json, year, folder_rel_path,
                        raw_zotero_json, version, sync_state, created_at, updated_at
                    ) VALUES (?, 'preprint', ?, '[{"firstName":"Grace","lastName":"Hopper","creatorType":"author"}]', 2025, ?, '{}', 1, 'dirty', 1000, 1000)
                    """,
                    arguments: [itemKey, "BlobPaper\(i)", folder]
                )
                try db.execute(
                    sql: "INSERT INTO collection_items (collection_key, item_key) VALUES ('COL00001', ?)",
                    arguments: [itemKey]
                )
                try db.execute(
                    sql: "INSERT INTO item_tags (item_key, tag_name, tag_type) VALUES (?, 'blobtag', 0)",
                    arguments: [itemKey]
                )
                try db.execute(
                    sql: """
                    INSERT INTO attachments (
                        zotero_key, parent_item_key, filename, rel_path, local_state, version, sync_state, updated_at
                    ) VALUES (?, ?, 'paper.pdf', ?, 'missing', 1, 'dirty', 1000)
                    """,
                    arguments: [attKey, itemKey, relPath]
                )
                try db.execute(
                    sql: """
                    INSERT INTO annotations (
                        zotero_key, attachment_key, parent_item_key, annotation_type, color,
                        page_index, text, position_json, version, sync_state, updated_at
                    ) VALUES (?, ?, ?, 'highlight', '#ffd400', 0, ?, '{}', 1, 'dirty', 1000)
                    """,
                    arguments: [annKey, attKey, itemKey, "BlobHighlight\(i)"]
                )
            }
        }

        // Pre-populate one attachment file on disk in Vault B before cold pull.
        let presentFileB = dirB.appendingPathComponent("library/BITM0001/paper.pdf")
        try FileManager.default.createDirectory(at: presentFileB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("%PDF-1.4\n".utf8).write(to: presentFileB)

        // 1. Bootstrap snapshot export from Vault A: assert chunked collection_items and item_tags reads.
        recorderA.reset()
        let reportA = try await BlobMetadataSync.sync(vaultRoot: dirA, store: blob, clock: clock)
        #expect(reportA.snapshotUploaded)
        let snapSQL = recorderA.snapshot()
        let snapColReads = snapSQL.filter { $0.contains("FROM collection_items WHERE item_key") }.count
        let snapTagReads = snapSQL.filter { $0.contains("FROM item_tags WHERE item_key") }.count
        #expect(snapColReads == 2, "Expected 2 chunked collection_items reads during snapshot export, got \(snapColReads)")
        #expect(snapTagReads == 2, "Expected 2 chunked item_tags reads during snapshot export, got \(snapTagReads)")

        // 2. Cold pull into Vault B: assert zero per-row SELECT COUNT(*) and chunked FTS rebuild.
        _ = try LibraryStore.shared(vaultRoot: dirB)
        recorderB.reset()
        clock.advance(5)
        let reportB = try await BlobMetadataSync.sync(vaultRoot: dirB, store: blob, clock: clock)
        #expect(reportB.snapshotDownloaded)
        #expect(reportB.pulled.items == itemCount)
        #expect(reportB.pulled.attachments == itemCount)
        #expect(reportB.pulled.annotations == itemCount)

        let pullSQL = recorderB.snapshot()
        let perRowCountChecks = pullSQL.filter {
            $0.contains("SELECT COUNT(*) FROM") && $0.contains("WHERE zotero_key =")
        }.count
        let perRowAttMetaReads = pullSQL.filter { $0.contains("SELECT local_state, sha256, remote_backend") }.count
        let ftsDeletes = pullSQL.filter { $0.contains("DELETE FROM fts_items") }.count
        let ftsItemReads = pullSQL.filter { $0.contains("SELECT zotero_key, title, creators_json, abstract FROM items") }.count
        #expect(perRowCountChecks == 0, "Expected zero per-row SELECT COUNT(*) checks in applyRemote, got \(perRowCountChecks)")
        #expect(perRowAttMetaReads == 0, "Expected zero per-row attachment metadata reads in applyRemote, got \(perRowAttMetaReads)")
        #expect(ftsDeletes == 2, "Expected 2 chunked FTS deletes for 1,000 items, got \(ftsDeletes)")
        #expect(ftsItemReads == 2, "Expected 2 chunked FTS item reads for 1,000 items, got \(ftsItemReads)")

        let storeB = try LibraryStore.shared(vaultRoot: dirB)
        let bVerify = try storeB.database.read { db -> (Int, Int, Int, String?, String?) in
            let ftsTotal = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fts_items") ?? 0
            let hitFirst = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fts_items WHERE fts_items MATCH 'blobpaper1'") ?? 0
            let hitLast = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fts_items WHERE fts_items MATCH 'blobhighlight1000'") ?? 0
            let state1 = try String.fetchOne(db, sql: "SELECT local_state FROM attachments WHERE zotero_key = 'BATT0001'")
            let state2 = try String.fetchOne(db, sql: "SELECT local_state FROM attachments WHERE zotero_key = 'BATT0002'")
            return (ftsTotal, hitFirst, hitLast, state1, state2)
        }
        #expect(bVerify.0 == itemCount)
        #expect(bVerify.1 == 1)
        #expect(bVerify.2 == 1)
        #expect(bVerify.3 == "present")
        #expect(bVerify.4 == "missing")

        // 3. Mark BATT0001 as 'dirty' on Vault B, then push 550 incremental item/attachment updates + 1 delete from Vault A.
        try storeB.database.write { db in
            try db.execute(sql: "UPDATE attachments SET local_state = 'dirty' WHERE zotero_key = 'BATT0001'")
        }

        clock.advance(10)
        try storeA.database.write { db in
            for i in 1...550 {
                let itemKey = String(format: "BITM%04d", i)
                try db.execute(
                    sql: "UPDATE items SET title = ?, sync_state = 'dirty', updated_at = 2000 WHERE zotero_key = ?",
                    arguments: ["UpdatedBlobPaper\(i)", itemKey]
                )
            }
            try db.execute(
                sql: "UPDATE attachments SET last_read_page = 7, sync_state = 'dirty', updated_at = 2000 WHERE zotero_key = 'BATT0001'"
            )
            try db.execute(sql: "DELETE FROM items WHERE zotero_key = 'BITM1000'")
            try db.execute(
                sql: "INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, created_at) VALUES ('item', 'BITM1000', 'delete', 'del-bitm1000', 2000)"
            )
        }

        recorderA.reset()
        let incPush = try await BlobMetadataSync.push(vaultRoot: dirA, store: blob, compactionThreshold: 100, clock: clock)
        #expect(incPush.pushed == 552)
        let incPushSQL = recorderA.snapshot()
        let incItemReads = incPushSQL.filter { $0.contains("SELECT * FROM items WHERE zotero_key") }.count
        let incColReads = incPushSQL.filter { $0.contains("FROM collection_items WHERE item_key") }.count
        let incTagReads = incPushSQL.filter { $0.contains("FROM item_tags WHERE item_key") }.count
        #expect(incItemReads == 2, "Expected 2 chunked item reads for 550 pending ops, got \(incItemReads)")
        #expect(incColReads == 2, "Expected 2 chunked collection_items reads for 550 pending ops, got \(incColReads)")
        #expect(incTagReads == 2, "Expected 2 chunked item_tags reads for 550 pending ops, got \(incTagReads)")

        // Pull incremental ops on Vault B and verify dirty local_state preservation + deleted FTS cleanup.
        clock.advance(5)
        let incPull = try await BlobMetadataSync.pull(vaultRoot: dirB, store: blob, clock: clock)
        #expect(incPull.pulled.items == 550)
        #expect(incPull.pulled.attachments == 1)
        #expect(incPull.pulled.deleted == 1)

        let postInc = try storeB.database.read { db -> (String?, Int?, Int, Int) in
            let dirtyState = try String.fetchOne(db, sql: "SELECT local_state FROM attachments WHERE zotero_key = 'BATT0001'")
            let lastPage = try Int.fetchOne(db, sql: "SELECT last_read_page FROM attachments WHERE zotero_key = 'BATT0001'")
            let deletedFTS = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fts_items WHERE item_key = 'BITM1000'") ?? -1
            let updatedHit = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fts_items WHERE fts_items MATCH 'updatedblobpaper550'") ?? -1
            return (dirtyState, lastPage, deletedFTS, updatedHit)
        }
        #expect(postInc.0 == "dirty")
        #expect(postInc.1 == 7)
        #expect(postInc.2 == 0)
        #expect(postInc.3 == 1)

        // 4. Orphan-parent attachment and annotation ops are skipped without failing applyRemote.
        clock.advance(10)
        let orphanHLC = HybridLogicalClock.tick(last: nil, now: clock.now(), deviceID: "dev-orphan")
        let orphanHLC2 = HybridLogicalClock.tick(last: orphanHLC, now: clock.now(), deviceID: "dev-orphan")
        let orphanBatch = MetadataSyncOpBatch(
            deviceID: "dev-orphan",
            seq: 1,
            createdAt: Int64(clock.now().timeIntervalSince1970),
            ops: [
                MetadataSyncOp(
                    id: "orphan-att-op",
                    entityType: "attachment",
                    entityKey: "BATTORPH",
                    operation: "upsert",
                    hlc: orphanHLC,
                    updatedAt: Int64(clock.now().timeIntervalSince1970),
                    attachment: SyncAttachmentRecord(
                        key: "BATTORPH",
                        parentItemKey: "MISSING_ITEM",
                        filename: "orphan.pdf",
                        contentType: "application/pdf",
                        relPath: "library/MISSING_ITEM/orphan.pdf",
                        sha256: nil,
                        sizeBytes: nil,
                        pageCount: nil,
                        remoteBackend: nil,
                        remoteObjectKey: nil,
                        remoteProviderID: nil,
                        remoteETag: nil,
                        linkMode: "imported_file",
                        title: nil,
                        url: nil,
                        updatedAt: Int64(clock.now().timeIntervalSince1970),
                        hlc: orphanHLC
                    )
                ),
                MetadataSyncOp(
                    id: "orphan-ann-op",
                    entityType: "annotation",
                    entityKey: "BANNORPH",
                    operation: "upsert",
                    hlc: orphanHLC2,
                    updatedAt: Int64(clock.now().timeIntervalSince1970),
                    annotation: SyncAnnotationRecord(
                        key: "BANNORPH",
                        attachmentKey: "MISSING_ATT",
                        parentItemKey: "BITM0001",
                        annotationType: "highlight",
                        color: "#ffd400",
                        pageIndex: 0,
                        text: "orphan",
                        comment: nil,
                        positionJSON: "{}",
                        sortIndex: nil,
                        updatedAt: Int64(clock.now().timeIntervalSince1970),
                        hlc: orphanHLC2
                    )
                ),
            ]
        )
        let orphanData = try JSONEncoder().encode(orphanBatch)
        let orphanTmp = blobDir.appendingPathComponent("orphan-batch.json")
        try orphanData.write(to: orphanTmp)
        _ = try await blob.put(
            localURL: orphanTmp,
            objectKey: "\(BlobMetadataSync.opsPrefix)dev-orphan/000001.json",
            contentType: "application/json",
            sha256: ContentHash.sha256Hex(data: orphanData),
            onProgress: nil
        )

        let orphanPull = try await BlobMetadataSync.pull(vaultRoot: dirB, store: blob, clock: clock)
        #expect(orphanPull.pulled.attachments == 0)
        #expect(orphanPull.pulled.annotations == 0)
        let orphanCounts = try storeB.database.read { db -> (Int, Int) in
            let att = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM attachments WHERE zotero_key = 'BATTORPH'") ?? -1
            let ann = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM annotations WHERE zotero_key = 'BANNORPH'") ?? -1
            return (att, ann)
        }
        #expect(orphanCounts == (0, 0))
    }
}

private final class ConcurrentOpTrackingBlobStore: BlobStore, @unchecked Sendable {
    let base: LocalBlobStore
    private let lock = NSLock()
    private var inFlight = 0
    private var maxInFlight = 0

    init(base: LocalBlobStore) {
        self.base = base
    }

    var backendKind: String { base.backendKind }
    func healthCheck() async throws { try await base.healthCheck() }
    func stat(objectKey: String, providerId: String?) async throws -> BlobDescriptor? {
        try await base.stat(objectKey: objectKey, providerId: providerId)
    }
    func put(localURL: URL, objectKey: String, contentType: String, sha256: String, onProgress: (@Sendable (BlobTransferProgress) -> Void)?) async throws -> BlobDescriptor {
        try await base.put(localURL: localURL, objectKey: objectKey, contentType: contentType, sha256: sha256, onProgress: onProgress)
    }
    func get(objectKey: String, providerId: String?, to localURL: URL, onProgress: (@Sendable (BlobTransferProgress) -> Void)?) async throws -> BlobDescriptor {
        enter()
        defer { leave() }
        if objectKey.hasPrefix(BlobMetadataSync.opsPrefix) {
            // Make earlier batches take slightly longer so completions arrive out of order.
            let isEarly = objectKey.hasSuffix("000001.json") || objectKey.hasSuffix("000002.json")
            try await Task.sleep(nanoseconds: isEarly ? 60_000_000 : 30_000_000)
        }
        return try await base.get(objectKey: objectKey, providerId: providerId, to: localURL, onProgress: onProgress)
    }
    func move(from oldKey: String, providerId: String?, to newKey: String) async throws -> BlobDescriptor {
        try await base.move(from: oldKey, providerId: providerId, to: newKey)
    }
    func delete(objectKey: String, providerId: String?) async throws {
        try await base.delete(objectKey: objectKey, providerId: providerId)
    }
    func list(prefix: String) async throws -> [BlobDescriptor] {
        try await base.list(prefix: prefix)
    }

    var peakConcurrency: Int {
        lock.lock()
        defer { lock.unlock() }
        return maxInFlight
    }

    private func enter() {
        lock.lock()
        inFlight += 1
        if inFlight > maxInFlight {
            maxInFlight = inFlight
        }
        lock.unlock()
    }

    private func leave() {
        lock.lock()
        inFlight -= 1
        lock.unlock()
    }
}
