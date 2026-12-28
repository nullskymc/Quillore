import Foundation
import GRDB

struct StoredCollection: Sendable {
    var key: String
    var parentKey: String?
    var name: String
}

struct StoredNote: Sendable {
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

struct StoredMetaAttachment: Sendable, Equatable {
    var key: String
    var filename: String
    var relPath: String
    var sha256: String?
    var sizeBytes: Int64?
    var localState: String

    func metaDictionary() -> [String: Any] {
        [
            "filename": filename,
            "key": key,
            "local_state": localState,
            "rel_path": relPath,
            "sha256": StableJSON.value(sha256),
            "size_bytes": StableJSON.value(sizeBytes),
        ]
    }
}

struct StoredProjectionAnnotation: Sendable, Equatable {
    var key: String
    var parentItemKey: String
    var annotationType: String
    var color: String
    var pageIndex: Int
    var text: String?
    var comment: String?
    var positionJSON: String
    var sortIndex: String?
}

/// Reads and writes `.quillore/library.sqlite`, including FTS5 and the in-database outbox.
public final class LibraryStore: Sendable {
    public let database: DatabaseStore
    public let vaultRoot: URL

    /// Returns a process-wide cached `LibraryStore` for `vaultRoot`, keyed by standardized path
    /// and `.quillore/library.sqlite`'s `systemFileNumber`. Reopens automatically if the database
    /// file is replaced or deleted on disk.
    public static func shared(vaultRoot: URL) throws -> LibraryStore {
        try LibraryStoreCache.shared.store(for: vaultRoot)
    }

    /// Evicts any cached `LibraryStore` entry for `vaultRoot`.
    public static func evictCached(vaultRoot: URL) {
        LibraryStoreCache.shared.evict(vaultRoot: vaultRoot)
    }

    /// Evicts all cached `LibraryStore` entries.
    public static func evictAllCached() {
        LibraryStoreCache.shared.evictAll()
    }

    public convenience init(vaultRoot: URL) throws {
        try self.init(vaultRoot: vaultRoot, sqlObserver: nil)
    }

    internal init(vaultRoot: URL, sqlObserver: (@Sendable (String) -> Void)?) throws {
        self.vaultRoot = vaultRoot
        let databaseURL = vaultRoot
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        database = try DatabaseStore(path: databaseURL, sqlObserver: sqlObserver)
        try database.applySchema()
        try SyncConflictResolver.backfillIfNeeded(store: self)
    }

    public func reproject() throws {
        let links = try projectionLinks()
        try VaultLayout(root: vaultRoot).reprojectCollections(links)
    }

    public func projectionLinks(forItemKeys itemKeys: Set<String>) throws -> [CollectionProjectionLink] {
        guard !itemKeys.isEmpty else { return [] }
        return try database.read { db in
            try Self.projectionLinks(db, forItemKeys: itemKeys)
        }
    }

    func reconcileIncrementalProjection(
        before: [CollectionProjectionLink],
        after: [CollectionProjectionLink]
    ) throws {
        guard !before.isEmpty || !after.isEmpty else { return }
        let layout = VaultLayout(root: vaultRoot)
        let beforeMap = try layout.plannedSymlinkMap(before)
        let afterMap = try layout.plannedSymlinkMap(after)
        guard beforeMap != afterMap else { return }
        _ = try layout.reconcileIncrementalSymlinks(removing: beforeMap, ensuring: afterMap)
    }

    public func reconcileIncrementalProjection(
        before: [CollectionProjectionLink],
        forItemKeys itemKeys: Set<String>
    ) throws {
        let after = itemKeys.isEmpty ? [] : try projectionLinks(forItemKeys: itemKeys)
        try reconcileIncrementalProjection(before: before, after: after)
    }

