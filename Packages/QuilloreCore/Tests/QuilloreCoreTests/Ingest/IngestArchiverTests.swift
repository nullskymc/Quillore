import AppKit
import CoreGraphics
import GRDB
import XCTest
@testable import QuilloreCore

final class IngestArchiverTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    func testLocalPDFArchivesFolderHashSymlinkAndKeepsSource() throws {
        let vault = try makeVault()
        try insertCollection(vault.store, key: "C2LLEC22", parent: nil, name: "Reading")
        let source = try writePDF(named: "Ada-Quillore.pdf", pages: [String(repeating: "entropy minimization adaptation ", count: 6)])
        let sourceHash = try ContentHash.sha256Hex(file: source)
        let archiver = IngestArchiver(vaultRoot: vault.root, keys: ScriptedKeys(["PDFKE2A2"]))
        let result = try archiver.archive(
            candidate(key: "ABCD2345", title: "QuilloreIngestToken", doi: nil, tags: ["seed"], pdf: .local(source)),
            localPDF: source,
            collections: ["Reading"],
            tags: ["smoke", "seed"],
            options: IngestArchiveOptions()
        )
        let folder = "library/2024_Ada_QuilloreIngestToken [ABCD2345]"
        XCTAssertEqual(result.key, "ABCD2345")
        XCTAssertEqual(result.citeKey, "Ada2024QuilloreIngestToken")
        XCTAssertEqual(result.folderPath, folder)
        XCTAssertFalse(result.duplicate)
        XCTAssertEqual(result.attachmentKey, "PDFKE2A2")
        let paper = vault.root.appendingPathComponent(folder).appendingPathComponent("paper.pdf")
        XCTAssertTrue(FileManager.default.fileExists(atPath: paper.path))
        XCTAssertEqual(try ContentHash.sha256Hex(file: paper), sourceHash)
        XCTAssertEqual(result.pdf?.sha256, sourceHash)
        XCTAssertGreaterThan(result.pdf?.pageCount ?? 0, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try ContentHash.sha256Hex(file: source), sourceHash)
        let meta = try String(contentsOf: vault.root.appendingPathComponent(folder).appendingPathComponent("meta.json"), encoding: .utf8)
        XCTAssertTrue(meta.contains("QuilloreIngestToken"))
        let linkDir = vault.root.appendingPathComponent("collections/Reading")
        let links = try FileManager.default.contentsOfDirectory(at: linkDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(links.count, 1)
        let target = try FileManager.default.destinationOfSymbolicLink(atPath: links[0].path)
        XCTAssertTrue(target.contains("paper.pdf"))
        let attachment = try vault.store.database.read { db in
            try XCTUnwrap(Row.fetchOne(db, sql: "SELECT sync_state, version, filename, title, url, local_state, zotero_link_mode FROM attachments WHERE zotero_key = 'PDFKE2A2'"))
        }
        let syncState: String = attachment["sync_state"]
        let version: Int = attachment["version"]
        let filename: String = attachment["filename"]
        let attachmentTitle: String = attachment["title"]
        let attachmentURL: String? = attachment["url"]
        let localState: String = attachment["local_state"]
        let linkMode: String = attachment["zotero_link_mode"]
        XCTAssertEqual(syncState, "dirty")
        XCTAssertEqual(version, 0)
        XCTAssertEqual(filename, "paper.pdf")
        XCTAssertEqual(attachmentTitle, "Ada-Quillore.pdf")
        XCTAssertNil(attachmentURL)
        XCTAssertEqual(localState, "present")
        XCTAssertEqual(linkMode, "imported_file")
        let tags = try vault.store.database.read { db in
            try String.fetchAll(db, sql: "SELECT tag_name FROM item_tags WHERE item_key = 'ABCD2345' ORDER BY tag_name")
        }
        XCTAssertEqual(tags, ["seed", "smoke"])
    }

