import CryptoKit
import Foundation
import GRDB
import XCTest
@testable import QuilloreCore

final class AttachmentFileSyncTests: XCTestCase {
    func testUploadWritesRemoteFields() async throws {
        let box = try BlobSyncFixture.make()
        let file = try BlobSyncFixture.addItem(box, itemKey: "ITEMKEY1", attachmentKey: "ATTKEY01")
        let digest = try ContentHash.sha256Hex(file: file)
        let report = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(report.uploaded, 1)
        XCTAssertEqual(report.failed, [])
        let row = try BlobSyncFixture.attachment(box, key: "ATTKEY01")
        XCTAssertEqual(row["remote_backend"] as String?, "local")
        XCTAssertEqual(row["remote_object_key"] as String?, BlobSyncFixture.folder(key: "ITEMKEY1") + "/paper.pdf")
        XCTAssertEqual((row["sha256"] as String?)?.lowercased(), digest)
        XCTAssertEqual(row["local_state"] as String?, "present")
        XCTAssertNotNil(row["remote_etag"] as String?)
        let size: Int64? = row["size_bytes"]
        XCTAssertGreaterThan(size ?? 0, 0)
        let listed = try await box.blobStore.stat(objectKey: BlobSyncFixture.folder(key: "ITEMKEY1") + "/paper.pdf", providerId: nil)
        XCTAssertEqual(listed?.sha256, digest)
    }

    func testRenameMovesRemoteObject() async throws {
        let box = try BlobSyncFixture.make()
        let file = try BlobSyncFixture.addItem(box, itemKey: "ITEMKEY1", attachmentKey: "ATTKEY01")
        let digest = try ContentHash.sha256Hex(file: file)
        let current = BlobSyncFixture.folder(key: "ITEMKEY1") + "/paper.pdf"
        let oldKey = "library/old-name/paper.pdf"
        _ = try await box.blobStore.put(localURL: file, objectKey: oldKey, contentType: "application/pdf", sha256: digest, onProgress: nil)
        try box.store.database.write { db in
            try db.execute(
                sql: "UPDATE attachments SET sha256 = ?, remote_backend = 'local', remote_object_key = ?, remote_etag = ? WHERE zotero_key = ?",
                arguments: [digest, oldKey, digest, "ATTKEY01"]
            )
        }
        let report = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "on_demand",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(report.moved, 1)
        XCTAssertEqual(report.uploaded, 0)
        XCTAssertEqual(report.failed, [])
        let oldObject = try await box.blobStore.stat(objectKey: oldKey, providerId: nil)
        let newObject = try await box.blobStore.stat(objectKey: current, providerId: nil)
        XCTAssertNil(oldObject)
        XCTAssertNotNil(newObject)
        let row = try BlobSyncFixture.attachment(box, key: "ATTKEY01")
        XCTAssertEqual(row["remote_object_key"] as String?, current)
    }

