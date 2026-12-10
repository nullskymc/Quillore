import Foundation
import GRDB
import Testing
@testable import QuilloreCore

@Suite("Note editing and organize request parsing")
struct NoteEditingTests {
    @Test func saveUpdatesOnlyTheRequestedNoteAndProjectsTheFile() throws {
        let box = try EditVault()
        defer { box.cleanup() }
        try box.insertItem()
        try box.insertNote(key: "NOTEOLD1", markdown: "OldPrimaryBody", version: 4, updatedAt: 100)
        try box.insertNote(key: "NOTENEW2", markdown: "SecondBodyStay", version: 9, updatedAt: 200)

        let saved = try box.store.saveNote(itemKey: "ITEM0001", noteKey: "NOTENEW2", markdown: "Second kept\n\nQuilloreNoteToken")
        #expect(saved.noteKey == "NOTENEW2")
        #expect(saved.updatedAt == editingDay(try box.updatedAt("NOTENEW2")))

        let rows = try box.noteRows()
        #expect(rows["NOTEOLD1"]?.markdown == "OldPrimaryBody")
        #expect(rows["NOTEOLD1"]?.sync == "synced")
        #expect(rows["NOTENEW2"]?.markdown == "Second kept\n\nQuilloreNoteToken")
        #expect(rows["NOTENEW2"]?.sync == "dirty")
        #expect(rows["NOTEOLD1"]?.version == 4)
        #expect(rows["NOTENEW2"]?.version == 9)

        let file = try box.notesFile()
        #expect(file.contains("<!-- quillore-note: NOTEOLD1 -->\nOldPrimaryBody"))
        #expect(file.contains("<!-- quillore-note: NOTENEW2 -->\nSecond kept\n\nQuilloreNoteToken"))
        #expect(!file.contains("SecondBodyStay"))

        let edited = try box.outbox(key: "NOTENEW2")
        #expect(edited.map(\.operation) == ["upsert"])
        let payload = try #require(edited.first?.payload)
        let object = try #require(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        #expect(object["itemType"] as? String == "note")
        #expect(object["key"] as? String == "NOTENEW2")
        #expect(object["parentItem"] as? String == "ITEM0001")
        #expect(object["version"] as? Int == 9)
        #expect((object["note"] as? String)?.contains("QuilloreNoteToken") == true)
        #expect(try box.outbox(key: "NOTEOLD1").isEmpty)

        let hits = try box.match("QuilloreNoteToken")
        #expect(hits == ["ITEM0001"])
        #expect(try box.match("OldPrimaryBody") == ["ITEM0001"])
    }

    @Test func creatingANoteAllocatesAKeyAndDeletingWritesTheRightOutboxRow() throws {
        let box = try EditVault()
        defer { box.cleanup() }
        try box.insertItem()
        try box.insertNote(key: "NOTEOLD1", markdown: "KeepThisSentence", version: 4, updatedAt: 100)

        let created = try box.store.saveNote(itemKey: "ITEM0001", noteKey: nil, markdown: "BrandNewChild")
        #expect(created.noteKey != "NOTEOLD1")
        #expect(ZoteroKey.isValid(created.noteKey))
        let createdKey = created.noteKey
        #expect(try box.notesFile().contains("<!-- quillore-note: \(createdKey) -->\nBrandNewChild"))
        #expect(try box.match("BrandNewChild") == ["ITEM0001"])
        let createdOutbox = try box.outbox(key: createdKey)
        #expect(createdOutbox.map(\.operation) == ["upsert"])
        #expect(createdOutbox.first?.payload?.contains("\"version\":0") == true)

        try box.store.deleteNote(noteKey: "NOTEOLD1")
        #expect(try box.noteRows()["NOTEOLD1"] == nil)
        #expect(try box.noteRows()[createdKey]?.markdown == "BrandNewChild")
        let file = try box.notesFile()
        #expect(!file.contains("NOTEOLD1"))
        #expect(!file.contains("KeepThisSentence"))
        #expect(file.contains("<!-- quillore-note: \(createdKey) -->"))
        let deleted = try box.outbox(key: "NOTEOLD1")
        #expect(deleted.map(\.operation) == ["delete"])
        let deletePayload = try #require(deleted.first?.payload)
        let deleteObject = try #require(JSONSerialization.jsonObject(with: Data(deletePayload.utf8)) as? [String: Any])
        #expect(deleteObject["itemType"] as? String == "note")
        #expect(deleteObject["key"] as? String == "NOTEOLD1")
        #expect(deleteObject["version"] as? Int == 4)
        #expect(try box.match("KeepThisSentence").isEmpty)
        #expect(try box.match("BrandNewChild") == ["ITEM0001"])

        try box.store.deleteNote(noteKey: createdKey)
        #expect(try box.noteRows()[createdKey] == nil)
        #expect(try box.notesFile().isEmpty)
        #expect(try box.outbox(key: createdKey).isEmpty)
        #expect(try box.match("BrandNewChild").isEmpty)
    }

