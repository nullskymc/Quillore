import Foundation
import GRDB
import Testing
@testable import QuilloreCore

@Suite("App library snapshot")
struct AppSnapshotTests {
    @Test func snapshotMatchesTheFrontendShapeAndStaysReadOnly() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-app-snapshot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(vaultRoot: root)
        let now: Int64 = 1_700_000_000
        try store.database.write { db in
            try db.execute(
                sql: "INSERT INTO collections (zotero_key, parent_key, name, updated_at) VALUES (?, NULL, ?, ?)",
                arguments: ["COLROOT01", "Root", now]
            )
            try db.execute(
                sql: "INSERT INTO collections (zotero_key, parent_key, name, updated_at) VALUES (?, ?, ?, ?)",
                arguments: ["COLCHILD1", "COLROOT01", "Child", now]
            )
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year, venue, doi, arxiv_id, abstract,
                    folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, '{}', ?, ?)
                """,
                arguments: [
                    "BBBBBBBB", "conferencePaper", "Beta",
                    #"[{"creatorType":"author","firstName":"Ada","lastName":"Lovelace"}]"#,
                    2020, "CVPR", nil, nil, "Second.", "library/beta", now, now,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year, venue, doi, arxiv_id, abstract,
                    folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES (?, ?, ?, ?, NULL, NULL, ?, ?, ?, ?, '{}', ?, ?)
                """,
                arguments: [
                    "AAAAAAAA", "preprint", "Alpha",
                    #"[{"creatorType":"author","name":"World Health Organization"}]"#,
                    "10.1000/alpha", "2010.12345", nil, "library/alpha", now + 10, now + 10,
                ]
            )
            try db.execute(
                sql: "INSERT INTO collection_items (collection_key, item_key) VALUES ('COLCHILD1', 'AAAAAAAA')"
            )
            try db.execute(sql: "INSERT INTO tags (name) VALUES ('tta')")
            try db.execute(sql: "INSERT INTO item_tags (item_key, tag_name, tag_type) VALUES ('AAAAAAAA', 'tta', 0)")
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, local_state,
                    zotero_link_mode, remote_backend, title, url, updated_at, size_bytes, page_count
                ) VALUES ('ATTAAAA1', 'AAAAAAAA', 'paper.pdf', 'application/pdf', 'library/alpha/paper.pdf',
                          'present', 'imported_file', 'gdrive', NULL, 'https://example.com/skip', ?, 12, 3)
                """,
                arguments: [now]
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, local_state,
                    zotero_link_mode, title, url, updated_at
                ) VALUES ('ATTAAAA2', 'AAAAAAAA', '', 'text/html', '', 'missing', 'linked_url', 'Slide', 'https://example.com/slide', ?)
                """,
                arguments: [now]
            )
            try db.execute(
                sql: """
                INSERT INTO notes (zotero_key, parent_item_key, title, markdown, updated_at)
                VALUES ('NOTEAAAA', 'AAAAAAAA', NULL, 'hello', ?)
                """,
                arguments: [now]
            )
            try db.execute(
                sql: """
                INSERT INTO annotations (
                    zotero_key, attachment_key, parent_item_key, annotation_type, page_index, position_json, updated_at
                ) VALUES ('ANNNOTE1', 'ATTAAAA1', 'AAAAAAAA', 'highlight', 0, '{}', ?)
                """,
                arguments: [now]
            )
        }

        let snapshot = try store.appSnapshot()
        #expect(snapshot.items.map(\.key) == ["BBBBBBBB", "AAAAAAAA"])
        let alpha = try #require(snapshot.items.first { $0.key == "AAAAAAAA" })
        #expect(alpha.kind == "preprint")
        #expect(alpha.year == 0)
        #expect(alpha.venue == "")
        #expect(alpha.abstract == "")
        #expect(alpha.authors == ["World Health Organization"])
        #expect(alpha.doi == "10.1000/alpha")
        #expect(alpha.arxiv == "2010.12345")
        #expect(alpha.tags == ["tta"])
        #expect(alpha.collectionKeys == ["COLCHILD1"])
        #expect(alpha.recent == false)
        #expect(alpha.attachments.map(\.key) == ["ATTAAAA1", "ATTAAAA2"])
        #expect(alpha.attachments[0].title == "paper.pdf")
        #expect(alpha.attachments[0].url == nil)
        #expect(alpha.attachments[0].linkMode == "imported_file")
        #expect(alpha.attachments[0].remoteBackend == "gdrive")
        #expect(alpha.attachments[0].annotationCount == 1)
        #expect(alpha.attachments[0].sizeBytes == 12)
        #expect(alpha.attachments[1].title == "Slide")
        #expect(alpha.attachments[1].filename == nil)
        #expect(alpha.attachments[1].url == "https://example.com/slide")
        #expect(alpha.notes.count == 1)
        #expect(alpha.notes[0].title == "笔记")
        #expect(alpha.notes[0].markdown == "hello")
        #expect(alpha.notes[0].updatedAt == "2023-11-14")
        #expect(snapshot.collections.map(\.key) == ["COLCHILD1", "COLROOT01"])
        #expect(snapshot.collections[0].parentKey == "COLROOT01")
        #expect(snapshot.collections[1].parentKey == nil)

        let object = try #require(JSONSerialization.jsonObject(with: snapshot.jsonData()) as? [String: Any])
        #expect(object["vaultRoot"] as? String == snapshot.vaultRoot)
        let items = try #require(object["items"] as? [[String: Any]])
        let first = try #require(items.first { $0["key"] as? String == "AAAAAAAA" })
        for key in ["key", "title", "authors", "year", "venue", "kind", "doi", "arxiv", "abstract", "tags", "collectionKeys", "attachments", "notes", "recent", "lastOpenedAt"] {
            #expect(first.keys.contains(key))
        }
        #expect(first["lastOpenedAt"] is NSNull)
        #expect(alpha.lastOpenedAt == nil)
        let attachments = try #require(first["attachments"] as? [[String: Any]])
        let pdf = try #require(attachments.first)
        #expect(pdf["annotationCount"] as? Int == 1)
        #expect(pdf["filename"] as? String == "paper.pdf")
        #expect(pdf["url"] is NSNull)
        let collections = try #require(object["collections"] as? [[String: Any]])
        #expect(collections[1]["parentKey"] is NSNull)

        let readOnly = try LibraryStore.appSnapshot(vaultRoot: root)
        #expect(readOnly == snapshot)
        let databaseURL = root.appendingPathComponent(".quillore/library.sqlite")
        var configuration = Configuration()
        configuration.readonly = true
        let queue = try DatabaseQueue(path: databaseURL.storagePath, configuration: configuration)
        do {
            try queue.write { db in
                try db.execute(sql: "UPDATE items SET title = 'nope' WHERE zotero_key = 'AAAAAAAA'")
            }
            Issue.record("read-only connection should reject writes")
        } catch {
            #expect(String(describing: error).contains("readonly"))
        }
    }

    @Test func recentReadingUsesTheNewestAttachmentAccessWithinThirtyDays() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-app-recent-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(vaultRoot: root)
        let now = Int64(Date().timeIntervalSince1970)
        let fresh = now - 86_400
        let stale = now - 40 * 86_400
        try store.database.write { db in
            for (key, title, attachment, accessed) in [
                ("AAAAAAAA", "Fresh", "CCCCCCCC", fresh),
                ("BBBBBBBB", "Stale", "DDDDDDDD", stale),
            ] {
                try db.execute(
                    sql: """
                    INSERT INTO items (
                        zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at
                    ) VALUES (?, 'preprint', ?, ?, '{}', ?, ?)
                    """,
                    arguments: [key, title, "library/\(key)", now, now]
                )
                try db.execute(
                    sql: """
                    INSERT INTO attachments (
                        zotero_key, parent_item_key, filename, content_type, rel_path, updated_at, last_accessed_at
                    ) VALUES (?, ?, 'paper.pdf', 'application/pdf', ?, ?, ?)
                    """,
                    arguments: [attachment, key, "library/\(key)/paper.pdf", now, accessed]
                )
            }
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, updated_at, last_accessed_at
                ) VALUES ('EEEEEEEE', 'AAAAAAAA', 'older.pdf', 'application/pdf', 'library/AAAAAAAA/older.pdf', ?, ?)
                """,
                arguments: [now, fresh - 10]
            )
        }
        let snapshot = try store.appSnapshot()
        let freshItem = try #require(snapshot.items.first { $0.key == "AAAAAAAA" })
        let staleItem = try #require(snapshot.items.first { $0.key == "BBBBBBBB" })
        #expect(freshItem.recent)
        #expect(freshItem.lastOpenedAt == fresh * 1000)
        #expect(!staleItem.recent)
        #expect(staleItem.lastOpenedAt == stale * 1000)

        let later = Date(timeIntervalSince1970: TimeInterval(now + 10))
        try AttachmentAccessRecorder.record(vaultRoot: root, attachmentKey: "CCCCCCCC", now: later)
        let ignored = Date(timeIntervalSince1970: TimeInterval(now + 20))
        try AttachmentAccessRecorder.record(vaultRoot: root, attachmentKey: "CCCCCCCC", now: ignored, minimumInterval: 60)
        let stored: Int64? = try store.database.read { db in
            try Int64.fetchOne(db, sql: "SELECT last_accessed_at FROM attachments WHERE zotero_key = 'CCCCCCCC'")
        }
        #expect(stored == now + 10)
    }

    @Test func snapshotDecodesHTMLEntitiesFallsBackToPublisherAndExposesRichMetadata() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-app-rich-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(vaultRoot: root)
        let createdSec: Int64 = 1_700_000_100
        let updatedSec: Int64 = 1_700_000_250
        let rawZotero = """
        {
          "key": "DUET0001",
          "itemType": "conferencePaper",
          "title": "DUET: Uncertainty-aware Exploration &amp; Exploitation &#x2013; Part &#39;I&#39;",
          "date": "2024-08-11",
          "publisher": "Association for Computational Linguistics &amp; Co.",
          "pages": "101&#8211;115",
          "volume": "3",
          "issue": "2",
          "proceedingsTitle": "Proceedings of ACL &amp; EMNLP",
          "conferenceName": "ACL &quot;2024&quot;",
          "place": "Bangkok, Thailand",
          "url": "https://aclanthology.org/2024.acl-long.1"
        }
        """
        let aclFallbackJSON = """
        {
          "key": "ACL00002",
          "itemType": "conferencePaper",
          "title": "ACL Paper Without Proceedings",
          "proceedingsTitle": "   ",
          "publisher": "Association for Computational Linguistics"
        }
        """
        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year, date_raw, venue, doi, arxiv_id, url,
                    abstract, folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES (?, ?, ?, '[]', 2024, ?, ?, NULL, NULL, ?, ?, 'library/duet', ?, ?, ?)
                """,
                arguments: [
                    "DUET0001",
                    "conferencePaper",
                    "DUET: Uncertainty-aware Exploration &amp; Exploitation &lt;v1&gt; &#39;test&#39; A&nbsp;B",
                    "2024-08-11",
                    "",
                    "https://aclanthology.org/2024.acl-long.1",
                    "Abstract with &amp; and &quot;quotes&quot; &apos;here&apos;.",
                    rawZotero,
                    createdSec,
                    updatedSec,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year, venue,
                    folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES (?, ?, ?, '[]', 2024, NULL, 'library/acl', ?, 0, 0)
                """,
                arguments: [
                    "ACL00002",
                    "conferencePaper",
                    "ACL Paper Without Proceedings",
                    aclFallbackJSON,
                ]
            )
        }

        let snapshot = try store.appSnapshot()
        let duet = try #require(snapshot.items.first { $0.key == "DUET0001" })
        #expect(duet.title == "DUET: Uncertainty-aware Exploration & Exploitation <v1> 'test' A B")
        #expect(duet.venue == "Proceedings of ACL & EMNLP")
        #expect(duet.abstract == "Abstract with & and \"quotes\" 'here'.")
        #expect(duet.url == "https://aclanthology.org/2024.acl-long.1")
        #expect(duet.dateRaw == "2024-08-11")
        #expect(duet.publisher == "Association for Computational Linguistics & Co.")
        #expect(duet.pages == "101–115")
        #expect(duet.volume == "3")
        #expect(duet.issue == "2")
        #expect(duet.proceedingsTitle == "Proceedings of ACL & EMNLP")
        #expect(duet.conferenceName == "ACL \"2024\"")
        #expect(duet.place == "Bangkok, Thailand")
        #expect(duet.createdAt == createdSec * 1000)
        #expect(duet.updatedAt == updatedSec * 1000)

        let acl = try #require(snapshot.items.first { $0.key == "ACL00002" })
        #expect(acl.venue == "Association for Computational Linguistics")
        #expect(acl.createdAt == nil)
        #expect(acl.updatedAt == nil)

        let object = try #require(JSONSerialization.jsonObject(with: snapshot.jsonData()) as? [String: Any])
        let items = try #require(object["items"] as? [[String: Any]])
        let duetJSON = try #require(items.first { $0["key"] as? String == "DUET0001" })
        #expect(duetJSON["url"] as? String == "https://aclanthology.org/2024.acl-long.1")
        #expect(duetJSON["dateRaw"] as? String == "2024-08-11")
        #expect(duetJSON["publisher"] as? String == "Association for Computational Linguistics & Co.")
        #expect(duetJSON["pages"] as? String == "101–115")
        #expect(duetJSON["volume"] as? String == "3")
        #expect(duetJSON["issue"] as? String == "2")
        #expect(duetJSON["proceedingsTitle"] as? String == "Proceedings of ACL & EMNLP")
        #expect(duetJSON["conferenceName"] as? String == "ACL \"2024\"")
        #expect(duetJSON["place"] as? String == "Bangkok, Thailand")
        #expect(duetJSON["createdAt"] as? Int64 == createdSec * 1000)
        #expect(duetJSON["updatedAt"] as? Int64 == updatedSec * 1000)
    }
}
