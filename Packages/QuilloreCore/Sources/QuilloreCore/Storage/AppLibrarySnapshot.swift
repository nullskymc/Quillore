import Foundation
import GRDB

extension LibraryStore {
    /// Every collection and top-level item, including attachment and note bodies.
    public func appSnapshot() throws -> AppLibrarySnapshot {
        try database.read { db in
            try Self.makeAppSnapshot(db, vaultRoot: Self.normalizedRoot(vaultRoot))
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
        var configuration = Configuration()
        configuration.readonly = true
        configuration.foreignKeysEnabled = true
        configuration.busyMode = .timeout(5)
        let queue = try DatabaseQueue(path: databaseURL.storagePath, configuration: configuration)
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

    /// Opens `.quillore/library.sqlite` read-only. Does not create the file or apply schema.
    public static func appSnapshot(vaultRoot: URL) throws -> AppLibrarySnapshot {
        let root = URL(fileURLWithPath: normalizedRoot(vaultRoot), isDirectory: true)
        let databaseURL = root
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        guard FileManager.default.fileExists(atPath: databaseURL.storagePath) else {
            throw LibraryError.databaseNotFound(databaseURL.storagePath)
        }
        var configuration = Configuration()
        configuration.readonly = true
        configuration.foreignKeysEnabled = true
        configuration.busyMode = .timeout(5)
        configuration.prepareDatabase { database in
            try database.execute(sql: "PRAGMA query_only = ON")
            try database.execute(sql: "PRAGMA busy_timeout = 5000")
        }
        let queue = try DatabaseQueue(path: databaseURL.storagePath, configuration: configuration)
        return try queue.read { db in
            try makeAppSnapshot(db, vaultRoot: normalizedRoot(root))
        }
    }

    static func makeAppSnapshot(_ db: Database, vaultRoot: String) throws -> AppLibrarySnapshot {
        let attachmentColumns = Set(try db.columns(in: "attachments").map(\.name))
        let readSQL = attachmentColumns.contains("last_accessed_at")
            ? "(SELECT MAX(ax.last_accessed_at) FROM attachments ax WHERE ax.parent_item_key = i.zotero_key)"
            : "NULL"
        let titleSQL = attachmentColumns.contains("title") ? "a.title" : "NULL"
        let urlSQL = attachmentColumns.contains("url") ? "a.url" : "NULL"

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

        var attachments: [String: [AppAttachment]] = [:]
        let attachmentSQL = """
        SELECT a.parent_item_key, a.zotero_key, a.filename, a.content_type, a.local_state,
               a.size_bytes, a.page_count, a.zotero_link_mode, a.remote_backend,
               \(titleSQL) AS title, \(urlSQL) AS url,
               (SELECT COUNT(*) FROM annotations an WHERE an.attachment_key = a.zotero_key) AS annotation_count
        FROM attachments a
        ORDER BY a.parent_item_key, a.zotero_key
        """
        for row in try Row.fetchAll(db, sql: attachmentSQL) {
            let parent: String = row["parent_item_key"]
            let filename: String = row["filename"]
            let storedTitle: String? = row["title"]
            let size: Int64? = row["size_bytes"]
            let pages: Int? = row["page_count"]
            let remote: String? = row["remote_backend"]
            let url: String? = row["url"]
            let annotations: Int64 = row["annotation_count"]
            let trimmedName = filename.trimmingCharacters(in: .whitespacesAndNewlines)
            let linkMode: String = row["zotero_link_mode"]
            attachments[parent, default: []].append(AppAttachment(
                key: row["zotero_key"],
                title: displayTitle(storedTitle, filename: trimmedName),
                filename: trimmedName.isEmpty ? nil : trimmedName,
                contentType: row["content_type"],
                linkMode: linkMode,
                localState: row["local_state"],
                remoteBackend: nonEmpty(remote),
                url: linkMode == "imported_url" || linkMode == "linked_url" ? nonEmpty(url) : nil,
                sizeBytes: size,
                pageCount: pages,
                annotationCount: Int(annotations)
            ))
        }

        var notes: [String: [AppNote]] = [:]
        for row in try Row.fetchAll(
            db,
            sql: """
            SELECT parent_item_key, zotero_key, title, markdown, updated_at
            FROM notes
            ORDER BY parent_item_key, updated_at, zotero_key
            """
        ) {
            let parent: String = row["parent_item_key"]
            let updated: Int64 = row["updated_at"]
            let storedTitle: String? = row["title"]
            let markdown: String = row["markdown"]
            notes[parent, default: []].append(AppNote(
                key: row["zotero_key"],
                title: nonEmpty(storedTitle) ?? "笔记",
                markdown: markdown,
                updatedAt: isoDate(updated)
            ))
        }

        let itemSQL = """
        SELECT i.zotero_key, i.item_type, i.title, i.creators_json, i.year, i.date_raw, i.venue,
               i.doi, i.arxiv_id, i.url, i.abstract, i.raw_zotero_json, i.created_at, i.updated_at,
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
                attachments: attachments[key] ?? [],
                notes: notes[key] ?? [],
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
                updatedAt: updated.flatMap { $0 > 0 ? $0 * 1000 : nil }
            )
        }

        return AppLibrarySnapshot(vaultRoot: vaultRoot, collections: collections, items: items)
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

enum LibraryStorePath {
    static func normalized(_ url: URL) -> String {
        var path = url.standardizedFileURL.storagePath
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }
}
