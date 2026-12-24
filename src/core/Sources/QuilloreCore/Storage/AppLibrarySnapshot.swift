import Foundation
import GRDB

private final class ReadOnlyDatabaseQueueCache: @unchecked Sendable {
    static let shared = ReadOnlyDatabaseQueueCache()

    private struct Entry {
        let fileNumber: NSNumber?
        let queue: DatabaseQueue
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func queue(for databaseURL: URL) throws -> DatabaseQueue {
        let path = databaseURL.storagePath
        guard FileManager.default.fileExists(atPath: path) else {
            invalidate(path: path)
            throw LibraryError.databaseNotFound(path)
        }
        let fileNumber = (try? FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber]) as? NSNumber

        lock.lock()
        if let existing = entries[path], existing.fileNumber == fileNumber {
            lock.unlock()
            return existing.queue
        }
        lock.unlock()

        var configuration = Configuration()
        configuration.readonly = true
        configuration.foreignKeysEnabled = true
        configuration.busyMode = .timeout(5)
        configuration.prepareDatabase { database in
            try database.execute(sql: "PRAGMA query_only = ON")
            try database.execute(sql: "PRAGMA busy_timeout = 5000")
        }
        let created = try DatabaseQueue(path: path, configuration: configuration)

        lock.lock()
        entries[path] = Entry(fileNumber: fileNumber, queue: created)
        lock.unlock()
        return created
    }

    func invalidate(path: String) {
        lock.lock()
        entries.removeValue(forKey: path)
        lock.unlock()
    }
}

extension LibraryStore {
    /// Every collection and top-level item, with note previews instead of full markdown bodies.
    public func appSnapshot() throws -> AppLibrarySnapshot {
        try database.read { db in
            try Self.makeAppSnapshot(db, vaultRoot: Self.normalizedRoot(vaultRoot))
        }
    }

    /// Loads one full note body on demand for `notes.get`.
    public func note(key: String) throws -> AppNoteDetail? {
        try database.read { db in
            try Self.fetchNoteDetail(db, key: key)
        }
    }

    /// Loads one full note body read-only using the cached read-only `DatabaseQueue`.
    public static func note(vaultRoot: URL, key: String) throws -> AppNoteDetail? {
        let root = URL(fileURLWithPath: normalizedRoot(vaultRoot), isDirectory: true)
        let databaseURL = root
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        let queue = try ReadOnlyDatabaseQueueCache.shared.queue(for: databaseURL)
        return try queue.read { db in
            try fetchNoteDetail(db, key: key)
        }
    }

    /// Loads one top-level item in O(1) for mutation delta responses.
    public func appItem(key: String) throws -> AppLibraryItem? {
        try appItems(keys: [key]).first
    }

