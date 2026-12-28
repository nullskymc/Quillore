import Foundation
import GRDB

extension LibraryStore {
    public func listTree() throws -> CollectionTree {
        try database.read { db in
            let collections = try Self.fetchCollections(db)
            let byKey = Dictionary(uniqueKeysWithValues: collections.map { ($0.key, $0) })
            let memberships = try Row.fetchAll(
                db,
                sql: """
                SELECT ci.collection_key, ci.item_key
                FROM collection_items ci
                JOIN items i ON i.zotero_key = ci.item_key
                WHERE i.trashed_at IS NULL
                """
            )
            var direct: [String: Set<String>] = [:]
            for row in memberships {
                let collection: String = row["collection_key"]
                let item: String = row["item_key"]
                direct[collection, default: []].insert(item)
            }
            let childrenOf = Dictionary(grouping: collections.filter { collection in
                guard let parent = collection.parentKey else { return false }
                return byKey[parent] != nil
            }, by: \.parentKey)

            func descendantItems(_ key: String) -> Set<String> {
                var items = direct[key] ?? []
                for child in childrenOf[key] ?? [] {
                    items.formUnion(descendantItems(child.key))
                }
                return items
            }

            func node(_ collection: StoredCollection) -> CollectionNode {
                let children = (childrenOf[collection.key] ?? []).sorted(by: collectionSort)
                return CollectionNode(
                    key: collection.key,
                    name: collection.name,
                    path: Self.sanitizedPath(of: collection.key, in: byKey),
                    directCount: direct[collection.key]?.count ?? 0,
                    descendantCount: descendantItems(collection.key).count,
                    children: children.map(node)
                )
            }

            let roots = collections.filter { collection in
                guard let parent = collection.parentKey else { return true }
                return byKey[parent] == nil
            }.sorted(by: collectionSort)
            let unfiled = try Int.fetchOne(
                db,
                sql: """
                SELECT COUNT(*) FROM items i
                WHERE i.trashed_at IS NULL
                  AND NOT EXISTS (
                    SELECT 1 FROM collection_items ci WHERE ci.item_key = i.zotero_key
                )
                """
            ) ?? 0
            return CollectionTree(collections: roots.map(node), unfiled: unfiled)
        }
    }

    public func listItems(collection: String?, unfiled: Bool, tag: String?, recent: Int?) throws -> ItemList {
        if let recent, recent < 1 {
            throw LibraryError.invalidArgument("--recent must be >= 1")
        }
        return try database.read { db in
            let loaded = try Self.loadSummaries(db)
            var items = loaded
            if let collection {
                let key = try Self.resolveCollectionKey(collection, db: db)
                let allowed = try Self.collectionSubtree(key, db: db)
                items = items.filter { summary in
                    !Set(summary.collectionKeys).isDisjoint(with: allowed)
                }
            }
            if unfiled {
                items = items.filter { $0.collectionKeys.isEmpty }
            }
            if let tag {
                items = items.filter { $0.tags.contains(tag) }
            }
            if let recent {
                items.sort { lhs, rhs in
                    if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
                    return lhs.itemKey < rhs.itemKey
                }
                items = Array(items.prefix(recent))
            } else {
                items.sort { lhs, rhs in
                    let leftYear = lhs.year ?? Int.min
                    let rightYear = rhs.year ?? Int.min
                    if leftYear != rightYear { return leftYear > rightYear }
                    if lhs.title != rhs.title { return lhs.title < rhs.title }
                    return lhs.itemKey < rhs.itemKey
                }
            }
            return ItemList(items: items.map(\.summary))
        }
    }

