import CoreText
import Foundation
import GRDB
import PDFKit
import Testing
@testable import QuilloreCore

@Suite("Annotation store")
struct AnnotationStoreTests {
    private let itemKey = "AAAAAAAA"
    private let attachmentKey = "ATTAAAA1"

    @Test func createUpdateDeleteAndOutbox() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let created = try harness.store.create(
            attachmentKey: attachmentKey,
            type: "highlight",
            color: "#FFD400",
            pageIndex: 0,
            rects: [[298.4, 424, 72.1, 412.5]],
            text: "quoted",
            comment: "remember",
            pageLabel: "1",
            textOffset: 0,
            pageHeight: 792
        )
        #expect(created.color == "#ffd400")
        #expect(created.syncState == "dirty")
        #expect(created.version == 0)
        #expect(created.pageLabel == "1")
        #expect(created.rects == [[72.1, 412.5, 298.4, 424]])
        #expect(ZoteroKey.isValid(created.key))
        #expect(harness.notifier.count == 1)

        let outbox = try SyncOutbox(database: harness.library.database)
        let pending = try outbox.pending()
        #expect(pending.count == 1)
        #expect(pending[0].entityType == "annotation")
        #expect(pending[0].operation == "upsert")
        let payload = try jsonObject(pending[0].payloadJSON)
        #expect(payload["itemType"] as? String == "annotation")
        #expect(payload["parentItem"] as? String == attachmentKey)
        #expect(payload["key"] as? String == created.key)
        let position = try #require(payload["annotationPosition"] as? String)
        let positionObject = try jsonObject(position)
        #expect(positionObject["pageIndex"] as? Int == 0)
        #expect(positionObject["pageLabel"] == nil)

        let updated = try harness.store.update(key: created.key, color: "#ff6666", comment: "later")
        #expect(updated.color == "#ff6666")
        #expect(updated.comment == "later")
        #expect(updated.syncState == "dirty")
        let afterUpdate = try outbox.pending()
        #expect(afterUpdate.count == 1)
        let updatedPayload = try jsonObject(afterUpdate[0].payloadJSON)
        #expect(updatedPayload["annotationColor"] as? String == "#ff6666")
        #expect(updatedPayload["annotationComment"] as? String == "later")

