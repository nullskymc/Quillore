import CryptoKit
import Foundation
import GRDB
import Testing
@testable import QuilloreCore

struct LinkedAttachmentImporterTests {
    @Test func copiesFromRecordedPathThenFolderAndLeavesSyncStateAlone() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quillore-linked-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("vault", isDirectory: true)
        let original = root.appendingPathComponent("original", isDirectory: true)
        let picked = root.appendingPathComponent("picked/OneDrive-个人/论文", isDirectory: true)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: picked.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("%PDF-1.4\nsame-mac\n".utf8).write(to: original.appendingPathComponent("here.pdf"))
        try Data("%PDF-1.4\nonedrive\n".utf8).write(to: picked.appendingPathComponent("sub/moved.pdf"))
        try Data("%PDF-1.4\nbyname\n".utf8).write(to: picked.appendingPathComponent("loose.pdf"))

        try EmptyLibrary.create(at: vault)
        let library = try LibraryStore(vaultRoot: vault)
        try library.database.write { db in
            try db.execute(sql: """
            INSERT INTO items (zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at)
            VALUES ('PARENT01', 'journalArticle', 'Paper', 'library/2024_A_Paper [PARENT01]', '{}', 0, 0)
            """)
            let rows: [(String, String, String?)] = [
                ("LINKHERE", "here.pdf", original.appendingPathComponent("here.pdf").path),
                ("LINKONED", "moved.pdf", "/Users/elsewhere/Library/CloudStorage/OneDrive-个人/论文/sub/moved.pdf"),
                ("LINKNAME", "loose.pdf", "/Volumes/Old Disk/papers/loose.pdf"),
                ("LINKGONE", "gone.pdf", "/Volumes/Old Disk/papers/gone.pdf"),
            ]
            for (key, name, path) in rows {
                try db.execute(
                    sql: """
                    INSERT INTO attachments (zotero_key, parent_item_key, filename, rel_path, local_state, zotero_link_mode, sync_state, updated_at, linked_path)
                    VALUES (?, 'PARENT01', ?, ?, 'missing', 'linked_file', 'synced', 0, ?)
                    """,
                    arguments: [key, name, "library/2024_A_Paper [PARENT01]/\(name)", path]
                )
            }
        }

        let backlog = try LinkedAttachmentImporter.backlog(vaultRoot: vault)
        #expect(backlog.missing == 4)
        #expect(backlog.suggestedFolder == "/Volumes/Old Disk/papers")

        let sameMac = try LinkedAttachmentImporter.importFiles(vaultRoot: vault, folder: nil)
        #expect(sameMac.copied == 1)
        #expect(sameMac.remaining == 3)

        let picked2 = try LinkedAttachmentImporter.importFiles(vaultRoot: vault, folder: root.appendingPathComponent("picked"))
        #expect(picked2.copied == 2)
        #expect(picked2.unmatchedNames == ["gone.pdf"])