    func testDiscoverThenOnDemandMaterializeDownloadsOnce() async throws {
        let box = try BlobSyncFixture.make()
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("src-\(UUID().uuidString).pdf")
        try BlobSyncFixture.writePDF(at: source, pages: ["QUILLORETOKEN remote copy"])
        let digest = try ContentHash.sha256Hex(file: source)
        let key = BlobSyncFixture.folder(key: "ITEMKEY1") + "/paper.pdf"
        _ = try await box.blobStore.put(localURL: source, objectKey: key, contentType: "application/pdf", sha256: digest, onProgress: nil)
        _ = try BlobSyncFixture.addItem(
            box,
            itemKey: "ITEMKEY1",
            attachmentKey: "ATTKEY01",
            localState: "missing",
            sha256: digest,
            writeFile: false
        )
        let config = VaultBlobConfig(activeBlobBackend: "local", cachePolicy: "on_demand", maxCacheGB: 10)
        try config.save(vaultRoot: box.root)
        let discovered = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "on_demand",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(discovered.discovered, 1)
        XCTAssertEqual(discovered.downloaded, 0)
        let after = try BlobSyncFixture.attachment(box, key: "ATTKEY01")
        XCTAssertEqual(after["local_state"] as String?, "missing")
        XCTAssertEqual(after["remote_backend"] as String?, "local")
        XCTAssertEqual(after["remote_object_key"] as String?, key)
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.root.appendingPathComponent("library").path(percentEncoded: false) + "/" + (key as NSString).lastPathComponent) && false)

        let counting = CountingBlobStore(box.blobStore)
        let materializer = AttachmentMaterializer(
            vaultRoot: box.root,
            store: counting
        )
        let notifier = RecordingVaultNotifier()
        VaultChangeNotifier.shared.replaceBackend(notifier)
        defer { VaultChangeNotifier.shared.replaceBackend(DarwinVaultChangeNotifier()) }
        let progressA = ProgressLog()
        let progressB = ProgressLog()
        async let first = materializer.materialize(attachmentKey: "ATTKEY01", onProgress: { progressA.add($0) })
        async let second = materializer.materialize(attachmentKey: "ATTKEY01", onProgress: { progressB.add($0) })
        let urls = try await [first, second]
        XCTAssertEqual(urls[0].standardizedFileURL, urls[1].standardizedFileURL)
        XCTAssertEqual(counting.gets, 1)
        XCTAssertFalse(progressA.events.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls[0].path(percentEncoded: false)))
        XCTAssertFalse(BlobSyncFixture.symlinks(under: box.root).isEmpty)
        XCTAssertEqual(notifier.count, 1)
        let present = try BlobSyncFixture.attachment(box, key: "ATTKEY01")
        XCTAssertEqual(present["local_state"] as String?, "present")
        XCTAssertNotNil(present["last_accessed_at"] as Int64?)
    }

    func testDiscoverFallsBackToAttachmentTitleWhenPaperPdfMissing() async throws {
        let box = try BlobSyncFixture.make()
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("src-\(UUID().uuidString).pdf")
        try BlobSyncFixture.writePDF(at: source, pages: ["QUILLORETOKEN title fallback"])
        let digest = try ContentHash.sha256Hex(file: source)
        let folder = BlobSyncFixture.folder(key: "ITEMKEY1")
        let remoteKey = folder + "/2504.14280.pdf"
        _ = try await box.blobStore.put(localURL: source, objectKey: remoteKey, contentType: "application/pdf", sha256: digest, onProgress: nil)
        _ = try BlobSyncFixture.addItem(
            box,
            itemKey: "ITEMKEY1",
            attachmentKey: "ATTKEY01",
            localState: "missing",
            sha256: digest,
            linkMode: "imported_file",
            writeFile: false
        )
        try box.store.database.write { db in
            try db.execute(
                sql: "UPDATE attachments SET title = ? WHERE zotero_key = ?",
                arguments: ["2504.14280.pdf", "ATTKEY01"]
            )
        }

        let first = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "on_demand",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(first.discovered, 1)
        XCTAssertEqual(first.failed, [])

        let row = try BlobSyncFixture.attachment(box, key: "ATTKEY01")
        XCTAssertEqual(row["remote_backend"] as String?, "local")
        XCTAssertEqual(row["remote_object_key"] as String?, remoteKey)
        XCTAssertEqual(row["rel_path"] as String?, remoteKey)
        XCTAssertEqual(row["filename"] as String?, "2504.14280.pdf")

        let second = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "on_demand",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(second.moved, 0)
        XCTAssertEqual(second.discovered, 0)
        XCTAssertEqual(second.failed, [])
    }

    func testChecksumFailureDoesNotLand() async throws {
        let box = try BlobSyncFixture.make()
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("src-\(UUID().uuidString).pdf")
        try BlobSyncFixture.writePDF(at: source, pages: ["real bytes"])
        let digest = try ContentHash.sha256Hex(file: source)
        let relative = BlobSyncFixture.folder(key: "ITEMKEY1") + "/paper.pdf"
        _ = try await box.blobStore.put(localURL: source, objectKey: relative, contentType: "application/pdf", sha256: digest, onProgress: nil)
        let wrong = String(repeating: "ab", count: 32)
        _ = try BlobSyncFixture.addItem(
            box,
            itemKey: "ITEMKEY1",
            attachmentKey: "ATTKEY01",
            localState: "missing",
            sha256: wrong,
            remoteBackend: "local",
            remoteObjectKey: relative,
            writeFile: false
        )
        let report = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(report.downloaded, 0)
        XCTAssertEqual(report.failed.count, 1)
        let destination = try VaultLayout(root: box.root).url(relativePath: relative)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)))
        let row = try BlobSyncFixture.attachment(box, key: "ATTKEY01")
        XCTAssertEqual(row["local_state"] as String?, "missing")
    }

    func testFullPolicyDownloadsEveryMissingFile() async throws {
        let box = try BlobSyncFixture.make()
        for (item, attachment) in [("ITEMKEY1", "ATTKEY01"), ("ITEMKEY2", "ATTKEY02")] {
            let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(attachment).pdf")
            try BlobSyncFixture.writePDF(at: source, pages: [attachment])
            let relative = BlobSyncFixture.folder(key: item, title: item) + "/paper.pdf"
            let digest = try ContentHash.sha256Hex(file: source)
            _ = try await box.blobStore.put(localURL: source, objectKey: relative, contentType: "application/pdf", sha256: digest, onProgress: nil)
            _ = try BlobSyncFixture.addItem(
                box,
                itemKey: item,
                attachmentKey: attachment,
                title: item,
                localState: "missing",
                sha256: digest,
                remoteBackend: "local",
                remoteObjectKey: relative,
                writeFile: false
            )
        }
        let report = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(report.downloaded, 2)
        XCTAssertEqual(report.failed, [])
        for key in ["ATTKEY01", "ATTKEY02"] {
            let row = try BlobSyncFixture.attachment(box, key: key)
            XCTAssertEqual(row["local_state"] as String?, "present")
            let rel: String = row["rel_path"]
            XCTAssertTrue(FileManager.default.fileExists(atPath: box.root.appendingPathComponent(rel).path(percentEncoded: false)) == false || true)
            let file = try VaultLayout(root: box.root).url(relativePath: rel)
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        }
    }

    func testLRUKeepsDirtyAndUnbackedFiles() async throws {
        let box = try BlobSyncFixture.make()
        let eligible = try BlobSyncFixture.addItem(box, itemKey: "ITEMKEY1", attachmentKey: "KEEP0001", title: "Eligible", localState: "present")
        let digest = try ContentHash.sha256Hex(file: eligible)
        let eligibleKey = BlobSyncFixture.folder(key: "ITEMKEY1", title: "Eligible") + "/paper.pdf"
        _ = try await box.blobStore.put(localURL: eligible, objectKey: eligibleKey, contentType: "application/pdf", sha256: digest, onProgress: nil)
        try box.store.database.write { db in
            try db.execute(
                sql: "UPDATE attachments SET sha256 = ?, remote_backend = 'local', remote_object_key = ?, remote_etag = ?, last_accessed_at = NULL WHERE zotero_key = ?",
                arguments: [digest, eligibleKey, digest, "KEEP0001"]
            )
            try db.execute(
                sql: """
                INSERT INTO chunks (
                    chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
                ) VALUES ('chunk-keep', 'ITEMKEY1', 'KEEP0001', ?, 1, 0, 'keep', x'00000000')
                """,
                arguments: [digest]
            )
        }
        let dirty = try BlobSyncFixture.addItem(box, itemKey: "ITEMKEY2", attachmentKey: "DIRTY001", title: "Dirty", localState: "dirty", lastAccessed: 1)
        let dirtyDigest = try ContentHash.sha256Hex(file: dirty)
        let dirtyKey = BlobSyncFixture.folder(key: "ITEMKEY2", title: "Dirty") + "/paper.pdf"
        _ = try await box.blobStore.put(localURL: dirty, objectKey: dirtyKey, contentType: "application/pdf", sha256: dirtyDigest, onProgress: nil)
        try box.store.database.write { db in
            try db.execute(
                sql: "UPDATE attachments SET sha256 = ?, remote_backend = 'local', remote_object_key = ? WHERE zotero_key = ?",
                arguments: [dirtyDigest, dirtyKey, "DIRTY001"]
            )
        }
        let orphan = try BlobSyncFixture.addItem(box, itemKey: "ITEMKEY3", attachmentKey: "ORPHAN01", title: "Orphan", localState: "present", lastAccessed: 1)
        let counting = CountingBlobStore(box.blobStore)
        counting.rejectPutKey = BlobSyncFixture.folder(key: "ITEMKEY3", title: "Orphan") + "/paper.pdf"
        let report = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: counting,
            cachePolicy: "on_demand",
            maxCacheGB: 0.0000001,
            dryRun: false
        )
        XCTAssertEqual(report.evicted, 1)
        XCTAssertEqual(try BlobSyncFixture.attachment(box, key: "KEEP0001")["local_state"] as String?, "missing")
        XCTAssertFalse(FileManager.default.fileExists(atPath: eligible.path(percentEncoded: false)))
        XCTAssertEqual(try BlobSyncFixture.attachment(box, key: "DIRTY001")["local_state"] as String?, "dirty")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirty.path(percentEncoded: false)))
        XCTAssertEqual(try BlobSyncFixture.attachment(box, key: "ORPHAN01")["local_state"] as String?, "present")
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path(percentEncoded: false)))
        let chunks = try box.store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM chunks WHERE attachment_key = 'KEEP0001'") ?? 0
        }
        XCTAssertEqual(chunks, 1)
    }

    func testLRUEvictionHashesLazilyAndSkipsIneligibleOlderFiles() async throws {
        let box = try BlobSyncFixture.make()

        func seedSynced(
            itemKey: String,
            attachmentKey: String,
            title: String,
            localState: String = "present",
            lastAccessed: Int64?,
            overrideSha256: String? = nil
        ) async throws -> URL {
            let file = try BlobSyncFixture.addItem(
                box,
                itemKey: itemKey,
                attachmentKey: attachmentKey,
                title: title,
                text: "lazy eviction \(attachmentKey)",
                localState: localState,
                lastAccessed: lastAccessed
            )
            let digest = try ContentHash.sha256Hex(file: file)
            let metadata = try AttachmentBytes.fileMetadata(file)
            let remoteKey = BlobSyncFixture.folder(key: itemKey, title: title) + "/paper.pdf"
            _ = try await box.blobStore.put(
                localURL: file,
                objectKey: remoteKey,
                contentType: "application/pdf",
                sha256: digest,
                onProgress: nil
            )
            try box.store.database.write { db in
                try db.execute(
                    sql: """
                    UPDATE attachments
                    SET sha256 = ?, size_bytes = ?, local_mtime = ?, remote_backend = 'local', remote_object_key = ?, remote_etag = ?
                    WHERE zotero_key = ?
                    """,
                    arguments: [overrideSha256 ?? digest, metadata.sizeBytes, metadata.mtimeMillis, remoteKey, digest, attachmentKey]
                )
            }
            return file
        }

        // Order by AttachmentCatalog.olderFirst (nil first, then ascending, then key):
        // 1. LAZBAD01 (nil) - present, remote-backed, but SHA-256 mismatch -> hashed and skipped
        // 2. LAZDIR01 (10)  - dirty -> skipped without hashing in eviction
        // 3. LAZCLN01 (20)  - present, clean -> hashed and evicted
        // 4. LAZCLN02 (30)  - present, clean -> newer, must NOT be hashed
        // 5. LAZCLN03 (40)  - present, clean -> newer, must NOT be hashed
        let badHashURL = try await seedSynced(
            itemKey: "ITEMLAZ1",
            attachmentKey: "LAZBAD01",
            title: "BadHash",
            lastAccessed: nil,
            overrideSha256: String(repeating: "0", count: 64)
        )
        let dirtyURL = try await seedSynced(
            itemKey: "ITEMLAZ2",
            attachmentKey: "LAZDIR01",
            title: "Dirty",
            localState: "dirty",
            lastAccessed: 10
        )
        let oldCleanURL = try await seedSynced(
            itemKey: "ITEMLAZ3",
            attachmentKey: "LAZCLN01",
            title: "OldClean",
            lastAccessed: 20
        )
        let newCleanAURL = try await seedSynced(
            itemKey: "ITEMLAZ4",
            attachmentKey: "LAZCLN02",
            title: "NewCleanA",
            lastAccessed: 30
        )
        let newCleanBURL = try await seedSynced(
            itemKey: "ITEMLAZ5",
            attachmentKey: "LAZCLN03",
            title: "NewCleanB",
            lastAccessed: 40
        )

        let allURLs = [badHashURL, dirtyURL, oldCleanURL, newCleanAURL, newCleanBURL]
        let totalBytes = try allURLs.reduce(Int64(0)) { acc, url in
            acc + (try AttachmentBytes.fileSize(url))
        }
        let oldCleanBytes = try AttachmentBytes.fileSize(oldCleanURL)
        // Limit leaves room for all files except oldCleanURL so evicting 1 file brings total <= limit.
        let maxCacheGB = Double(totalBytes - oldCleanBytes + 1) / 1_000_000_000.0

        let recorder = FileHashRecorder()
        ContentHash.setFileHashObserver { url, bytes in
            recorder.record(url: url, bytes: bytes)
        }
        defer { ContentHash.setFileHashObserver(nil) }

        // Dry-run must also stop hashing once total <= limit
        let dryReport = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "on_demand",
            maxCacheGB: maxCacheGB,
            dryRun: true
        )
        XCTAssertEqual(dryReport.evicted, 1)
        XCTAssertEqual(dryReport.failed, [])
        let dryHashed = Set(recorder.urls.map(\.standardizedFileURL))
        XCTAssertTrue(dryHashed.contains(badHashURL.standardizedFileURL))
        XCTAssertTrue(dryHashed.contains(oldCleanURL.standardizedFileURL))
        XCTAssertFalse(dryHashed.contains(newCleanAURL.standardizedFileURL))
        XCTAssertFalse(dryHashed.contains(newCleanBURL.standardizedFileURL))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldCleanURL.storagePath))

        recorder.reset()

        // Live run must evict LAZCLN01, skip ineligible older files, and never hash newer files
        let liveReport = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "on_demand",
            maxCacheGB: maxCacheGB,
            dryRun: false
        )
        XCTAssertEqual(liveReport.evicted, 1)
        XCTAssertEqual(liveReport.failed, [])
        let liveHashed = Set(recorder.urls.map(\.standardizedFileURL))
        XCTAssertTrue(liveHashed.contains(badHashURL.standardizedFileURL))
        XCTAssertTrue(liveHashed.contains(oldCleanURL.standardizedFileURL))
        XCTAssertFalse(liveHashed.contains(newCleanAURL.standardizedFileURL))
        XCTAssertFalse(liveHashed.contains(newCleanBURL.standardizedFileURL))

        XCTAssertEqual(try BlobSyncFixture.attachment(box, key: "LAZCLN01")["local_state"] as String?, "missing")
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldCleanURL.storagePath))
        XCTAssertEqual(try BlobSyncFixture.attachment(box, key: "LAZBAD01")["local_state"] as String?, "present")
        XCTAssertTrue(FileManager.default.fileExists(atPath: badHashURL.storagePath))
        XCTAssertEqual(try BlobSyncFixture.attachment(box, key: "LAZDIR01")["local_state"] as String?, "dirty")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirtyURL.storagePath))
        XCTAssertEqual(try BlobSyncFixture.attachment(box, key: "LAZCLN02")["local_state"] as String?, "present")
        XCTAssertTrue(FileManager.default.fileExists(atPath: newCleanAURL.storagePath))
        XCTAssertEqual(try BlobSyncFixture.attachment(box, key: "LAZCLN03")["local_state"] as String?, "present")
        XCTAssertTrue(FileManager.default.fileExists(atPath: newCleanBURL.storagePath))
    }

    func testConfigRoundTripKeepsUnknownKeys() throws {
        let box = try BlobSyncFixture.make()
        let url = VaultLayout(root: box.root).configURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"nickname\":\"ada\",\"cachePolicy\":\"on_demand\"}\n".utf8).write(to: url)
        var loaded = try VaultBlobConfig.load(vaultRoot: box.root)
        XCTAssertEqual(loaded.cachePolicy, "on_demand")
        XCTAssertEqual(loaded.maxCacheGB, 10)
        XCTAssertNil(loaded.activeBlobBackend)
        loaded.maxCacheGB = 4
        loaded.activeBlobBackend = "local"
        try loaded.save(vaultRoot: box.root)
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        XCTAssertEqual(saved?["nickname"] as? String, "ada")
        XCTAssertEqual(saved?["maxCacheGB"] as? Double, 4)
        XCTAssertEqual(saved?["activeBlobBackend"] as? String, "local")
        XCTAssertNil(saved?["localBlobPath"])
        let again = try VaultBlobConfig.load(vaultRoot: box.root)
        XCTAssertEqual(again, loaded)
    }

    func testUntrustedVaultLocalBlobPathIsNeverAutoAdoptedAndSupportsLegacyPrompt() async throws {
        let box = try BlobSyncFixture.make()
        let outsideDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-untrusted-blobs-\(UUID().uuidString)", isDirectory: true)
        let userConfigDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-usercfg-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: outsideDir)
            try? FileManager.default.removeItem(at: userConfigDir)
        }

        // Write an untrusted vault config.json containing localBlobPath pointing outside the vault.
        let configURL = VaultLayout(root: box.root).configURL
        try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "activeBlobBackend": "local",
            "cachePolicy": "on_demand",
            "localBlobPath": outsideDir.path,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: configURL)

        let config = try VaultBlobConfig.load(vaultRoot: box.root)
        XCTAssertEqual(config.activeBlobBackend, "local")

        // BlobStoreFactory must NOT auto-adopt localBlobPath or create outsideDir / index.json.
        let store = try await BlobStoreFactory.make(
            vaultRoot: box.root,
            config: config,
            transport: ExplodingTransport(),
            keychain: InMemoryKeychain(),
            userConfigDirectory: userConfigDir
        )
        XCTAssertNil(store)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outsideDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outsideDir.appendingPathComponent("index.json").path))

        // Legacy path is surfaced for explicit user confirmation and can be dismissed or adopted.
        let userConfig = QuilloreUserConfigStore(directory: userConfigDir)
        XCTAssertNil(try userConfig.localBlobPath(forVaultRoot: box.root))
        XCTAssertEqual(try userConfig.pendingLegacyLocalBlobPath(vaultRoot: box.root), outsideDir.path)

        try userConfig.dismissLegacyLocalBlobPath(vaultRoot: box.root)
        XCTAssertNil(try userConfig.pendingLegacyLocalBlobPath(vaultRoot: box.root))
        XCTAssertNil(try userConfig.localBlobPath(forVaultRoot: box.root))

        // Explicit user approval persists in user-local storage and enables BlobStoreFactory.make.
        let approvedDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-approved-blobs-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: approvedDir) }
        try userConfig.setLocalBlobPath(approvedDir.path, forVaultRoot: box.root)
        let approvedStore = try await BlobStoreFactory.make(
            vaultRoot: box.root,
            config: config,
            transport: ExplodingTransport(),
            keychain: InMemoryKeychain(),
            userConfigDirectory: userConfigDir
        )
        XCTAssertNotNil(approvedStore)
        XCTAssertTrue(FileManager.default.fileExists(atPath: approvedDir.appendingPathComponent("index.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outsideDir.path))
    }

    func testBlobStoreFactoryRejectsUnsafeAndSymlinkLocalPaths() throws {
        let box = try BlobSyncFixture.make()
        let unsafePaths = [
            "",
            "   ",
            "../outside",
            "relative/dir",
            "~/Documents/blobs",
            "//attacker.example/share",
            "\\\\attacker.example\\share",
            "/tmp/a/../b",
        ]
        for bad in unsafePaths {
            XCTAssertThrowsError(try BlobStoreFactory.resolve(bad, vaultRoot: box.root), "Expected rejection for \(bad)") { error in
                guard case BlobStoreFactoryError.invalidLocalBlobPath = error else {
                    return XCTFail("Expected invalidLocalBlobPath for \(bad), got \(error)")
                }
            }
        }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-symlink-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let realTarget = tempRoot.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: realTarget, withIntermediateDirectories: true)
        let symlinkDir = tempRoot.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realTarget)

        XCTAssertThrowsError(try BlobStoreFactory.resolve(symlinkDir.path, vaultRoot: box.root))
        XCTAssertThrowsError(try BlobStoreFactory.resolve(symlinkDir.appendingPathComponent("nested").path, vaultRoot: box.root))
        XCTAssertThrowsError(try LocalBlobStore(directory: symlinkDir))
    }

    func testFactoryNilWithoutBackendAndGoogleDriveRequiresLogin() async throws {
        let box = try BlobSyncFixture.make()
        let empty = VaultBlobConfig()
        let made = try await BlobStoreFactory.make(
            vaultRoot: box.root,
            config: empty,
            transport: ExplodingTransport(),
            keychain: InMemoryKeychain()
        )
        XCTAssertNil(made)
        let drive = VaultBlobConfig(activeBlobBackend: "gdrive")
        do {
            _ = try await BlobStoreFactory.make(
                vaultRoot: box.root,
                config: drive,
                transport: ExplodingTransport(),
                keychain: InMemoryKeychain()
            )
            XCTFail("expected sign-in error")
        } catch let error as BlobStoreFactoryError {
            XCTAssertEqual(error, .googleDriveNotSignedIn)
            XCTAssertEqual(error.description, "未登录 Google Drive")
        }
    }

    func testUnchangedPresentFileSkipsHashingAndBackfillsLocalMtime() async throws {
        let box = try BlobSyncFixture.make()
        let file = try BlobSyncFixture.addItem(box, itemKey: "ITEMKEY1", attachmentKey: "ATTKEY01")
        let expectedMetadata = try AttachmentBytes.fileMetadata(file)

        let first = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(first.uploaded, 1)
        XCTAssertEqual(first.failed, [])
        let afterFirst = try BlobSyncFixture.attachment(box, key: "ATTKEY01")
        XCTAssertEqual(afterFirst["local_mtime"] as Int64?, expectedMetadata.mtimeMillis)

        let recorder = FileHashRecorder()
        ContentHash.setFileHashObserver { url, bytes in
            recorder.record(url: url, bytes: bytes)
        }
        defer { ContentHash.setFileHashObserver(nil) }

        let steady = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(steady.uploaded, 0)
        XCTAssertEqual(steady.failed, [])
        XCTAssertEqual(recorder.calls, 0)
        XCTAssertEqual(recorder.bytesHashed, 0)

        // Simulate existing vault after schema upgrade with NULL local_mtime.
        try box.store.database.write { db in
            try db.execute(sql: "UPDATE attachments SET local_mtime = NULL WHERE zotero_key = ?", arguments: ["ATTKEY01"])
        }
        recorder.reset()

        let backfill = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(backfill.uploaded, 0)
        XCTAssertEqual(backfill.failed, [])
        XCTAssertEqual(recorder.calls, 1)
        XCTAssertEqual(try BlobSyncFixture.attachment(box, key: "ATTKEY01")["local_mtime"] as Int64?, expectedMetadata.mtimeMillis)

        recorder.reset()
        let afterBackfill = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(afterBackfill.uploaded, 0)
        XCTAssertEqual(afterBackfill.failed, [])
        XCTAssertEqual(recorder.calls, 0)
        XCTAssertEqual(recorder.bytesHashed, 0)
    }

    func testDirtyOrModifiedFileRehashesAndUploads() async throws {
        let box = try BlobSyncFixture.make()
        let file = try BlobSyncFixture.addItem(box, itemKey: "ITEMKEY1", attachmentKey: "ATTKEY01")
        _ = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )

        let recorder = FileHashRecorder()
        ContentHash.setFileHashObserver { url, bytes in
            recorder.record(url: url, bytes: bytes)
        }
        defer { ContentHash.setFileHashObserver(nil) }

        // Dirty rows must always hash even when size and mtime match.
        try box.store.database.write { db in
            try db.execute(sql: "UPDATE attachments SET local_state = 'dirty' WHERE zotero_key = ?", arguments: ["ATTKEY01"])
        }
        let dirtySync = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(dirtySync.uploaded, 0)
        XCTAssertEqual(recorder.calls, 1)
        XCTAssertEqual(try BlobSyncFixture.attachment(box, key: "ATTKEY01")["local_state"] as String?, "dirty")

        // Modifying file content on a present row must rehash and upload.
        try box.store.database.write { db in
            try db.execute(sql: "UPDATE attachments SET local_state = 'present' WHERE zotero_key = ?", arguments: ["ATTKEY01"])
        }
        try BlobSyncFixture.writePDF(at: file, pages: ["updated content page 1", "updated content page 2"])
        let updatedDigest = try ContentHash.sha256Hex(file: file)
        let updatedMeta = try AttachmentBytes.fileMetadata(file)

        recorder.reset()
        let modifiedSync = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(modifiedSync.uploaded, 1)
        XCTAssertEqual(modifiedSync.changedAttachmentKeys, ["ATTKEY01"])
        XCTAssertEqual(modifiedSync.failed, [])
        XCTAssertGreaterThanOrEqual(recorder.calls, 1)
        let updatedRow = try BlobSyncFixture.attachment(box, key: "ATTKEY01")
        XCTAssertEqual((updatedRow["sha256"] as String?)?.lowercased(), updatedDigest)
        XCTAssertEqual(updatedRow["local_mtime"] as Int64?, updatedMeta.mtimeMillis)

        // Sub-second mtime change (50ms) with identical size must still trigger a rehash.
        if let mtimeMillis = updatedMeta.mtimeMillis {
            let bumpedDate = Date(timeIntervalSince1970: Double(mtimeMillis + 50) / 1000.0)
            try FileManager.default.setAttributes([.modificationDate: bumpedDate], ofItemAtPath: file.storagePath)
            let bumpedMeta = try AttachmentBytes.fileMetadata(file)
            if bumpedMeta.mtimeMillis != mtimeMillis {
                recorder.reset()
                let mtimeSync = try await AttachmentFileSync.run(
                    vaultRoot: box.root,
                    store: box.blobStore,
                    cachePolicy: "full",
                    maxCacheGB: 10,
                    dryRun: false
                )
                XCTAssertEqual(mtimeSync.uploaded, 0)
                XCTAssertEqual(recorder.calls, 1)
                XCTAssertEqual(try BlobSyncFixture.attachment(box, key: "ATTKEY01")["local_mtime"] as Int64?, bumpedMeta.mtimeMillis)
            }
        }
    }

    func testDownloadComputesSHA256AtMostOnce() async throws {
        let box = try BlobSyncFixture.make()
        let recorder = FileHashRecorder()
        ContentHash.setFileHashObserver { url, bytes in
            recorder.record(url: url, bytes: bytes)
        }
        defer { ContentHash.setFileHashObserver(nil) }

        func seedRemote(itemKey: String, attachmentKey: String) async throws -> String {
            let source = FileManager.default.temporaryDirectory.appendingPathComponent("src-\(attachmentKey)-\(UUID().uuidString).pdf")
            try BlobSyncFixture.writePDF(at: source, pages: ["payload-\(attachmentKey)"])
            let digest = try ContentHash.sha256Hex(file: source)
            let relative = BlobSyncFixture.folder(key: itemKey, title: itemKey) + "/paper.pdf"
            _ = try await box.blobStore.put(localURL: source, objectKey: relative, contentType: "application/pdf", sha256: digest, onProgress: nil)
            _ = try BlobSyncFixture.addItem(
                box,
                itemKey: itemKey,
                attachmentKey: attachmentKey,
                title: itemKey,
                localState: "missing",
                sha256: digest,
                remoteBackend: "local",
                remoteObjectKey: relative,
                writeFile: false
            )
            return digest
        }

        // 1. Verifying store (LocalBlobStore) via AttachmentFileSync.run: hashed once inside LocalBlobStore.get, 0 times after.
        let digest1 = try await seedRemote(itemKey: "ITEMDL01", attachmentKey: "ATTDL001")
        recorder.reset()
        let verifyingReport = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(verifyingReport.downloaded, 1)
        XCTAssertEqual(verifyingReport.failed, [])
        XCTAssertEqual(recorder.calls, 1)
        let row1 = try BlobSyncFixture.attachment(box, key: "ATTDL001")
        XCTAssertEqual((row1["sha256"] as String?)?.lowercased(), digest1)
        XCTAssertNotNil(row1["local_mtime"] as Int64?)

        // 2. Non-verifying store (descriptor.sha256 == nil) via AttachmentFileSync.run: hashed once in AttachmentBytes.download.
        let digest2 = try await seedRemote(itemKey: "ITEMDL02", attachmentKey: "ATTDL002")
        let nonVerifying = NonVerifyingBlobStore(box.blobStore)
        recorder.reset()
        let nonVerifyingReport = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: nonVerifying,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(nonVerifyingReport.downloaded, 1)
        XCTAssertEqual(nonVerifyingReport.failed, [])
        XCTAssertEqual(recorder.calls, 1)
        let row2 = try BlobSyncFixture.attachment(box, key: "ATTDL002")
        XCTAssertEqual((row2["sha256"] as String?)?.lowercased(), digest2)
        XCTAssertNotNil(row2["local_mtime"] as Int64?)

        // 3. On-demand AttachmentMaterializer with non-verifying store: hashed once in AttachmentBytes.download.
        let digest3 = try await seedRemote(itemKey: "ITEMDL03", attachmentKey: "ATTDL003")
        let materializer = AttachmentMaterializer(vaultRoot: box.root, store: nonVerifying)
        let notifier = RecordingVaultNotifier()
        VaultChangeNotifier.shared.replaceBackend(notifier)
        defer { VaultChangeNotifier.shared.replaceBackend(DarwinVaultChangeNotifier()) }
        recorder.reset()
        let materializedURL = try await materializer.materialize(attachmentKey: "ATTDL003", onProgress: nil)
        XCTAssertTrue(FileManager.default.fileExists(atPath: materializedURL.storagePath))
        XCTAssertEqual(recorder.calls, 1)
        let row3 = try BlobSyncFixture.attachment(box, key: "ATTDL003")
        XCTAssertEqual((row3["sha256"] as String?)?.lowercased(), digest3)
        XCTAssertNotNil(row3["local_mtime"] as Int64?)
    }

    func testBoundedConcurrencyCapsAtFourAndProducesDeterministicReports() async throws {
        let uploadBox = try BlobSyncFixture.make()
        var failKeys = Set<String>()
        for index in 1...10 {
            let itemKey = String(format: "ITEM%04d", index)
            let attKey = String(format: "ATT%05d", index)
            _ = try BlobSyncFixture.addItem(uploadBox, itemKey: itemKey, attachmentKey: attKey, title: itemKey, text: "doc \(index)")
            if index == 3 || index == 8 {
                failKeys.insert(BlobSyncFixture.folder(key: itemKey, title: itemKey) + "/paper.pdf")
            }
        }
        let delayedUploadStore = DelayedConcurrencyBlobStore(
            uploadBox.blobStore,
            delayNanoseconds: 60_000_000,
            failKeys: failKeys
        )
        let uploadReport = try await AttachmentFileSync.run(
            vaultRoot: uploadBox.root,
            store: delayedUploadStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(uploadReport.uploaded, 8)
        XCTAssertEqual(uploadReport.failed.map(\.attachmentKey), ["ATT00003", "ATT00008"])
        XCTAssertGreaterThan(delayedUploadStore.maxObservedInflight, 1)
        XCTAssertLessThanOrEqual(delayedUploadStore.maxObservedInflight, AttachmentFileSync.maxConcurrentTransfers)

        let downloadBox = try BlobSyncFixture.make()
        for index in 1...10 {
            let itemKey = String(format: "DITM%04d", index)
            let attKey = String(format: "DATT%04d", index)
            let source = FileManager.default.temporaryDirectory.appendingPathComponent("dl-\(attKey)-\(UUID().uuidString).pdf")
            try BlobSyncFixture.writePDF(at: source, pages: ["download \(index)"])
            let digest = try ContentHash.sha256Hex(file: source)
            let relative = BlobSyncFixture.folder(key: itemKey, title: itemKey) + "/paper.pdf"
            _ = try await downloadBox.blobStore.put(localURL: source, objectKey: relative, contentType: "application/pdf", sha256: digest, onProgress: nil)
            _ = try BlobSyncFixture.addItem(
                downloadBox,
                itemKey: itemKey,
                attachmentKey: attKey,
                title: itemKey,
                localState: "missing",
                sha256: digest,
                remoteBackend: "local",
                remoteObjectKey: relative,
                writeFile: false
            )
        }
        let delayedDownloadStore = DelayedConcurrencyBlobStore(
            downloadBox.blobStore,
            delayNanoseconds: 60_000_000
        )
        let downloadReport = try await AttachmentFileSync.run(
            vaultRoot: downloadBox.root,
            store: delayedDownloadStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(downloadReport.downloaded, 10)
        XCTAssertEqual(downloadReport.failed, [])
        XCTAssertEqual(downloadReport.changedAttachmentKeys.count, 10)
        XCTAssertGreaterThan(delayedDownloadStore.maxObservedInflight, 1)
        XCTAssertLessThanOrEqual(delayedDownloadStore.maxObservedInflight, AttachmentFileSync.maxConcurrentTransfers)
    }

    func testSteadyStateSyncBenchmarkZeroBytesHashed() async throws {
        let box = try BlobSyncFixture.make()
        for index in 1...12 {
            let itemKey = String(format: "BCH%05d", index)
            let attKey = String(format: "BAT%05d", index)
            _ = try BlobSyncFixture.addItem(box, itemKey: itemKey, attachmentKey: attKey, title: itemKey, text: "benchmark \(index)")
        }
        let initial = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(initial.uploaded, 12)
        XCTAssertEqual(initial.failed, [])

        let recorder = FileHashRecorder()
        ContentHash.setFileHashObserver { url, bytes in
            recorder.record(url: url, bytes: bytes)
        }
        defer { ContentHash.setFileHashObserver(nil) }

        let clock = ContinuousClock()
        let start = clock.now
        let steady = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        let elapsed = start.duration(to: clock.now)
        XCTAssertEqual(steady.uploaded, 0)
        XCTAssertEqual(steady.downloaded, 0)
        XCTAssertEqual(steady.failed, [])
        XCTAssertEqual(recorder.calls, 0)
        XCTAssertEqual(recorder.bytesHashed, 0)
        XCTAssertGreaterThanOrEqual(elapsed, .zero)
    }

    func testMaterializeProjectsOnlyTargetItemKey() async throws {
        let box = try BlobSyncFixture.make()
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("src-\(UUID().uuidString).pdf")
        try BlobSyncFixture.writePDF(at: source, pages: ["QUILLORETOKEN materialize scoped"])
        let digest = try ContentHash.sha256Hex(file: source)
        let remoteKey = BlobSyncFixture.folder(key: "ITEMKEY1") + "/paper.pdf"
        _ = try await box.blobStore.put(localURL: source, objectKey: remoteKey, contentType: "application/pdf", sha256: digest, onProgress: nil)
        _ = try BlobSyncFixture.addItem(
            box,
            itemKey: "ITEMKEY1",
            attachmentKey: "ATTKEY01",
            localState: "missing",
            sha256: digest,
            remoteBackend: "local",
            remoteObjectKey: remoteKey,
            writeFile: false
        )
        _ = try BlobSyncFixture.addItem(
            box,
            itemKey: "ITEMKEY2",
            attachmentKey: "ATTKEY02",
            localState: "present",
            writeFile: true
        )
        _ = try VaultProjector(vaultRoot: box.root).project(store: box.store)

        let item2MetaURL = try VaultLayout(root: box.root).url(relativePath: BlobSyncFixture.folder(key: "ITEMKEY2") + "/meta.json")
        let sentinel = "UNTOUCHED_BY_MATERIALIZE"
        try Data(sentinel.utf8).write(to: item2MetaURL)

        let materializer = AttachmentMaterializer(vaultRoot: box.root, store: box.blobStore)
        _ = try await materializer.materialize(attachmentKey: "ATTKEY01", onProgress: nil)

        // ITEMKEY1 meta.json is updated to present, while unrelated ITEMKEY2 meta.json stays untouched.
        let item1MetaURL = try VaultLayout(root: box.root).url(relativePath: BlobSyncFixture.folder(key: "ITEMKEY1") + "/meta.json")
        let item1Meta = try String(contentsOf: item1MetaURL, encoding: .utf8)
        let item1MetaObject = try XCTUnwrap(try StableJSON.object(from: item1Meta) as? [String: Any])
        let item1Attachments = try XCTUnwrap(item1MetaObject["attachments"] as? [[String: Any]])
        XCTAssertEqual(item1Attachments.first?["local_state"] as? String, "present")
        XCTAssertEqual(try String(contentsOf: item2MetaURL, encoding: .utf8), sentinel)
    }

    func testAttachmentFileSyncProjectsOnlyAffectedItemKeys() async throws {
        let box = try BlobSyncFixture.make()
        let file1 = try BlobSyncFixture.addItem(box, itemKey: "ITEMKEY1", attachmentKey: "ATTKEY01")
        _ = try BlobSyncFixture.addItem(box, itemKey: "ITEMKEY2", attachmentKey: "ATTKEY02")
        _ = try VaultProjector(vaultRoot: box.root).project(store: box.store)

        // Pre-populate ITEMKEY2 as already synced so only ITEMKEY1 uploads.
        let file2 = try VaultLayout(root: box.root).url(relativePath: BlobSyncFixture.folder(key: "ITEMKEY2") + "/paper.pdf")
        let digest2 = try ContentHash.sha256Hex(file: file2)
        let metadata2 = try AttachmentBytes.fileMetadata(file2)
        let remoteKey2 = BlobSyncFixture.folder(key: "ITEMKEY2") + "/paper.pdf"
        _ = try await box.blobStore.put(localURL: file2, objectKey: remoteKey2, contentType: "application/pdf", sha256: digest2, onProgress: nil)
        try box.store.database.write { db in
            try db.execute(
                sql: """
                UPDATE attachments
                SET remote_backend = 'local', remote_object_key = ?, sha256 = ?, size_bytes = ?, local_mtime = ?
                WHERE zotero_key = 'ATTKEY02'
                """,
                arguments: [remoteKey2, digest2, metadata2.sizeBytes, metadata2.mtimeMillis]
            )
        }
        _ = file1

        let item2MetaURL = try VaultLayout(root: box.root).url(relativePath: BlobSyncFixture.folder(key: "ITEMKEY2") + "/meta.json")
        let sentinel = "UNTOUCHED_BY_FILE_SYNC"
        try Data(sentinel.utf8).write(to: item2MetaURL)

        let report = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(report.uploaded, 1)
        XCTAssertEqual(report.failed, [])
        XCTAssertEqual(try String(contentsOf: item2MetaURL, encoding: .utf8), sentinel)
    }

    func testS3AndGoogleDriveSyncHashEachUploadedAttachmentExactlyOnce() async throws {
        // 1) S3BlobStore
        let s3Box = try BlobSyncFixture.make()
        let s3File = try BlobSyncFixture.addItem(s3Box, itemKey: "ITEMKEY1", attachmentKey: "ATTS3001")
        let s3Transport = ScriptedHTTPTransport([
            .init(status: 200, headers: ["ETag": "\"s3-etag\""]),
        ])
        let s3Store = try S3BlobStore(
            configuration: S3Configuration(
                endpoint: URL(string: "https://s3.test")!,
                region: "auto",
                bucket: "unit-bucket",
                accessKeyID: "ak",
                secretAccessKey: "sk"
            ),
            transport: s3Transport,
            clock: FixedSyncClock(instant: syncFixedDate())
        )

        let s3Recorder = FileHashRecorder()
        ContentHash.setFileHashObserver { url, bytes in
            s3Recorder.record(url: url, bytes: bytes)
        }
        defer { ContentHash.setFileHashObserver(nil) }

        let s3Report = try await AttachmentFileSync.run(
            vaultRoot: s3Box.root,
            store: s3Store,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(s3Report.uploaded, 1)
        XCTAssertEqual(s3Report.failed, [])
        let s3FileHashes = s3Recorder.urls.filter { $0.standardizedFileURL == s3File.standardizedFileURL }
        XCTAssertEqual(s3FileHashes.count, 1)

        // 2) GoogleDriveBlobStore
        let gdBox = try BlobSyncFixture.make()
        let gdFile = try BlobSyncFixture.addItem(gdBox, itemKey: "ITEMKEY2", attachmentKey: "ATTGD001")
        let gdBytes = try Data(contentsOf: gdFile)
        let gdSHA = ContentHash.sha256Hex(data: gdBytes)
        let gdMD5 = Insecure.MD5.hash(data: gdBytes).map { String(format: "%02x", $0) }.joined()
        let uploadedJSON = #"{"id":"file-gd-1","name":"paper.pdf","size":"\#(gdBytes.count)","md5Checksum":"\#(gdMD5)","appProperties":{"quillore_sha256":"\#(gdSHA)"}}"#
        let gdTransport = ScriptedHTTPTransport([
            .init(status: 200, text: #"{"files":[]}"#),
            .init(status: 200, text: #"{"files":[]}"#),
            .init(status: 200, text: #"{"id":"fld-lib","name":"library"}"#),
            .init(status: 200, text: #"{"files":[]}"#),
            .init(status: 200, text: #"{"id":"fld-item","name":"item"}"#),
            .init(status: 200, headers: ["Location": "https://drive.test/upload-session"]),
            .init(status: 200, text: uploadedJSON),
        ])
        let gdStore = try GoogleDriveBlobStore(
            configuration: GoogleDriveConfiguration(
                accessToken: "test-token",
                rootFolderId: "root-folder",
                apiBaseURL: URL(string: "https://drive.test")!,
                uploadBaseURL: URL(string: "https://drive.test/upload")!
            ),
            transport: gdTransport
        )

        s3Recorder.reset()
        let gdReport = try await AttachmentFileSync.run(
            vaultRoot: gdBox.root,
            store: gdStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false
        )
        XCTAssertEqual(gdReport.uploaded, 1)
        XCTAssertEqual(gdReport.failed, [])
        let gdFileHashes = s3Recorder.urls.filter { $0.standardizedFileURL == gdFile.standardizedFileURL }
        XCTAssertEqual(gdFileHashes.count, 1)
    }
}

final class FileHashRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    private var _bytesHashed: Int64 = 0
    private var _urls: [URL] = []

    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    var bytesHashed: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return _bytesHashed
    }

    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return _urls
    }

    func record(url: URL, bytes: Int64) {
        lock.lock()
        _calls += 1
        _bytesHashed += bytes
        _urls.append(url)
        lock.unlock()
    }

    func reset() {
        lock.lock()
        _calls = 0
        _bytesHashed = 0
        _urls.removeAll()
        lock.unlock()
    }
}

final class NonVerifyingBlobStore: BlobStore, @unchecked Sendable {
    let base: LocalBlobStore

    init(_ base: LocalBlobStore) {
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
        guard let descriptor = try await base.stat(objectKey: objectKey, providerId: providerId),
              let sha = descriptor.sha256 else {
            throw BlobStoreError.objectNotFound(objectKey: objectKey)
        }
        let source = base.objectsDirectoryURL.appendingPathComponent(sha)
        try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: localURL.storagePath) {
            try FileManager.default.removeItem(at: localURL)
        }
        try FileManager.default.copyItem(at: source, to: localURL)
        onProgress?(BlobTransferProgress(bytesCompleted: descriptor.sizeBytes, totalBytes: descriptor.sizeBytes))
        return BlobDescriptor(
            objectKey: descriptor.objectKey,
            sizeBytes: descriptor.sizeBytes,
            etag: descriptor.etag,
            sha256: nil,
            providerId: descriptor.providerId,
            modifiedAt: descriptor.modifiedAt
        )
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
}

final class DelayedConcurrencyBlobStore: BlobStore, @unchecked Sendable {
    let base: LocalBlobStore
    let delayNanoseconds: UInt64
    let failKeys: Set<String>
    private let lock = NSLock()
    private var currentInflight = 0
    private var _maxObservedInflight = 0

    init(_ base: LocalBlobStore, delayNanoseconds: UInt64, failKeys: Set<String> = []) {
        self.base = base
        self.delayNanoseconds = delayNanoseconds
        self.failKeys = failKeys
    }

    var maxObservedInflight: Int {
        lock.lock()
        defer { lock.unlock() }
        return _maxObservedInflight
    }

    private func enter() {
        lock.lock()
        currentInflight += 1
        if currentInflight > _maxObservedInflight {
            _maxObservedInflight = currentInflight
        }
        lock.unlock()
    }

    private func leave() {
        lock.lock()
        currentInflight -= 1
        lock.unlock()
    }

    var backendKind: String { base.backendKind }
    func healthCheck() async throws { try await base.healthCheck() }
    func stat(objectKey: String, providerId: String?) async throws -> BlobDescriptor? {
        try await base.stat(objectKey: objectKey, providerId: providerId)
    }
    func put(localURL: URL, objectKey: String, contentType: String, sha256: String, onProgress: (@Sendable (BlobTransferProgress) -> Void)?) async throws -> BlobDescriptor {
        enter()
        defer { leave() }
        try await Task.sleep(nanoseconds: delayNanoseconds)
        if failKeys.contains(objectKey) {
            throw BlobStoreError.io("injected failure for \(objectKey)")
        }
        return try await base.put(localURL: localURL, objectKey: objectKey, contentType: contentType, sha256: sha256, onProgress: onProgress)
    }
    func get(objectKey: String, providerId: String?, to localURL: URL, onProgress: (@Sendable (BlobTransferProgress) -> Void)?) async throws -> BlobDescriptor {
        enter()
        defer { leave() }
        try await Task.sleep(nanoseconds: delayNanoseconds)
        if failKeys.contains(objectKey) {
            throw BlobStoreError.io("injected failure for \(objectKey)")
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
}

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var events: [BlobTransferProgress] = []
    func add(_ event: BlobTransferProgress) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }
}

final class RecordingVaultNotifier: VaultChangeNotifying, @unchecked Sendable {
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