        try harness.library.database.write { db in
            try db.execute(sql: "UPDATE annotations SET version = 3 WHERE zotero_key = ?", arguments: [created.key])
        }
        try harness.store.delete(key: created.key)
        let afterDelete = try outbox.pending()
        #expect(afterDelete.count == 1)
        #expect(afterDelete[0].operation == "delete")
        let deletePayload = try jsonObject(afterDelete[0].payloadJSON)
        #expect(deletePayload["version"] as? Int == 3)
        #expect(deletePayload["parentItem"] as? String == attachmentKey)
        #expect(try harness.store.list(attachmentKey: attachmentKey).isEmpty)
    }

    @Test func deletingAnUnpushedAnnotationRemovesTheUpsert() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let created = try harness.store.create(
            attachmentKey: attachmentKey,
            type: "highlight",
            color: "#ffd400",
            pageIndex: 0,
            rects: [[10, 10, 40, 20]],
            text: "new",
            comment: nil,
            pageLabel: nil,
            pageHeight: 792
        )
        let outbox = try SyncOutbox(database: harness.library.database)
        #expect(try outbox.pending().count == 1)
        try harness.store.delete(key: created.key)
        #expect(try outbox.pending().isEmpty)
        let remaining = try harness.library.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM annotations WHERE zotero_key = ?", arguments: [created.key])
        }
        #expect(remaining == 0)
    }

    @Test func sortIndexUsesPageOffsetAndDistanceFromTheTop() throws {
        #expect(AnnotationSortIndex.jsRound(368) == 368)
        #expect(AnnotationSortIndex.jsRound(368.5) == 369)
        #expect(AnnotationSortIndex.top(pageHeight: 792, rects: [[72.1, 412.5, 298.4, 424]]) == 368)
        #expect(AnnotationSortIndex.make(pageIndex: 2, textOffset: 148, top: 368) == "00002|000148|00368")

        let harness = try Harness()
        defer { harness.cleanup() }
        let created = try harness.store.create(
            attachmentKey: attachmentKey,
            type: "highlight",
            color: "#5fb236",
            pageIndex: 2,
            rects: [[72.1, 412.5, 298.4, 424]],
            text: "quoted",
            comment: nil,
            pageLabel: "3",
            textOffset: 148,
            pageHeight: 792
        )
        #expect(created.sortIndex == "00002|000148|00368")
        let note = try harness.store.create(
            attachmentKey: attachmentKey,
            type: "note",
            color: "#2ea8e5",
            pageIndex: 0,
            rects: [],
            text: nil,
            comment: "margin",
            pageLabel: nil,
            pageHeight: 792
        )
        #expect(note.rects == [[0, 770, 22, 792]])
    }

    @Test func projectionWritesAnnotationsJSON() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let created = try harness.store.create(
            attachmentKey: attachmentKey,
            type: "highlight",
            color: "#a28ae5",
            pageIndex: 0,
            rects: [[72.1, 412.5, 298.4, 424]],
            text: "quoted",
            comment: "side",
            pageLabel: "iv",
            pageHeight: 792
        )
        let folder = try #require(try harness.library.database.read { db in
            try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [itemKey])
        })
        let url = harness.root.appendingPathComponent(folder).appendingPathComponent("annotations.json")
        let text = try String(contentsOf: url, encoding: .utf8)
        let rows = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
        let row = try #require(rows.first)
        #expect(row["key"] as? String == created.key)
        #expect(row["pageLabel"] as? String == "iv")
        let position = try #require(row["position"] as? [String: Any])
        let parsed = AnnotationGeometry.parsePosition(try StableJSON.string(from: position, pretty: false))
        #expect(parsed.rects.count == 1)
        #expect(abs((parsed.rects[0][0]) - 72.1) < 0.001)
        #expect(abs((parsed.rects[0][3]) - 424) < 0.001)
        let again = try VaultProjector(vaultRoot: harness.root).project(store: harness.library, itemKeys: [itemKey])
        #expect(!again.filesWritten.contains { $0.hasSuffix("annotations.json") })
    }

    @Test func rejectsAnnotationsOnNonPDFAttachments() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        try harness.library.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, local_state, updated_at
                ) VALUES ('ATTHTML2', ?, 'slide.html', 'text/html', '', 'missing', 1)
                """,
                arguments: [itemKey]
            )
        }
        #expect(throws: AnnotationError.notPDF("ATTHTML2")) {
            try harness.store.create(
                attachmentKey: "ATTHTML2",
                type: "highlight",
                color: "#ffd400",
                pageIndex: 0,
                rects: [[1, 2, 3, 4]],
                text: "x",
                comment: nil,
                pageLabel: nil
            )
        }
    }

    @Test func cliAnnotateAddLocatesTheQuoteWithPDFKit() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let folder = try #require(try harness.library.database.read { db in
            try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [itemKey])
        })
        let pdf = harness.root.appendingPathComponent(folder).appendingPathComponent("paper.pdf")
        try FileManager.default.createDirectory(at: pdf.deletingLastPathComponent(), withIntermediateDirectories: true)
        try quotePDF(text: "entropy minimization").write(to: pdf)
        let document = try #require(PDFDocument(url: pdf))
        let extracted = try #require(document.page(at: 0)?.string)
        #expect(extracted.contains("entropy minimization"))

        let located = try AnnotationQuoteLocator.locate(pdfURL: pdf, page: 1, quote: "entropy minimization")
        #expect(located.pageIndex == 0)
        #expect(located.textOffset >= 0)
        #expect(!located.rects.isEmpty)
        #expect(located.pageHeight == 792)
        for rect in located.rects {
            #expect(rect[0] < rect[2])
            #expect(rect[1] < rect[3])
            #expect(rect[0] < 120)
            #expect(rect[1] > 300)
            #expect(rect[3] < 500)
        }
        #expect(throws: AnnotationError.self) {
            try AnnotationQuoteLocator.locate(pdfURL: pdf, page: 1, quote: "not on this page")
        }

        let created = try harness.store.create(
            attachmentKey: attachmentKey,
            type: "highlight",
            color: "#ffd400",
            pageIndex: located.pageIndex,
            rects: located.rects,
            text: "entropy minimization",
            comment: "cli",
            pageLabel: "1",
            textOffset: located.textOffset,
            pageHeight: located.pageHeight
        )
        let listed = try harness.store.list(attachmentKey: attachmentKey)
        #expect(listed.map(\.key) == [created.key])
        #expect(listed[0].text == "entropy minimization")
        #expect(listed[0].rects == located.rects)
    }

    @Test func highlightEditsWriteAnnotationsWithoutScanningLibraryOrModifyingCollections() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let layout = VaultLayout(root: harness.root)
        let folder = try #require(try harness.library.database.read { db in
            try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [itemKey])
        })
        let itemDir = try layout.url(relativePath: folder)
        try FileManager.default.createDirectory(at: itemDir, withIntermediateDirectories: true)

        // Place a sentinel symlink under collections/ that would be removed if reconcileSymlinks ran.
        let sentinelDir = layout.collectionsDirectoryURL.appendingPathComponent("_Sentinel", isDirectory: true)
        try FileManager.default.createDirectory(at: sentinelDir, withIntermediateDirectories: true)
        let sentinelLink = sentinelDir.appendingPathComponent("untouched.pdf")
        try FileManager.default.createSymbolicLink(atPath: sentinelLink.storagePath, withDestinationPath: "../../library/missing.pdf")

        // Make library/ execute-only so contentsOfDirectory(library/) fails if indexItemDirectories() runs.
        let libraryPath = layout.libraryDirectoryURL.storagePath
        #expect(chmod(libraryPath, 0o111) == 0)
        defer { _ = chmod(libraryPath, 0o755) }

        let created = try harness.store.create(
            attachmentKey: attachmentKey,
            type: "highlight",
            color: "#ffd400",
            pageIndex: 0,
            rects: [[10, 20, 100, 35]],
            text: "scoped highlight",
            comment: "first",
            pageLabel: "1",
            pageHeight: 792
        )
        let annotationsURL = itemDir.appendingPathComponent("annotations.json")
        let afterCreate = try #require(JSONSerialization.jsonObject(with: try Data(contentsOf: annotationsURL)) as? [[String: Any]])
        #expect(afterCreate.count == 1)
        #expect(afterCreate[0]["key"] as? String == created.key)

        _ = try harness.store.update(key: created.key, color: "#ff6666", comment: "second")
        let afterUpdate = try #require(JSONSerialization.jsonObject(with: try Data(contentsOf: annotationsURL)) as? [[String: Any]])
        #expect(afterUpdate.count == 1)
        #expect(afterUpdate[0]["comment"] as? String == "second")

        try harness.store.delete(key: created.key)
        let afterDelete = try #require(JSONSerialization.jsonObject(with: try Data(contentsOf: annotationsURL)) as? [[String: Any]])
        #expect(afterDelete.isEmpty)

        // Collections directory was never modified: sentinel stays intact and no _Unfiled symlink was created.
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: sentinelLink.storagePath)) == "../../library/missing.pdf")
        #expect(!FileManager.default.fileExists(atPath: layout.collectionsDirectoryURL.appendingPathComponent("_Unfiled").storagePath))
    }

    private func annotationItem(position: String) -> [String: Any] {
        [
            "key": "HLIGHT82",
            "version": 2,
            "data": [
                "key": "HLIGHT82",
                "version": 2,
                "itemType": "annotation",
                "parentItem": attachmentKey,
                "annotationType": "highlight",
                "annotationText": "quoted",
                "annotationComment": "remember",
                "annotationColor": "#ffd400",
                "annotationPosition": position,
            ] as [String: Any],
        ]
    }
}

private struct Harness {
    var root: URL
    var library: LibraryStore
    var store: AnnotationStore
    var notifier: CountingNotifier

    init() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-annot-\(UUID().uuidString)", isDirectory: true)
        let library = try LibraryStore(vaultRoot: root)
        let folder = VaultPath.libraryFolderRelativePath(
            year: 2024,
            firstAuthorLastName: "Lovelace",
            title: "Quote Paper",
            zoteroKey: "AAAAAAAA"
        )
        try library.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year, folder_rel_path, raw_zotero_json,
                    created_at, updated_at
                ) VALUES (?, 'preprint', 'Quote Paper', ?, 2024, ?, '{}', 1, 1)
                """,
                arguments: [
                    "AAAAAAAA",
                    #"[{"creatorType":"author","firstName":"Ada","lastName":"Lovelace"}]"#,
                    folder,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, local_state,
                    zotero_link_mode, updated_at
                ) VALUES ('ATTAAAA1', 'AAAAAAAA', 'paper.pdf', 'application/pdf', ?, 'present', 'imported_file', 1)
                """,
                arguments: [folder + "/paper.pdf"]
            )
        }
        let notifier = CountingNotifier()
        self.root = root
        self.library = library
        self.store = AnnotationStore(library: library, notifier: notifier)
        self.notifier = notifier
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}

private final class CountingNotifier: VaultChangeNotifying, @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func vaultDidChange() {
        lock.lock()
        value += 1
        lock.unlock()
    }
}

private func jsonObject(_ text: String?) throws -> [String: Any] {
    try #require(jsonValue(text?.data(using: .utf8)) as? [String: Any])
}

private func jsonValue(_ data: Data?) -> Any? {
    guard let data, !data.isEmpty else { return nil }
    return try? JSONSerialization.jsonObject(with: data)
}

private func quotePDF(text: String) -> Data {
    let data = NSMutableData()
    guard let consumer = CGDataConsumer(data: data as CFMutableData) else { return Data() }
    var box = CGRect(x: 0, y: 0, width: 612, height: 792)
    guard let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { return Data() }
    context.beginPDFPage(nil)
    let font = CTFontCreateWithName("Helvetica" as CFString, 18, nil)
    let attributes: [CFString: Any] = [
        kCTFontAttributeName: font,
        kCTForegroundColorAttributeName: CGColor(gray: 0, alpha: 1),
    ]
    let string = CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary)
    let line = CTLineCreateWithAttributedString(string!)
    context.textPosition = CGPoint(x: 72, y: 400)
    CTLineDraw(line, context)
    context.endPDFPage()
    context.closePDF()
    return data as Data
}
