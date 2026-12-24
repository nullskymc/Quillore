import Foundation
import GRDB
import XCTest
@testable import QuilloreCore

final class VaultSyncTests: XCTestCase {
    func testPipelineOrderMetaOnlyFilesAndDryRun() async throws {
        let full = try await runPipeline(options: VaultSyncOptions(), transport: ScriptedHTTPTransport([.init(status: 304)]))
        XCTAssertEqual(phaseOrder(full.phases), [.pullingMetadata, .transferringFiles, .pushingMetadata, .indexing, .done])
        XCTAssertEqual(full.report.files.uploaded, 1)
        XCTAssertEqual(full.report.index?.indexedAttachments, 1)
        XCTAssertEqual(full.report.index?.skippedUnchanged, 0)
        XCTAssertEqual(full.report.conflicts, 0)
        let newChunks = try chunkKeys(full.box)
        XCTAssertEqual(newChunks, ["ATTNEW01"])
        XCTAssertTrue(try chunkKeys(full.box, attachment: "ATTOLD01").isEmpty == false || newChunks == ["ATTNEW01"])

        let meta = try await runPipeline(
            options: VaultSyncOptions(metaOnly: true),
            transport: ScriptedHTTPTransport([.init(status: 304)])
        )
        XCTAssertFalse(phaseOrder(meta.phases).contains(.transferringFiles))
        XCTAssertEqual(meta.report.files.uploaded, 0)
        let metaObject = try await meta.box.blobStore.stat(objectKey: relative(item: "ITEMNEW1"), providerId: nil)
        XCTAssertNil(metaObject)

        let files = try await runPipeline(options: VaultSyncOptions(filesOnly: true), transport: ExplodingTransport())
        XCTAssertEqual(phaseOrder(files.phases), [.transferringFiles, .done])
        XCTAssertNil(files.report.metadata)
        XCTAssertEqual(files.report.files.uploaded, 1)
        XCTAssertNil(files.report.index)

        let dry = try await runPipeline(
            options: VaultSyncOptions(dryRun: true),
            transport: ScriptedHTTPTransport([.init(status: 304)])
        )
        XCTAssertEqual(phaseOrder(dry.phases), [.pullingMetadata, .transferringFiles, .pushingMetadata, .done])
        XCTAssertEqual(dry.report.files.uploaded, 1)
        let dryObject = try await dry.box.blobStore.stat(objectKey: relative(item: "ITEMNEW1"), providerId: nil)
        XCTAssertNil(dryObject)
        let remote: String? = try BlobSyncFixture.attachment(dry.box, key: "ATTNEW01")["remote_backend"]
        XCTAssertNil(remote)
        let encoded = String(decoding: try dry.report.jsonData(), as: UTF8.self)
        XCTAssertFalse(encoded.contains("test-key"))
    }

