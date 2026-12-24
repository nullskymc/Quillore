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