    @Test func organizeRequestParsingTrimsListsAndMembershipUsesCollectionKeys() throws {
        let parsed = try LibraryEditRequest.organize(from: [
            "itemKey": "  ITEM0001 ",
            "addCollections": NSArray(array: ["COLB0002", "  "]),
            "removeCollections": ["COLA0001"],
            "addTags": [" fresh ", "beta"],
            "removeTags": NSNull(),
        ])
        #expect(parsed.itemKey == "ITEM0001")
        #expect(parsed.addCollections == ["COLB0002"])
        #expect(parsed.removeCollections == ["COLA0001"])
        #expect(parsed.addTags == ["fresh", "beta"])
        #expect(parsed.removeTags.isEmpty)

        let omitted = try LibraryEditRequest.organize(from: ["itemKey": "ITEM0001", "addTags": ["only"]])
        #expect(omitted.addCollections.isEmpty)
        #expect(omitted.removeCollections.isEmpty)
        #expect(omitted.removeTags.isEmpty)

        let box = try EditVault()
        defer { box.cleanup() }
        try box.insertItem()
        try box.insertCollection(key: "COLA0001", name: "Alpha")
        try box.insertCollection(key: "COLB0002", name: "Beta")
        try box.store.database.write { db in
            try db.execute(sql: "INSERT INTO collection_items (collection_key, item_key) VALUES ('COLA0001', 'ITEM0001')")
            try db.execute(sql: "INSERT INTO tags (name) VALUES ('drop')")
            try db.execute(sql: "INSERT INTO tags (name) VALUES ('keep')")
            try db.execute(sql: "INSERT INTO item_tags (item_key, tag_name, tag_type) VALUES ('ITEM0001', 'drop', 0)")
            try db.execute(sql: "INSERT INTO item_tags (item_key, tag_name, tag_type) VALUES ('ITEM0001', 'keep', 0)")
        }
        _ = try box.store.organize(
            id: parsed.itemKey,
            addCollections: parsed.addCollections,
            removeCollections: parsed.removeCollections,
            addTags: parsed.addTags,
            removeTags: ["drop"]
        )
        let membership = try box.store.itemMembership(id: "ITEM0001")
        #expect(membership.itemKey == "ITEM0001")
        #expect(membership.collectionKeys == ["COLB0002"])
        #expect(membership.tags == ["beta", "fresh", "keep"])
        let data = try QuilloreJSON.encode(membership)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["itemKey"] as? String == "ITEM0001")
        #expect(object["collectionKeys"] as? [String] == ["COLB0002"])
        #expect(object["tags"] as? [String] == ["beta", "fresh", "keep"])

