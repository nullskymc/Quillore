import Foundation
import GRDB

struct ImportedCollection: Sendable {
    var key: String
    var parentKey: String?
    var name: String
    var version: Int
    var lastSyncedJSON: String
    var updatedAt: Int64
}

struct ImportedItem: Sendable {
    var key: String
    var itemType: String
    var title: String
    var creators: [LibraryCreator]
    var year: Int?
    var dateRaw: String?
    var venue: String?
    var doi: String?
    var arxivID: String?
    var url: String?
    var abstract: String?
    var citeKey: String?
    var folderRelPath: String
    var extra: String?
    var rawZoteroJSON: String
    var version: Int
    var createdAt: Int64
    var updatedAt: Int64
}

struct ImportedAttachment: Sendable {
    var key: String
    var parentItemKey: String
    var filename: String
    var contentType: String
    var relPath: String
    var sha256: String?
    var sizeBytes: Int64?
    var pageCount: Int?
    var localState: String
    var linkMode: String
    var version: Int
    var updatedAt: Int64
    var title: String?
    var url: String?
}

struct ImportedNote: Sendable {
    var key: String
    var parentItemKey: String
    var title: String?
    var markdown: String
    var htmlRaw: String?
    var version: Int
    var lastSyncedJSON: String
    var updatedAt: Int64
}

struct ImportedTag: Sendable {
    var itemKey: String
    var name: String
    var type: Int
}

struct LibraryImport: Sendable {
    var syncState: [(key: String, value: String, updatedAt: Int64)]
    var collections: [ImportedCollection]
    var items: [ImportedItem]
    var memberships: [(collectionKey: String, itemKey: String)]
    var tags: [ImportedTag]
    var attachments: [ImportedAttachment]
    var notes: [ImportedNote]
}

struct StoredCollection: Sendable {
    var key: String
    var parentKey: String?
    var name: String
}

struct StoredNote {
    var key: String
    var parentItemKey: String
    var title: String?
    var markdown: String
    var htmlRaw: String?
    var version: Int
    var syncState: String
    var lastSyncedJSON: String?
    var updatedAt: Int64
    var sortTime: Int64
}

/// Reads and writes `.quillore/library.sqlite`, including FTS5 and the in-database outbox.
public final class LibraryStore: Sendable {
    public let database: DatabaseStore
    public let vaultRoot: URL

    public init(vaultRoot: URL) throws {
        self.vaultRoot = vaultRoot
        let databaseURL = vaultRoot
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        database = try DatabaseStore(path: databaseURL)
        try database.applySchema()
    }