    /// Loads a specific set of top-level items in O(K) for mutation delta responses.
    public func appItems(keys: [String]) throws -> [AppLibraryItem] {
        let uniqueKeys = Array(Set(keys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }))
        guard !uniqueKeys.isEmpty else { return [] }
        return try database.read { db in
            try Self.makeAppItems(db, keys: uniqueKeys)
        }
    }

    /// Loads a single collection for delta responses.
    public func appCollection(key: String) throws -> AppCollection? {
        try database.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT zotero_key, parent_key, name FROM collections WHERE zotero_key = ?",
                arguments: [key]
            ) else { return nil }
            return AppCollection(key: row["zotero_key"], name: row["name"], parentKey: row["parent_key"])
        }
    }

    /// Returns `rootKey` and all descendant collection keys in the collection tree.
    public func descendantCollectionKeys(rootKey: String) throws -> [String] {
        try database.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT zotero_key, parent_key FROM collections")
            var byParent: [String: [String]] = [:]
            for row in rows {
                if let parent: String = row["parent_key"] {
                    let key: String = row["zotero_key"]
                    byParent[parent, default: []].append(key)
                }
            }
            var visited: Set<String> = [rootKey]
            var result: [String] = [rootKey]
            var stack: [String] = [rootKey]
            while let current = stack.popLast() {
                for child in byParent[current] ?? [] {
                    if visited.insert(child).inserted {
                        result.append(child)
                        stack.append(child)
                    }
                }
            }
            return result
        }
    }

    /// One attachment row for `quillore://pdf/<key>`. Read-only; missing database or row yields nil.
    public static func pdfAttachment(vaultRoot: URL, key: String) throws -> PDFAttachmentLocation? {
        guard ZoteroKey.isValid(key) else { return nil }
        let root = URL(fileURLWithPath: normalizedRoot(vaultRoot), isDirectory: true)
        let databaseURL = root
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        guard FileManager.default.fileExists(atPath: databaseURL.storagePath) else { return nil }
        let queue = try ReadOnlyDatabaseQueueCache.shared.queue(for: databaseURL)
        return try queue.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT rel_path, local_state FROM attachments WHERE zotero_key = ?",
                arguments: [key]
            ) else { return nil }
            let path: String = row["rel_path"]
            let state: String = row["local_state"]
            return PDFAttachmentLocation(relativePath: path, localState: state)
        }
    }

    /// Returns the parent `items.zotero_key` for an attachment. Read-only.
    public static func parentItemKey(vaultRoot: URL, attachmentKey: String) -> String? {
        guard ZoteroKey.isValid(attachmentKey) else { return nil }
        let root = URL(fileURLWithPath: normalizedRoot(vaultRoot), isDirectory: true)
        let databaseURL = root
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        guard FileManager.default.fileExists(atPath: databaseURL.storagePath) else { return nil }
        guard let queue = try? ReadOnlyDatabaseQueueCache.shared.queue(for: databaseURL) else {
            return nil
        }
        return try? queue.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT parent_item_key FROM attachments WHERE zotero_key = ?",
                arguments: [attachmentKey]
            )
        }
    }

    /// Opens `.quillore/library.sqlite` read-only, reusing a cached `DatabaseQueue` across calls.
    public static func appSnapshot(vaultRoot: URL) throws -> AppLibrarySnapshot {
        let root = URL(fileURLWithPath: normalizedRoot(vaultRoot), isDirectory: true)
        let databaseURL = root
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        let queue = try ReadOnlyDatabaseQueueCache.shared.queue(for: databaseURL)
        return try queue.read { db in
            try makeAppSnapshot(db, vaultRoot: normalizedRoot(root))
        }
    }

    static func makeAppSnapshot(_ db: Database, vaultRoot: String) throws -> AppLibrarySnapshot {
        let attachmentColumns = Set(try db.columns(in: "attachments").map(\.name))
        let itemColumns = Set(try db.columns(in: "items").map(\.name))
        let readSQL = attachmentColumns.contains("last_accessed_at")
            ? "(SELECT MAX(ax.last_accessed_at) FROM attachments ax WHERE ax.parent_item_key = i.zotero_key)"
            : "NULL"
        let titleSQL = attachmentColumns.contains("title") ? "a.title" : "NULL"
        let urlSQL = attachmentColumns.contains("url") ? "a.url" : "NULL"
        let lastReadPageSQL = attachmentColumns.contains("last_read_page") ? "a.last_read_page" : "NULL"
        let lastReadScaleSQL = attachmentColumns.contains("last_read_scale") ? "a.last_read_scale" : "NULL"
        let lastReadZoomSQL = attachmentColumns.contains("last_read_zoom_mode") ? "a.last_read_zoom_mode" : "NULL"
        let lastReadDestYSQL = attachmentColumns.contains("last_read_dest_y") ? "a.last_read_dest_y" : "NULL"
        let autoCropSQL = attachmentColumns.contains("auto_crop") ? "a.auto_crop" : "NULL"

        let starredSQL = itemColumns.contains("starred") ? "i.starred" : "0"
        let readStatusSQL = itemColumns.contains("read_status") ? "i.read_status" : "NULL"
        let trashedAtSQL = itemColumns.contains("trashed_at") ? "i.trashed_at" : "NULL"
        let coverAnnSQL = itemColumns.contains("cover_annotation_key") ? "i.cover_annotation_key" : "NULL"
        let primaryAttSQL = itemColumns.contains("primary_attachment_key") ? "i.primary_attachment_key" : "NULL"

        let collections = try Row.fetchAll(
            db,
            sql: "SELECT zotero_key, parent_key, name FROM collections ORDER BY name, zotero_key"
        ).map { row in
            AppCollection(key: row["zotero_key"], name: row["name"], parentKey: row["parent_key"])
        }
        let knownCollections = Set(collections.map(\.key))

        var collectionKeys: [String: [String]] = [:]
        for row in try Row.fetchAll(
            db,
            sql: "SELECT item_key, collection_key FROM collection_items ORDER BY item_key, collection_key"
        ) {
            let item: String = row["item_key"]
            let collection: String = row["collection_key"]
            guard knownCollections.contains(collection) else { continue }
            collectionKeys[item, default: []].append(collection)
        }

        var tags: [String: [String]] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT item_key, tag_name FROM item_tags ORDER BY item_key, tag_name") {
            let item: String = row["item_key"]
            let tag: String = row["tag_name"]
            tags[item, default: []].append(tag)
        }

        var annotationCounts: [String: Int] = [:]
        for row in try Row.fetchAll(
            db,
            sql: "SELECT attachment_key, COUNT(*) AS cnt FROM annotations GROUP BY attachment_key"
        ) {
            let attachmentKey: String = row["attachment_key"]
            let count: Int64 = row["cnt"]
            annotationCounts[attachmentKey] = Int(count)
        }

        var attachments: [String: [AppAttachment]] = [:]
        let attachmentSQL = """
        SELECT a.parent_item_key, a.zotero_key, a.filename, a.content_type, a.local_state,
               a.size_bytes, a.page_count, a.zotero_link_mode, a.remote_backend,
               \(titleSQL) AS title, \(urlSQL) AS url,
               \(lastReadPageSQL) AS last_read_page, \(lastReadScaleSQL) AS last_read_scale,
               \(lastReadZoomSQL) AS last_read_zoom_mode, \(lastReadDestYSQL) AS last_read_dest_y,
               \(autoCropSQL) AS auto_crop
        FROM attachments a
        ORDER BY a.parent_item_key, a.zotero_key
        """
        for row in try Row.fetchAll(db, sql: attachmentSQL) {
            let parent: String = row["parent_item_key"]
            let attKey: String = row["zotero_key"]
            let filename: String = row["filename"]
            let storedTitle: String? = row["title"]
            let size: Int64? = row["size_bytes"]
            let pages: Int? = row["page_count"]
            let remote: String? = row["remote_backend"]
            let url: String? = row["url"]
            let lastReadPage: Int? = row["last_read_page"]
            let lastReadScale: Double? = row["last_read_scale"]
            let lastReadZoomMode: String? = row["last_read_zoom_mode"]
            let lastReadDestY: Double? = row["last_read_dest_y"]
            let autoCropInt: Int? = row["auto_crop"]
            let annotations = annotationCounts[attKey] ?? 0
            let trimmedName = filename.trimmingCharacters(in: .whitespacesAndNewlines)
            let linkMode: String = row["zotero_link_mode"]
            attachments[parent, default: []].append(AppAttachment(
                key: attKey,
                title: displayTitle(storedTitle, filename: trimmedName),
                filename: trimmedName.isEmpty ? nil : trimmedName,
                contentType: row["content_type"],
                linkMode: linkMode,
                localState: row["local_state"],
                remoteBackend: nonEmpty(remote),
                url: linkMode == "imported_url" || linkMode == "linked_url" ? nonEmpty(url) : nil,
                sizeBytes: size,
                pageCount: pages,
                annotationCount: annotations,
                lastReadPage: lastReadPage,
                lastReadScale: lastReadScale,
                lastReadZoomMode: nonEmpty(lastReadZoomMode),
                lastReadDestY: lastReadDestY,
                autoCrop: autoCropInt.map { $0 != 0 }
            ))
        }

        var notes: [String: [AppNote]] = [:]
        for row in try Row.fetchAll(
            db,
            sql: """
            SELECT parent_item_key, zotero_key, title, COALESCE(substr(markdown, 1, 1024), '') AS markdown_prefix, updated_at
            FROM notes
            ORDER BY parent_item_key, updated_at, zotero_key
            """
        ) {
            let parent: String = row["parent_item_key"]
            let updated: Int64 = row["updated_at"]
            let storedTitle: String? = row["title"]
            let markdownPrefix: String = row["markdown_prefix"]
            notes[parent, default: []].append(AppNote(
                key: row["zotero_key"],
                title: nonEmpty(storedTitle) ?? "笔记",
                markdown: nil,
                preview: notePreviewSnippet(markdownPrefix),
                updatedAt: isoDate(updated)
            ))
        }

        let itemSQL = """
        SELECT i.zotero_key, i.item_type, i.title, i.creators_json, i.year, i.date_raw, i.venue,
               i.doi, i.arxiv_id, i.url, i.abstract, i.raw_zotero_json, i.created_at, i.updated_at,
               \(starredSQL) AS starred, \(readStatusSQL) AS read_status,
               \(trashedAtSQL) AS trashed_at, \(coverAnnSQL) AS cover_annotation_key,
               \(primaryAttSQL) AS primary_attachment_key,
               \(readSQL) AS last_read_at
        FROM items i
        ORDER BY CASE WHEN i.year IS NULL THEN 1 ELSE 0 END, i.year DESC, i.title ASC, i.zotero_key ASC
        """
        let recentAfter = Int64(Date().timeIntervalSince1970) - 30 * 24 * 60 * 60
        let items = try Row.fetchAll(db, sql: itemSQL).map { row -> AppLibraryItem in
            let key: String = row["zotero_key"]
            let rawTitle: String = row["title"]
            let year: Int? = row["year"]
            let dateRaw: String? = row["date_raw"]
            let venue: String? = row["venue"]
            let doi: String? = row["doi"]
            let arxiv: String? = row["arxiv_id"]
            let itemURL: String? = row["url"]
            let abstract: String? = row["abstract"]
            let rawJSON: String = row["raw_zotero_json"]
            let created: Int64? = row["created_at"]
            let updated: Int64? = row["updated_at"]
            let creators: String = row["creators_json"]
            let opened: Int64? = row["last_read_at"]
            let starredValue: Int = (row["starred"] as Int?) ?? 0
            let explicitReadStatus = nonEmpty(row["read_status"] as String?)
            let trashedAtSec: Int64? = row["trashed_at"]
            let coverAnnotationKey = nonEmpty(row["cover_annotation_key"] as String?)
            let primaryAttachmentKey = nonEmpty(row["primary_attachment_key"] as String?)
            let itemAttachments = attachments[key] ?? []
            let itemNotes = notes[key] ?? []
            let effectiveStatus = inferEffectiveReadStatus(
                explicit: explicitReadStatus,
                attachments: itemAttachments
            )
            let rawFields = rawZoteroFields(rawJSON)
            let resolvedVenue = HTMLEntities.nonEmptyDecoded(venue) ?? ZoteroVenue.extract(from: rawFields) ?? ""
            return AppLibraryItem(
                key: key,
                title: HTMLEntities.decode(rawTitle),
                authors: LibraryCreator.parse(creators).map(\.displayName).filter { !$0.isEmpty },
                year: year ?? 0,
                venue: resolvedVenue,
                kind: row["item_type"],
                doi: nonEmpty(doi),
                arxiv: nonEmpty(arxiv),
                abstract: abstract.map(HTMLEntities.decode) ?? "",
                tags: tags[key] ?? [],
                collectionKeys: collectionKeys[key] ?? [],
                attachments: itemAttachments,
                notes: itemNotes,
                recent: opened.map { $0 >= recentAfter } ?? false,
                lastOpenedAt: opened.map { $0 * 1000 },
                url: nonEmpty(itemURL) ?? nonEmpty(rawFields["url"] as? String),
                dateRaw: HTMLEntities.nonEmptyDecoded(dateRaw) ?? rawField(rawFields, "date"),
                publisher: rawField(rawFields, "publisher"),
                pages: rawField(rawFields, "pages"),
                volume: rawField(rawFields, "volume"),
                issue: rawField(rawFields, "issue"),
                proceedingsTitle: rawField(rawFields, "proceedingsTitle"),
                conferenceName: rawField(rawFields, "conferenceName"),
                place: rawField(rawFields, "place"),
                createdAt: created.flatMap { $0 > 0 ? $0 * 1000 : nil },
                updatedAt: updated.flatMap { $0 > 0 ? $0 * 1000 : nil },
                starred: starredValue != 0,
                readStatus: explicitReadStatus,
                effectiveReadStatus: effectiveStatus,
                trashedAt: trashedAtSec.flatMap { $0 > 0 ? $0 * 1000 : nil },
                coverAnnotationKey: coverAnnotationKey,
                primaryAttachmentKey: primaryAttachmentKey
            )
        }

        return AppLibrarySnapshot(vaultRoot: vaultRoot, collections: collections, items: items)
    }

    static func makeAppItems(_ db: Database, keys: [String]) throws -> [AppLibraryItem] {
        guard !keys.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ", ")
        let keyArgs = StatementArguments(keys)

        let attachmentColumns = Set(try db.columns(in: "attachments").map(\.name))
        let itemColumns = Set(try db.columns(in: "items").map(\.name))
        let readSQL = attachmentColumns.contains("last_accessed_at")
            ? "(SELECT MAX(ax.last_accessed_at) FROM attachments ax WHERE ax.parent_item_key = i.zotero_key)"
            : "NULL"
        let titleSQL = attachmentColumns.contains("title") ? "a.title" : "NULL"
        let urlSQL = attachmentColumns.contains("url") ? "a.url" : "NULL"
        let lastReadPageSQL = attachmentColumns.contains("last_read_page") ? "a.last_read_page" : "NULL"
        let lastReadScaleSQL = attachmentColumns.contains("last_read_scale") ? "a.last_read_scale" : "NULL"
        let lastReadZoomSQL = attachmentColumns.contains("last_read_zoom_mode") ? "a.last_read_zoom_mode" : "NULL"
        let lastReadDestYSQL = attachmentColumns.contains("last_read_dest_y") ? "a.last_read_dest_y" : "NULL"
        let autoCropSQL = attachmentColumns.contains("auto_crop") ? "a.auto_crop" : "NULL"

        let starredSQL = itemColumns.contains("starred") ? "i.starred" : "0"
        let readStatusSQL = itemColumns.contains("read_status") ? "i.read_status" : "NULL"
        let trashedAtSQL = itemColumns.contains("trashed_at") ? "i.trashed_at" : "NULL"
        let coverAnnSQL = itemColumns.contains("cover_annotation_key") ? "i.cover_annotation_key" : "NULL"
        let primaryAttSQL = itemColumns.contains("primary_attachment_key") ? "i.primary_attachment_key" : "NULL"

        var collectionKeys: [String: [String]] = [:]
        for row in try Row.fetchAll(
            db,
            sql: """
            SELECT ci.item_key, ci.collection_key
            FROM collection_items ci
            INNER JOIN collections c ON c.zotero_key = ci.collection_key
            WHERE ci.item_key IN (\(placeholders))
            ORDER BY ci.item_key, ci.collection_key
            """,
            arguments: keyArgs
        ) {
            let item: String = row["item_key"]
            let collection: String = row["collection_key"]
            collectionKeys[item, default: []].append(collection)
        }

        var tags: [String: [String]] = [:]
        for row in try Row.fetchAll(
            db,
            sql: "SELECT item_key, tag_name FROM item_tags WHERE item_key IN (\(placeholders)) ORDER BY item_key, tag_name",
            arguments: keyArgs
        ) {
            let item: String = row["item_key"]
            let tag: String = row["tag_name"]
            tags[item, default: []].append(tag)
        }

        var annotationCounts: [String: Int] = [:]
        for row in try Row.fetchAll(
            db,
            sql: """
            SELECT an.attachment_key, COUNT(*) AS cnt
            FROM annotations an
            INNER JOIN attachments a ON a.zotero_key = an.attachment_key
            WHERE a.parent_item_key IN (\(placeholders))
            GROUP BY an.attachment_key
            """,
            arguments: keyArgs
        ) {
            let attachmentKey: String = row["attachment_key"]
            let count: Int64 = row["cnt"]
            annotationCounts[attachmentKey] = Int(count)
        }

        var attachments: [String: [AppAttachment]] = [:]
        let attachmentSQL = """
        SELECT a.parent_item_key, a.zotero_key, a.filename, a.content_type, a.local_state,
               a.size_bytes, a.page_count, a.zotero_link_mode, a.remote_backend,
               \(titleSQL) AS title, \(urlSQL) AS url,
               \(lastReadPageSQL) AS last_read_page, \(lastReadScaleSQL) AS last_read_scale,
               \(lastReadZoomSQL) AS last_read_zoom_mode, \(lastReadDestYSQL) AS last_read_dest_y,
               \(autoCropSQL) AS auto_crop
        FROM attachments a
        WHERE a.parent_item_key IN (\(placeholders))
        ORDER BY a.parent_item_key, a.zotero_key
        """
        for row in try Row.fetchAll(db, sql: attachmentSQL, arguments: keyArgs) {
            let parent: String = row["parent_item_key"]
            let attKey: String = row["zotero_key"]
            let filename: String = row["filename"]
            let storedTitle: String? = row["title"]
            let size: Int64? = row["size_bytes"]
            let pages: Int? = row["page_count"]
            let remote: String? = row["remote_backend"]
            let url: String? = row["url"]
            let lastReadPage: Int? = row["last_read_page"]
            let lastReadScale: Double? = row["last_read_scale"]
            let lastReadZoomMode: String? = row["last_read_zoom_mode"]
            let lastReadDestY: Double? = row["last_read_dest_y"]
            let autoCropInt: Int? = row["auto_crop"]
            let trimmedName = filename.trimmingCharacters(in: .whitespacesAndNewlines)
            let linkMode: String = row["zotero_link_mode"]
            attachments[parent, default: []].append(AppAttachment(
                key: attKey,
                title: displayTitle(storedTitle, filename: trimmedName),
                filename: trimmedName.isEmpty ? nil : trimmedName,
                contentType: row["content_type"],
                linkMode: linkMode,
                localState: row["local_state"],
                remoteBackend: nonEmpty(remote),
                url: linkMode == "imported_url" || linkMode == "linked_url" ? nonEmpty(url) : nil,
                sizeBytes: size,
                pageCount: pages,
                annotationCount: annotationCounts[attKey] ?? 0,
                lastReadPage: lastReadPage,
                lastReadScale: lastReadScale,
                lastReadZoomMode: nonEmpty(lastReadZoomMode),
                lastReadDestY: lastReadDestY,
                autoCrop: autoCropInt.map { $0 != 0 }
            ))
        }

        var notes: [String: [AppNote]] = [:]
        for row in try Row.fetchAll(
            db,
            sql: """
            SELECT parent_item_key, zotero_key, title, COALESCE(substr(markdown, 1, 1024), '') AS markdown_prefix, updated_at
            FROM notes
            WHERE parent_item_key IN (\(placeholders))
            ORDER BY parent_item_key, updated_at, zotero_key
            """,
            arguments: keyArgs
        ) {
            let parent: String = row["parent_item_key"]
            let updated: Int64 = row["updated_at"]
            let storedTitle: String? = row["title"]
            let markdownPrefix: String = row["markdown_prefix"]
            notes[parent, default: []].append(AppNote(
                key: row["zotero_key"],
                title: nonEmpty(storedTitle) ?? "笔记",
                markdown: nil,
                preview: notePreviewSnippet(markdownPrefix),
                updatedAt: isoDate(updated)
            ))
        }

        let itemSQL = """
        SELECT i.zotero_key, i.item_type, i.title, i.creators_json, i.year, i.date_raw, i.venue,
               i.doi, i.arxiv_id, i.url, i.abstract, i.raw_zotero_json, i.created_at, i.updated_at,
               \(starredSQL) AS starred, \(readStatusSQL) AS read_status,
               \(trashedAtSQL) AS trashed_at, \(coverAnnSQL) AS cover_annotation_key,
               \(primaryAttSQL) AS primary_attachment_key,
               \(readSQL) AS last_read_at
        FROM items i
        WHERE i.zotero_key IN (\(placeholders))
        ORDER BY CASE WHEN i.year IS NULL THEN 1 ELSE 0 END, i.year DESC, i.title ASC, i.zotero_key ASC
        """
        let recentAfter = Int64(Date().timeIntervalSince1970) - 30 * 24 * 60 * 60
        return try Row.fetchAll(db, sql: itemSQL, arguments: keyArgs).map { row -> AppLibraryItem in
            let key: String = row["zotero_key"]
            let rawTitle: String = row["title"]
            let year: Int? = row["year"]
            let dateRaw: String? = row["date_raw"]
            let venue: String? = row["venue"]
            let doi: String? = row["doi"]
            let arxiv: String? = row["arxiv_id"]
            let itemURL: String? = row["url"]
            let abstract: String? = row["abstract"]
            let rawJSON: String = row["raw_zotero_json"]
            let created: Int64? = row["created_at"]
            let updated: Int64? = row["updated_at"]
            let creators: String = row["creators_json"]
            let opened: Int64? = row["last_read_at"]
            let starredValue: Int = (row["starred"] as Int?) ?? 0
            let explicitReadStatus = nonEmpty(row["read_status"] as String?)
            let trashedAtSec: Int64? = row["trashed_at"]
            let coverAnnotationKey = nonEmpty(row["cover_annotation_key"] as String?)
            let primaryAttachmentKey = nonEmpty(row["primary_attachment_key"] as String?)
            let itemAttachments = attachments[key] ?? []
            let itemNotes = notes[key] ?? []
            let effectiveStatus = inferEffectiveReadStatus(
                explicit: explicitReadStatus,
                attachments: itemAttachments
            )
            let rawFields = rawZoteroFields(rawJSON)
            let resolvedVenue = HTMLEntities.nonEmptyDecoded(venue) ?? ZoteroVenue.extract(from: rawFields) ?? ""
            return AppLibraryItem(
                key: key,
                title: HTMLEntities.decode(rawTitle),
                authors: LibraryCreator.parse(creators).map(\.displayName).filter { !$0.isEmpty },
                year: year ?? 0,
                venue: resolvedVenue,
                kind: row["item_type"],
                doi: nonEmpty(doi),
                arxiv: nonEmpty(arxiv),
                abstract: abstract.map(HTMLEntities.decode) ?? "",
                tags: tags[key] ?? [],
                collectionKeys: collectionKeys[key] ?? [],
                attachments: itemAttachments,
                notes: itemNotes,
                recent: opened.map { $0 >= recentAfter } ?? false,
                lastOpenedAt: opened.map { $0 * 1000 },
                url: nonEmpty(itemURL) ?? nonEmpty(rawFields["url"] as? String),
                dateRaw: HTMLEntities.nonEmptyDecoded(dateRaw) ?? rawField(rawFields, "date"),
                publisher: rawField(rawFields, "publisher"),
                pages: rawField(rawFields, "pages"),
                volume: rawField(rawFields, "volume"),
                issue: rawField(rawFields, "issue"),
                proceedingsTitle: rawField(rawFields, "proceedingsTitle"),
                conferenceName: rawField(rawFields, "conferenceName"),
                place: rawField(rawFields, "place"),
                createdAt: created.flatMap { $0 > 0 ? $0 * 1000 : nil },
                updatedAt: updated.flatMap { $0 > 0 ? $0 * 1000 : nil },
                starred: starredValue != 0,
                readStatus: explicitReadStatus,
                effectiveReadStatus: effectiveStatus,
                trashedAt: trashedAtSec.flatMap { $0 > 0 ? $0 * 1000 : nil },
                coverAnnotationKey: coverAnnotationKey,
                primaryAttachmentKey: primaryAttachmentKey
            )
        }
    }

    private static func fetchNoteDetail(_ db: Database, key: String) throws -> AppNoteDetail? {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT parent_item_key, zotero_key, title, markdown, updated_at FROM notes WHERE zotero_key = ?",
            arguments: [trimmed]
        ) else { return nil }
        let parent: String = row["parent_item_key"]
        let updated: Int64 = row["updated_at"]
        let storedTitle: String? = row["title"]
        let markdown: String = row["markdown"]
        return AppNoteDetail(
            key: row["zotero_key"],
            itemKey: parent,
            title: nonEmpty(storedTitle) ?? "笔记",
            markdown: markdown,
            preview: notePreviewSnippet(markdown),
            updatedAt: isoDate(updated)
        )
    }

    /// Computes a short plain-text preview snippet from markdown for snapshot metadata.
    public static func notePreviewSnippet(_ markdown: String, maxLength: Int = 200) -> String {
        var text = markdown
        if text.hasPrefix("---\n") || text.hasPrefix("---\r\n") {
            let lines = text.components(separatedBy: .newlines)
            if lines.count > 1, let closingIdx = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
                text = lines[(closingIdx + 1)...].joined(separator: "\n")
            }
        }
        var plainParts: [String] = []
        plainParts.reserveCapacity(16)
        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("<!--") {
                continue
            }
            var cleaned = trimmed
            // Replace markdown images ![alt](url) with space and links [label](url) with label
            cleaned = cleaned.replacingOccurrences(of: #"!\[[^\]]*\]\([^)]+\)"#, with: " ", options: .regularExpression)
            cleaned = cleaned.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
            cleaned = cleaned.replacingOccurrences(of: #"[`*_>#|]"#, with: "", options: .regularExpression)
            let collapsed = cleaned.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            if !collapsed.isEmpty {
                plainParts.append(collapsed)
                if plainParts.reduce(0, { $0 + $1.count + 1 }) > maxLength + 32 {
                    break
                }
            }
        }
        let joined = plainParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard joined.count > maxLength else { return joined }
        let endIdx = joined.index(joined.startIndex, offsetBy: max(1, maxLength - 1))
        return String(joined[..<endIdx]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private static func inferEffectiveReadStatus(
        explicit: String?,
        attachments: [AppAttachment]
    ) -> String {
        if let explicit, explicit == "inbox" || explicit == "reading" || explicit == "read" {
            return explicit
        }
        let hasReadProgress = attachments.contains { ($0.lastReadPage ?? 0) >= 2 }
        let hasAnnotations = attachments.contains { $0.annotationCount > 0 }
        return (hasReadProgress || hasAnnotations) ? "reading" : "inbox"
    }

    private static func rawZoteroFields(_ rawJSON: String) -> [String: Any] {
        guard let data = rawJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return (object["data"] as? [String: Any]) ?? object
    }

    private static func rawField(_ fields: [String: Any], _ key: String) -> String? {
        guard let text = fields[key] as? String else { return nil }
        return HTMLEntities.nonEmptyDecoded(text)
    }

    private static func normalizedRoot(_ url: URL) -> String {
        var path = url.standardizedFileURL.storagePath
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Prefer the stored attachment title. Fall back to the filename so the list is never blank.
    private static func displayTitle(_ title: String?, filename: String) -> String {
        if let title = nonEmpty(title) { return title }
        if !filename.isEmpty { return filename }
        return ""
    }

    private static func isoDate(_ unix: Int64) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(unix)))
    }
}