    func testDOIWithoutPDFIsUnfiledAndHasNoSymlink() throws {
        let vault = try makeVault()
        try insertCollection(vault.store, key: "C2LLEC22", parent: nil, name: "Reading")
        let archiver = IngestArchiver(vaultRoot: vault.root)
        let result = try archiver.archive(
            candidate(key: "BBBBBBB3", title: "Bare DOI Paper", doi: "10.1000/Bare.ID", needsReview: true),
            localPDF: nil,
            collections: [],
            tags: [],
            options: IngestArchiveOptions()
        )
        XCTAssertFalse(result.duplicate)
        XCTAssertNil(result.attachmentKey)
        XCTAssertNil(result.pdf)
        XCTAssertTrue(result.needsReview)
        XCTAssertTrue(result.warnings.contains("Tagged needs-review"))
        let memberships = try vault.store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM collection_items") ?? 0
        }
        XCTAssertEqual(memberships, 0)
        let tags = try vault.store.database.read { db in
            try String.fetchAll(db, sql: "SELECT tag_name FROM item_tags WHERE item_key = 'BBBBBBB3'")
        }
        XCTAssertEqual(tags, ["needs-review"])
        XCTAssertEqual(symlinkCount(at: vault.root.appendingPathComponent("collections")), 0)
        let meta = vault.root.appendingPathComponent(result.folderPath).appendingPathComponent("meta.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: meta.path))
        let placed = try vault.store.database.read { db in
            try String.fetchOne(db, sql: "SELECT doi FROM items WHERE zotero_key = 'BBBBBBB3'")
        }
        XCTAssertEqual(placed, "10.1000/Bare.ID")
    }