        let states = try library.database.read { db in
            try GRDB.Row.fetchAll(db, sql: "SELECT zotero_key, local_state, sync_state, sha256, rel_path FROM attachments ORDER BY zotero_key")
        }
        let movedRel: String = try #require(states.first { ($0["zotero_key"] as String) == "LINKONED" })["rel_path"]
        #expect(try Data(contentsOf: vault.appendingPathComponent(movedRel)) == Data("%PDF-1.4\nonedrive\n".utf8))
        let present = states.filter { ($0["local_state"] as String) == "present" }.map { $0["zotero_key"] as String }
        #expect(present == ["LINKHERE", "LINKNAME", "LINKONED"])
        #expect(states.allSatisfy { ($0["sync_state"] as String) == "synced" })
        #expect(states.filter { ($0["local_state"] as String) == "present" }.allSatisfy { ($0["sha256"] as String?) != nil })
        #expect(try LinkedAttachmentImporter.backlog(vaultRoot: vault).missing == 1)
    }

    @Test func zoteroStoredFileDownloadsWithoutABlobBackend() async throws {
        let vault = FileManager.default.temporaryDirectory.appendingPathComponent("quillore-noblob-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: vault) }
        try EmptyLibrary.create(at: vault)
        let library = try LibraryStore(vaultRoot: vault)
        try library.database.write { db in
            try db.execute(sql: """
            INSERT INTO items (zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at)
            VALUES ('PARENT02', 'journalArticle', 'Paper', 'library/2024_A_Paper [PARENT02]', '{}', 0, 0)
            """)
            try db.execute(sql: """
            INSERT INTO attachments (zotero_key, parent_item_key, filename, rel_path, local_state, zotero_link_mode, sync_state, updated_at)
            VALUES ('STORED01', 'PARENT02', 'paper.pdf', 'library/2024_A_Paper [PARENT02]/paper.pdf', 'missing', 'imported_file', 'synced', 0)
            """)
        }
        let made = try await AttachmentMaterializer.make(vaultRoot: vault, transport: ScriptedHTTPTransport([]), keychain: InMemoryKeychain())
        #expect(made != nil)
        let direct = AttachmentMaterializer(
            vaultRoot: vault,
            store: nil,
            zoteroAuth: InMemoryPersonalKeyAuthProvider(userID: "42", apiKey: "test-api-key"),
            transport: ScriptedHTTPTransport([.init(status: 200, text: "%PDF-1.4\nfrom-zotero\n")])
        )
        _ = try await direct.materialize(attachmentKey: "STORED01", onProgress: nil)
        let row = try #require(try library.database.read { db in
            try GRDB.Row.fetchOne(db, sql: "SELECT local_state, remote_backend, rel_path FROM attachments WHERE zotero_key = 'STORED01'")
        })
        let relPath: String = row["rel_path"]
        #expect(try Data(contentsOf: vault.appendingPathComponent(relPath)) == Data("%PDF-1.4\nfrom-zotero\n".utf8))
        #expect(row["local_state"] as String == "present")
        #expect((row["remote_backend"] as String?) == nil)
    }

    @Test func extractsWebDAVArchivesByKeyAndRejectsWrongChecksums() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quillore-webdav-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("vault", isDirectory: true)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        let download = root.appendingPathComponent("Google Drive/zotero", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: download, withIntermediateDirectories: true)

        let good = Data(("%PDF-1.4\n" + String(repeating: "webdav body ", count: 400)).utf8)
        try good.write(to: staging.appendingPathComponent("论文.pdf"))
        try Data("<properties/>".utf8).write(to: staging.appendingPathComponent("notes.txt"))
        try zip(["论文.pdf", "notes.txt"], in: staging, to: download.appendingPathComponent("ZIPGOOD1.zip"))
        try Data("%PDF-1.4\ntampered\n".utf8).write(to: staging.appendingPathComponent("other.pdf"))
        try zip(["other.pdf"], in: staging, to: download.appendingPathComponent("ZIPBAD01.zip"))
        try Data("<properties version=\"1\"/>".utf8).write(to: download.appendingPathComponent("ZIPGOOD1.prop"))

        try EmptyLibrary.create(at: vault)
        let library = try LibraryStore(vaultRoot: vault)
        let goodMD5 = Insecure.MD5.hash(data: good).map { String(format: "%02x", $0) }.joined()
        try library.database.write { db in
            try db.execute(sql: """
            INSERT INTO items (zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at)
            VALUES ('PARENT03', 'journalArticle', 'Paper', 'library/2024_A_Paper [PARENT03]', '{}', 0, 0)
            """)
            for (key, name, md5) in [("ZIPGOOD1", "论文.pdf", goodMD5), ("ZIPBAD01", "other.pdf", String(repeating: "0", count: 32)), ("ZIPNONE1", "absent.pdf", goodMD5)] {
                try db.execute(
                    sql: """
                    INSERT INTO attachments (zotero_key, parent_item_key, filename, rel_path, local_state, zotero_link_mode, remote_etag, sync_state, updated_at)
                    VALUES (?, 'PARENT03', ?, ?, 'missing', 'imported_file', ?, 'synced', 0)
                    """,
                    arguments: [key, name, "library/2024_A_Paper [PARENT03]/\(name)", md5]
                )
            }
        }

        let backlog = try LinkedAttachmentImporter.backlog(vaultRoot: vault)
        #expect(backlog.missing == 3)
        #expect(backlog.stored == 3)
        #expect(try LinkedAttachmentImporter.importFiles(vaultRoot: vault, folder: nil).copied == 0)

        let report = try LinkedAttachmentImporter.importFiles(vaultRoot: vault, folder: root.appendingPathComponent("Google Drive"))
        #expect(report.copied == 1)
        #expect(report.unmatchedNames.sorted() == ["absent.pdf", "other.pdf"])
        let rows = try library.database.read { db in
            try GRDB.Row.fetchAll(db, sql: "SELECT zotero_key, local_state, sync_state, rel_path FROM attachments ORDER BY zotero_key")
        }
        let goodRow = try #require(rows.first { ($0["zotero_key"] as String) == "ZIPGOOD1" })
        #expect(goodRow["local_state"] as String == "present")
        #expect(try Data(contentsOf: vault.appendingPathComponent(goodRow["rel_path"] as String)) == good)
        #expect(rows.allSatisfy { ($0["sync_state"] as String) == "synced" })
        let leftovers = try FileManager.default.subpathsOfDirectory(atPath: vault.appendingPathComponent("library").path)
        #expect(!leftovers.contains { $0.hasSuffix(".part") })
    }

    @Test func decodesZoteroBase64EntryNames() {
        let encoded = "%ZB64" + Data("论文 – α.pdf".utf8).base64EncodedString()
        #expect(LinkedAttachmentImporter.decodedName(encoded) == "论文 – α.pdf")
        #expect(LinkedAttachmentImporter.decodedName("plain.pdf") == "plain.pdf")
    }

    @Test func linkedFilesBackedByBlobStoreAreNotMissing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quillore-linked-remote-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let vault = root.appendingPathComponent("vault", isDirectory: true)
        try EmptyLibrary.create(at: vault)
        let library = try LibraryStore(vaultRoot: vault)
        try library.database.write { db in
            try db.execute(sql: """
            INSERT INTO items (zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at)
            VALUES ('PARENT04', 'journalArticle', 'Cloud Linked Paper', 'library/2025_A_Cloud [PARENT04]', '{}', 0, 0)
            """)
            try db.execute(sql: """
            INSERT INTO attachments (zotero_key, parent_item_key, filename, rel_path, local_state, zotero_link_mode, linked_path, remote_backend, sync_state, updated_at)
            VALUES ('LINKEDGD', 'PARENT04', 'cloud.pdf', 'library/2025_A_Cloud [PARENT04]/cloud.pdf', 'missing', 'linked_file', '/Volumes/app/.CloudStorage/Data/OneDrive-个人/论文/cloud.pdf', 'gdrive', 'synced', 0)
            """)
        }

        let backlog = try LinkedAttachmentImporter.backlog(vaultRoot: vault)
        #expect(backlog.missing == 0)
        #expect(backlog.suggestedFolder == nil)
    }

    private func zip(_ names: [String], in directory: URL, to archive: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = directory
        process.arguments = ["-q", "-X", archive.path] + names
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }
}