    func projectionLinks() throws -> [CollectionProjectionLink] {
        try database.read { db in
            try Self.projectionLinks(db)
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

    static let sqliteInChunkSize = 500

    static func refreshSearchIndex(_ db: Database, itemKey: String) throws {
        try refreshSearchIndices(db, itemKeys: [itemKey])
    }

    static func refreshSearchIndices(_ db: Database, itemKeys: Set<String>) throws {
        guard !itemKeys.isEmpty else { return }

        let sortedKeys = itemKeys.sorted()
        let insertStatement = try db.makeStatement(
            sql: """
            INSERT INTO fts_items (item_key, title, creators, abstract, notes, tags)
            VALUES (?, ?, ?, ?, ?, ?)
            """
        )

        var offset = 0
        while offset < sortedKeys.count {
            let end = min(offset + sqliteInChunkSize, sortedKeys.count)
            let chunk = Array(sortedKeys[offset..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let keyArgs = StatementArguments(chunk)

            try db.execute(
                sql: "DELETE FROM fts_items WHERE item_key IN (\(placeholders))",
                arguments: keyArgs
            )

            let itemRows = try Row.fetchAll(
                db,
                sql: "SELECT zotero_key, title, creators_json, abstract FROM items WHERE zotero_key IN (\(placeholders)) ORDER BY zotero_key",
                arguments: keyArgs
            )
            guard !itemRows.isEmpty else {
                offset = end
                continue
            }

            let noteRows = try Row.fetchAll(
                db,
                sql: "SELECT parent_item_key, markdown FROM notes WHERE parent_item_key IN (\(placeholders)) ORDER BY parent_item_key, updated_at, zotero_key",
                arguments: keyArgs
            )
            var notePartsByItem: [String: [String]] = [:]
            for row in noteRows {
                let parentKey: String = row["parent_item_key"]
                let markdown: String = row["markdown"]
                notePartsByItem[parentKey, default: []].append(markdown)
            }

            let annotationRows = try Row.fetchAll(
                db,
                sql: "SELECT parent_item_key, text, comment FROM annotations WHERE parent_item_key IN (\(placeholders)) ORDER BY parent_item_key, page_index, zotero_key",
                arguments: keyArgs
            )
            for ann in annotationRows {
                let parentKey: String = ann["parent_item_key"]
                if let annText = ann["text"] as String?, !annText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    notePartsByItem[parentKey, default: []].append(annText)
                }
                if let annComment = ann["comment"] as String?, !annComment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    notePartsByItem[parentKey, default: []].append(annComment)
                }
            }

            let tagRows = try Row.fetchAll(
                db,
                sql: "SELECT item_key, tag_name FROM item_tags WHERE item_key IN (\(placeholders)) ORDER BY item_key, tag_name",
                arguments: keyArgs
            )
            var tagsByItem: [String: [String]] = [:]
            for row in tagRows {
                let itemKey: String = row["item_key"]
                let tagName: String = row["tag_name"]
                tagsByItem[itemKey, default: []].append(tagName)
            }

            for row in itemRows {
                let itemKey: String = row["zotero_key"]
                let rawTitle: String = row["title"]
                let creatorsJSON: String = row["creators_json"]
                let rawAbstract: String = (row["abstract"] as String?) ?? ""
                let rawCreators = LibraryCreator.parse(creatorsJSON).map(\.displayName).joined(separator: " ")
                let rawNotes = (notePartsByItem[itemKey] ?? []).joined(separator: "\n")
                let rawTags = (tagsByItem[itemKey] ?? []).joined(separator: " ")

                let title = SearchTextTokenizer.tokenizeForIndex(rawTitle)
                let creators = SearchTextTokenizer.tokenizeForIndex(rawCreators)
                let abstract = SearchTextTokenizer.tokenizeForIndex(rawAbstract)
                let notes = SearchTextTokenizer.tokenizeForIndex(rawNotes)
                let tags = SearchTextTokenizer.tokenizeForIndex(rawTags)

                try insertStatement.execute(arguments: [itemKey, title, creators, abstract, notes, tags])
            }

            offset = end
        }
    }

    public static func refreshAllSearchIndices(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM fts_items")
        let keys = try String.fetchAll(db, sql: "SELECT zotero_key FROM items ORDER BY zotero_key")
        try refreshSearchIndices(db, itemKeys: Set(keys))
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
        let itemColumns = Set(try db.columns(in: "items").map(\.name))
        let primaryAttSQL = itemColumns.contains("primary_attachment_key") ? "primary_attachment_key" : "NULL"
        let items = try Row.fetchAll(
            db,
            sql: "SELECT zotero_key, folder_rel_path, \(primaryAttSQL) AS primary_attachment_key FROM items WHERE trashed_at IS NULL ORDER BY zotero_key"
        )
        let attachmentRows = try Row.fetchAll(
            db,
            sql: """
            SELECT parent_item_key, zotero_key, filename, rel_path, content_type
            FROM attachments
            WHERE rel_path != '' AND local_state IN ('present', 'dirty')
            ORDER BY parent_item_key, zotero_key
            """
        )
        var pdfsByItem: [String: [PDFAttachment]] = [:]
        for row in attachmentRows {
            let filename: String = row["filename"]
            let contentType: String = row["content_type"]
            let relPath: String = row["rel_path"]
            guard isPDF(contentType: contentType, filename: filename), !relPath.isEmpty else { continue }
            let parent: String = row["parent_item_key"]
            let key: String = row["zotero_key"]
            pdfsByItem[parent, default: []].append(PDFAttachment(key: key, filename: filename, relPath: relPath))
        }
        let membershipRows = try Row.fetchAll(
            db,
            sql: "SELECT item_key, collection_key FROM collection_items ORDER BY item_key, collection_key"
        )
        var membershipsByItem: [String: [String]] = [:]
        for row in membershipRows {
            let itemKey: String = row["item_key"]
            let collectionKey: String = row["collection_key"]
            membershipsByItem[itemKey, default: []].append(collectionKey)
        }

        var links: [CollectionProjectionLink] = []
        for item in items {
            let itemKey: String = item["zotero_key"]
            let folder: String = item["folder_rel_path"]
            let primaryKey: String? = item["primary_attachment_key"]
            var pdfs = pdfsByItem[itemKey] ?? []
            pdfs.sort { lhs, rhs in
                let leftExplicit = primaryKey != nil && lhs.key == primaryKey
                let rightExplicit = primaryKey != nil && rhs.key == primaryKey
                if leftExplicit != rightExplicit { return leftExplicit }
                let leftPrimary = lhs.filename == "paper.pdf"
                let rightPrimary = rhs.filename == "paper.pdf"
                if leftPrimary != rightPrimary { return leftPrimary }
                return lhs.key < rhs.key
            }
            guard let pdf = pdfs.first else { continue }
            let folderName = (folder as NSString).lastPathComponent
            let linkName = VaultPath.collectionLinkFileName(
                itemFolderName: folderName,
                attachmentFileName: pdf.filename,
                role: .primary
            )
            let memberships = membershipsByItem[itemKey] ?? []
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

    static func projectionLinks(_ db: Database, forItemKeys itemKeys: Set<String>) throws -> [CollectionProjectionLink] {
        guard !itemKeys.isEmpty else { return [] }

        let sortedKeys = itemKeys.sorted()
        let itemColumns = Set(try db.columns(in: "items").map(\.name))
        let primaryAttSQL = itemColumns.contains("primary_attachment_key") ? "primary_attachment_key" : "NULL"

        struct ScopedItem {
            var key: String
            var folderRelPath: String
            var primaryAttachmentKey: String?
        }

        var items: [ScopedItem] = []
        var offset = 0
        while offset < sortedKeys.count {
            let end = min(offset + sqliteInChunkSize, sortedKeys.count)
            let chunk = Array(sortedKeys[offset..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT zotero_key, folder_rel_path, \(primaryAttSQL) AS primary_attachment_key
                FROM items
                WHERE trashed_at IS NULL AND zotero_key IN (\(placeholders))
                ORDER BY zotero_key
                """,
                arguments: StatementArguments(chunk)
            )
            for row in rows {
                items.append(ScopedItem(
                    key: row["zotero_key"],
                    folderRelPath: row["folder_rel_path"],
                    primaryAttachmentKey: row["primary_attachment_key"]
                ))
            }
            offset = end
        }
        guard !items.isEmpty else { return [] }

        let activeKeys = items.map(\.key)
        var pdfsByItem: [String: [PDFAttachment]] = [:]
        offset = 0
        while offset < activeKeys.count {
            let end = min(offset + sqliteInChunkSize, activeKeys.count)
            let chunk = Array(activeKeys[offset..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let attachmentRows = try Row.fetchAll(
                db,
                sql: """
                SELECT parent_item_key, zotero_key, filename, rel_path, content_type
                FROM attachments
                WHERE parent_item_key IN (\(placeholders))
                  AND rel_path != ''
                  AND local_state IN ('present', 'dirty')
                ORDER BY parent_item_key, zotero_key
                """,
                arguments: StatementArguments(chunk)
            )
            for row in attachmentRows {
                let filename: String = row["filename"]
                let contentType: String = row["content_type"]
                let relPath: String = row["rel_path"]
                guard isPDF(contentType: contentType, filename: filename), !relPath.isEmpty else { continue }
                let parent: String = row["parent_item_key"]
                let key: String = row["zotero_key"]
                pdfsByItem[parent, default: []].append(PDFAttachment(key: key, filename: filename, relPath: relPath))
            }
            offset = end
        }

        let itemsWithPDFs = items.filter { !(pdfsByItem[$0.key] ?? []).isEmpty }
        guard !itemsWithPDFs.isEmpty else { return [] }

        let pdfItemKeys = itemsWithPDFs.map(\.key)
        var membershipsByItem: [String: [String]] = [:]
        var referencedCollectionKeys: Set<String> = []
        offset = 0
        while offset < pdfItemKeys.count {
            let end = min(offset + sqliteInChunkSize, pdfItemKeys.count)
            let chunk = Array(pdfItemKeys[offset..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let membershipRows = try Row.fetchAll(
                db,
                sql: """
                SELECT item_key, collection_key
                FROM collection_items
                WHERE item_key IN (\(placeholders))
                ORDER BY item_key, collection_key
                """,
                arguments: StatementArguments(chunk)
            )
            for row in membershipRows {
                let itemKey: String = row["item_key"]
                let collectionKey: String = row["collection_key"]
                membershipsByItem[itemKey, default: []].append(collectionKey)
                referencedCollectionKeys.insert(collectionKey)
            }
            offset = end
        }

        let byKey = try fetchCollectionAncestors(db, startingKeys: referencedCollectionKeys)

        var links: [CollectionProjectionLink] = []
        for item in itemsWithPDFs {
            var pdfs = pdfsByItem[item.key] ?? []
            pdfs.sort { lhs, rhs in
                let leftExplicit = item.primaryAttachmentKey != nil && lhs.key == item.primaryAttachmentKey
                let rightExplicit = item.primaryAttachmentKey != nil && rhs.key == item.primaryAttachmentKey
                if leftExplicit != rightExplicit { return leftExplicit }
                let leftPrimary = lhs.filename == "paper.pdf"
                let rightPrimary = rhs.filename == "paper.pdf"
                if leftPrimary != rightPrimary { return leftPrimary }
                return lhs.key < rhs.key
            }
            guard let pdf = pdfs.first else { continue }
            let folderName = (item.folderRelPath as NSString).lastPathComponent
            let linkName = VaultPath.collectionLinkFileName(
                itemFolderName: folderName,
                attachmentFileName: pdf.filename,
                role: .primary
            )
            let memberships = membershipsByItem[item.key] ?? []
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

    static func fetchCollectionAncestors(
        _ db: Database,
        startingKeys: Set<String>
    ) throws -> [String: StoredCollection] {
        var result: [String: StoredCollection] = [:]
        var frontier = startingKeys
        while !frontier.isEmpty {
            let sorted = frontier.sorted()
            var nextFrontier: Set<String> = []
            var offset = 0
            while offset < sorted.count {
                let end = min(offset + sqliteInChunkSize, sorted.count)
                let chunk = Array(sorted[offset..<end])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let rows = try Row.fetchAll(
                    db,
                    sql: "SELECT zotero_key, parent_key, name FROM collections WHERE zotero_key IN (\(placeholders))",
                    arguments: StatementArguments(chunk)
                )
                for row in rows {
                    let key: String = row["zotero_key"]
                    let parentKey: String? = row["parent_key"]
                    let name: String = row["name"]
                    result[key] = StoredCollection(key: key, parentKey: parentKey, name: name)
                    if let parentKey, result[parentKey] == nil {
                        nextFrontier.insert(parentKey)
                    }
                }
                offset = end
            }
            frontier = nextFrontier.subtracting(result.keys)
        }
        return result
    }

    static func itemKeys(inCollectionKeys collectionKeys: Set<String>, db: Database) throws -> Set<String> {
        guard !collectionKeys.isEmpty else { return [] }
        let sorted = collectionKeys.sorted()
        var result: Set<String> = []
        var offset = 0
        while offset < sorted.count {
            let end = min(offset + sqliteInChunkSize, sorted.count)
            let chunk = Array(sorted[offset..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let keys = try String.fetchAll(
                db,
                sql: "SELECT DISTINCT item_key FROM collection_items WHERE collection_key IN (\(placeholders))",
                arguments: StatementArguments(chunk)
            )
            result.formUnion(keys)
            offset = end
        }
        return result
    }

    static func fetchCollections(_ db: Database) throws -> [StoredCollection] {
        try Row.fetchAll(
            db,
            sql: "SELECT zotero_key, parent_key, name FROM collections ORDER BY zotero_key"
        ).map { row in
            StoredCollection(key: row["zotero_key"], parentKey: row["parent_key"], name: row["name"])
        }
    }

    static func collectionsByKey(_ db: Database) throws -> [String: StoredCollection] {
        let collections = try fetchCollections(db)
        return Dictionary(uniqueKeysWithValues: collections.map { ($0.key, $0) })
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
        let primaryKey: String? = (try db.columns(in: "items").contains(where: { $0.name == "primary_attachment_key" }))
            ? try String.fetchOne(db, sql: "SELECT primary_attachment_key FROM items WHERE zotero_key = ?", arguments: [itemKey])
            : nil
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT zotero_key, filename, rel_path, content_type, local_state
            FROM attachments
            WHERE parent_item_key = ?
            ORDER BY CASE WHEN zotero_key = ? THEN 0 WHEN filename = 'paper.pdf' THEN 1 ELSE 2 END, zotero_key
            """,
            arguments: [itemKey, primaryKey ?? ""]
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

    static func buildMetaObject(
        citeKey: String?,
        rawZoteroJSON: String,
        collections: [String],
        tags: [String],
        attachments: [StoredMetaAttachment]
    ) -> [String: Any] {
        let zotero = (try? StableJSON.object(from: rawZoteroJSON)) ?? [:]
        return [
            "attachments": attachments.map { $0.metaDictionary() },
            "cite_key": citeKey ?? "",
            "collections": collections,
            "tags": tags,
            "zotero": zotero,
        ]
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
        let attachments: [StoredMetaAttachment] = attachmentRows.map { attachment in
            StoredMetaAttachment(
                key: attachment["zotero_key"],
                filename: attachment["filename"],
                relPath: attachment["rel_path"],
                sha256: attachment["sha256"],
                sizeBytes: attachment["size_bytes"],
                localState: attachment["local_state"]
            )
        }
        return buildMetaObject(
            citeKey: citeKey,
            rawZoteroJSON: raw,
            collections: collections,
            tags: tags,
            attachments: attachments
        )
    }

    static func collectionPaths(_ db: Database, itemKey: String) throws -> [String] {
        let byKey = try collectionsByKey(db)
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

    static func forEachKeyChunk(
        _ keys: [String],
        body: (_ placeholders: String, _ arguments: StatementArguments) throws -> Void
    ) throws {
        var offset = 0
        while offset < keys.count {
            let end = min(offset + sqliteInChunkSize, keys.count)
            let chunk = Array(keys[offset..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            try body(placeholders, StatementArguments(chunk))
            offset = end
        }
    }

    static func collectionKeysByItemKey(_ db: Database, itemKeys: [String]? = nil) throws -> [String: [String]] {
        var grouped: [String: [String]] = [:]
        func collect(_ rows: [Row]) {
            for row in rows {
                let itemKey: String = row["item_key"]
                let collectionKey: String = row["collection_key"]
                grouped[itemKey, default: []].append(collectionKey)
            }
        }
        if let itemKeys {
            guard !itemKeys.isEmpty else { return [:] }
            try forEachKeyChunk(itemKeys) { placeholders, args in
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT item_key, collection_key
                    FROM collection_items
                    WHERE item_key IN (\(placeholders))
                    ORDER BY item_key, collection_key
                    """,
                    arguments: args
                )
                collect(rows)
            }
        } else {
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT item_key, collection_key FROM collection_items ORDER BY item_key, collection_key"
            )
            collect(rows)
        }
        return grouped
    }

    static func tagNamesByItemKey(_ db: Database, itemKeys: [String]? = nil) throws -> [String: [String]] {
        var grouped: [String: [String]] = [:]
        func collect(_ rows: [Row]) {
            for row in rows {
                let itemKey: String = row["item_key"]
                let tagName: String = row["tag_name"]
                grouped[itemKey, default: []].append(tagName)
            }
        }
        if let itemKeys {
            guard !itemKeys.isEmpty else { return [:] }
            try forEachKeyChunk(itemKeys) { placeholders, args in
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT item_key, tag_name
                    FROM item_tags
                    WHERE item_key IN (\(placeholders))
                    ORDER BY item_key, tag_name
                    """,
                    arguments: args
                )
                collect(rows)
            }
        } else {
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT item_key, tag_name FROM item_tags ORDER BY item_key, tag_name"
            )
            collect(rows)
        }
        return grouped
    }

    static func metaAttachmentsByItemKey(_ db: Database, itemKeys: [String]? = nil) throws -> [String: [StoredMetaAttachment]] {
        var grouped: [String: [StoredMetaAttachment]] = [:]
        func collect(_ rows: [Row]) {
            for row in rows {
                let parentKey: String = row["parent_item_key"]
                let attachment = StoredMetaAttachment(
                    key: row["zotero_key"],
                    filename: row["filename"],
                    relPath: row["rel_path"],
                    sha256: row["sha256"],
                    sizeBytes: row["size_bytes"],
                    localState: row["local_state"]
                )
                grouped[parentKey, default: []].append(attachment)
            }
        }
        if let itemKeys {
            guard !itemKeys.isEmpty else { return [:] }
            try forEachKeyChunk(itemKeys) { placeholders, args in
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT parent_item_key, zotero_key, filename, rel_path, sha256, size_bytes, local_state
                    FROM attachments
                    WHERE parent_item_key IN (\(placeholders))
                    ORDER BY parent_item_key, zotero_key
                    """,
                    arguments: args
                )
                collect(rows)
            }
        } else {
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT parent_item_key, zotero_key, filename, rel_path, sha256, size_bytes, local_state
                FROM attachments
                ORDER BY parent_item_key, zotero_key
                """
            )
            collect(rows)
        }
        return grouped
    }

    static func projectionAnnotationsByItemKey(_ db: Database, itemKeys: [String]? = nil) throws -> [String: [StoredProjectionAnnotation]] {
        var grouped: [String: [StoredProjectionAnnotation]] = [:]
        func collect(_ rows: [Row]) {
            for row in rows {
                let parentKey: String = row["parent_item_key"]
                let annotation = StoredProjectionAnnotation(
                    key: row["zotero_key"],
                    parentItemKey: parentKey,
                    annotationType: row["annotation_type"],
                    color: row["color"],
                    pageIndex: row["page_index"],
                    text: row["text"],
                    comment: row["comment"],
                    positionJSON: row["position_json"],
                    sortIndex: row["sort_index"]
                )
                grouped[parentKey, default: []].append(annotation)
            }
        }
        if let itemKeys {
            guard !itemKeys.isEmpty else { return [:] }
            try forEachKeyChunk(itemKeys) { placeholders, args in
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT parent_item_key, zotero_key, annotation_type, color, page_index, text, comment, position_json, sort_index
                    FROM annotations
                    WHERE parent_item_key IN (\(placeholders))
                    ORDER BY parent_item_key, zotero_key
                    """,
                    arguments: args
                )
                collect(rows)
            }
        } else {
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT parent_item_key, zotero_key, annotation_type, color, page_index, text, comment, position_json, sort_index
                FROM annotations
                ORDER BY parent_item_key, zotero_key
                """
            )
            collect(rows)
        }
        return grouped
    }

    func storedNotes(itemKey: String) throws -> [StoredNote] {
        try database.read { db in
            try Self.storedNotes(db, itemKey: itemKey)
        }
    }

    func allStoredNotesByItemKey() throws -> [String: [StoredNote]] {
        try database.read { db in
            try Self.allStoredNotesByItemKey(db)
        }
    }

    static func allStoredNotesByItemKey(_ db: Database) throws -> [String: [StoredNote]] {
        try storedNotesByItemKey(db, itemKeys: nil)
    }

    static func storedNotesByItemKey(_ db: Database, itemKeys: [String]? = nil) throws -> [String: [StoredNote]] {
        var grouped: [String: [StoredNote]] = [:]
        func collect(_ rows: [Row]) {
            for row in rows {
                let note = storedNote(from: row)
                grouped[note.parentItemKey, default: []].append(note)
            }
        }
        if let itemKeys {
            guard !itemKeys.isEmpty else { return [:] }
            try forEachKeyChunk(itemKeys) { placeholders, args in
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT zotero_key, parent_item_key, title, markdown, html_raw, version, sync_state,
                           last_synced_json, updated_at
                    FROM notes
                    WHERE parent_item_key IN (\(placeholders))
                    """,
                    arguments: args
                )
                collect(rows)
            }
        } else {
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT zotero_key, parent_item_key, title, markdown, html_raw, version, sync_state,
                       last_synced_json, updated_at
                FROM notes
                """
            )
            collect(rows)
        }
        for key in grouped.keys {
            grouped[key]?.sort {
                if $0.sortTime != $1.sortTime { return $0.sortTime < $1.sortTime }
                return $0.key < $1.key
            }
        }
        return grouped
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
        let notes = rows.map(storedNote(from:))
        return notes.sorted {
            if $0.sortTime != $1.sortTime { return $0.sortTime < $1.sortTime }
            return $0.key < $1.key
        }
    }

    private static func storedNote(from row: Row) -> StoredNote {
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

private final class LibraryStoreCache: @unchecked Sendable {
    static let shared = LibraryStoreCache()

    private struct Entry {
        let fileNumber: UInt64?
        let store: LibraryStore
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func store(for vaultRoot: URL) throws -> LibraryStore {
        let normalizedPath = LibraryStorePath.normalized(vaultRoot)
        let normalizedURL = URL(fileURLWithPath: normalizedPath, isDirectory: true)
        let databaseURL = normalizedURL
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")

        return try lock.withLock {
            let currentFileNumber = Self.systemFileNumber(at: databaseURL)
            if let currentFileNumber,
               let existing = entries[normalizedPath],
               existing.fileNumber == currentFileNumber {
                return existing.store
            }

            entries.removeValue(forKey: normalizedPath)
            let opened = try LibraryStore(vaultRoot: normalizedURL)
            let openedFileNumber = Self.systemFileNumber(at: databaseURL)
            entries[normalizedPath] = Entry(fileNumber: openedFileNumber, store: opened)
            return opened
        }
    }

    func evict(vaultRoot: URL) {
        let normalizedPath = LibraryStorePath.normalized(vaultRoot)
        lock.withLock {
            _ = entries.removeValue(forKey: normalizedPath)
        }
    }

    func evictAll() {
        lock.withLock {
            entries.removeAll()
        }
    }

    private static func systemFileNumber(at url: URL) -> UInt64? {
        guard let value = try? FileManager.default.attributesOfItem(atPath: url.storagePath)[.systemFileNumber] else {
            return nil
        }
        if let number = value as? NSNumber {
            return number.uint64Value
        }
        return value as? UInt64
    }
}