/// Updates `attachments.last_accessed_at` (unix seconds) after a PDF is opened.
/// A write within `minimumInterval` of the stored time is skipped. The database is not created.
public enum AttachmentAccessRecorder {
    public static func record(
        vaultRoot: URL,
        attachmentKey: String,
        now: Date = Date(),
        minimumInterval: TimeInterval = 60
    ) throws {
        guard ZoteroKey.isValid(attachmentKey) else { return }
        if VaultGuard.isProductionVault(url: vaultRoot) { return }
        let root = URL(fileURLWithPath: LibraryStorePath.normalized(vaultRoot), isDirectory: true)
        let databaseURL = root
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        guard FileManager.default.fileExists(atPath: databaseURL.storagePath) else { return }
        let seconds = Int64(now.timeIntervalSince1970)
        let store = try DatabaseStore(path: databaseURL)
        try store.write { db in
            let previous: Int64? = try Int64.fetchOne(
                db,
                sql: "SELECT last_accessed_at FROM attachments WHERE zotero_key = ?",
                arguments: [attachmentKey]
            )
            if let previous, TimeInterval(seconds - previous) >= 0, TimeInterval(seconds - previous) < minimumInterval {
                return
            }
            try db.execute(
                sql: "UPDATE attachments SET last_accessed_at = ? WHERE zotero_key = ?",
                arguments: [seconds, attachmentKey]
            )
        }
    }
}