    func testDOIAndArxivDuplicatesAttachOnlyWhenPDFIsMissing() throws {
        let vault = try makeVault()
        let archiver = IngestArchiver(vaultRoot: vault.root, keys: ScriptedKeys(["PDFKE2A2", "PDFKE2B3"]))
        let first = try archiver.archive(
            candidate(key: "ABCD2345", title: "Duplicate DOI", doi: "10.1000/Test.ID"),
            localPDF: nil,
            collections: [],
            tags: [],
            options: IngestArchiveOptions()
        )
        XCTAssertFalse(first.duplicate)
        let source = try writePDF(named: "second.pdf", pages: ["a short page of text for the attached pdf file"])
        let second = try archiver.archive(
            candidate(
                key: "BBBBBBB3",
                title: "Should Not Create",
                doi: "https://doi.org/10.1000/test.id",
                pdf: .local(source)
            ),
            localPDF: source,
            collections: [],
            tags: [],
            options: IngestArchiveOptions()
        )
        XCTAssertTrue(second.duplicate)
        XCTAssertTrue(second.attachedToExisting)
        XCTAssertEqual(second.key, "ABCD2345")
        XCTAssertEqual(second.attachmentKey, "PDFKE2A2")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        let items = try vault.store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items") ?? 0
        }
        XCTAssertEqual(items, 1)
        let third = try archiver.archive(
            candidate(key: "CCCCCCC4", title: "Again", doi: "10.1000/TEST.ID", pdf: .local(source)),
            localPDF: source,
            collections: [],
            tags: [],
            options: IngestArchiveOptions()
        )
        XCTAssertTrue(third.duplicate)
        XCTAssertFalse(third.attachedToExisting)
        XCTAssertNil(third.attachmentKey)
        let attachments = try vault.store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM attachments") ?? 0
        }
        XCTAssertEqual(attachments, 1)

        let arxivFirst = try archiver.archive(
            candidate(key: "DDDDDDD2", title: "Arxiv Paper", arxiv: "2101.12345"),
            localPDF: nil,
            collections: [],
            tags: [],
            options: IngestArchiveOptions()
        )
        XCTAssertFalse(arxivFirst.duplicate)
        let arxivSecond = try archiver.archive(
            candidate(key: "EEEEEEE3", title: "Arxiv v2", arxiv: "2101.12345v2", pdf: .local(source)),
            localPDF: source,
            collections: [],
            tags: [],
            options: IngestArchiveOptions()
        )
        XCTAssertTrue(arxivSecond.duplicate)
        XCTAssertTrue(arxivSecond.attachedToExisting)
        XCTAssertEqual(arxivSecond.key, "DDDDDDD2")
        XCTAssertEqual(arxivSecond.attachmentKey, "PDFKE2B3")
    }

    func testUnknownAndAmbiguousCollectionsWriteNothing() throws {
        let vault = try makeVault()
        try insertCollection(vault.store, key: "C2LLEC22", parent: nil, name: "Notes")
        try insertCollection(vault.store, key: "C2LLEC33", parent: nil, name: "Notes")
        let source = try writePDF(named: "orphan.pdf", pages: ["orphan pdf text that should not be archived into the vault"])
        let archiver = IngestArchiver(vaultRoot: vault.root, keys: ScriptedKeys(["PDFKE2A2"]))
        XCTAssertThrowsError(try archiver.archive(
            candidate(key: "ABCD2345", title: "Missing Collection", pdf: .local(source)),
            localPDF: source,
            collections: ["Not A Real Collection"],
            tags: [],
            options: IngestArchiveOptions()
        )) { error in
            guard case LibraryError.collectionNotFound = error else {
                return XCTFail("\(error)")
            }
        }
        XCTAssertThrowsError(try archiver.archive(
            candidate(key: "BBBBBBB3", title: "Ambiguous", pdf: .local(source)),
            localPDF: source,
            collections: ["Notes"],
            tags: [],
            options: IngestArchiveOptions()
        )) { error in
            guard case LibraryError.ambiguousCollection = error else {
                return XCTFail("\(error)")
            }
        }
        let items = try vault.store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items") ?? 0
        }
        XCTAssertEqual(items, 0)
        XCTAssertFalse(libraryContainsPDF(vault.root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testTransactionFailureRollsBackTheFile() throws {
        let vault = try makeVault()
        let source = try writePDF(named: "rollback.pdf", pages: ["rollback pdf text that must disappear when the write fails"])
        var archiver = IngestArchiver(vaultRoot: vault.root, keys: ScriptedKeys(["PDFKE2A2"]))
        archiver.beforeCommit = { throw RollbackProbe() }
        XCTAssertThrowsError(try archiver.archive(
            candidate(key: "ABCD2345", title: "Rollback Paper", pdf: .local(source)),
            localPDF: source,
            collections: [],
            tags: [],
            options: IngestArchiveOptions()
        )) { error in
            XCTAssertTrue(error is RollbackProbe)
        }
        let items = try vault.store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items") ?? 0
        }
        let queued = try vault.store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_outbox") ?? 0
        }
        XCTAssertEqual(items, 0)
        XCTAssertEqual(queued, 0)
        XCTAssertFalse(libraryContainsPDF(vault.root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testOutboxPushSendsParentThenAttachmentAndClearsQueue() async throws {
        let vault = try makeVault()
        let source = try writePDF(named: "push.pdf", pages: ["push pdf body"])
        let archiver = IngestArchiver(vaultRoot: vault.root, keys: ScriptedKeys(["PDFKE2A2"]))
        let result = try archiver.archive(
            candidate(key: "ABCD2345", title: "Push Paper", doi: "10.5555/push", pdf: .remote(URL(string: "https://example.test/push.pdf")!)),
            localPDF: source,
            collections: [],
            tags: ["queued"],
            options: IngestArchiveOptions()
        )
        let outbox = try SyncOutbox(database: vault.store.database)
        let pending = try outbox.pending()
        XCTAssertEqual(pending.map(\.entityType), ["item", "attachment"])
        XCTAssertEqual(pending.map(\.entityKey), ["ABCD2345", "PDFKE2A2"])
        let transport = ScriptedHTTPTransport([
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "11"], text: #"{"successful":{"0":{"key":"ABCD2345","version":3}},"unchanged":{},"failed":{}}"#),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "12"], text: #"{"successful":{"0":{"key":"PDFKE2A2","version":4}},"unchanged":{},"failed":{}}"#),
        ])
        let engine = ZoteroSyncEngine(
            auth: InMemoryPersonalKeyAuthProvider(userID: "42", apiKey: "test-api-key"),
            transport: transport,
            baseURL: URL(string: "https://zotero.test")!
        )
        let report = try await engine.push(outbox: outbox)
        XCTAssertEqual(report.sent.map(\.entityKey), ["ABCD2345", "PDFKE2A2"])
        XCTAssertEqual(report.failures, [])
        let requests = transport.recorded()
        XCTAssertEqual(requests.count, 2)
        XCTAssertNil(requests[0].header(ZoteroHTTP.ifUnmodifiedSinceVersion))
        XCTAssertNil(requests[1].header(ZoteroHTTP.ifUnmodifiedSinceVersion))
        let parent = try jsonArray(requests[0].body)
        let child = try jsonArray(requests[1].body)
        XCTAssertEqual(parent.count, 1)
        XCTAssertEqual(child.count, 1)
        let parentObject = try XCTUnwrap(parent[0] as? [String: Any])
        let childObject = try XCTUnwrap(child[0] as? [String: Any])
        XCTAssertEqual(parentObject["itemType"] as? String, "journalArticle")
        XCTAssertEqual(parentObject["key"] as? String, "ABCD2345")
        XCTAssertEqual(jsonInt(parentObject["version"]), 0)
        XCTAssertNil(parentObject["parentItem"])
        XCTAssertEqual(childObject["itemType"] as? String, "attachment")
        XCTAssertEqual(childObject["parentItem"] as? String, "ABCD2345")
        XCTAssertEqual(childObject["linkMode"] as? String, "imported_file")
        XCTAssertEqual(childObject["filename"] as? String, "paper.pdf")
        XCTAssertEqual(childObject["contentType"] as? String, "application/pdf")
        XCTAssertEqual(childObject["title"] as? String, "Full Text PDF")
        XCTAssertEqual(childObject["url"] as? String, "https://example.test/push.pdf")
        XCTAssertNil(childObject["extra"])
        let storedSHA = try vault.store.database.read { db in
            try String.fetchOne(db, sql: "SELECT sha256 FROM attachments WHERE zotero_key = 'PDFKE2A2'")
        }
        XCTAssertEqual(storedSHA, result.pdf?.sha256)
        XCTAssertTrue(try outbox.pending().isEmpty)
        try vault.store.applyPushSuccess(report, now: Date())
        let versions = try vault.store.database.read { db -> (Int, String, Int, String) in
            let item = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT version, sync_state FROM items WHERE zotero_key = 'ABCD2345'"))
            let attachment = try XCTUnwrap(Row.fetchOne(db, sql: "SELECT version, sync_state FROM attachments WHERE zotero_key = 'PDFKE2A2'"))
            return (item["version"], item["sync_state"], attachment["version"], attachment["sync_state"])
        }
        XCTAssertEqual(versions.0, 3)
        XCTAssertEqual(versions.1, "synced")
        XCTAssertEqual(versions.2, 4)
        XCTAssertEqual(versions.3, "synced")
    }

    func testIndexTouchesOnlyTheNewAttachmentAndFTSFindsTheTitle() async throws {
        let vault = try makeVault()
        let oldPDF = vault.root.appendingPathComponent("library/OLDITEM2/paper.pdf")
        try writePDF(at: oldPDF, pages: [String(repeating: "older paper entropy text ", count: 8)])
        try vault.store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES ('OLDITEM2', 'document', 'Older Paper', '[]', 'library/OLDITEM2', '{}', 1, 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, local_state, updated_at
                ) VALUES ('OLDATT22', 'OLDITEM2', 'paper.pdf', 'application/pdf', 'library/OLDITEM2/paper.pdf', 'present', 1)
                """
            )
        }
        let source = try writePDF(named: "new.pdf", pages: [String(repeating: "fresh quillore ingest passage ", count: 8)])
        let archiver = IngestArchiver(vaultRoot: vault.root, keys: ScriptedKeys(["PDFKE2A2"]))
        let result = try archiver.archive(
            candidate(key: "ABCD2345", title: "QuilloreIngestToken", pdf: .local(source)),
            localPDF: source,
            collections: [],
            tags: [],
            options: IngestArchiveOptions()
        )
        let embedder = RecordingEmbedder()
        let report = try await LibraryIndex(store: vault.store).run(
            attachmentKeys: [try XCTUnwrap(result.attachmentKey)],
            embedder: embedder,
            notifier: nil
        )
        XCTAssertEqual(report.indexedAttachments, 1)
        XCTAssertGreaterThan(report.chunksWritten, 0)
        XCTAssertFalse(embedder.texts.isEmpty)
        let indexed = try vault.store.database.read { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT attachment_key FROM chunks ORDER BY attachment_key")
        }
        XCTAssertEqual(indexed, ["PDFKE2A2"])
        let hits = try vault.store.database.read { db in
            try String.fetchAll(db, sql: "SELECT item_key FROM fts_items WHERE fts_items MATCH ?", arguments: ["QuilloreIngestToken"])
        }
        XCTAssertEqual(hits, ["ABCD2345"])
    }

    func testCiteKeySuffixAndCollectionPath() throws {
        let vault = try makeVault()
        try insertCollection(vault.store, key: "C2LAB222", parent: nil, name: "Lab")
        try insertCollection(vault.store, key: "C2VIS222", parent: "C2LAB222", name: "Vision")
        let archiver = IngestArchiver(vaultRoot: vault.root)
        let first = try archiver.archive(
            candidate(key: "ABCD2345", title: "Shared Title", year: "2020"),
            localPDF: nil,
            collections: ["Lab/Vision"],
            tags: [],
            options: IngestArchiveOptions()
        )
        let second = try archiver.archive(
            candidate(key: "BBBBBBB3", title: "Shared Title", year: "2020"),
            localPDF: nil,
            collections: ["C2VIS222"],
            tags: [],
            options: IngestArchiveOptions()
        )
        XCTAssertEqual(first.citeKey, "Ada2020Shared")
        XCTAssertEqual(second.citeKey, "Ada2020Shareda")
        let members = try vault.store.database.read { db in
            try String.fetchAll(db, sql: "SELECT item_key FROM collection_items WHERE collection_key = 'C2VIS222' ORDER BY item_key")
        }
        XCTAssertEqual(members, ["ABCD2345", "BBBBBBB3"])
        let dry = try archiver.archive(
            candidate(key: "CCCCCCC4", title: "Dry Run Paper", doi: "10.1000/Dry"),
            localPDF: nil,
            collections: ["Lab/Vision"],
            tags: ["later"],
            options: IngestArchiveOptions(dryRun: true)
        )
        XCTAssertEqual(dry.key, "CCCCCCC4")
        XCTAssertFalse(dry.duplicate)
        let count = try vault.store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items") ?? 0
        }
        XCTAssertEqual(count, 2)
    }

    func testDryRunDuplicateDoesNotWrite() throws {
        let vault = try makeVault()
        let archiver = IngestArchiver(vaultRoot: vault.root)
        _ = try archiver.archive(
            candidate(key: "ABCD2345", title: "Already", doi: "10.1000/Already"),
            localPDF: nil,
            collections: [],
            tags: [],
            options: IngestArchiveOptions()
        )
        let dry = try archiver.archive(
            candidate(key: "BBBBBBB3", title: "Again", doi: "DOI:10.1000/already"),
            localPDF: nil,
            collections: [],
            tags: [],
            options: IngestArchiveOptions(dryRun: true)
        )
        XCTAssertTrue(dry.duplicate)
        XCTAssertEqual(dry.key, "ABCD2345")
        let count = try vault.store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items") ?? 0
        }
        XCTAssertEqual(count, 1)
    }

    private func jsonInt(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber { return number.intValue }
        return nil
    }

    private struct Vault {
        var root: URL
        var store: LibraryStore
    }

    private func makeVault() throws -> Vault {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("QuilloreIngest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return Vault(root: root, store: try LibraryStore(vaultRoot: root))
    }

    private func insertCollection(_ store: LibraryStore, key: String, parent: String?, name: String) throws {
        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at)
                VALUES (?, ?, ?, 1, 'synced', 1)
                """,
                arguments: [key, parent, name]
            )
        }
    }

    private func candidate(
        key: String,
        title: String,
        year: String = "2024",
        doi: String? = nil,
        arxiv: String? = nil,
        tags: [String] = [],
        needsReview: Bool = false,
        pdf: IngestPDFSource? = nil
    ) -> IngestCandidate {
        var fields = ["date": year]
        if let doi {
            fields["DOI"] = doi
        }
        if let arxiv {
            fields["url"] = "https://arxiv.org/abs/\(arxiv)"
            fields["extra"] = "arXiv:\(arxiv)"
        }
        let item = ZoteroItemData(
            key: key,
            itemType: "journalArticle",
            title: title,
            creators: [ZoteroCreator(creatorType: "author", firstName: "A", lastName: "Ada")],
            fields: fields,
            tags: tags.map { ZoteroTag(tag: $0) }
        )
        return IngestCandidate(
            zoteroKey: key,
            itemData: item,
            pdf: pdf,
            identifiers: IngestIdentifiers(doi: doi, arxivId: arxiv, url: fields["url"]),
            provenance: IngestProvenance(source: .pdf, redirected: false, chain: ["pdf"]),
            needsReview: needsReview
        )
    }

    private func writePDF(named name: String, pages: [String]) throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("QuilloreIngest-pdf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        roots.append(directory)
        let url = directory.appendingPathComponent(name)
        try writePDF(at: url, pages: pages)
        return url
    }

    private func writePDF(at url: URL, pages: [String]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            throw IngestError.invalidResponse("Could not create a PDF")
        }
        for page in pages {
            context.beginPDFPage(nil)
            let line = NSAttributedString(string: page, attributes: [.font: NSFont.systemFont(ofSize: 12)])
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            line.draw(in: CGRect(x: 36, y: 36, width: 540, height: 720))
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
        try (data as Data).write(to: url)
    }

    private func libraryContainsPDF(_ root: URL) -> Bool {
        let library = root.appendingPathComponent("library")
        guard let enumerator = FileManager.default.enumerator(at: library, includingPropertiesForKeys: nil) else {
            return false
        }
        for case let url as URL in enumerator {
            if url.lastPathComponent == "paper.pdf" || url.lastPathComponent.hasSuffix(".pdf.partial") || url.lastPathComponent.hasSuffix(".pdf.backup") {
                return true
            }
        }
        return false
    }

    private func symlinkCount(at url: URL) -> Int {
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isSymbolicLinkKey]) else {
            return 0
        }
        var count = 0
        for case let file as URL in enumerator {
            if (try? file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                count += 1
            }
        }
        return count
    }

    private func jsonArray(_ data: Data?) throws -> [Any] {
        let body = try XCTUnwrap(data)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [Any])
    }
}

private struct RollbackProbe: Error {}

private final class ScriptedKeys: IngestKeyGenerator, @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: [String]

    init(_ keys: [String]) {
        remaining = keys
    }

    func nextKey() -> String {
        lock.lock()
        defer { lock.unlock() }
        if remaining.isEmpty { return "ZZZZZZZ2" }
        return remaining.removeFirst()
    }
}

private final class RecordingEmbedder: TextEmbedder, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var texts: [String] = []

    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        lock.lock()
        texts.append(text)
        lock.unlock()
        return [1, 0, 0, 0]
    }
}
