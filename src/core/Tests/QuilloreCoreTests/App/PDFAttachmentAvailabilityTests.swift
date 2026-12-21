import Foundation
import GRDB
import XCTest
@testable import QuilloreCore

final class PDFAttachmentAvailabilityTests: XCTestCase {
    func testRemoteNeedsBackendAndZoteroImportNeedsOnlyCredentials() {
        XCTAssertFalse(PDFAttachmentAvailability.isDownloadable(
            backendConfigured: false,
            remoteBackend: "gdrive",
            linkMode: "imported_file",
            zoteroConfigured: true
        ))
        XCTAssertTrue(PDFAttachmentAvailability.isDownloadable(
            backendConfigured: true,
            remoteBackend: "gdrive",
            linkMode: "linked_url",
            zoteroConfigured: false
        ))
        XCTAssertTrue(PDFAttachmentAvailability.isDownloadable(
            backendConfigured: true,
            remoteBackend: "  local  ",
            linkMode: "linked_file",
            zoteroConfigured: false
        ))
        XCTAssertTrue(PDFAttachmentAvailability.isDownloadable(
            backendConfigured: true,
            remoteBackend: "",
            linkMode: "imported_file",
            zoteroConfigured: true
        ))
        XCTAssertTrue(PDFAttachmentAvailability.isDownloadable(
            backendConfigured: true,
            remoteBackend: nil,
            linkMode: "imported_url",
            zoteroConfigured: true
        ))
        XCTAssertFalse(PDFAttachmentAvailability.isDownloadable(
            backendConfigured: true,
            remoteBackend: " ",
            linkMode: "imported_file",
            zoteroConfigured: false
        ))
        XCTAssertFalse(PDFAttachmentAvailability.isDownloadable(
            backendConfigured: true,
            remoteBackend: nil,
            linkMode: "linked_file",
            zoteroConfigured: true
        ))
        XCTAssertTrue(PDFAttachmentAvailability.isDownloadable(
            backendConfigured: false,
            remoteBackend: nil,
            linkMode: "imported_url",
            zoteroConfigured: true
        ))
    }

    func testBackendConfiguredIgnoresBlankNames() {
        XCTAssertFalse(PDFAttachmentAvailability.backendConfigured(VaultBlobConfig()))
        XCTAssertFalse(PDFAttachmentAvailability.backendConfigured(VaultBlobConfig(activeBlobBackend: "  ")))
        XCTAssertTrue(PDFAttachmentAvailability.backendConfigured(VaultBlobConfig(activeBlobBackend: "local")))
    }

    func testFactsReadTheAttachmentRow() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-pdf-avail-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(vaultRoot: root)
        try store.database.write { database in
            try database.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES ('AAAAAAAA', 'journalArticle', 'Paper', '[]', 'library/Paper', '{}', 1, 1)
                """
            )
            try database.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, rel_path, local_state, remote_backend, zotero_link_mode, updated_at
                ) VALUES ('BBBBBBBB', 'AAAAAAAA', 'paper.pdf', 'library/Paper/paper.pdf', 'missing', 'gdrive', 'imported_file', 1)
                """
            )
        }
        let facts = try PDFAttachmentAvailability.facts(vaultRoot: root, key: "BBBBBBBB")
        XCTAssertEqual(facts, PDFAttachmentFacts(localState: "missing", remoteBackend: "gdrive", linkMode: "imported_file"))
        XCTAssertNil(try PDFAttachmentAvailability.facts(vaultRoot: root, key: "CCCCCCCC"))
    }
}