public struct StoredReadingProgress: Sendable, Equatable {
    public var page: Int?
    public var scale: Double?
    public var zoomMode: String?
    public var destY: Double?
    public var autoCrop: Bool?

    public init(page: Int?, scale: Double?, zoomMode: String?, destY: Double?, autoCrop: Bool?) {
        self.page = page
        self.scale = scale
        self.zoomMode = zoomMode
        self.destY = destY
        self.autoCrop = autoCrop
    }
}

/// Records reading progress (page, scale, zoom mode, vertical dest Y, auto-crop) locally on every turn
/// and debounces sync dirtying (`markDirty == true`) until dwell >= 10s, close, or page delta >= 3.
public enum ReadingProgressRecorder {
    public static func load(vaultRoot: URL, attachmentKey: String) throws -> StoredReadingProgress? {
        guard ZoteroKey.isValid(attachmentKey) else { return nil }
        let root = URL(fileURLWithPath: LibraryStorePath.normalized(vaultRoot), isDirectory: true)
        let databaseURL = root
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        guard FileManager.default.fileExists(atPath: databaseURL.storagePath) else { return nil }
        let store = try DatabaseStore(path: databaseURL)
        return try store.read { db in
            let cols = Set(try db.columns(in: "attachments").map(\.name))
            guard cols.contains("last_read_page") else { return nil }
            let scaleCol = cols.contains("last_read_scale") ? "last_read_scale" : "NULL"
            let zoomCol = cols.contains("last_read_zoom_mode") ? "last_read_zoom_mode" : "NULL"
            let destCol = cols.contains("last_read_dest_y") ? "last_read_dest_y" : "NULL"
            let cropCol = cols.contains("auto_crop") ? "auto_crop" : "NULL"
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT last_read_page, \(scaleCol) AS last_read_scale, \(zoomCol) AS last_read_zoom_mode, \(destCol) AS last_read_dest_y, \(cropCol) AS auto_crop FROM attachments WHERE zotero_key = ?",
                arguments: [attachmentKey]
            ) else {
                return nil
            }
            let cropInt: Int? = row["auto_crop"]
            return StoredReadingProgress(
                page: row["last_read_page"],
                scale: row["last_read_scale"],
                zoomMode: row["last_read_zoom_mode"],
                destY: row["last_read_dest_y"],
                autoCrop: cropInt.map { $0 != 0 }
            )
        }
    }

    public static func record(
        vaultRoot: URL,
        attachmentKey: String,
        page: Int? = nil,
        scale: Double? = nil,
        zoomMode: String? = nil,
        destY: Double? = nil,
        autoCrop: Bool? = nil,
        markDirty: Bool,
        now: Date = Date()
    ) throws {
        guard ZoteroKey.isValid(attachmentKey) else { return }
        if VaultGuard.isProductionVault(url: vaultRoot) { return }
        let root = URL(fileURLWithPath: LibraryStorePath.normalized(vaultRoot), isDirectory: true)
        let databaseURL = root
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        guard FileManager.default.fileExists(atPath: databaseURL.storagePath) else { return }
        let seconds = Int64(now.timeIntervalSince1970)
        let store = try DatabaseStore(path: databaseURL)
        try store.write { db in
            let cols = Set(try db.columns(in: "attachments").map(\.name))
            var assignments: [String] = []
            var args: [any DatabaseValueConvertible] = []
            if let page, page >= 1, cols.contains("last_read_page") {
                assignments.append("last_read_page = ?")
                args.append(page)
            }
            if let scale, cols.contains("last_read_scale") {
                assignments.append("last_read_scale = ?")
                args.append(scale)
            }
            if let zoomMode, cols.contains("last_read_zoom_mode") {
                assignments.append("last_read_zoom_mode = ?")
                args.append(zoomMode)
            }
            if let destY, cols.contains("last_read_dest_y") {
                assignments.append("last_read_dest_y = ?")
                args.append(destY)
            }
            if let autoCrop, cols.contains("auto_crop") {
                assignments.append("auto_crop = ?")
                args.append(autoCrop ? 1 : 0)
            }
            if cols.contains("last_accessed_at") {
                assignments.append("last_accessed_at = ?")
                args.append(seconds)
            }
            if markDirty {
                assignments.append("sync_state = 'dirty'")
                assignments.append("updated_at = ?")
                args.append(seconds)
            }
            guard !assignments.isEmpty else { return }
            args.append(attachmentKey)
            try db.execute(
                sql: "UPDATE attachments SET \(assignments.joined(separator: ", ")) WHERE zotero_key = ?",
                arguments: StatementArguments(args)
            )
        }
    }
}

enum LibraryStorePath {
    static func normalized(_ url: URL) -> String {
        var path = url.standardizedFileURL.storagePath
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }
}