    func importLibrary(_ batch: LibraryImport) throws {
        try database.write { db in
            for entry in batch.syncState {
                try db.execute(
                    sql: "INSERT INTO sync_state (key, value, updated_at) VALUES (?, ?, ?)",
                    arguments: [entry.key, entry.value, entry.updatedAt]
                )
            }
            for collection in Self.ordered(batch.collections) {
                try db.execute(
                    sql: """
                    INSERT INTO collections (
                        zotero_key, parent_key, name, version, sync_state, last_synced_json, updated_at
                    ) VALUES (?, ?, ?, ?, 'synced', ?, ?)
                    """,
                    arguments: [
                        collection.key,
                        collection.parentKey,
                        collection.name,
                        collection.version,
                        collection.lastSyncedJSON,
                        collection.updatedAt,
                    ]
                )
            }
            for item in batch.items {
                let creators = try LibraryCreator.jsonText(item.creators)
                try db.execute(
                    sql: """
                    INSERT INTO items (
                        zotero_key, item_type, title, creators_json, year, date_raw, venue, doi, arxiv_id, url,
                        abstract, cite_key, folder_rel_path, extra, raw_zotero_json, version, sync_state,
                        last_synced_json, created_at, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'synced', ?, ?, ?)
                    """,
                    arguments: [
                        item.key,
                        item.itemType,
                        item.title,
                        creators,
                        item.year,
                        item.dateRaw,
                        item.venue,
                        item.doi,
                        item.arxivID,
                        item.url,
                        item.abstract,
                        item.citeKey,
                        item.folderRelPath,
                        item.extra,
                        item.rawZoteroJSON,
                        item.version,
                        item.rawZoteroJSON,
                        item.createdAt,
                        item.updatedAt,
                    ]
                )
            }
            for membership in batch.memberships {
                try db.execute(
                    sql: "INSERT INTO collection_items (collection_key, item_key) VALUES (?, ?)",
                    arguments: [membership.collectionKey, membership.itemKey]
                )
            }
            for tag in batch.tags {
                try db.execute(sql: "INSERT OR IGNORE INTO tags (name) VALUES (?)", arguments: [tag.name])
                try db.execute(
                    sql: "INSERT OR IGNORE INTO item_tags (item_key, tag_name, tag_type) VALUES (?, ?, ?)",
                    arguments: [tag.itemKey, tag.name, tag.type]
                )
            }
            for attachment in batch.attachments {
                try db.execute(
                    sql: """
                    INSERT INTO attachments (
                        zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes,
                        page_count, local_state, zotero_link_mode, version, sync_state, updated_at, title, url
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'synced', ?, ?, ?)
                    """,
                    arguments: [
                        attachment.key,
                        attachment.parentItemKey,
                        attachment.filename,
                        attachment.contentType,
                        attachment.relPath,
                        attachment.sha256,
                        attachment.sizeBytes,
                        attachment.pageCount,
                        attachment.localState,
                        attachment.linkMode,
                        attachment.version,
                        attachment.updatedAt,
                        attachment.title,
                        attachment.url,
                    ]
                )
            }
            for note in batch.notes {
                try db.execute(
                    sql: """
                    INSERT INTO notes (
                        zotero_key, parent_item_key, title, markdown, html_raw, version, sync_state,
                        last_synced_json, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, 'synced', ?, ?)
                    """,
                    arguments: [
                        note.key,
                        note.parentItemKey,
                        note.title,
                        note.markdown,
                        note.htmlRaw,
                        note.version,
                        note.lastSyncedJSON,
                        note.updatedAt,
                    ]
                )
            }
            for item in batch.items {
                try Self.refreshSearchIndex(db, itemKey: item.key)
            }
        }
    }

    public func reproject() throws {
        let links = try projectionLinks()
        try VaultLayout(root: vaultRoot).reprojectCollections(links)
    }

    func projectionLinks() throws -> [CollectionProjectionLink] {
        try database.read { db in
            try Self.projectionLinks(db)
        }
    }

    func writeMigrationSidecars() throws {
        let keys = try database.read { db in
            try String.fetchAll(db, sql: "SELECT zotero_key FROM items ORDER BY zotero_key")
        }
        for key in keys {
            try writeMeta(itemKey: key)
            try writeNotesFile(itemKey: key)
            try writeAnnotationsFile(itemKey: key, replacingExisting: true)
        }
    }

    func writeMeta(itemKey: String) throws {
        let payload = try database.read { db in
            try Self.metaObject(db, itemKey: itemKey)
        }
        let folder = try folderRelativePath(itemKey: itemKey)
        let directory = try VaultLayout(root: vaultRoot).url(relativePath: folder)
        let data = try StableJSON.data(from: payload, pretty: true)
        try data.write(to: directory.appendingPathComponent("meta.json"), options: .atomic)
    }

    func writeNotesFile(itemKey: String) throws {
        let notes = try storedNotes(itemKey: itemKey)
        let folder = try folderRelativePath(itemKey: itemKey)
        let directory = try VaultLayout(root: vaultRoot).url(relativePath: folder)
        let text = NoteText.notesFile(notes: notes.map { ($0.key, $0.markdown) })
        try Data(text.utf8).write(to: directory.appendingPathComponent("notes.md"), options: .atomic)
    }

    func writeAnnotationsFile(itemKey: String, replacingExisting: Bool) throws {
        let folder = try folderRelativePath(itemKey: itemKey)
        let url = try VaultLayout(root: vaultRoot).url(relativePath: folder).appendingPathComponent("annotations.json")
        if !replacingExisting, FileManager.default.fileExists(atPath: url.storagePath) {
            return
        }
        try Data("[]\n".utf8).write(to: url, options: .atomic)
    }