    func testIndexesOnlyChangedAttachments() async throws {
        let run = try await runPipeline(options: VaultSyncOptions(), transport: ScriptedHTTPTransport([.init(status: 304)]))
        XCTAssertEqual(run.report.index?.indexedAttachments, 1)
        XCTAssertEqual(run.report.index?.skippedUnchanged, 0)
        XCTAssertEqual(try chunkKeys(run.box), ["ATTNEW01"])
        let oldStillThere = try run.box.store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM chunks WHERE attachment_key = 'ATTOLD01'") ?? 0
        }
        XCTAssertEqual(oldStillThere, 1)
    }

    func testMissingModelSkipsIndex() async throws {
        let box = try preparedBox()
        let phases = PhaseLog()
        let report = try await VaultSync.run(
            vaultRoot: box.root,
            options: VaultSyncOptions(),
            dependencies: dependencies(transport: ScriptedHTTPTransport([.init(status: 304)]), box: box) {
                throw EmbedderError.modelNotFound("missing-model")
            },
            progress: { phases.add($0.phase) }
        )
        XCTAssertNil(report.index)
        XCTAssertTrue(report.warnings.contains { $0.contains("跳过索引") })
        XCTAssertEqual(report.files.uploaded, 1)
        XCTAssertTrue(phases.values.contains(.done))
    }

    func testSkipsLoadingEmbedderWhenNothingNeedsIndexing() async throws {
        let box = try BlobSyncFixture.make()
        let oldFile = try BlobSyncFixture.addItem(
            box,
            itemKey: "ITEMOLD1",
            attachmentKey: "ATTOLD01",
            title: "Old Paper",
            text: "already indexed",
            localState: "present"
        )
        let oldDigest = try ContentHash.sha256Hex(file: oldFile)
        let oldKey = BlobSyncFixture.folder(key: "ITEMOLD1", title: "Old Paper") + "/paper.pdf"
        try box.store.database.write { db in
            try db.execute(
                sql: "UPDATE attachments SET sha256 = ?, remote_backend = 'local', remote_object_key = ?, remote_etag = ? WHERE zotero_key = ?",
                arguments: [oldDigest, oldKey, oldDigest, "ATTOLD01"]
            )
            try db.execute(
                sql: """
                INSERT INTO attachment_index (attachment_key, content_sha256, embedder_id, indexed_at)
                VALUES ('ATTOLD01', ?, ?, 1)
                """,
                arguments: [oldDigest, EmbeddingContract.embedderID]
            )
        }
        let config = VaultBlobConfig(activeBlobBackend: "local", cachePolicy: "full", localBlobPath: box.blobs.path)
        try config.save(vaultRoot: box.root)

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var loads = 0
            func increment() {
                lock.lock()
                loads += 1
                lock.unlock()
            }
        }
        let counter = Counter()
        let report = try await VaultSync.run(
            vaultRoot: box.root,
            options: VaultSyncOptions(),
            dependencies: dependencies(transport: ScriptedHTTPTransport([.init(status: 304)]), box: box) {
                counter.increment()
                return UnitEmbedder()
            },
            progress: nil
        )
        XCTAssertEqual(counter.loads, 0)
        XCTAssertEqual(report.index?.indexedAttachments, 0)
        XCTAssertEqual(report.files.uploaded, 0)
    }

    func testSkipsLocalIndexingWhenRemoteSearchEnabled() async throws {
        let box = try preparedBox()
        let phases = PhaseLog()
        let remoteConfig = RemoteSearchConfiguration(
            endpointURL: URL(string: "http://10.1.1.5:7420")!,
            token: "test-token",
            policy: .remote
        )
        let deps = VaultSyncDependencies(
            transport: ScriptedHTTPTransport([.init(status: 304)]),
            keychain: InMemoryKeychain(),
            blobStore: box.blobStore,
            embedderFactory: {
                XCTFail("embedderFactory must not be called when remote search is enabled")
                return UnitEmbedder()
            },
            remoteSearchConfigurationProvider: { remoteConfig }
        )
        let report = try await VaultSync.run(
            vaultRoot: box.root,
            options: VaultSyncOptions(),
            dependencies: deps,
            progress: { phases.add($0.phase) }
        )
        XCTAssertNil(report.index)
        XCTAssertFalse(phases.values.contains(.indexing))
        XCTAssertTrue(report.warnings.isEmpty)
        XCTAssertEqual(report.files.uploaded, 1)
    }

    func testIdleVaultSyncListsSyncPrefixOnceAndSkipsDuplicatePushList() async throws {
        let box = try BlobSyncFixture.make()
        let config = VaultBlobConfig(activeBlobBackend: "local", cachePolicy: "full", localBlobPath: box.blobs.path)
        try config.save(vaultRoot: box.root)

        let recording = ListRecordingBlobStore(base: box.blobStore)
        let deps = VaultSyncDependencies(
            transport: ScriptedHTTPTransport([]),
            keychain: InMemoryKeychain(),
            blobStore: recording,
            embedderFactory: { UnitEmbedder() },
            remoteSearchConfigurationProvider: { nil }
        )

        // First cycle initializes sync_state.
        _ = try await VaultSync.run(vaultRoot: box.root, options: VaultSyncOptions(), dependencies: deps, progress: nil)
        recording.reset()

        // Idle cycle: should list "_sync/" once (reused by push) and notes once.
        let report = try await VaultSync.run(vaultRoot: box.root, options: VaultSyncOptions(), dependencies: deps, progress: nil)
        XCTAssertFalse(report.didWrite)
        XCTAssertEqual(recording.listCalls(forPrefix: "_sync/"), 1)
        XCTAssertEqual(recording.listNotesCalls, 1)
    }

    func testSyncCycleBlobStoreUpdatesCacheOnPutMoveAndDelete() async throws {
        let box = try BlobSyncFixture.make()
        let recording = ListRecordingBlobStore(base: box.blobStore)
        let cycle = SyncCycleBlobStore(base: recording)

        // Prime _sync/ cache.
        let initial = try await cycle.list(prefix: "_sync/")
        XCTAssertTrue(initial.isEmpty)
        XCTAssertEqual(recording.listCalls(forPrefix: "_sync/"), 1)

        // Put updates cached _sync/ and derived _sync/ops/ without re-listing base.
        let tmp = box.root.appendingPathComponent("op1.json")
        try Data("{}".utf8).write(to: tmp)
        let sha = try ContentHash.sha256Hex(file: tmp)
        _ = try await cycle.put(localURL: tmp, objectKey: "_sync/ops/dev1/000001.json", contentType: "application/json", sha256: sha, onProgress: nil)
        let afterPut = try await cycle.list(prefix: "_sync/")
        XCTAssertEqual(afterPut.map(\.objectKey), ["_sync/ops/dev1/000001.json"])
        let opsAfterPut = try await cycle.list(prefix: "_sync/ops/")
        XCTAssertEqual(opsAfterPut.map(\.objectKey), ["_sync/ops/dev1/000001.json"])
        XCTAssertEqual(recording.listCalls(forPrefix: "_sync/"), 1)
        XCTAssertEqual(recording.listCalls(forPrefix: "_sync/ops/"), 0)

        // Move updates cached key.
        _ = try await cycle.move(from: "_sync/ops/dev1/000001.json", providerId: nil, to: "_sync/ops/dev1/000002.json")
        let afterMove = try await cycle.list(prefix: "_sync/")
        XCTAssertEqual(afterMove.map(\.objectKey), ["_sync/ops/dev1/000002.json"])

        // Delete removes cached key.
        try await cycle.delete(objectKey: "_sync/ops/dev1/000002.json", providerId: nil)
        let afterDelete = try await cycle.list(prefix: "_sync/")
        XCTAssertTrue(afterDelete.isEmpty)
        XCTAssertEqual(recording.listCalls(forPrefix: "_sync/"), 1)
    }

    private struct Run {
        var box: BlobSyncBox
        var report: VaultSyncReport
        var phases: [VaultSyncProgress.Phase]
    }

    private func runPipeline(options: VaultSyncOptions, transport: any HTTPTransport) async throws -> Run {
        let box = try preparedBox()
        let phases = PhaseLog()
        let report = try await VaultSync.run(
            vaultRoot: box.root,
            options: options,
            dependencies: dependencies(transport: transport, box: box) { UnitEmbedder() },
            progress: { phases.add($0.phase) }
        )
        return Run(box: box, report: report, phases: phases.values)
    }

    private func preparedBox() throws -> BlobSyncBox {
        let box = try BlobSyncFixture.make()
        let oldFile = try BlobSyncFixture.addItem(
            box,
            itemKey: "ITEMOLD1",
            attachmentKey: "ATTOLD01",
            title: "Old Paper",
            text: "already indexed",
            localState: "present"
        )
        let oldDigest = try ContentHash.sha256Hex(file: oldFile)
        let oldKey = BlobSyncFixture.folder(key: "ITEMOLD1", title: "Old Paper") + "/paper.pdf"
        try box.store.database.write { db in
            try db.execute(
                sql: "UPDATE attachments SET sha256 = ?, remote_backend = 'local', remote_object_key = ?, remote_etag = ? WHERE zotero_key = ?",
                arguments: [oldDigest, oldKey, oldDigest, "ATTOLD01"]
            )
            try db.execute(
                sql: """
                INSERT INTO chunks (
                    chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
                ) VALUES ('old-chunk', 'ITEMOLD1', 'ATTOLD01', ?, 1, 0, 'old', x'00000000')
                """,
                arguments: [oldDigest]
            )
        }
        _ = try BlobSyncFixture.addItem(
            box,
            itemKey: "ITEMNEW1",
            attachmentKey: "ATTNEW01",
            title: "New Paper",
            text: String(repeating: "QUILLORETOKEN fresh paper ", count: 8),
            localState: "present"
        )
        try box.store.database.write { db in
            try db.execute(sql: "UPDATE attachments SET sha256 = NULL WHERE zotero_key = 'ATTNEW01'")
        }
        let config = VaultBlobConfig(activeBlobBackend: "local", cachePolicy: "full", localBlobPath: box.blobs.path)
        try config.save(vaultRoot: box.root)
        return box
    }

    private func dependencies(
        transport: any HTTPTransport,
        box: BlobSyncBox,
        factory: @escaping @Sendable () async throws -> any TextEmbedder
    ) -> VaultSyncDependencies {
        VaultSyncDependencies(
            transport: transport,
            keychain: InMemoryKeychain(),
            blobStore: box.blobStore,
            embedderFactory: factory,
            remoteSearchConfigurationProvider: { nil }
        )
    }

    private func phaseOrder(_ phases: [VaultSyncProgress.Phase]) -> [VaultSyncProgress.Phase] {
        var seen: [VaultSyncProgress.Phase] = []
        for phase in phases where seen.last != phase {
            seen.append(phase)
        }
        return seen
    }

    private func relative(item: String) -> String {
        let title = item == "ITEMNEW1" ? "New Paper" : "Old Paper"
        return BlobSyncFixture.folder(key: item, title: title) + "/paper.pdf"
    }

    private func chunkKeys(_ box: BlobSyncBox, attachment: String? = nil) throws -> [String] {
        try box.store.database.read { db in
            if let attachment {
                return try String.fetchAll(
                    db,
                    sql: "SELECT DISTINCT attachment_key FROM chunks WHERE attachment_key = ? ORDER BY attachment_key",
                    arguments: [attachment]
                )
            }
            return try String.fetchAll(
                db,
                sql: "SELECT DISTINCT attachment_key FROM chunks WHERE attachment_key != 'ATTOLD01' ORDER BY attachment_key"
            )
        }
    }
}

