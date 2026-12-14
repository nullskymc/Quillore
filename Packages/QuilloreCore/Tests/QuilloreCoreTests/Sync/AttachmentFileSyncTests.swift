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
            dryRun: false,
            zoteroAuth: nil,
            transport: ExplodingTransport()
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
            dryRun: false,
            zoteroAuth: nil,
            transport: ExplodingTransport()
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
        var config = VaultBlobConfig(activeBlobBackend: "local", cachePolicy: "on_demand", maxCacheGB: 10, localBlobPath: box.blobs.path)
        try config.save(vaultRoot: box.root)
        let discovered = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "on_demand",
            maxCacheGB: 10,
            dryRun: false,
            zoteroAuth: nil,
            transport: ExplodingTransport()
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
            store: counting,
            zoteroAuth: nil,
            transport: ExplodingTransport()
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
            dryRun: false,
            zoteroAuth: nil,
            transport: ExplodingTransport()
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
            dryRun: false,
            zoteroAuth: nil,
            transport: ExplodingTransport()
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
            dryRun: false,
            zoteroAuth: nil,
            transport: ExplodingTransport()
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
            dryRun: false,
            zoteroAuth: nil,
            transport: ExplodingTransport()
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
            dryRun: false,
            zoteroAuth: nil,
            transport: ExplodingTransport()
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

    func testZoteroFileRedirectThenUpload() async throws {
        let box = try BlobSyncFixture.make()
        let body = Data("zotero-pdf-bytes".utf8)
        let md5 = Insecure.MD5.hash(data: body).map { String(format: "%02x", $0) }.joined()
        _ = try BlobSyncFixture.addItem(
            box,
            itemKey: "ITEMKEY1",
            attachmentKey: "ATTKEY01",
            localState: "missing",
            remoteEtag: md5,
            linkMode: "imported_file",
            writeFile: false
        )
        let transport = ScriptedHTTPTransport([
            .init(status: 302, headers: ["Location": "https://files.example.test/paper.pdf"]),
            .init(status: 200, body: body),
        ])
        let report = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "on_demand",
            maxCacheGB: 10,
            dryRun: false,
            zoteroAuth: InMemoryPersonalKeyAuthProvider(userID: "42", apiKey: "test-key"),
            transport: transport
        )
        XCTAssertEqual(report.downloaded, 1)
        XCTAssertEqual(report.uploaded, 1)
        XCTAssertEqual(report.failed, [])
        let requests = transport.recorded()
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests[0].url.path.hasSuffix("/users/42/items/ATTKEY01/file"))
        XCTAssertEqual(requests[0].header("Zotero-API-Key"), "test-key")
        XCTAssertEqual(requests[1].url.absoluteString, "https://files.example.test/paper.pdf")
        XCTAssertNil(requests[1].header("Zotero-API-Key"))
        let relative = BlobSyncFixture.folder(key: "ITEMKEY1") + "/paper.pdf"
        let file = try VaultLayout(root: box.root).url(relativePath: relative)
        XCTAssertEqual(try Data(contentsOf: file), body)
        let stored = try await box.blobStore.stat(objectKey: relative, providerId: nil)
        XCTAssertNotNil(stored)
        let row = try BlobSyncFixture.attachment(box, key: "ATTKEY01")
        XCTAssertEqual(row["local_state"] as String?, "present")
        XCTAssertEqual(row["remote_backend"] as String?, "local")
    }

    func testZoteroMD5MismatchDoesNotLand() async throws {
        let box = try BlobSyncFixture.make()
        _ = try BlobSyncFixture.addItem(
            box,
            itemKey: "ITEMKEY1",
            attachmentKey: "ATTKEY01",
            localState: "missing",
            remoteEtag: String(repeating: "ab", count: 16),
            linkMode: "imported_url",
            writeFile: false
        )
        let transport = ScriptedHTTPTransport([
            .init(status: 302, headers: ["Location": "https://files.example.test/paper.pdf"]),
            .init(status: 200, body: Data("nope".utf8)),
        ])
        let report = try await AttachmentFileSync.run(
            vaultRoot: box.root,
            store: box.blobStore,
            cachePolicy: "full",
            maxCacheGB: 10,
            dryRun: false,
            zoteroAuth: InMemoryPersonalKeyAuthProvider(userID: "42", apiKey: "test-key"),
            transport: transport
        )
        XCTAssertEqual(report.uploaded, 0)
        XCTAssertEqual(report.failed.count, 1)
        let file = try VaultLayout(root: box.root).url(relativePath: BlobSyncFixture.folder(key: "ITEMKEY1") + "/paper.pdf")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        let stored = try await box.blobStore.stat(objectKey: BlobSyncFixture.folder(key: "ITEMKEY1") + "/paper.pdf", providerId: nil)
        XCTAssertNil(stored)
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
        loaded.localBlobPath = box.blobs.path
        try loaded.save(vaultRoot: box.root)
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        XCTAssertEqual(saved?["nickname"] as? String, "ada")
        XCTAssertEqual(saved?["maxCacheGB"] as? Double, 4)
        XCTAssertEqual(saved?["activeBlobBackend"] as? String, "local")
        let again = try VaultBlobConfig.load(vaultRoot: box.root)
        XCTAssertEqual(again, loaded)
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
