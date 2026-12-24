import Foundation
import GRDB
import XCTest
@testable import QuilloreCore

final class VaultDoctorTests: XCTestCase {
    func testHealthyVaultIsAllOk() throws {
        let box = try healthy()
        let report = try VaultDoctor.run(
            vaultRoot: box.root,
            keychain: box.keychain,
            modelDirectory: box.model,
            userConfigDirectory: box.userConfigDirectory
        )
        let bad = report.checks.filter { $0.status != .ok }
        XCTAssertEqual(bad.map(\.name), [], bad.map { "\($0.name) \($0.status.rawValue) \($0.message)" }.joined(separator: "\n"))
        XCTAssertTrue(report.ok)
        let json = String(decoding: try report.jsonData(), as: UTF8.self)
        XCTAssertFalse(json.contains("SECRETKEY"))
        XCTAssertFalse(json.contains("REFRESHSECRET"))
        XCTAssertFalse(report.textSummary().contains("SECRETKEY"))
    }

    func testBrokenVaultReportsEachProblem() throws {
        let box = try healthy()
        let folder = BlobSyncFixture.folder(key: "ITEMKEY1")
        let pdf = try VaultLayout(root: box.root).url(relativePath: folder + "/paper.pdf")
        try FileManager.default.removeItem(at: pdf)
        try FileManager.default.createDirectory(at: box.root.appendingPathComponent("library/NotInDatabase", isDirectory: true), withIntermediateDirectories: true)
        let linkParent = box.root.appendingPathComponent("collections/_Unfiled", isDirectory: true)
        try FileManager.default.createDirectory(at: linkParent, withIntermediateDirectories: true)
        let dangling = linkParent.appendingPathComponent("dangling.pdf")
        try FileManager.default.createSymbolicLink(atPath: dangling.path(percentEncoded: false), withDestinationPath: "../../library/missing.pdf")
        let absolute = linkParent.appendingPathComponent("absolute.pdf")
        try FileManager.default.createSymbolicLink(atPath: absolute.path(percentEncoded: false), withDestinationPath: "/tmp/quillore-doctor-abs")
        try box.store.database.write { db in
            try db.execute(sql: "UPDATE attachments SET sha256 = 'ffff' WHERE zotero_key = 'ATTKEY01'")
            try db.execute(
                sql: """
                INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, attempts, last_error, created_at)
                VALUES ('item', 'ITEMKEY1', 'upsert', 'token', 1, 'conflict: title', 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, attempts, last_error, created_at)
                VALUES ('note', 'NOTEKEY1', 'upsert', 'token-2', 2, 'timeout', 1)
                """
            )
        }
        try Data("{".utf8).write(to: VaultLayout(root: box.root).configURL)
        let report = try VaultDoctor.run(vaultRoot: box.root, keychain: box.keychain, modelDirectory: box.model)
        XCTAssertFalse(report.ok)
        XCTAssertEqual(status(report, "directories.files"), .error)
        XCTAssertEqual(status(report, "directories.unknown"), .warn)
        XCTAssertEqual(status(report, "symlinks"), .error)
        XCTAssertTrue(message(report, "symlinks").contains("悬空"))
        XCTAssertTrue(message(report, "symlinks").contains("绝对路径"))
        XCTAssertEqual(status(report, "index.freshness"), .warn)
        XCTAssertEqual(status(report, "sync.outbox"), .warn)
        XCTAssertTrue(message(report, "sync.outbox").contains("conflict 1"))
        XCTAssertTrue(message(report, "sync.outbox").contains("last_error 2"))
        XCTAssertEqual(status(report, "config.file"), .error)
    }