    private func folderRelativePath(itemKey: String) throws -> String {
        try database.read { db in
            guard let folder = try String.fetchOne(
                db,
                sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?",
                arguments: [itemKey]
            ) else {
                throw LibraryError.itemNotFound(itemKey)
            }
            return folder
        }
    }

    private static func ordered(_ collections: [ImportedCollection]) -> [ImportedCollection] {
        let keys = Set(collections.map(\.key))
        var remaining = collections
        var ordered: [ImportedCollection] = []
        var seen = Set<String>()
        while !remaining.isEmpty {
            let ready = remaining.filter { collection in
                guard let parent = collection.parentKey, keys.contains(parent) else { return true }
                return seen.contains(parent)
            }.sorted { $0.key < $1.key }
            if ready.isEmpty {
                return ordered + remaining.sorted { $0.key < $1.key }
            }
            ordered.append(contentsOf: ready)
            seen.formUnion(ready.map(\.key))
            remaining.removeAll { seen.contains($0.key) }
        }
        return ordered
    }

    static func refreshSearchIndex(_ db: Database, itemKey: String) throws {
        try db.execute(sql: "DELETE FROM fts_items WHERE item_key = ?", arguments: [itemKey])
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT title, creators_json, abstract FROM items WHERE zotero_key = ?",
            arguments: [itemKey]
        ) else {
            return
        }
        let rawTitle: String = row["title"]
        let creatorsJSON: String = row["creators_json"]
        let rawAbstract: String = (row["abstract"] as String?) ?? ""
        let rawCreators = LibraryCreator.parse(creatorsJSON).map(\.displayName).joined(separator: " ")
        let rawNotes = try String.fetchAll(
            db,
            sql: "SELECT markdown FROM notes WHERE parent_item_key = ? ORDER BY updated_at, zotero_key",
            arguments: [itemKey]
        ).joined(separator: "\n")
        let rawTags = try String.fetchAll(
            db,
            sql: "SELECT tag_name FROM item_tags WHERE item_key = ? ORDER BY tag_name",
            arguments: [itemKey]
        ).joined(separator: " ")

        let title = SearchTextTokenizer.tokenizeForIndex(rawTitle)
        let creators = SearchTextTokenizer.tokenizeForIndex(rawCreators)
        let abstract = SearchTextTokenizer.tokenizeForIndex(rawAbstract)
        let notes = SearchTextTokenizer.tokenizeForIndex(rawNotes)
        let tags = SearchTextTokenizer.tokenizeForIndex(rawTags)

