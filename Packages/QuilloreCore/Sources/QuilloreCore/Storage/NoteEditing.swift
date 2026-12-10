import Foundation
import GRDB

/// One item's tags and collection keys after an organize write.
public struct ItemMembership: Codable, Sendable, Equatable {
    public var itemKey: String
    public var tags: [String]
    public var collectionKeys: [String]

    public init(itemKey: String, tags: [String], collectionKeys: [String]) {
        self.itemKey = itemKey
        self.tags = tags
        self.collectionKeys = collectionKeys
    }
}

/// `notes.save` result. `updatedAt` is a UTC `yyyy-MM-dd` date, matching the app snapshot.
public struct SavedNote: Codable, Sendable, Equatable {
    public var noteKey: String
    public var updatedAt: String

    public init(noteKey: String, updatedAt: String) {
        self.noteKey = noteKey
        self.updatedAt = updatedAt
    }
}

/// Fields for `items.organize`. Collection values are keys, paths, or names; `LibraryStore.organize` resolves them.
public struct ItemOrganizeRequest: Sendable, Equatable {
    public var itemKey: String
    public var addCollections: [String]
    public var removeCollections: [String]
    public var addTags: [String]
    public var removeTags: [String]

    public init(
        itemKey: String,
        addCollections: [String],
        removeCollections: [String],
        addTags: [String],
        removeTags: [String]
    ) {
        self.itemKey = itemKey
        self.addCollections = addCollections
        self.removeCollections = removeCollections
        self.addTags = addTags
        self.removeTags = removeTags
    }
}

/// Fields for `notes.save`. A nil `noteKey` creates a child note.
public struct NoteSaveRequest: Sendable, Equatable {
    public var itemKey: String
    public var noteKey: String?
    public var markdown: String

    public init(itemKey: String, noteKey: String?, markdown: String) {
        self.itemKey = itemKey
        self.noteKey = noteKey
        self.markdown = markdown
    }
}

/// Parses bridge parameter dictionaries. Missing list fields are empty. Blank list entries are dropped.
public enum LibraryEditRequest {
    public static func organize(from params: [String: Any]) throws -> ItemOrganizeRequest {
        ItemOrganizeRequest(
            itemKey: try requiredText(params["itemKey"], message: "请指定文献"),
            addCollections: try stringList(params["addCollections"], message: "分类参数格式不正确"),
            removeCollections: try stringList(params["removeCollections"], message: "分类参数格式不正确"),
            addTags: try stringList(params["addTags"], message: "标签参数格式不正确"),
            removeTags: try stringList(params["removeTags"], message: "标签参数格式不正确")
        )
    }

    public static func noteSave(from params: [String: Any]) throws -> NoteSaveRequest {
        guard let markdown = params["markdown"], !(markdown is NSNull) else {
            throw LibraryError.invalidArgument("缺少笔记正文")
        }
        guard let markdown = markdown as? String else {
            throw LibraryError.invalidArgument("笔记正文格式不正确")
        }
        return NoteSaveRequest(
            itemKey: try requiredText(params["itemKey"], message: "请指定文献"),
            noteKey: try optionalKey(params["noteKey"]),
            markdown: markdown
        )
    }

    public static func noteDeleteKey(from params: [String: Any]) throws -> String {
        try requiredText(params["noteKey"], message: "请指定笔记")
    }