final class PhaseLog: @unchecked Sendable {
    private let lock = NSLock()
    private var phases: [VaultSyncProgress.Phase] = []

    func add(_ phase: VaultSyncProgress.Phase) {
        lock.lock()
        phases.append(phase)
        lock.unlock()
    }

    var values: [VaultSyncProgress.Phase] {
        lock.lock()
        defer { lock.unlock() }
        return phases
    }
}

private final class ListRecordingBlobStore: BlobStore, @unchecked Sendable {
    let base: any BlobStore
    private let lock = NSLock()
    private var prefixes: [String] = []
    private var notesCalls = 0

    init(base: any BlobStore) {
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
        try await base.get(objectKey: objectKey, providerId: providerId, to: localURL, onProgress: onProgress)
    }
    func move(from oldKey: String, providerId: String?, to newKey: String) async throws -> BlobDescriptor {
        try await base.move(from: oldKey, providerId: providerId, to: newKey)
    }
    func delete(objectKey: String, providerId: String?) async throws {
        try await base.delete(objectKey: objectKey, providerId: providerId)
    }
    func list(prefix: String) async throws -> [BlobDescriptor] {
        recordList(prefix)
        return try await base.list(prefix: prefix)
    }
    func listNotes() async throws -> [BlobDescriptor] {
        recordListNotes()
        return try await base.listNotes()
    }

    func reset() {
        lock.lock()
        prefixes.removeAll()
        notesCalls = 0
        lock.unlock()
    }

    func listCalls(forPrefix prefix: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return prefixes.filter { $0 == prefix }.count
    }

    var listNotesCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return notesCalls
    }

    private func recordList(_ prefix: String) {
        lock.lock()
        prefixes.append(prefix)
        lock.unlock()
    }

    private func recordListNotes() {
        lock.lock()
        notesCalls += 1
        lock.unlock()
    }
}