        try db.execute(
            sql: """
            INSERT INTO fts_items (item_key, title, creators, abstract, notes, tags)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
            arguments: [itemKey, title, creators, abstract, notes, tags]
        )
    }

    public static func refreshAllSearchIndices(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM fts_items")
        let keys = try String.fetchAll(db, sql: "SELECT zotero_key FROM items ORDER BY zotero_key")
        for key in keys {
            try refreshSearchIndex(db, itemKey: key)
        }
    }

    static func markDirty(_ db: Database, entityType: String, entityKey: String, table: String, payload: String, now: Int64) throws {
        try db.execute(
            sql: "UPDATE \(table) SET sync_state = 'dirty', updated_at = ? WHERE zotero_key = ?",
            arguments: [now, entityKey]
        )
        try db.execute(
            sql: """
            INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, payload_json, created_at)
            VALUES (?, ?, 'upsert', ?, ?, ?)
            """,
            arguments: [entityType, entityKey, WriteToken.make(), payload, now]
        )
    }

    static func projectionLinks(_ db: Database) throws -> [CollectionProjectionLink] {
        let collections = try fetchCollections(db)
        let byKey = Dictionary(uniqueKeysWithValues: collections.map { ($0.key, $0) })
        let items = try Row.fetchAll(db, sql: "SELECT zotero_key, folder_rel_path FROM items ORDER BY zotero_key")
        var links: [CollectionProjectionLink] = []
        for item in items {
            let itemKey: String = item["zotero_key"]
            let folder: String = item["folder_rel_path"]
            guard let pdf = try primaryPDF(db, itemKey: itemKey) else { continue }
            let folderName = (folder as NSString).lastPathComponent
            let linkName = VaultPath.collectionLinkFileName(
                itemFolderName: folderName,
                attachmentFileName: pdf.filename,
                role: .primary
            )
            let memberships = try String.fetchAll(
                db,
                sql: "SELECT collection_key FROM collection_items WHERE item_key = ? ORDER BY collection_key",
                arguments: [itemKey]
            )
            if memberships.isEmpty {
                links.append(CollectionProjectionLink(
                    collectionNames: [],
                    linkFileName: linkName,
                    targetRelativePath: pdf.relPath
                ))
                continue
            }
            for collectionKey in memberships {
                links.append(CollectionProjectionLink(
                    collectionNames: ancestorNames(of: collectionKey, in: byKey),
                    linkFileName: linkName,
                    targetRelativePath: pdf.relPath
                ))
            }
        }
        return links
    }

    static func fetchCollections(_ db: Database) throws -> [StoredCollection] {
        try Row.fetchAll(
            db,
            sql: "SELECT zotero_key, parent_key, name FROM collections ORDER BY zotero_key"
        ).map { row in
            StoredCollection(key: row["zotero_key"], parentKey: row["parent_key"], name: row["name"])
        }
    }

    static func ancestorNames(of key: String, in collections: [String: StoredCollection]) -> [String] {
        var names: [String] = []
        var current: String? = key
        var seen = Set<String>()
        while let cursor = current, seen.insert(cursor).inserted, let collection = collections[cursor] {
            names.append(collection.name)
            current = collection.parentKey
        }
        return names.reversed()
    }

    static func sanitizedPath(of key: String, in collections: [String: StoredCollection]) -> String {
        ancestorNames(of: key, in: collections).map(VaultPath.sanitizeCollectionName).joined(separator: "/")
    }

    struct PDFAttachment {
        var key: String
        var filename: String
        var relPath: String
    }

    static func primaryPDF(_ db: Database, itemKey: String) throws -> PDFAttachment? {
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT zotero_key, filename, rel_path, content_type, local_state
            FROM attachments
            WHERE parent_item_key = ?
            ORDER BY CASE filename WHEN 'paper.pdf' THEN 0 ELSE 1 END, zotero_key
            """,
            arguments: [itemKey]
        )
        for row in rows {
            let state: String = row["local_state"]
            let filename: String = row["filename"]
            let contentType: String = row["content_type"]
            let relPath: String = row["rel_path"]
            guard state == "present", !relPath.isEmpty, isPDF(contentType: contentType, filename: filename) else {
                continue
            }
            let key: String = row["zotero_key"]
            return PDFAttachment(key: key, filename: filename, relPath: relPath)
        }
        return nil
    }

    static func isPDF(contentType: String, filename: String) -> Bool {
        let type = contentType.lowercased()
        if type == "application/pdf" || type.hasPrefix("application/pdf;") {
            return true
        }
        return filename.lowercased().hasSuffix(".pdf")
    }

    static func metaObject(_ db: Database, itemKey: String) throws -> [String: Any] {
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT cite_key, raw_zotero_json FROM items WHERE zotero_key = ?",
            arguments: [itemKey]
        ) else {
            throw LibraryError.itemNotFound(itemKey)
        }
        let citeKey: String? = row["cite_key"]
        let raw: String = row["raw_zotero_json"]
        let zotero = (try? StableJSON.object(from: raw)) ?? [:]
        let collections = try collectionPaths(db, itemKey: itemKey)
        let tags = try tagNames(db, itemKey: itemKey)
        let attachmentRows = try Row.fetchAll(
            db,
            sql: """
            SELECT zotero_key, filename, rel_path, sha256, size_bytes, local_state
            FROM attachments WHERE parent_item_key = ? ORDER BY zotero_key
            """,
            arguments: [itemKey]
        )
        let attachments: [[String: Any]] = attachmentRows.map { attachment in
            let sha: String? = attachment["sha256"]
            let size: Int64? = attachment["size_bytes"]
            return [
                "filename": attachment["filename"] as String,
                "key": attachment["zotero_key"] as String,
                "local_state": attachment["local_state"] as String,
                "rel_path": attachment["rel_path"] as String,
                "sha256": StableJSON.value(sha),
                "size_bytes": StableJSON.value(size),
            ]
        }
        return [
            "attachments": attachments,
            "cite_key": citeKey ?? "",
            "collections": collections,
            "tags": tags,
            "zotero": zotero,
        ]
    }

    static func collectionPaths(_ db: Database, itemKey: String) throws -> [String] {
        let collections = try fetchCollections(db)
        let byKey = Dictionary(uniqueKeysWithValues: collections.map { ($0.key, $0) })
        let keys = try String.fetchAll(
            db,
            sql: "SELECT collection_key FROM collection_items WHERE item_key = ? ORDER BY collection_key",
            arguments: [itemKey]
        )
        return keys.map { sanitizedPath(of: $0, in: byKey) }.sorted()
    }

    static func tagNames(_ db: Database, itemKey: String) throws -> [String] {
        try String.fetchAll(
            db,
            sql: "SELECT tag_name FROM item_tags WHERE item_key = ? ORDER BY tag_name",
            arguments: [itemKey]
        )
    }

    func storedNotes(itemKey: String) throws -> [StoredNote] {
        try database.read { db in
            try Self.storedNotes(db, itemKey: itemKey)
        }
    }

    static func storedNotes(_ db: Database, itemKey: String) throws -> [StoredNote] {
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT zotero_key, parent_item_key, title, markdown, html_raw, version, sync_state,
                   last_synced_json, updated_at
            FROM notes WHERE parent_item_key = ?
            """,
            arguments: [itemKey]
        )
        let notes = rows.map { row -> StoredNote in
            let updated: Int64 = row["updated_at"]
            let lastSynced: String? = row["last_synced_json"]
            return StoredNote(
                key: row["zotero_key"],
                parentItemKey: row["parent_item_key"],
                title: row["title"],
                markdown: row["markdown"],
                htmlRaw: row["html_raw"],
                version: row["version"],
                syncState: row["sync_state"],
                lastSyncedJSON: lastSynced,
                updatedAt: updated,
                sortTime: noteSortTime(lastSyncedJSON: lastSynced, updatedAt: updated)
            )
        }
        return notes.sorted {
            if $0.sortTime != $1.sortTime { return $0.sortTime < $1.sortTime }
            return $0.key < $1.key
        }
    }

    static func noteSortTime(lastSyncedJSON: String?, updatedAt: Int64) -> Int64 {
        guard let lastSyncedJSON,
              let data = lastSyncedJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let added = object["dateAdded"] as? String else {
            return updatedAt
        }
        let parsed = ZoteroTime.unixSeconds(added)
        return parsed == 0 ? updatedAt : parsed
    }

    func absolutePath(_ relative: String) -> String? {
        guard !relative.isEmpty else { return nil }
        var root = vaultRoot.storagePath
        if root.count > 1, root.hasSuffix("/") {
            root.removeLast()
        }
        return root + "/" + relative
    }
}

/// Shared Zotero venue extraction using the agreed fallback chain and HTML entity decoding.
enum ZoteroVenue {
    static let fallbackKeys = [
        "publicationTitle",
        "proceedingsTitle",
        "conferenceName",
        "repository",
        "bookTitle",
        "websiteTitle",
        "publisher",
        "institution",
        "university",
    ]

    static func extract(from fields: [String: String]) -> String? {
        for key in fallbackKeys {
            if let value = HTMLEntities.nonEmptyDecoded(fields[key]) {
                return value
            }
        }
        return nil
    }

    static func extract(from fields: [String: Any]) -> String? {
        for key in fallbackKeys {
            if let text = fields[key] as? String,
               let value = HTMLEntities.nonEmptyDecoded(text) {
                return value
            }
        }
        return nil
    }
}
