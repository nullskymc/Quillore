import Foundation
import GRDB
import Testing
@testable import QuilloreCore

@Suite("Workspace redesign M1")
struct WorkspaceRedesignM1Tests {
    private func makeTempVault(name: String = #function) throws -> (root: URL, store: LibraryStore) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-m1-\(UUID().uuidString)", isDirectory: true)
        try EmptyLibrary.create(at: root)
        let store = try LibraryStore(vaultRoot: root)
        return (root, store)
    }

    @Test func legacyItemsTableGetsNewColumnsWithoutDataLoss() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-legacy-items-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = root.appendingPathComponent(".quillore/library.sqlite")
        try FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let queue = try DatabaseQueue(path: dbURL.storagePath)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE items (
                    zotero_key TEXT PRIMARY KEY,
                    item_type TEXT NOT NULL,
                    title TEXT NOT NULL,
                    creators_json TEXT NOT NULL DEFAULT '[]',
                    year INTEGER,
                    date_raw TEXT,
                    venue TEXT,
                    doi TEXT,
                    arxiv_id TEXT,
                    url TEXT,
                    abstract TEXT,
                    cite_key TEXT,
                    folder_rel_path TEXT NOT NULL,
                    extra TEXT,
                    raw_zotero_json TEXT NOT NULL,
                    version INTEGER NOT NULL DEFAULT 0,
                    sync_state TEXT NOT NULL DEFAULT 'synced',
                    last_synced_json TEXT,
                    created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL
                )
            """)
            try db.execute(sql: """
                INSERT INTO items (zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at)
                VALUES ('ITEM0001', 'journalArticle', 'Legacy Paper', 'library/legacy', '{}', 100, 100)
            """)
        }
        try queue.close()

        let store = try DatabaseStore(path: dbURL)
        try store.applySchema()
        try store.read { db in
            let columns = Set(try db.columns(in: "items").map(\.name))
            #expect(columns.contains("starred"))
            #expect(columns.contains("read_status"))
            #expect(columns.contains("trashed_at"))
            #expect(columns.contains("cover_annotation_key"))
            let title = try String.fetchOne(db, sql: "SELECT title FROM items WHERE zotero_key = 'ITEM0001'")
            #expect(title == "Legacy Paper")
        }
    }

    @Test func busyRetryRecoversFromTransientSQLiteBusy() throws {
        var attempts = 0
        let value = try DatabaseStore.withBusyRetry(maxRetries: 3, initialDelaySeconds: 0.005) {
            attempts += 1
            if attempts < 3 {
                throw DatabaseError(resultCode: .SQLITE_BUSY, message: "database is locked")
            }
            return "ok"
        }
        #expect(value == "ok")
        #expect(attempts == 3)
    }

    @Test func hlcSyncRecordsDecodeLegacyAndPreserveNewOptionalFields() throws {
        let legacyItemJSON = """
        {
            "key": "ITEM1234",
            "itemType": "preprint",
            "title": "Legacy Item",
            "creators": [],
            "folderRelPath": "library/item",
            "rawZoteroJSON": "{}",
            "collectionKeys": [],
            "tags": [],
            "createdAt": 1000,
            "updatedAt": 2000,
            "hlc": "00001765850000000:0000:mac-mini"
        }
        """
        let decodedItem = try JSONDecoder().decode(SyncItemRecord.self, from: Data(legacyItemJSON.utf8))
        #expect(decodedItem.starred == nil)
        #expect(decodedItem.readStatus == nil)
        #expect(decodedItem.trashedAt == nil)
        #expect(decodedItem.coverAnnotationKey == nil)

        var newItem = decodedItem
        newItem.starred = true
        newItem.readStatus = "reading"
        newItem.trashedAt = 1_700_000_500
        newItem.coverAnnotationKey = "ANNCOVER"
        let encoded = try JSONEncoder().encode(newItem)
        let roundTripped = try JSONDecoder().decode(SyncItemRecord.self, from: encoded)
        #expect(roundTripped.starred == true)
        #expect(roundTripped.readStatus == "reading")
        #expect(roundTripped.trashedAt == 1_700_000_500)
        #expect(roundTripped.coverAnnotationKey == "ANNCOVER")

        let legacyAttJSON = """
        {
            "key": "ATT12345",
            "parentItemKey": "ITEM1234",
            "filename": "paper.pdf",
            "contentType": "application/pdf",
            "relPath": "library/item/paper.pdf",
            "linkMode": "imported_file",
            "updatedAt": 2000,
            "hlc": "00001765850000000:0000:mac-mini"
        }
        """
        let decodedAtt = try JSONDecoder().decode(SyncAttachmentRecord.self, from: Data(legacyAttJSON.utf8))
        #expect(decodedAtt.lastReadPage == nil)
        #expect(decodedAtt.lastReadZoomMode == nil)
        #expect(decodedAtt.lastReadDestY == nil)
    }

    @Test func softDeleteFiltersListsSearchBibTeXAndProjectorButStaysInSnapshot() throws {
        let (root, store) = try makeTempVault()
        defer { try? FileManager.default.removeItem(at: root) }

        let col = try store.createCollection(name: "TestCol", parentKey: nil)
        let keyA = try store.createItem(CreateItemInput(
            title: "Active Paper",
            authors: ["Alice Smith"],
            year: 2025,
            collectionKeys: [col.key],
            tags: ["keep"]
        ))
        let keyB = try store.createItem(CreateItemInput(
            title: "Trashed Paper",
            authors: ["Bob Jones"],
            year: 2025,
            collectionKeys: [col.key],
            tags: ["keep"]
        ))

        try store.trashItem(key: keyB)

        // Default queries exclude trashed item
        let listed = try store.listItems(collection: nil, unfiled: false, tag: nil, recent: nil)
        #expect(listed.items.map(\.itemKey) == [keyA])

        let tree = try store.listTree()
        #expect(tree.collections.first?.directCount == 1)

        let bib = try store.bibliography(collection: nil, ids: nil)
        #expect(bib.map(\.itemKey) == [keyA])

        let searchRes = try VaultSearch(store: store).search(
            query: "Trashed",
            embedder: IdleTestEmbedder(),
            mode: .lexical,
            top: 5,
            collection: nil,
            tag: nil,
            year: nil
        )
        #expect(searchRes.results.isEmpty)

        // Snapshot exposes trashed item with trashedAt != nil
        let snap = try store.appSnapshot()
        let trashedSnap = try #require(snap.items.first { $0.key == keyB })
        #expect(trashedSnap.trashedAt != nil)

        // Restore brings it back
        try store.restoreItem(key: keyB)
        let listedAfterRestore = try store.listItems(collection: nil, unfiled: false, tag: nil, recent: nil)
        #expect(Set(listedAfterRestore.items.map(\.itemKey)) == Set([keyA, keyB]))

        // Expired trash purge removes old trashed items only
        try store.trashItem(key: keyB)
        try store.database.write { db in
            try db.execute(sql: "UPDATE items SET trashed_at = 100 WHERE zotero_key = ?", arguments: [keyB])
        }
        let purgedCount = try store.purgeExpiredTrash(olderThanDays: 30, now: Date(timeIntervalSince1970: 100 + 31 * 86_400))
        #expect(purgedCount == 1)
        let snapAfterPurge = try store.appSnapshot()
        #expect(snapAfterPurge.items.map(\.key) == [keyA])
    }

    @Test func annotationCommentsAndTextAreIndexedInFTS5AndEffectiveStatusInfersReading() throws {
        let (root, store) = try makeTempVault()
        defer { try? FileManager.default.removeItem(at: root) }

        let itemKey = try store.createItem(CreateItemInput(
            title: "Paper Without Keyword",
            authors: ["Carol"],
            year: 2026
        ))
        let pdfSource = root.appendingPathComponent("sample.pdf")
        try Data("%PDF-1.4\n%%EOF\n".utf8).write(to: pdfSource)
        let attKey = try store.attachLocalPDF(itemKey: itemKey, sourceURL: pdfSource)

        // Before annotations/progress, effectiveReadStatus is inbox even when notes exist
        _ = try store.saveNote(itemKey: itemKey, noteKey: nil, markdown: "# Reading Notes\n\nInitial outline.")
        var snap = try store.appSnapshot()
        #expect(snap.items.first?.effectiveReadStatus == "inbox")

        // Create annotation with unique comment
        let annStore = AnnotationStore(library: store)
        let ann = try annStore.create(
            attachmentKey: attKey,
            type: "image",
            color: "#ffd400",
            pageIndex: 0,
            rects: [[10, 10, 100, 100]],
            text: "Architecture diagram snippet",
            comment: "kalmanfilterinsight",
            pageLabel: "1",
            pageHeight: 792
        )

        // Annotation comment should now match in FTS5
        let searchHit = try VaultSearch(store: store).search(
            query: "kalmanfilterinsight",
            embedder: IdleTestEmbedder(),
            mode: .lexical,
            top: 5,
            collection: nil,
            tag: nil,
            year: nil
        )
        #expect(searchHit.results.map(\.itemKey) == [itemKey])

        // Update item state: pin cover + mark read
        try store.updateItemState(
            key: itemKey,
            starred: true,
            readStatus: .set("read"),
            coverAnnotationKey: .set(ann.key)
        )
        snap = try store.appSnapshot()
        let item = try #require(snap.items.first)
        #expect(item.starred == true)
        #expect(item.readStatus == "read")
        #expect(item.effectiveReadStatus == "read")
        #expect(item.coverAnnotationKey == ann.key)

        // Clear readStatus -> inferred "reading" because annotation exists
        try store.updateItemState(key: itemKey, readStatus: .clear)
        snap = try store.appSnapshot()
        #expect(snap.items.first?.effectiveReadStatus == "reading")

        // Deleting annotation clears cover_annotation_key and removes FTS hit
        try annStore.delete(key: ann.key)
        snap = try store.appSnapshot()
        #expect(snap.items.first?.coverAnnotationKey == nil)
        let searchAfterDelete = try VaultSearch(store: store).search(
            query: "kalmanfilterinsight",
            embedder: IdleTestEmbedder(),
            mode: .lexical,
            top: 5,
            collection: nil,
            tag: nil,
            year: nil
        )
        #expect(searchAfterDelete.results.isEmpty)
    }

    @Test func readingProgressRecorderPersistsLocallyAndDebouncesDirtyFlag() throws {
        let (root, store) = try makeTempVault()
        defer { try? FileManager.default.removeItem(at: root) }

        let itemKey = try store.createItem(CreateItemInput(title: "Progress Paper", year: 2026))
        let pdfSource = root.appendingPathComponent("prog.pdf")
        try Data("%PDF-1.4\n%%EOF\n".utf8).write(to: pdfSource)
        let attKey = try store.attachLocalPDF(itemKey: itemKey, sourceURL: pdfSource)
        try store.database.write { db in
            try db.execute(sql: "UPDATE attachments SET sync_state = 'synced' WHERE zotero_key = ?", arguments: [attKey])
        }

        try ReadingProgressRecorder.record(
            vaultRoot: root,
            attachmentKey: attKey,
            page: 5,
            scale: 1.35,
            zoomMode: "manual",
            destY: 420.5,
            autoCrop: true,
            markDirty: false
        )

        let loaded = try #require(try ReadingProgressRecorder.load(vaultRoot: root, attachmentKey: attKey))
        #expect(loaded.page == 5)
        #expect(loaded.scale == 1.35)
        #expect(loaded.zoomMode == "manual")
        #expect(loaded.destY == 420.5)
        #expect(loaded.autoCrop == true)

        let syncStateBeforeDirty = try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT sync_state FROM attachments WHERE zotero_key = ?", arguments: [attKey])
        }
        #expect(syncStateBeforeDirty == "synced")

        try ReadingProgressRecorder.record(vaultRoot: root, attachmentKey: attKey, page: 8, markDirty: true)
        let syncStateAfterDirty = try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT sync_state FROM attachments WHERE zotero_key = ?", arguments: [attKey])
        }
        #expect(syncStateAfterDirty == "dirty")

        let snap = try store.appSnapshot()
        let attSnap = try #require(snap.items.first?.attachments.first)
        #expect(attSnap.lastReadPage == 8)
        #expect(attSnap.autoCrop == true)
        #expect(snap.items.first?.effectiveReadStatus == "reading")
    }

    @Test func renameTagMergesSafelyAndDeleteTagCleansItems() throws {
        let (root, store) = try makeTempVault()
        defer { try? FileManager.default.removeItem(at: root) }

        let colA = try store.createCollection(name: "ColA", parentKey: nil)
        let key1 = try store.createItem(CreateItemInput(title: "One", tags: ["old-tag", "new-tag"]))
        let key2 = try store.createItem(CreateItemInput(title: "Two", tags: ["old-tag"]))

        try store.batchOrganize(
            itemKeys: [key1, key2],
            addCollections: [colA.key],
            addTags: ["batch-tag"]
        )
        try store.renameTag(from: "old-tag", to: "new-tag")

        let snapAfterRename = try store.appSnapshot()
        let item1 = try #require(snapAfterRename.items.first { $0.key == key1 })
        let item2 = try #require(snapAfterRename.items.first { $0.key == key2 })
        #expect(item1.tags == ["batch-tag", "new-tag"])
        #expect(item2.tags == ["batch-tag", "new-tag"])
        #expect(item1.collectionKeys == [colA.key])
        #expect(item2.collectionKeys == [colA.key])

        try store.deleteTag("new-tag")
        let snapAfterDelete = try store.appSnapshot()
        #expect(snapAfterDelete.items.first { $0.key == key1 }?.tags == ["batch-tag"])
        #expect(snapAfterDelete.items.first { $0.key == key2 }?.tags == ["batch-tag"])
    }
}

private struct IdleTestEmbedder: TextEmbedder {
    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        throw EmbedderError.predictionFailed("idle")
    }
}
