import Foundation
import GRDB
import Testing
@testable import QuilloreCore

@Suite("Sync conflicts")
struct SyncConflictsTests {
    @Test func listsParsedFieldsAndResolvesBothWays() throws {
        let root = try makeVault()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(vaultRoot: root)
        let now: Int64 = 1_700_000_000
        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO sync_state (key, value, updated_at) VALUES ('zotero_library_version', '40', ?)
                """,
                arguments: [now]
            )
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at
                ) VALUES ('AAAAAAAA', 'journalArticle', 'Local Title', 'library/AAAAAAAA', '{}', 4, 'dirty', ?, ?)
                """,
                arguments: [now, now]
            )
            try db.execute(
                sql: """
                INSERT INTO notes (
                    zotero_key, parent_item_key, title, markdown, version, sync_state, updated_at
                ) VALUES ('BBBBBBBB', 'AAAAAAAA', 'Note', 'local note', 2, 'dirty', ?)
                """,
                arguments: [now]
            )
        }
        let noteDir = root.appendingPathComponent("library/AAAAAAAA", isDirectory: true)
        try FileManager.default.createDirectory(at: noteDir, withIntermediateDirectories: true)
        let noteFile = noteDir.appendingPathComponent("notes.conflict-20260101.md")
        try Data("remote note".utf8).write(to: noteFile)

        let outbox = try SyncOutbox(database: store.database)
        let keep = try outbox.enqueue(
            entityType: "item",
            entityKey: "AAAAAAAA",
            operation: "upsert",
            payloadJSON: try payload(version: 4, title: "Local Title")
        )
        try outbox.markConflict(id: keep.id, detail: try conflictJSON(
            entityType: "item",
            entityKey: "AAAAAAAA",
            localTitle: "Local Title",
            remoteTitle: "Remote Title",
            remoteVersion: 12,
            field: "title"
        ))
        let take = try outbox.enqueue(
            entityType: "note",
            entityKey: "BBBBBBBB",
            operation: "upsert",
            payloadJSON: try payload(version: 2, title: "Note")
        )
        try outbox.markConflict(id: take.id, detail: "deleted")

        let listed = try SyncConflicts.list(vaultRoot: root)
        #expect(listed.conflicts.map(\.id) == [keep.id, take.id])
        let item = try #require(listed.conflicts.first { $0.id == keep.id })
        #expect(item.entityType == "item")
        #expect(item.entityKey == "AAAAAAAA")
        #expect(item.title == "Local Title")
        #expect(item.fields == [SyncConflictField(field: "题名", localValue: "Local Title", remoteValue: "Remote Title")])
        let note = try #require(listed.conflicts.first { $0.id == take.id })
        #expect(note.title == "Note")
        #expect(note.fields == [SyncConflictField(field: "同步", localValue: "", remoteValue: SyncConflicts.remoteUnavailable)])
        #expect(listed.noteFiles.map(\.name) == ["notes.conflict-20260101.md"])
        #expect(listed.noteFiles[0].path == noteFile.standardizedFileURL.path)

        let kept = try SyncConflicts.resolve(vaultRoot: root, id: keep.id, choice: .keepLocal)
        #expect(kept.conflicts.map(\.id) == [take.id])
        let row = try #require(try outbox.entry(id: keep.id))
        #expect(row.lastError == nil)
        #expect(row.attempts == 0)
        let object = try #require(json(row.payloadJSON))
        #expect(object["version"] as? Int == 12)
        let body = try #require(json(object["bodyJSON"] as? String))
        #expect(body["version"] as? Int == 12)

        let taken = try SyncConflicts.resolve(vaultRoot: root, id: take.id, choice: .takeRemote)
        #expect(taken.conflicts.isEmpty)
        #expect(try outbox.entry(id: take.id) == nil)
        let noteRow = try store.database.read { db in
            try Row.fetchOne(db, sql: "SELECT version, sync_state FROM notes WHERE zotero_key = 'BBBBBBBB'")
        }
        let version: Int = try #require(noteRow?["version"])
        let state: String = try #require(noteRow?["sync_state"])
        #expect(version == 0)
        #expect(state == "synced")
        let cursor = try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = 'zotero_library_version'")
        }
        #expect(cursor == "40")

        let remote = try outbox.enqueue(entityType: "item", entityKey: "AAAAAAAA", operation: "upsert", payloadJSON: try payload(version: 12, title: "Local Title"))
        try outbox.markConflict(id: remote.id, detail: try conflictJSON(
            entityType: "item",
            entityKey: "AAAAAAAA",
            localTitle: "Local Title",
            remoteTitle: "Remote Title",
            remoteVersion: 12,
            field: "title"
        ))
        _ = try SyncConflicts.resolve(vaultRoot: root, id: remote.id, choice: .takeRemote)
        let itemRow = try store.database.read { db in
            try Row.fetchOne(db, sql: "SELECT version, sync_state FROM items WHERE zotero_key = 'AAAAAAAA'")
        }
        #expect(itemRow?["version"] as Int? == 0)
        #expect(itemRow?["sync_state"] as String? == "synced")
        let rewound = try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = 'zotero_library_version'")
        }
        #expect(rewound == "11")
    }

    private func makeVault() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-conflicts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func payload(version: Int, title: String) throws -> String {
        let body = try canonical(["key": "AAAAAAAA", "title": title, "version": version])
        let payload = OutboxMutationPayload(version: version, bodyJSON: body, local: ItemFieldSnapshot(title: title, modifiedAt: Date(timeIntervalSince1970: 10)))
        return String(decoding: try SyncJSON.encoder().encode(payload), as: UTF8.self)
    }

    private func conflictJSON(
        entityType: String,
        entityKey: String,
        localTitle: String,
        remoteTitle: String,
        remoteVersion: Int,
        field: String
    ) throws -> String {
        let remote = try canonical(["version": remoteVersion, "data": ["title": remoteTitle, "version": remoteVersion]])
        let payload = ZoteroConflictPayload(
            statusCode: 412,
            entityType: entityType,
            entityKey: entityKey,
            local: ItemFieldSnapshot(title: localTitle, modifiedAt: Date(timeIntervalSince1970: 20)),
            remoteRawJSON: remote,
            scalarConflicts: [ScalarConflict(field: field, base: "Base", local: localTitle, remote: remoteTitle, kept: localTitle, recorded: remoteTitle)]
        )
        return String(decoding: try SyncJSON.encoder().encode(payload), as: UTF8.self)
    }

    private func canonical(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func json(_ text: String?) -> [String: Any]? {
        guard let text, let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}
