import Foundation
import GRDB
import Testing
@testable import QuilloreCore

@Suite("Multi-attachment support")
struct MultiAttachmentTests {
    private func makeVault() throws -> (root: URL, store: LibraryStore) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-multi-att-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try LibraryStore(vaultRoot: root)
        return (root, store)
    }

    private func writeMinimalPDF(to url: URL) throws {
        let bytes = "%PDF-1.4\n1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n2 0 obj << /Type /Pages /Kids [] /Count 0 >> endobj\ntrailer << /Root 1 0 R >>\n%%EOF\n"
        try Data(bytes.utf8).write(to: url, options: .atomic)
    }

    @Test func multiAttachmentCRUDAndPrimaryProjection() throws {
        let (root, store) = try makeVault()
        defer { try? FileManager.default.removeItem(at: root) }

        let col = try store.createCollection(name: "MultiAtt", parentKey: nil)
        let itemKey = try store.createItem(CreateItemInput(
            itemType: "conferencePaper",
            title: "Multi Object Paper",
            authors: ["Ada Lovelace"],
            year: 2026,
            collectionKeys: [col.key]
        ))

        let tmpDir = root.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let pdf1 = tmpDir.appendingPathComponent("main.pdf")
        let pdf2 = tmpDir.appendingPathComponent("appendix.pdf")
        let slides = tmpDir.appendingPathComponent("slides.txt")
        let slidesDup = tmpDir.appendingPathComponent("slides.txt")
        try writeMinimalPDF(to: pdf1)
        try writeMinimalPDF(to: pdf2)
        try Data("Slide deck notes".utf8).write(to: slides, options: .atomic)

        let att1 = try store.attachLocalFile(itemKey: itemKey, sourceURL: pdf1)
        let att2 = try store.attachLocalFile(itemKey: itemKey, sourceURL: pdf2, title: "Appendix PDF")
        let fileAtt = try store.attachLocalFile(itemKey: itemKey, sourceURL: slides)
        let fileAtt2 = try store.attachLocalFile(itemKey: itemKey, sourceURL: slidesDup)
        let linkAtt = try store.addLinkAttachment(itemKey: itemKey, url: "https://github.com/example/repo", title: "Code Repo")

        // Reject invalid URL scheme
        #expect(throws: LibraryError.self) {
            try store.addLinkAttachment(itemKey: itemKey, url: "ftp://example.com/file")
        }

        // Reject setting non-PDF as primary
        #expect(throws: LibraryError.self) {
            try store.setPrimaryAttachment(itemKey: itemKey, attachmentKey: fileAtt)
        }
        #expect(throws: LibraryError.self) {
            try store.setPrimaryAttachment(itemKey: itemKey, attachmentKey: linkAtt)
        }

        // Snapshot contains all 5 attachments with correct metadata
        let snap1 = try store.appSnapshot()
        let item1 = try #require(snap1.items.first(where: { $0.key == itemKey }))
        #expect(item1.attachments.count == 5)
        let f1 = try #require(item1.attachments.first(where: { $0.key == fileAtt }))
        let f2 = try #require(item1.attachments.first(where: { $0.key == fileAtt2 }))
        #expect(f1.filename == "slides.txt")
        #expect(f2.filename == "slides-2.txt")
        let link = try #require(item1.attachments.first(where: { $0.key == linkAtt }))
        #expect(link.linkMode == "linked_url")
        #expect(link.contentType == "text/uri-list")
        #expect(link.url == "https://github.com/example/repo")
        #expect(link.title == "Code Repo")

        // Rename attachment
        try store.renameAttachment(attachmentKey: linkAtt, title: "Official GitHub")
        let snapRenamed = try store.appSnapshot()
        let linkRenamed = try #require(snapRenamed.items.first(where: { $0.key == itemKey })?.attachments.first(where: { $0.key == linkAtt }))
        #expect(linkRenamed.title == "Official GitHub")

        // Set second PDF as explicit primary and verify projection symlink follows it
        try store.setPrimaryAttachment(itemKey: itemKey, attachmentKey: att2)
        let snap2 = try store.appSnapshot()
        #expect(snap2.items.first(where: { $0.key == itemKey })?.primaryAttachmentKey == att2)

        let projected = try store.database.read { db in
            try VaultProjector(vaultRoot: root).collectionLinks(db)
        }
        let targetForCol = try #require(projected.values.first)
        #expect(targetForCol.hasSuffix("/appendix.pdf"))

        let primaryRow = try store.database.read { db in
            try LibraryStore.primaryPDF(db, itemKey: itemKey)
        }
        #expect(primaryRow?.key == att2)

        // Delete link attachment safely (does not delete item folder)
        try store.deleteAttachment(attachmentKey: linkAtt)
        let folder = try #require(try store.itemFolderURL(itemKey: itemKey))
        #expect(FileManager.default.fileExists(atPath: folder.path))

        // Delete primary PDF clears primary_attachment_key and falls back to att1
        try store.deleteAttachment(attachmentKey: att2)
        let snap3 = try store.appSnapshot()
        #expect(snap3.items.first(where: { $0.key == itemKey })?.primaryAttachmentKey == nil)
        let fallbackRow = try store.database.read { db in
            try LibraryStore.primaryPDF(db, itemKey: itemKey)
        }
        #expect(fallbackRow?.key == att1)
    }

    @Test func attachLocalFileRejectsFilesOver200MB() throws {
        let (root, store) = try makeVault()
        defer { try? FileManager.default.removeItem(at: root) }

        let itemKey = try store.createItem(CreateItemInput(
            itemType: "preprint",
            title: "Size Limit Paper",
            authors: ["Grace Hopper"],
            year: 2026
        ))

        let hugeURL = root.appendingPathComponent("huge.bin")
        FileManager.default.createFile(atPath: hugeURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: hugeURL)
        try handle.truncate(atOffset: UInt64(LibraryStore.maxAttachmentFileBytes + 1))
        try handle.close()

        #expect(throws: LibraryError.self) {
            try store.attachLocalFile(itemKey: itemKey, sourceURL: hugeURL)
        }
    }

    @Test func syncItemRecordDecodesLegacyJSONWithoutPrimaryAttachmentKey() throws {
        let legacyJSON = #"""
        {
          "key": "ITEM0001",
          "itemType": "preprint",
          "title": "Legacy Item",
          "creators": [],
          "folderRelPath": "library/2025_Legacy [ITEM0001]",
          "rawZoteroJSON": "{}",
          "collectionKeys": [],
          "tags": [],
          "createdAt": 1700000000,
          "updatedAt": 1700000000,
          "hlc": "0001700000000000:0000:macA"
        }
        """#
        let decoded = try JSONDecoder().decode(SyncItemRecord.self, from: Data(legacyJSON.utf8))
        #expect(decoded.primaryAttachmentKey == nil)

        var updated = decoded
        updated.primaryAttachmentKey = "ATT00002"
        let encoded = try JSONEncoder().encode(updated)
        let roundtrip = try JSONDecoder().decode(SyncItemRecord.self, from: encoded)
        #expect(roundtrip.primaryAttachmentKey == "ATT00002")
    }

    @Test func attachmentFileSyncHandlesNonPDFAndSkipsLinkedURL() async throws {
        let (root, store) = try makeVault()
        defer { try? FileManager.default.removeItem(at: root) }

        let blobRoot = root.appendingPathComponent("blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: blobRoot, withIntermediateDirectories: true)
        let blobStore = try LocalBlobStore(directory: blobRoot)

        let itemKey = try store.createItem(CreateItemInput(
            itemType: "conferencePaper",
            title: "Sync Multi File",
            authors: ["Alan Turing"],
            year: 2026
        ))

        let slides = root.appendingPathComponent("deck.md")
        try Data("# Talk Slides".utf8).write(to: slides, options: .atomic)
        let fileKey = try store.attachLocalFile(itemKey: itemKey, sourceURL: slides)
        let linkKey = try store.addLinkAttachment(itemKey: itemKey, url: "https://example.org/demo", title: "Demo")

        let report = try await AttachmentFileSync.run(
            vaultRoot: root,
            store: blobStore,
            cachePolicy: "all",
            maxCacheGB: 10,
            dryRun: false
        )
        #expect(report.failed.isEmpty)
        #expect(report.uploaded == 1)

        let fileRow = try #require(try AttachmentCatalog.fetch(store, key: fileKey))
        #expect(fileRow.remoteObjectKey == fileRow.relPath)
        #expect(fileRow.remoteBackend == blobStore.backendKind)

        let linkRow = try #require(try AttachmentCatalog.fetch(store, key: linkKey))
        #expect(linkRow.remoteObjectKey == nil)
        #expect(linkRow.remoteBackend == nil)
    }
}