    public func show(id: String) throws -> ItemDetail {
        try database.read { db in
            guard let itemKey = try Self.resolveItemKey(id, db: db) else {
                throw LibraryError.itemNotFound(id)
            }
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM items WHERE zotero_key = ?", arguments: [itemKey]) else {
                throw LibraryError.itemNotFound(id)
            }
            let creators = LibraryCreator.parse(row["creators_json"])
            let folder: String = row["folder_rel_path"]
            let attachmentRows = try Row.fetchAll(
                db,
                sql: """
                SELECT zotero_key, filename, content_type, rel_path, local_state, size_bytes, page_count, sha256,
                       title, url, zotero_link_mode, remote_backend,
                       (SELECT COUNT(*) FROM annotations WHERE annotations.attachment_key = attachments.zotero_key) AS annotation_count
                FROM attachments WHERE parent_item_key = ? ORDER BY zotero_key
                """,
                arguments: [itemKey]
            )
            let attachments: [AttachmentDetail] = attachmentRows.map { attachment in
                let rel: String = attachment["rel_path"]
                let size: Int64? = attachment["size_bytes"]
                let pages: Int? = attachment["page_count"]
                let sha: String? = attachment["sha256"]
                let title: String? = attachment["title"]
                let url: String? = attachment["url"]
                let remote: String? = attachment["remote_backend"]
                let annotations: Int64 = attachment["annotation_count"]
                return AttachmentDetail(
                    key: attachment["zotero_key"],
                    filename: attachment["filename"],
                    contentType: attachment["content_type"],
                    path: absolutePath(rel),
                    localState: attachment["local_state"],
                    sizeBytes: size,
                    pageCount: pages,
                    sha256: sha,
                    title: title,
                    url: url,
                    linkMode: attachment["zotero_link_mode"],
                    remoteBackend: remote,
                    annotationCount: Int(annotations)
                )
            }
            let pdf = try Self.primaryPDF(db, itemKey: itemKey)
            let notes = try Self.storedNotes(db, itemKey: itemKey)
            let annotations = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM annotations WHERE parent_item_key = ?",
                arguments: [itemKey]
            ) ?? 0
            let year: Int? = row["year"]
            let rawJSON: String? = row["raw_zotero_json"]
            let rawFields: [String: Any] = {
                guard let rawJSON,
                      let data = rawJSON.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return [:]
                }
                return (obj["data"] as? [String: Any]) ?? obj
            }()
            func rawField(_ key: String) -> String? {
                HTMLEntities.nonEmptyDecoded(rawFields[key] as? String)
            }
            let rawTitle: String = row["title"]
            let storedVenue: String? = row["venue"]
            let resolvedVenue = HTMLEntities.nonEmptyDecoded(storedVenue) ?? ZoteroVenue.extract(from: rawFields)
            let storedAbstract: String? = row["abstract"]
            let resolvedAbstract = HTMLEntities.nonEmptyDecoded(storedAbstract) ?? rawField("abstractNote")
            return ItemDetail(
                itemKey: itemKey,
                citeKey: row["cite_key"],
                itemType: row["item_type"],
                title: HTMLEntities.decode(rawTitle),
                creators: creators,
                year: year,
                date: row["date_raw"],
                venue: resolvedVenue,
                publisher: rawField("publisher"),
                pages: rawField("pages"),
                volume: rawField("volume"),
                issue: rawField("issue"),
                place: rawField("place"),
                proceedingsTitle: rawField("proceedingsTitle"),
                conferenceName: rawField("conferenceName"),
                doi: row["doi"],
                arxivID: row["arxiv_id"],
                url: row["url"],
                abstract: resolvedAbstract,
                folderPath: absolutePath(folder) ?? vaultRoot.storagePath,
                pdfPath: pdf.flatMap { absolutePath($0.relPath) },
                attachments: attachments,
                collections: try Self.collectionPaths(db, itemKey: itemKey),
                tags: try Self.tagNames(db, itemKey: itemKey),
                noteCount: notes.count,
                noteKeys: notes.map(\.key),
                annotationCount: annotations,
                syncState: row["sync_state"]
            )
        }
    }

    public func organize(
        id: String,
        addCollections: [String],
        removeCollections: [String],
        addTags: [String],
        removeTags: [String]
    ) throws -> OrganizeResult {
        if addCollections.isEmpty && removeCollections.isEmpty && addTags.isEmpty && removeTags.isEmpty {
            throw LibraryError.invalidArgument("organize requires --add-col, --rm-col, --add-tag, or --rm-tag")
        }
        let result = try database.write { db -> (OrganizeResult, String, Bool, [CollectionProjectionLink], [CollectionProjectionLink]) in
            guard let itemKey = try Self.resolveItemKey(id, db: db) else {
                throw LibraryError.itemNotFound(id)
            }
            let beforeLinks: [CollectionProjectionLink]
            if !addCollections.isEmpty || !removeCollections.isEmpty {
                beforeLinks = try Self.projectionLinks(db, forItemKeys: [itemKey])
            } else {
                beforeLinks = []
            }
            var changed = false
            var collectionsChanged = false
            for spec in addCollections {
                let collectionKey = try Self.resolveCollectionKey(spec, db: db)
                let count = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM collection_items WHERE collection_key = ? AND item_key = ?",
                    arguments: [collectionKey, itemKey]
                ) ?? 0
                if count == 0 {
                    try db.execute(
                        sql: "INSERT INTO collection_items (collection_key, item_key) VALUES (?, ?)",
                        arguments: [collectionKey, itemKey]
                    )
                    changed = true
                    collectionsChanged = true
                }
            }
            for spec in removeCollections {
                let collectionKey = try Self.resolveCollectionKey(spec, db: db)
                try db.execute(
                    sql: "DELETE FROM collection_items WHERE collection_key = ? AND item_key = ?",
                    arguments: [collectionKey, itemKey]
                )
                if db.changesCount > 0 {
                    changed = true
                    collectionsChanged = true
                }
            }
            for name in addTags {
                let tag = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if tag.isEmpty {
                    throw LibraryError.invalidArgument("tag name is empty")
                }
                try db.execute(sql: "INSERT OR IGNORE INTO tags (name) VALUES (?)", arguments: [tag])
                let count = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM item_tags WHERE item_key = ? AND tag_name = ?",
                    arguments: [itemKey, tag]
                ) ?? 0
                if count == 0 {
                    try db.execute(
                        sql: "INSERT INTO item_tags (item_key, tag_name, tag_type) VALUES (?, ?, 0)",
                        arguments: [itemKey, tag]
                    )
                    changed = true
                }
            }
            for name in removeTags {
                let tag = name.trimmingCharacters(in: .whitespacesAndNewlines)
                try db.execute(
                    sql: "DELETE FROM item_tags WHERE item_key = ? AND tag_name = ?",
                    arguments: [itemKey, tag]
                )
                if db.changesCount > 0 {
                    changed = true
                    try db.execute(
                        sql: """
                        DELETE FROM tags WHERE name = ? AND NOT EXISTS (
                            SELECT 1 FROM item_tags WHERE tag_name = tags.name
                        )
                        """,
                        arguments: [tag]
                    )
                }
            }
            if changed {
                try Self.syncItemSnapshot(db, itemKey: itemKey)
                try Self.refreshSearchIndex(db, itemKey: itemKey)
                let payload = try String.fetchOne(
                    db,
                    sql: "SELECT raw_zotero_json FROM items WHERE zotero_key = ?",
                    arguments: [itemKey]
                ) ?? "{}"
                try Self.markDirty(db, entityType: "item", entityKey: itemKey, table: "items", payload: payload, now: Self.now())
            }
            let afterLinks: [CollectionProjectionLink] = collectionsChanged
                ? try Self.projectionLinks(db, forItemKeys: [itemKey])
                : []
            let organized = OrganizeResult(
                collections: try Self.collectionPaths(db, itemKey: itemKey),
                tags: try Self.tagNames(db, itemKey: itemKey),
                changed: changed
            )
            return (organized, itemKey, collectionsChanged, beforeLinks, afterLinks)
        }
        try writeMeta(itemKey: result.1)
        if result.2 {
            try reconcileIncrementalProjection(before: result.3, after: result.4)
        }
        return result.0
    }

    public func notes(id: String) throws -> NoteDocument {
        try database.read { db in
            guard let itemKey = try Self.resolveItemKey(id, db: db) else {
                throw LibraryError.itemNotFound(id)
            }
            return try Self.noteDocument(db, itemKey: itemKey)
        }
    }

    public func setNote(id: String, markdown: String) throws -> NoteDocument {
        try mutatePrimaryNote(id: id) { _ in markdown }
    }

    public func appendNote(id: String, text: String) throws -> NoteDocument {
        if text.isEmpty {
            throw LibraryError.invalidArgument("--text must not be empty")
        }
        return try mutatePrimaryNote(id: id) { existing in
            guard let existing, !existing.isEmpty else { return text }
            return existing + "\n\n" + text
        }
    }

    public func bibliography(collection: String?, ids: [String]?) throws -> [BibliographyEntry] {
        if let ids, ids.isEmpty {
            throw LibraryError.invalidArgument("--keys must include at least one id")
        }
        return try database.read { db in
            var keys = Set(try String.fetchAll(db, sql: "SELECT zotero_key FROM items WHERE trashed_at IS NULL"))
            if let collection {
                let collectionKey = try Self.resolveCollectionKey(collection, db: db)
                keys.formIntersection(try Self.itemKeys(in: collectionKey, db: db))
            }
            if let ids {
                var selected = Set<String>()
                for id in ids {
                    guard let key = try Self.resolveItemKey(id, db: db) else {
                        throw LibraryError.itemNotFound(id)
                    }
                    selected.insert(key)
                }
                keys.formIntersection(selected)
            }
            let entries: [BibliographyEntry] = try keys.compactMap { key in
                guard let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT zotero_key, cite_key, item_type, title, creators_json, year, venue, doi, url,
                           arxiv_id, extra, raw_zotero_json
                    FROM items WHERE zotero_key = ?
                    """,
                    arguments: [key]
                ) else {
                    return nil
                }
                let cite: String = row["cite_key"] ?? key
                let raw: String = row["raw_zotero_json"]
                let fields = stringFields(in: raw)
                let extra: String? = row["extra"]
                let year: Int? = row["year"]
                let bibtex = BibTeX.entry(
                    citeKey: cite,
                    itemType: row["item_type"],
                    title: row["title"],
                    creators: LibraryCreator.parse(row["creators_json"]),
                    year: year,
                    venue: row["venue"],
                    doi: row["doi"],
                    url: row["url"],
                    arxivID: row["arxiv_id"],
                    primaryClass: ArxivIdentifier.primaryClass(
                        extra: extra,
                        archiveLocation: fields["archiveLocation"]
                    ),
                    fields: fields
                )
                return BibliographyEntry(itemKey: key, citeKey: cite, bibtex: bibtex)
            }
            return entries.sorted {
                if $0.citeKey != $1.citeKey { return $0.citeKey < $1.citeKey }
                return $0.itemKey < $1.itemKey
            }
        }
    }

    func resolveItemKey(_ id: String) throws -> String? {
        try database.read { db in
            try Self.resolveItemKey(id, db: db)
        }
    }

    func resolveCollectionKey(_ spec: String) throws -> String {
        try database.read { db in
            try Self.resolveCollectionKey(spec, db: db)
        }
    }

    private func mutatePrimaryNote(id: String, body: (String?) -> String) throws -> NoteDocument {
        let itemKey = try database.write { db -> String in
            guard let itemKey = try Self.resolveItemKey(id, db: db) else {
                throw LibraryError.itemNotFound(id)
            }
            let notes = try Self.storedNotes(db, itemKey: itemKey)
            let markdown = body(notes.first?.markdown)
            let html = NoteText.html(from: markdown)
            let title = NoteText.title(from: markdown)
            let now = Self.now()
            let noteKey: String
            if let primary = notes.first {
                noteKey = primary.key
                try db.execute(
                    sql: """
                    UPDATE notes
                    SET title = ?, markdown = ?, html_raw = ?, sync_state = 'dirty', updated_at = ?
                    WHERE zotero_key = ?
                    """,
                    arguments: [title, markdown, html, now, noteKey]
                )
            } else {
                noteKey = try Self.allocateKey(db)
                try db.execute(
                    sql: """
                    INSERT INTO notes (
                        zotero_key, parent_item_key, title, markdown, html_raw, version, sync_state,
                        last_synced_json, updated_at
                    ) VALUES (?, ?, ?, ?, ?, 0, 'dirty', NULL, ?)
                    """,
                    arguments: [noteKey, itemKey, title, markdown, html, now]
                )
            }
            try Self.refreshSearchIndex(db, itemKey: itemKey)
            return itemKey
        }
        try writeNotesFile(itemKey: itemKey)
        return try notes(id: itemKey)
    }

    private static func noteDocument(_ db: Database, itemKey: String) throws -> NoteDocument {
        let notes = try storedNotes(db, itemKey: itemKey)
        let records = notes.map { note in
            NoteRecord(
                key: note.key,
                title: note.title,
                markdown: note.markdown,
                updatedAt: note.updatedAt,
                syncState: note.syncState
            )
        }
        let fileText = NoteText.notesFile(notes: notes.map { ($0.key, $0.markdown) })
        return NoteDocument(itemKey: itemKey, notes: records, fileText: fileText)
    }

    static func resolveItemKey(_ id: String, db: Database) throws -> String? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if let key = try String.fetchOne(
            db,
            sql: "SELECT zotero_key FROM items WHERE zotero_key = ? COLLATE NOCASE",
            arguments: [trimmed]
        ) {
            return key
        }
        if let key = try String.fetchOne(
            db,
            sql: "SELECT zotero_key FROM items WHERE cite_key = ?",
            arguments: [trimmed]
        ) {
            return key
        }
        let normalized = ArxivIdentifier.normalize(trimmed)
        guard normalized.contains(".") || normalized.contains("/") else { return nil }
        let rows = try Row.fetchAll(db, sql: "SELECT zotero_key, arxiv_id FROM items WHERE arxiv_id IS NOT NULL")
        for row in rows {
            let stored: String = row["arxiv_id"]
            if ArxivIdentifier.normalize(stored) == normalized {
                return row["zotero_key"]
            }
        }
        return nil
    }

    static func resolveCollectionKey(_ spec: String, db: Database) throws -> String {
        let query = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            throw LibraryError.collectionNotFound(spec)
        }
        let collections = try fetchCollections(db)
        let byKey = Dictionary(uniqueKeysWithValues: collections.map { ($0.key, $0) })
        if let match = collections.first(where: { $0.key.caseInsensitiveCompare(query) == .orderedSame }) {
            return match.key
        }
        let paths = collections.map { collection in
            (collection: collection, path: sanitizedPath(of: collection.key, in: byKey))
        }
        let normalizedPathQuery = query.replacingOccurrences(of: " / ", with: " · ")

        if query.contains("/") {
            let exactPathMatches = paths.filter { $0.path == query || $0.path == normalizedPathQuery }
            if exactPathMatches.count == 1 { return exactPathMatches[0].collection.key }
            if exactPathMatches.count > 1 {
                throw LibraryError.ambiguousCollection(query: query, candidates: exactPathMatches.map(\.path).sorted())
            }
        }

        let exactCaseSensitive = paths.filter { entry in
            entry.collection.name == query
                || VaultPath.sanitizeCollectionName(entry.collection.name) == query
                || entry.path == query
                || entry.path == normalizedPathQuery
        }
        if exactCaseSensitive.count == 1 { return exactCaseSensitive[0].collection.key }
        if exactCaseSensitive.count > 1 {
            throw LibraryError.ambiguousCollection(query: query, candidates: exactCaseSensitive.map(\.path).sorted())
        }

        let exactCaseInsensitive = paths.filter { entry in
            entry.collection.name.caseInsensitiveCompare(query) == .orderedSame
                || VaultPath.sanitizeCollectionName(entry.collection.name).caseInsensitiveCompare(query) == .orderedSame
                || entry.path.caseInsensitiveCompare(query) == .orderedSame
                || entry.path.caseInsensitiveCompare(normalizedPathQuery) == .orderedSame
        }
        if exactCaseInsensitive.count == 1 { return exactCaseInsensitive[0].collection.key }
        if exactCaseInsensitive.count > 1 {
            throw LibraryError.ambiguousCollection(query: query, candidates: exactCaseInsensitive.map(\.path).sorted())
        }

        let nameSubstrings = paths.filter { entry in
            entry.collection.name.localizedCaseInsensitiveContains(query)
                || VaultPath.sanitizeCollectionName(entry.collection.name).localizedCaseInsensitiveContains(query)
        }
        if nameSubstrings.count == 1 { return nameSubstrings[0].collection.key }
        if nameSubstrings.count > 1 {
            throw LibraryError.ambiguousCollection(query: query, candidates: nameSubstrings.map(\.path).sorted())
        }

        let queryTokens = query
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        if !queryTokens.isEmpty {
            let tokenMatches = paths.filter { entry in
                queryTokens.allSatisfy { token in
                    entry.path.localizedCaseInsensitiveContains(token)
                        || entry.collection.name.localizedCaseInsensitiveContains(token)
                }
            }
            if tokenMatches.count == 1 { return tokenMatches[0].collection.key }
            if tokenMatches.count > 1 {
                throw LibraryError.ambiguousCollection(query: query, candidates: tokenMatches.map(\.path).sorted())
            }
        }

        throw LibraryError.collectionNotFound(query)
    }

    private static func collectionSubtree(_ key: String, db: Database) throws -> Set<String> {
        let collections = try fetchCollections(db)
        var children: [String: [String]] = [:]
        for collection in collections {
            if let parent = collection.parentKey {
                children[parent, default: []].append(collection.key)
            }
        }
        var keys: Set<String> = []
        var stack = [key]
        while let current = stack.popLast() {
            if keys.insert(current).inserted {
                stack.append(contentsOf: children[current] ?? [])
            }
        }
        return keys
    }

    private static func itemKeys(in collectionKey: String, db: Database) throws -> Set<String> {
        let subtree = try collectionSubtree(collectionKey, db: db)
        let rows = try Row.fetchAll(db, sql: "SELECT collection_key, item_key FROM collection_items")
        var keys = Set<String>()
        for row in rows {
            let collection: String = row["collection_key"]
            if subtree.contains(collection) {
                let item: String = row["item_key"]
                keys.insert(item)
            }
        }
        return keys
    }

    private struct LoadedSummary {
        var summary: ItemSummary
        var collectionKeys: [String]
        var createdAt: Int64
        var year: Int?
        var title: String
        var itemKey: String
        var tags: [String]
    }

    private static func loadSummaries(_ db: Database) throws -> [LoadedSummary] {
        let collections = try fetchCollections(db)
        let byKey = Dictionary(uniqueKeysWithValues: collections.map { ($0.key, $0) })
        let items = try Row.fetchAll(
            db,
            sql: """
            SELECT zotero_key, cite_key, title, year, item_type, creators_json, created_at
            FROM items
            WHERE trashed_at IS NULL
            """
        )
        let memberships = try Row.fetchAll(db, sql: "SELECT collection_key, item_key FROM collection_items")
        var collectionsByItem: [String: [String]] = [:]
        for row in memberships {
            let item: String = row["item_key"]
            let collection: String = row["collection_key"]
            collectionsByItem[item, default: []].append(collection)
        }
        let tagRows = try Row.fetchAll(db, sql: "SELECT item_key, tag_name FROM item_tags")
        var tagsByItem: [String: [String]] = [:]
        for row in tagRows {
            let item: String = row["item_key"]
            let tag: String = row["tag_name"]
            tagsByItem[item, default: []].append(tag)
        }
        let pdfRows = try Row.fetchAll(
            db,
            sql: "SELECT parent_item_key, filename, content_type, local_state, rel_path FROM attachments"
        )
        var pdfItems = Set<String>()
        for row in pdfRows {
            let state: String = row["local_state"]
            let filename: String = row["filename"]
            let contentType: String = row["content_type"]
            let rel: String = row["rel_path"]
            guard state == "present", !rel.isEmpty, isPDF(contentType: contentType, filename: filename) else { continue }
            let parent: String = row["parent_item_key"]
            pdfItems.insert(parent)
        }
        return items.map { row in
            let key: String = row["zotero_key"]
            let creators = LibraryCreator.parse(row["creators_json"])
            let author = creators.first { $0.creatorType == "author" } ?? creators.first
            let collectionKeys = (collectionsByItem[key] ?? []).sorted()
            let paths = collectionKeys.map { sanitizedPath(of: $0, in: byKey) }.sorted()
            let tags = (tagsByItem[key] ?? []).sorted()
            let year: Int? = row["year"]
            let title: String = row["title"]
            let created: Int64 = row["created_at"]
            let cite: String? = row["cite_key"]
            let summary = ItemSummary(
                itemKey: key,
                citeKey: cite,
                title: title,
                year: year,
                itemType: row["item_type"],
                firstAuthor: author.map(\.familyName).flatMap { $0.isEmpty ? nil : $0 },
                collections: paths,
                tags: tags,
                hasPDF: pdfItems.contains(key)
            )
            return LoadedSummary(
                summary: summary,
                collectionKeys: collectionKeys,
                createdAt: created,
                year: year,
                title: title,
                itemKey: key,
                tags: tags
            )
        }
    }

    static func syncItemSnapshot(_ db: Database, itemKey: String) throws {
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT raw_zotero_json, version FROM items WHERE zotero_key = ?",
            arguments: [itemKey]
        ),
        let raw = row["raw_zotero_json"] as String?,
        var object = try? StableJSON.object(from: raw) as? [String: Any] else {
            return
        }
        let version: Int = row["version"]
        let collectionKeys = try String.fetchAll(
            db,
            sql: "SELECT collection_key FROM collection_items WHERE item_key = ? ORDER BY collection_key",
            arguments: [itemKey]
        )
        let tagRows = try Row.fetchAll(
            db,
            sql: "SELECT tag_name, tag_type FROM item_tags WHERE item_key = ? ORDER BY tag_name",
            arguments: [itemKey]
        )
        object["version"] = version
        object["collections"] = collectionKeys
        object["tags"] = tagRows.map { row -> [String: Any] in
            let type: Int = row["tag_type"]
            let name: String = row["tag_name"]
            return ["tag": name, "type": type]
        }
        let text = try StableJSON.string(from: object, pretty: false)
        try db.execute(
            sql: "UPDATE items SET raw_zotero_json = ? WHERE zotero_key = ?",
            arguments: [text, itemKey]
        )
    }

    private static func allocateKey(_ db: Database) throws -> String {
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

    private static func now() -> Int64 {
        Int64(Date().timeIntervalSince1970)
    }

    private func stringFields(in raw: String) -> [String: String] {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        var fields: [String: String] = [:]
        for (key, value) in object {
            if let text = value as? String {
                fields[key] = text
            }
        }
        return fields
    }
}

private func collectionSort(_ lhs: StoredCollection, _ rhs: StoredCollection) -> Bool {
    if lhs.name != rhs.name { return lhs.name < rhs.name }
    return lhs.key < rhs.key
}