        let note = try LibraryEditRequest.noteSave(from: ["itemKey": "ITEM0001", "noteKey": NSNull(), "markdown": ""])
        #expect(note.noteKey == nil)
        #expect(note.markdown == "")
        let blankKey = try LibraryEditRequest.noteSave(from: ["itemKey": "ITEM0001", "noteKey": "  ", "markdown": "x"])
        #expect(blankKey.noteKey == nil)
        #expect(try LibraryEditRequest.noteDeleteKey(from: ["noteKey": " NOTEOLD1 "]) == "NOTEOLD1")
    }

    @Test func malformedEditRequestsAreRejected() throws {
        let missing = Result { try LibraryEditRequest.organize(from: [:]) }
        #expect(missing.error as? LibraryError == .invalidArgument("请指定文献"))
        let badList = Result { try LibraryEditRequest.organize(from: ["itemKey": "ITEM0001", "addTags": "fresh"]) }
        #expect(badList.error as? LibraryError == .invalidArgument("标签参数格式不正确"))
        let badKey = Result { try LibraryEditRequest.noteSave(from: ["itemKey": "ITEM0001", "noteKey": 12, "markdown": "x"]) }
        #expect(badKey.error as? LibraryError == .invalidArgument("笔记标识格式不正确"))
        let noBody = Result { try LibraryEditRequest.noteSave(from: ["itemKey": "ITEM0001"]) }
        #expect(noBody.error as? LibraryError == .invalidArgument("缺少笔记正文"))
        let noNote = Result { try LibraryEditRequest.noteDeleteKey(from: [:]) }
        #expect(noNote.error as? LibraryError == .invalidArgument("请指定笔记"))
    }
}

private func editingDay(_ unix: Int64) -> String {
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(unix)))
}

private struct StoredEditNote {
    var markdown: String
    var sync: String
    var version: Int
}

private struct EditOutboxRow {
    var operation: String
    var payload: String?
}

private final class EditVault {
    let root: URL
    let store: LibraryStore

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-note-edit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("library/alpha", isDirectory: true), withIntermediateDirectories: true)
        store = try LibraryStore(vaultRoot: root)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }

    func insertItem() throws {
        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year, folder_rel_path, raw_zotero_json,
                    created_at, updated_at
                ) VALUES ('ITEM0001', 'journalArticle', 'Editing Paper', '[]', 2024, 'library/alpha', '{}', 1, 1)
                """
            )
        }
    }

    func insertCollection(key: String, name: String) throws {
        try store.database.write { db in
            try db.execute(
                sql: "INSERT INTO collections (zotero_key, parent_key, name, updated_at) VALUES (?, NULL, ?, 1)",
                arguments: [key, name]
            )
        }
    }

    func insertNote(key: String, markdown: String, version: Int, updatedAt: Int64) throws {
        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO notes (
                    zotero_key, parent_item_key, title, markdown, html_raw, version, sync_state, updated_at
                ) VALUES (?, 'ITEM0001', ?, ?, ?, ?, 'synced', ?)
                """,
                arguments: [key, markdown, markdown, "<p>\(markdown)</p>", version, updatedAt]
            )
        }
    }

    func noteRows() throws -> [String: StoredEditNote] {
        try store.database.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT zotero_key, markdown, sync_state, version FROM notes")
            var notes: [String: StoredEditNote] = [:]
            for row in rows {
                let key: String = row["zotero_key"]
                let version: Int = row["version"]
                notes[key] = StoredEditNote(markdown: row["markdown"], sync: row["sync_state"], version: version)
            }
            return notes
        }
    }

    func updatedAt(_ key: String) throws -> Int64 {
        try store.database.read { db in
            try Int64.fetchOne(db, sql: "SELECT updated_at FROM notes WHERE zotero_key = ?", arguments: [key]) ?? 0
        }
    }

    func notesFile() throws -> String {
        try String(contentsOf: root.appendingPathComponent("library/alpha/notes.md"), encoding: .utf8)
    }

    func outbox(key: String) throws -> [EditOutboxRow] {
        try store.database.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT operation, payload_json FROM sync_outbox WHERE entity_type = 'note' AND entity_key = ? ORDER BY id",
                arguments: [key]
            ).map { row in
                let payload: String? = row["payload_json"]
                return EditOutboxRow(operation: row["operation"], payload: payload)
            }
        }
    }

    func match(_ token: String) throws -> [String] {
        try store.database.read { db in
            try String.fetchAll(db, sql: "SELECT item_key FROM fts_items WHERE fts_items MATCH ?", arguments: [token])
        }
    }
}

private extension Result where Failure == any Error {
    var error: Failure? {
        if case .failure(let failure) = self { return failure }
        return nil
    }
}