    private static func requiredText(_ value: Any?, message: String) throws -> String {
        guard let value, !(value is NSNull), let text = value as? String else {
            throw LibraryError.invalidArgument(message)
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { throw LibraryError.invalidArgument(message) }
        return trimmed
    }

    /// Nil, null, or a blank string means "create". Any other non-string is rejected.
    private static func optionalKey(_ value: Any?) throws -> String? {
        if value == nil || value is NSNull { return nil }
        guard let text = value as? String else {
            throw LibraryError.invalidArgument("笔记标识格式不正确")
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func stringList(_ value: Any?, message: String) throws -> [String] {
        if value == nil || value is NSNull { return [] }
        let items: [Any]
        if let list = value as? [String] {
            return list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        } else if let list = value as? [Any] {
            items = list
        } else if let list = value as? NSArray {
            items = list.map { $0 }
        } else {
            throw LibraryError.invalidArgument(message)
        }
        var texts: [String] = []
        texts.reserveCapacity(items.count)
        for item in items {
            guard let text = item as? String else {
                throw LibraryError.invalidArgument(message)
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { texts.append(trimmed) }
        }
        return texts
    }
}

extension LibraryStore {
    /// Adds and removes collections and tags, then returns keys (not collection paths).
    public func itemMembership(id: String) throws -> ItemMembership {
        try database.read { db in
            guard let itemKey = try Self.resolveItemKey(id, db: db) else {
                throw LibraryError.itemNotFound(id)
            }
            let collectionKeys = try String.fetchAll(
                db,
                sql: "SELECT collection_key FROM collection_items WHERE item_key = ? ORDER BY collection_key",
                arguments: [itemKey]
            )
            return ItemMembership(
                itemKey: itemKey,
                tags: try Self.tagNames(db, itemKey: itemKey),
                collectionKeys: collectionKeys
            )
        }
    }

    /// Replaces one child note, or creates one when `noteKey` is nil or blank.
    /// Marks that note dirty, enqueues an outbox upsert, refreshes FTS, and rewrites `notes.md`.
    /// Other child notes on the same item are left unchanged.
    public func saveNote(itemKey: String, noteKey: String?, markdown: String) throws -> SavedNote {
        let saved = try database.write { db -> (key: String, updated: Int64, parent: String) in
            guard let parent = try Self.resolveItemKey(itemKey, db: db) else {
                throw LibraryError.itemNotFound(itemKey)
            }
            let html = NoteText.html(from: markdown)
            let title = NoteText.title(from: markdown)
            let now = Int64(Date().timeIntervalSince1970)
            let requested = noteKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let key: String
            let version: Int
            if requested.isEmpty {
                key = try allocateEditingKey(db)
                version = 0
                try db.execute(
                    sql: """
                    INSERT INTO notes (
                        zotero_key, parent_item_key, title, markdown, html_raw, version, sync_state,
                        last_synced_json, updated_at
                    ) VALUES (?, ?, ?, ?, ?, 0, 'synced', NULL, ?)
                    """,
                    arguments: [key, parent, title, markdown, html, now]
                )
            } else {
                guard let row = try Row.fetchOne(
                    db,
                    sql: "SELECT parent_item_key, version FROM notes WHERE zotero_key = ?",
                    arguments: [requested]
                ) else {
                    throw LibraryError.invalidArgument("找不到这条笔记")
                }
                let owner: String = row["parent_item_key"]
                if owner != parent {
                    throw LibraryError.invalidArgument("这条笔记不属于该文献")
                }
                key = requested
                version = row["version"]
                try db.execute(
                    sql: """
                    UPDATE notes
                    SET title = ?, markdown = ?, html_raw = ?
                    WHERE zotero_key = ?
                    """,
                    arguments: [title, markdown, html, key]
                )
            }
            let payload = try editingNotePayload(key: key, parent: parent, title: title, html: html, version: version)
            try Self.markDirty(db, entityType: "note", entityKey: key, table: "notes", payload: payload, now: now)
            try Self.refreshSearchIndex(db, itemKey: parent)
            let updated = try Int64.fetchOne(
                db,
                sql: "SELECT updated_at FROM notes WHERE zotero_key = ?",
                arguments: [key]
            ) ?? now
            return (key, updated, parent)
        }
        try writeNotesFile(itemKey: saved.parent)
        return SavedNote(noteKey: saved.key, updatedAt: editingISODate(saved.updated))
    }

    /// Deletes one child note and rewrites `notes.md`.
    /// A note that has been synced (`version > 0`) gets one outbox `delete` carrying that version.
    /// A note that has never been synced drops its pending upsert and does not enqueue a remote delete.
    public func deleteNote(noteKey: String) throws {
        let trimmed = noteKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            throw LibraryError.invalidArgument("请指定笔记")
        }
        let parent = try database.write { db -> String in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT parent_item_key, version FROM notes WHERE zotero_key = ?",
                arguments: [trimmed]
            ) else {
                throw LibraryError.invalidArgument("找不到这条笔记")
            }
            let parent: String = row["parent_item_key"]
            let version: Int = row["version"]
            try db.execute(sql: "DELETE FROM notes WHERE zotero_key = ?", arguments: [trimmed])
            try db.execute(
                sql: "DELETE FROM sync_outbox WHERE entity_type = 'note' AND entity_key = ?",
                arguments: [trimmed]
            )
            if version > 0 {
                let payload = try StableJSON.string(
                    from: [
                        "itemType": "note",
                        "key": trimmed,
                        "version": version,
                    ],
                    pretty: false
                )
                try db.execute(
                    sql: """
                    INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, payload_json, created_at)
                    VALUES ('note', ?, 'delete', ?, ?, ?)
                    """,
                    arguments: [trimmed, WriteToken.make(), payload, Int64(Date().timeIntervalSince1970)]
                )
            }
            try Self.refreshSearchIndex(db, itemKey: parent)
            return parent
        }
        try writeNotesFile(itemKey: parent)
    }
}

/// Same Zotero note object `LibraryStore.setNote` stores in the outbox.
private func editingNotePayload(key: String, parent: String, title: String?, html: String, version: Int) throws -> String {
    var object: [String: Any] = [
        "collections": [String](),
        "itemType": "note",
        "key": key,
        "note": html,
        "parentItem": parent,
        "relations": [String: String](),
        "tags": [[String: Any]](),
        "version": version,
    ]
    if let title {
        object["title"] = title
    }
    return try StableJSON.string(from: object, pretty: false)
}

private func editingISODate(_ unix: Int64) -> String {
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(unix)))
}

private func allocateEditingKey(_ db: Database) throws -> String {
    var generator = SystemRandomNumberGenerator()
    for _ in 0..<64 {
        let key = ZoteroKey.generate(using: &generator)
        let used = try Int.fetchOne(
            db,
            sql: """
            SELECT
                (SELECT COUNT(*) FROM items WHERE zotero_key = ?)
              + (SELECT COUNT(*) FROM collections WHERE zotero_key = ?)
              + (SELECT COUNT(*) FROM notes WHERE zotero_key = ?)
              + (SELECT COUNT(*) FROM attachments WHERE zotero_key = ?)
              + (SELECT COUNT(*) FROM annotations WHERE zotero_key = ?)
            """,
            arguments: [key, key, key, key, key]
        ) ?? 1
        if used == 0 { return key }
    }
    throw LibraryError.invalidArgument("could not allocate a Zotero key")
}