    func testFixRepairsSymlinksOnly() throws {
        let box = try healthy()
        let collections = box.root.appendingPathComponent("collections", isDirectory: true)
        if FileManager.default.fileExists(atPath: collections.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: collections)
        }
        try FileManager.default.createDirectory(at: collections.appendingPathComponent("_Unfiled", isDirectory: true), withIntermediateDirectories: true)
        let dangling = collections.appendingPathComponent("_Unfiled/gone.pdf")
        try FileManager.default.createSymbolicLink(atPath: dangling.path(percentEncoded: false), withDestinationPath: "../../library/nope.pdf")
        let before = try VaultDoctor.run(vaultRoot: box.root, fix: false, keychain: box.keychain, modelDirectory: box.model)
        XCTAssertEqual(status(before, "symlinks"), .error)
        let after = try VaultDoctor.run(vaultRoot: box.root, fix: true, keychain: box.keychain, modelDirectory: box.model)
        XCTAssertEqual(status(after, "symlinks"), .ok)
        XCTAssertFalse(BlobSyncFixture.symlinks(under: box.root).isEmpty)
        let resolved = BlobSyncFixture.symlinks(under: box.root).contains { path in
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return false }
            let url = URL(fileURLWithPath: target, relativeTo: URL(fileURLWithPath: path).deletingLastPathComponent()).standardizedFileURL
            return FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
        }
        XCTAssertTrue(resolved)
    }

    func testJournalAndMissingColumn() throws {
        let root: URL
        let keychain: InMemoryKeychain
        let model: URL
        do {
            let box = try healthy()
            root = box.root
            keychain = box.keychain
            model = box.model
        }
        var configuration = Configuration()
        let queue = try DatabaseQueue(path: VaultLayout(root: root).databaseURL.path(percentEncoded: false), configuration: configuration)
        try queue.inDatabase { db in
            try db.execute(sql: "PRAGMA journal_mode = DELETE")
        }
        let journal = try VaultDoctor.run(vaultRoot: root, keychain: keychain, modelDirectory: model)
        XCTAssertEqual(status(journal, "database.journal"), .error)
        XCTAssertTrue(message(journal, "database.journal").contains("delete"))

        let columnBox = try healthy()
        try columnBox.store.database.write { db in
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            try db.execute(sql: "ALTER TABLE attachments RENAME TO attachments_old")
            try db.execute(
                sql: """
                CREATE TABLE attachments (
                    zotero_key TEXT PRIMARY KEY,
                    parent_item_key TEXT,
                    filename TEXT,
                    content_type TEXT,
                    rel_path TEXT,
                    local_state TEXT,
                    updated_at INTEGER
                )
                """
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, local_state, updated_at)
                SELECT zotero_key, parent_item_key, filename, content_type, rel_path, local_state, updated_at FROM attachments_old
                """
            )
            try db.execute(sql: "DROP TABLE attachments_old")
        }
        let schema = try VaultDoctor.run(vaultRoot: columnBox.root, keychain: columnBox.keychain, modelDirectory: columnBox.model)
        XCTAssertEqual(status(schema, "database.schema"), .error)
        XCTAssertTrue(message(schema, "database.schema").contains("attachments.sha256"))
    }

    func testBackendMismatch() throws {
        let box = try healthy()
        var config = try VaultBlobConfig.load(vaultRoot: box.root)
        config.activeBlobBackend = "gdrive"
        try config.save(vaultRoot: box.root)
        let bare = InMemoryKeychain()
        let report = try VaultDoctor.run(vaultRoot: box.root, keychain: bare, modelDirectory: box.model)
        XCTAssertEqual(status(report, "config.backend"), .error)
        XCTAssertEqual(status(report, "credentials.gdrive"), .warn)
        XCTAssertEqual(message(report, "credentials.gdrive"), "无 refresh token（内置模式）")
        try bare.setPassword(
            service: GoogleDriveBlobStore.keychainService,
            account: GoogleDriveKeychainAccount.clientId,
            value: "custom-client.apps.googleusercontent.com"
        )
        let custom = try VaultDoctor.run(vaultRoot: box.root, keychain: bare, modelDirectory: box.model)
        XCTAssertEqual(status(custom, "credentials.gdrive"), .warn)
        XCTAssertEqual(message(custom, "credentials.gdrive"), "无 refresh token（自定义模式）")
        XCTAssertFalse(message(custom, "credentials.gdrive").contains("未配置"))
        XCTAssertFalse(report.textSummary().contains("REFRESHSECRET"))
    }

    private struct Healthy {
        var root: URL
        var store: LibraryStore
        var keychain: InMemoryKeychain
        var model: URL
        var userConfigDirectory: URL
    }

    private func healthy() throws -> Healthy {
        let box = try BlobSyncFixture.make()
        let file = try BlobSyncFixture.addItem(box, itemKey: "ITEMKEY1", attachmentKey: "ATTKEY01")
        let digest = try ContentHash.sha256Hex(file: file)
        try box.store.database.write { db in
            try db.execute(sql: "UPDATE attachments SET sha256 = ? WHERE zotero_key = 'ATTKEY01'", arguments: [digest])
            try db.execute(
                sql: "INSERT INTO sync_state (key, value, updated_at) VALUES ('zotero_library_version', '12', 1)"
            )
            try db.execute(
                sql: """
                INSERT INTO chunks (
                    chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
                ) VALUES ('c1', 'ITEMKEY1', 'ATTKEY01', ?, 1, 0, 'text', x'00000000')
                """,
                arguments: [digest]
            )
        }
        _ = try VaultProjector(vaultRoot: box.root).project(store: box.store)
        let config = VaultBlobConfig(activeBlobBackend: "local", cachePolicy: "full", maxCacheGB: 10)
        try config.save(vaultRoot: box.root)
        let userConfigDir = FileManager.default.temporaryDirectory.appendingPathComponent("quillore-usercfg-\(UUID().uuidString)", isDirectory: true)
        try QuilloreUserConfigStore(directory: userConfigDir).setLocalBlobPath(box.blobs.path, forVaultRoot: box.root)
        let keychain = InMemoryKeychain()
        try keychain.setPassword(service: GoogleDriveBlobStore.keychainService, account: GoogleDriveKeychainAccount.refreshToken, value: "REFRESHSECRET")
        let model = FileManager.default.temporaryDirectory.appendingPathComponent("quillore-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: model.appendingPathComponent("qwen3-embedding-0.6b-s128-int8.mlmodelc", isDirectory: true), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: model.appendingPathComponent("tokenizer.json"))
        return Healthy(root: box.root, store: box.store, keychain: keychain, model: model, userConfigDirectory: userConfigDir)
    }

    private func status(_ report: VaultDoctorReport, _ name: String) -> VaultDoctorStatus? {
        report.checks.first { $0.name == name }?.status
    }

    private func message(_ report: VaultDoctorReport, _ name: String) -> String {
        report.checks.first { $0.name == name }?.message ?? ""
    }
}
