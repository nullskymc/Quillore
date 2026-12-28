import Foundation
import GRDB
import PDFKit
import UniformTypeIdentifiers

/// Three-state patch field for nullable metadata columns: omit, clear to NULL, or set.
public enum PatchField<Value: Sendable>: Sendable {
    case unchanged
    case clear
    case set(Value)
}

/// Input for creating a new bibliographic item in the vault and queuing a Zotero upsert.
public struct CreateItemInput: Codable, Equatable, Sendable {
    public var itemType: String
    public var title: String
    public var authors: [String]
    public var year: Int?
    public var dateRaw: String?
    public var venue: String?
    public var publisher: String?
    public var pages: String?
    public var volume: String?
    public var issue: String?
    public var place: String?
    public var doi: String?
    public var arxivID: String?
    public var url: String?
    public var abstract: String?
    public var collectionKeys: [String]
    public var tags: [String]

    public init(
        itemType: String = "journalArticle",
        title: String,
        authors: [String] = [],
        year: Int? = nil,
        dateRaw: String? = nil,
        venue: String? = nil,
        publisher: String? = nil,
        pages: String? = nil,
        volume: String? = nil,
        issue: String? = nil,
        place: String? = nil,
        doi: String? = nil,
        arxivID: String? = nil,
        url: String? = nil,
        abstract: String? = nil,
        collectionKeys: [String] = [],
        tags: [String] = []
    ) {
        self.itemType = itemType
        self.title = title
        self.authors = authors
        self.year = year
        self.dateRaw = dateRaw
        self.venue = venue
        self.publisher = publisher
        self.pages = pages
        self.volume = volume
        self.issue = issue
        self.place = place
        self.doi = doi
        self.arxivID = arxivID
        self.url = url
        self.abstract = abstract
        self.collectionKeys = collectionKeys
        self.tags = tags
    }
}

/// Partial update patch for an existing bibliographic item.
/// `nil` leaves a field unchanged; an empty string clears optional metadata fields.
public struct UpdateItemInput: Codable, Equatable, Sendable {
    public var itemType: String?
    public var title: String?
    public var authors: [String]?
    public var year: Int?
    public var dateRaw: String?
    public var venue: String?
    public var publisher: String?
    public var pages: String?
    public var volume: String?
    public var issue: String?
    public var place: String?
    public var doi: String?
    public var arxivID: String?
    public var url: String?
    public var abstract: String?

    public init(
        itemType: String? = nil,
        title: String? = nil,
        authors: [String]? = nil,
        year: Int? = nil,
        dateRaw: String? = nil,
        venue: String? = nil,
        publisher: String? = nil,
        pages: String? = nil,
        volume: String? = nil,
        issue: String? = nil,
        place: String? = nil,
        doi: String? = nil,
        arxivID: String? = nil,
        url: String? = nil,
        abstract: String? = nil
    ) {
        self.itemType = itemType
        self.title = title
        self.authors = authors
        self.year = year
        self.dateRaw = dateRaw
        self.venue = venue
        self.publisher = publisher
        self.pages = pages
        self.volume = volume
        self.issue = issue
        self.place = place
        self.doi = doi
        self.arxivID = arxivID
        self.url = url
        self.abstract = abstract
    }
}

/// Summary returned when creating a collection.
public struct CreatedCollectionInfo: Codable, Equatable, Sendable {
    public var key: String
    public var name: String
    public var parentKey: String?

    public init(key: String, name: String, parentKey: String?) {
        self.key = key
        self.name = name
        self.parentKey = parentKey
    }
}

/// Summary returned after ingesting a source (DOI, arXiv ID, URL, or local PDF) into the vault.
public struct IngestedItemSummary: Codable, Equatable, Sendable {
    public var itemKey: String
    public var title: String
    public var duplicate: Bool

    public init(itemKey: String, title: String, duplicate: Bool) {
        self.itemKey = itemKey
        self.title = title
        self.duplicate = duplicate
    }
}

extension LibraryStore {
    /// Creates a new item in SQLite and the vault, updates FTS and collection symlinks, and queues a Zotero upsert.
    public func createItem(_ input: CreateItemInput) throws -> String {
        try guardProductionVault()
        let prepared = try CRUDHelpers.prepareCreateItem(input)
        let now = Int64(Date().timeIntervalSince1970)

        let created = try database.write { db -> (key: String, folderRelPath: String) in
            let itemKey = try CRUDHelpers.allocateUniqueKey(db)

            var resolvedCollections: [String] = []
            var seenCollections = Set<String>()
            for spec in input.collectionKeys {
                let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let colKey = try Self.resolveCollectionKey(trimmed, db: db)
                if seenCollections.insert(colKey).inserted {
                    resolvedCollections.append(colKey)
                }
            }

            let preferredCite = CiteKey.preferred(
                extra: nil,
                citationKeyField: nil,
                authorLastName: prepared.firstAuthor,
                year: prepared.year,
                title: prepared.title
            )
            let citeKey = try uniqueCiteKey(db, preferred: preferredCite, owner: itemKey)
            let folderRelPath = VaultPath.libraryFolderRelativePath(
                year: prepared.year,
                firstAuthorLastName: prepared.firstAuthor,
                title: prepared.title,
                zoteroKey: itemKey
            )

            let zoteroObject = prepared.zoteroObject(itemKey: itemKey, resolvedCollections: resolvedCollections)
            let resolvedExtra = CRUDHelpers.trimmedNonEmpty(zoteroObject["extra"] as? String)
            let resolvedVenue = ZoteroVenue.extract(from: zoteroObject)
            let rawZoteroJSON = try StableJSON.string(from: zoteroObject, pretty: false)

            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year, date_raw, venue, doi, arxiv_id, url,
                    abstract, cite_key, folder_rel_path, extra, raw_zotero_json, version, sync_state,
                    last_synced_json, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 'dirty', NULL, ?, ?)
                """,
                arguments: [
                    itemKey,
                    prepared.itemType,
                    prepared.title,
                    prepared.creatorsJSON,
                    prepared.year,
                    prepared.effectiveDateRaw,
                    resolvedVenue,
                    prepared.doi,
                    prepared.arxivID,
                    prepared.url,
                    prepared.abstract,
                    citeKey,
                    folderRelPath,
                    resolvedExtra,
                    rawZoteroJSON,
                    now,
                    now,
                ]
            )

            for collectionKey in resolvedCollections {
                try db.execute(
                    sql: "INSERT INTO collection_items (collection_key, item_key) VALUES (?, ?)",
                    arguments: [collectionKey, itemKey]
                )
            }
            for tag in prepared.cleanedTags {
                try db.execute(sql: "INSERT OR IGNORE INTO tags (name) VALUES (?)", arguments: [tag])
                try db.execute(
                    sql: "INSERT INTO item_tags (item_key, tag_name, tag_type) VALUES (?, ?, 0)",
                    arguments: [itemKey, tag]
                )
            }

            try Self.refreshSearchIndex(db, itemKey: itemKey)
            try Self.markDirty(
                db,
                entityType: OutboxEntityType.item.rawValue,
                entityKey: itemKey,
                table: "items",
                payload: rawZoteroJSON,
                now: now
            )

            return (itemKey, folderRelPath)
        }

        let folderURL = try VaultLayout(root: vaultRoot).url(relativePath: created.folderRelPath)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        try writeMeta(itemKey: created.key)
        try writeNotesFile(itemKey: created.key)
        try writeAnnotationsFile(itemKey: created.key, replacingExisting: false)
        VaultChangeNotifier.shared.vaultDidChange()
        return created.key
    }

    /// Updates metadata fields of an existing item, preserving unknown Zotero JSON fields, collections, tags, and version.
    public func updateItem(key: String, patch: UpdateItemInput) throws {
        try guardProductionVault()
        let now = Int64(Date().timeIntervalSince1970)

        let updated = try database.write { db -> (itemKey: String, folderRelPath: String) in
            guard let itemKey = try Self.resolveItemKey(key, db: db) else {
                throw LibraryError.itemNotFound(key)
            }
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT item_type, title, creators_json, year, date_raw, venue, doi, arxiv_id, url,
                       abstract, folder_rel_path, raw_zotero_json, version
                FROM items WHERE zotero_key = ?
                """,
                arguments: [itemKey]
            ) else {
                throw LibraryError.itemNotFound(key)
            }

            let existingItemType: String = row["item_type"]
            let existingTitle: String = row["title"]
            let existingCreatorsJSON: String = row["creators_json"]
            let existingYear: Int? = row["year"]
            let existingDateRaw: String? = row["date_raw"]
            let existingVenue: String? = row["venue"]
            let existingDOI: String? = row["doi"]
            let existingArxivID: String? = row["arxiv_id"]
            let existingURL: String? = row["url"]
            let existingAbstract: String? = row["abstract"]
            let folderRelPath: String = row["folder_rel_path"]
            let rawJSONString: String = row["raw_zotero_json"]
            let version: Int = row["version"]

            var zoteroObject = CRUDHelpers.mutableZoteroObject(from: rawJSONString)

            let newItemType: String
            if let rawType = patch.itemType {
                let trimmed = rawType.trimmingCharacters(in: .whitespacesAndNewlines)
                newItemType = trimmed.isEmpty ? existingItemType : trimmed
            } else {
                newItemType = existingItemType
            }

            let newTitle: String
            if let rawTitle = patch.title {
                let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    throw LibraryError.invalidArgument("文献标题不能为空")
                }
                newTitle = trimmed
            } else {
                newTitle = existingTitle
            }

            let newCreatorsJSON: String
            let zoteroCreators: [[String: Any]]
            if let rawAuthors = patch.authors {
                let parsed = CRUDHelpers.parseAuthors(rawAuthors)
                newCreatorsJSON = try LibraryCreator.jsonText(parsed)
                zoteroCreators = parsed.map(CRUDHelpers.zoteroCreatorDictionary)
            } else {
                newCreatorsJSON = existingCreatorsJSON
                let parsed = LibraryCreator.parse(existingCreatorsJSON)
                if let existingArray = zoteroObject["creators"] as? [[String: Any]], !parsed.isEmpty || existingArray.isEmpty {
                    zoteroCreators = existingArray.isEmpty ? [] : existingArray
                } else {
                    zoteroCreators = parsed.map(CRUDHelpers.zoteroCreatorDictionary)
                }
            }

            let newYear: Int?
            let newDateRaw: String?
            if let rawDate = patch.dateRaw {
                let cleanedDate = CRUDHelpers.trimmedNonEmpty(rawDate)
                newDateRaw = cleanedDate
                if let cleanedDate {
                    zoteroObject["date"] = cleanedDate
                } else {
                    zoteroObject.removeValue(forKey: "date")
                }
                if let explicitYear = patch.year {
                    newYear = explicitYear > 0 ? explicitYear : nil
                } else {
                    newYear = PublicationYear.parse(cleanedDate)
                }
            } else if let explicitYear = patch.year {
                let resolvedYear = explicitYear > 0 ? explicitYear : nil
                newYear = resolvedYear
                if let resolvedYear {
                    if PublicationYear.parse(existingDateRaw) != resolvedYear {
                        let yearText = String(resolvedYear)
                        newDateRaw = yearText
                        zoteroObject["date"] = yearText
                    } else {
                        newDateRaw = existingDateRaw
                    }
                } else {
                    newDateRaw = nil
                    zoteroObject.removeValue(forKey: "date")
                }
            } else {
                newYear = existingYear
                newDateRaw = existingDateRaw
            }

            let newVenue: String?
            if let rawVenue = patch.venue {
                let cleaned = CRUDHelpers.trimmedNonEmpty(rawVenue)
                newVenue = cleaned
                let targetKey = ZoteroItemSchema.venueFieldKey(for: newItemType)
                if let cleaned {
                    zoteroObject[targetKey] = cleaned
                    for otherKey in CRUDHelpers.primaryVenueKeys where otherKey != targetKey {
                        if let existingVenue, (zoteroObject[otherKey] as? String) == existingVenue {
                            zoteroObject.removeValue(forKey: otherKey)
                        }
                    }
                } else {
                    zoteroObject.removeValue(forKey: targetKey)
                    for otherKey in ZoteroVenue.fallbackKeys {
                        if let existingVenue, (zoteroObject[otherKey] as? String) == existingVenue {
                            zoteroObject.removeValue(forKey: otherKey)
                        }
                    }
                }
            } else {
                newVenue = existingVenue
            }

            CRUDHelpers.applyOptionalStringField(patch.publisher, key: "publisher", to: &zoteroObject)
            CRUDHelpers.applyOptionalStringField(patch.pages, key: "pages", to: &zoteroObject)
            CRUDHelpers.applyOptionalStringField(patch.volume, key: "volume", to: &zoteroObject)
            CRUDHelpers.applyOptionalStringField(patch.issue, key: "issue", to: &zoteroObject)
            CRUDHelpers.applyOptionalStringField(patch.place, key: "place", to: &zoteroObject)

            let newDOI: String?
            if let rawDOI = patch.doi {
                let cleaned = CRUDHelpers.trimmedNonEmpty(rawDOI)
                    .map(IngestText.trimDOI)
                    .flatMap(IngestIdentity.doi)
                newDOI = cleaned
                if let cleaned {
                    zoteroObject["DOI"] = cleaned
                } else {
                    zoteroObject.removeValue(forKey: "DOI")
                }
            } else {
                newDOI = existingDOI
            }

            let newURL: String?
            if let rawURL = patch.url {
                let cleaned = CRUDHelpers.trimmedNonEmpty(rawURL)
                newURL = cleaned
                if let cleaned {
                    zoteroObject["url"] = cleaned
                } else {
                    zoteroObject.removeValue(forKey: "url")
                }
            } else {
                newURL = existingURL
            }

            let newAbstract: String?
            if let rawAbstract = patch.abstract {
                let cleaned = CRUDHelpers.trimmedNonEmpty(rawAbstract)
                newAbstract = cleaned
                if let cleaned {
                    zoteroObject["abstractNote"] = cleaned
                } else {
                    zoteroObject.removeValue(forKey: "abstractNote")
                }
            } else {
                newAbstract = existingAbstract
            }

            let newArxivID: String?
            var explicitArxivForSanitize: String?
            if let rawArxiv = patch.arxivID {
                let cleaned = IngestIdentity.arxiv(CRUDHelpers.trimmedNonEmpty(rawArxiv))
                newArxivID = cleaned
                if ZoteroItemSchema.allows(field: "archiveID", itemType: newItemType) {
                    if let cleaned {
                        zoteroObject["archiveID"] = "arXiv:\(cleaned)"
                    } else {
                        zoteroObject.removeValue(forKey: "archiveID")
                    }
                } else if let cleaned, newItemType != existingItemType {
                    explicitArxivForSanitize = cleaned
                } else if cleaned == nil {
                    zoteroObject.removeValue(forKey: "archiveID")
                }
            } else {
                newArxivID = existingArxivID
            }

            // Preserve existing collections and tags from raw_zotero_json when present; backfill if absent.
            if zoteroObject["collections"] == nil {
                zoteroObject["collections"] = try String.fetchAll(
                    db,
                    sql: "SELECT collection_key FROM collection_items WHERE item_key = ? ORDER BY collection_key",
                    arguments: [itemKey]
                )
            }
            if zoteroObject["tags"] == nil {
                let tagRows = try Row.fetchAll(
                    db,
                    sql: "SELECT tag_name, tag_type FROM item_tags WHERE item_key = ? ORDER BY tag_name",
                    arguments: [itemKey]
                )
                zoteroObject["tags"] = tagRows.map { tagRow -> [String: Any] in
                    let tagName: String = tagRow["tag_name"]
                    let tagType: Int = tagRow["tag_type"]
                    return ["tag": tagName, "type": tagType]
                }
            }
            if zoteroObject["relations"] == nil {
                zoteroObject["relations"] = [String: String]()
            }

            zoteroObject["key"] = itemKey
            zoteroObject["itemType"] = newItemType
            zoteroObject["title"] = newTitle
            zoteroObject["creators"] = zoteroCreators
            zoteroObject["version"] = version

            zoteroObject = ZoteroItemSchema.sanitizeItemObject(
                zoteroObject,
                itemType: newItemType,
                explicitArxivID: explicitArxivForSanitize
            )

            let resolvedVenue = patch.venue != nil
                ? newVenue
                : (newItemType != existingItemType ? ZoteroVenue.extract(from: zoteroObject) : existingVenue)
            let resolvedExtra = CRUDHelpers.trimmedNonEmpty(zoteroObject["extra"] as? String)
            let updatedRawJSON = try StableJSON.string(from: zoteroObject, pretty: false)

            try db.execute(
                sql: """
                UPDATE items SET
                    item_type = ?, title = ?, creators_json = ?, year = ?, date_raw = ?, venue = ?,
                    doi = ?, arxiv_id = ?, url = ?, abstract = ?, extra = ?, raw_zotero_json = ?
                WHERE zotero_key = ?
                """,
                arguments: [
                    newItemType,
                    newTitle,
                    newCreatorsJSON,
                    newYear,
                    newDateRaw,
                    resolvedVenue,
                    newDOI,
                    newArxivID,
                    newURL,
                    newAbstract,
                    resolvedExtra,
                    updatedRawJSON,
                    itemKey,
                ]
            )

            try Self.refreshSearchIndex(db, itemKey: itemKey)
            try Self.markDirty(
                db,
                entityType: OutboxEntityType.item.rawValue,
                entityKey: itemKey,
                table: "items",
                payload: updatedRawJSON,
                now: now
            )
            return (itemKey, folderRelPath)
        }

        if let folderURL = try? VaultLayout(root: vaultRoot).url(relativePath: updated.folderRelPath),
           FileManager.default.fileExists(atPath: folderURL.storagePath) {
            try writeMeta(itemKey: updated.itemKey)
        }
        VaultChangeNotifier.shared.vaultDidChange()
    }

    /// Permanently deletes an item and all its child records (alias of `purgeItem(key:)`).
    public func deleteItem(key: String) throws {
        try purgeItem(key: key)
    }

    /// Updates quick reading state fields (`starred`, `read_status`, `cover_annotation_key`) and queues HLC sync.
    public func updateItemState(
        key: String,
        starred: Bool? = nil,
        readStatus: PatchField<String> = .unchanged,
        coverAnnotationKey: PatchField<String> = .unchanged
    ) throws {
        try guardProductionVault()
        let now = Int64(Date().timeIntervalSince1970)
        let updated = try database.write { db -> (itemKey: String, folderRelPath: String)? in
            guard let itemKey = try Self.resolveItemKey(key, db: db) else {
                throw LibraryError.itemNotFound(key)
            }
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT starred, read_status, cover_annotation_key, folder_rel_path, raw_zotero_json FROM items WHERE zotero_key = ?",
                arguments: [itemKey]
            ) else {
                throw LibraryError.itemNotFound(key)
            }
            let currentStarred = ((row["starred"] as Int?) ?? 0) != 0
            let currentReadStatus: String? = row["read_status"]
            let currentCover: String? = row["cover_annotation_key"]
            let folderRelPath: String = row["folder_rel_path"]
            let rawJSON: String = row["raw_zotero_json"]

            let nextStarred = starred ?? currentStarred
            let nextReadStatus: String?
            switch readStatus {
            case .unchanged:
                nextReadStatus = currentReadStatus
            case .clear:
                nextReadStatus = nil
            case .set(let raw):
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    nextReadStatus = nil
                } else {
                    guard trimmed == "inbox" || trimmed == "reading" || trimmed == "read" else {
                        throw LibraryError.invalidArgument("无效的阅读状态: \(raw)")
                    }
                    nextReadStatus = trimmed
                }
            }

            let nextCover: String?
            switch coverAnnotationKey {
            case .unchanged:
                nextCover = currentCover
            case .clear:
                nextCover = nil
            case .set(let raw):
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    nextCover = nil
                } else {
                    guard ZoteroKey.isValid(trimmed) else {
                        throw LibraryError.invalidArgument("无效的封面批注 Key: \(raw)")
                    }
                    nextCover = trimmed
                }
            }

            guard nextStarred != currentStarred || nextReadStatus != currentReadStatus || nextCover != currentCover else {
                return nil
            }
            try db.execute(
                sql: "UPDATE items SET starred = ?, read_status = ?, cover_annotation_key = ? WHERE zotero_key = ?",
                arguments: [nextStarred ? 1 : 0, nextReadStatus, nextCover, itemKey]
            )
            try Self.markDirty(
                db,
                entityType: OutboxEntityType.item.rawValue,
                entityKey: itemKey,
                table: "items",
                payload: rawJSON,
                now: now
            )
            return (itemKey, folderRelPath)
        }
        if let updated {
            if let folderURL = try? VaultLayout(root: vaultRoot).url(relativePath: updated.folderRelPath),
               FileManager.default.fileExists(atPath: folderURL.storagePath) {
                try? writeMeta(itemKey: updated.itemKey)
            }
            VaultChangeNotifier.shared.vaultDidChange()
        }
    }

    /// Moves an item to the soft-delete trash (`trashed_at = now`), preserving notes/annotations and syncing without a delete tombstone.
    public func trashItem(key: String) throws {
        try trashItems(keys: [key])
    }

    public func trashItems(keys: [String]) throws {
        try guardProductionVault()
        let cleanedKeys = CRUDHelpers.uniqueTrimmedStrings(keys)
        guard !cleanedKeys.isEmpty else { return }
        let now = Int64(Date().timeIntervalSince1970)
        let (changed, beforeLinks) = try database.write { db -> (Bool, [CollectionProjectionLink]) in
            var toTrash: [(itemKey: String, rawJSON: String)] = []
            for key in cleanedKeys {
                guard let itemKey = try Self.resolveItemKey(key, db: db) else {
                    throw LibraryError.itemNotFound(key)
                }
                guard let row = try Row.fetchOne(
                    db,
                    sql: "SELECT trashed_at, raw_zotero_json FROM items WHERE zotero_key = ?",
                    arguments: [itemKey]
                ) else { continue }
                let existingTrashed: Int64? = row["trashed_at"]
                if existingTrashed != nil { continue }
                toTrash.append((itemKey: itemKey, rawJSON: row["raw_zotero_json"]))
            }
            guard !toTrash.isEmpty else { return (false, []) }
            let before = try Self.projectionLinks(db, forItemKeys: Set(toTrash.map(\.itemKey)))
            for target in toTrash {
                try db.execute(
                    sql: "UPDATE items SET trashed_at = ? WHERE zotero_key = ?",
                    arguments: [now, target.itemKey]
                )
                try Self.markDirty(
                    db,
                    entityType: OutboxEntityType.item.rawValue,
                    entityKey: target.itemKey,
                    table: "items",
                    payload: target.rawJSON,
                    now: now
                )
            }
            return (true, before)
        }
        if changed {
            try reconcileIncrementalProjection(before: beforeLinks, after: [])
            VaultChangeNotifier.shared.vaultDidChange()
        }
    }

    /// Restores a soft-deleted item from the trash (`trashed_at = NULL`).
    public func restoreItem(key: String) throws {
        try restoreItems(keys: [key])
    }

    public func restoreItems(keys: [String]) throws {
        try guardProductionVault()
        let cleanedKeys = CRUDHelpers.uniqueTrimmedStrings(keys)
        guard !cleanedKeys.isEmpty else { return }
        let now = Int64(Date().timeIntervalSince1970)
        let (changed, afterLinks) = try database.write { db -> (Bool, [CollectionProjectionLink]) in
            var restoredKeys: Set<String> = []
            for key in cleanedKeys {
                guard let itemKey = try Self.resolveItemKey(key, db: db) else {
                    throw LibraryError.itemNotFound(key)
                }
                guard let row = try Row.fetchOne(
                    db,
                    sql: "SELECT trashed_at, raw_zotero_json FROM items WHERE zotero_key = ?",
                    arguments: [itemKey]
                ) else { continue }
                let existingTrashed: Int64? = row["trashed_at"]
                if existingTrashed == nil { continue }
                let rawJSON: String = row["raw_zotero_json"]
                try db.execute(
                    sql: "UPDATE items SET trashed_at = NULL WHERE zotero_key = ?",
                    arguments: [itemKey]
                )
                try Self.markDirty(
                    db,
                    entityType: OutboxEntityType.item.rawValue,
                    entityKey: itemKey,
                    table: "items",
                    payload: rawJSON,
                    now: now
                )
                restoredKeys.insert(itemKey)
            }
            guard !restoredKeys.isEmpty else { return (false, []) }
            let after = try Self.projectionLinks(db, forItemKeys: restoredKeys)
            return (true, after)
        }
        if changed {
            try reconcileIncrementalProjection(before: [], after: afterLinks)
            VaultChangeNotifier.shared.vaultDidChange()
        }
    }

    /// Permanently deletes multiple items from SQLite in a single transaction, moves their folders to `.quillore/trash`, and queues delete tombstones.
    public func purgeItems(keys: [String]) throws {
        try guardProductionVault()
        let cleanedKeys = CRUDHelpers.uniqueTrimmedStrings(keys)
        guard !cleanedKeys.isEmpty else { return }
        let now = Int64(Date().timeIntervalSince1970)

        struct PurgeTarget: Sendable {
            let itemKey: String
            let itemType: String
            let version: Int
            let folderRelPath: String
        }

        let (folderRelPaths, beforeLinks) = try database.write { db -> ([String], [CollectionProjectionLink]) in
            var exactByKey: [String: PurgeTarget] = [:]
            try CRUDHelpers.forEachChunk(cleanedKeys, size: Self.sqliteInChunkSize) { chunk in
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT zotero_key, item_type, version, folder_rel_path
                    FROM items
                    WHERE zotero_key IN (\(placeholders))
                    """,
                    arguments: StatementArguments(chunk)
                )
                for row in rows {
                    let itemKey: String = row["zotero_key"]
                    exactByKey[itemKey] = PurgeTarget(
                        itemKey: itemKey,
                        itemType: row["item_type"],
                        version: row["version"],
                        folderRelPath: row["folder_rel_path"]
                    )
                }
            }

            var targets: [PurgeTarget] = []
            targets.reserveCapacity(cleanedKeys.count)
            var seenResolved = Set<String>()
            for rawKey in cleanedKeys {
                let target: PurgeTarget
                if let exact = exactByKey[rawKey] {
                    target = exact
                } else {
                    guard let itemKey = try Self.resolveItemKey(rawKey, db: db),
                          let row = try Row.fetchOne(
                            db,
                            sql: "SELECT item_type, version, folder_rel_path FROM items WHERE zotero_key = ?",
                            arguments: [itemKey]
                          ) else {
                        throw LibraryError.itemNotFound(rawKey)
                    }
                    target = PurgeTarget(
                        itemKey: itemKey,
                        itemType: row["item_type"],
                        version: row["version"],
                        folderRelPath: row["folder_rel_path"]
                    )
                }
                if seenResolved.insert(target.itemKey).inserted {
                    targets.append(target)
                }
            }

            guard !targets.isEmpty else { return ([], []) }
            let resolvedItemKeys = targets.map(\.itemKey)
            let before = try Self.projectionLinks(db, forItemKeys: Set(resolvedItemKeys))

            var attachmentKeys: [String] = []
            var noteKeys: [String] = []
            var annotationKeys: [String] = []
            try CRUDHelpers.forEachChunk(resolvedItemKeys, size: Self.sqliteInChunkSize) { chunk in
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let args = StatementArguments(chunk)
                attachmentKeys.append(contentsOf: try String.fetchAll(
                    db,
                    sql: "SELECT zotero_key FROM attachments WHERE parent_item_key IN (\(placeholders))",
                    arguments: args
                ))
                noteKeys.append(contentsOf: try String.fetchAll(
                    db,
                    sql: "SELECT zotero_key FROM notes WHERE parent_item_key IN (\(placeholders))",
                    arguments: args
                ))
                annotationKeys.append(contentsOf: try String.fetchAll(
                    db,
                    sql: "SELECT zotero_key FROM annotations WHERE parent_item_key IN (\(placeholders))",
                    arguments: args
                ))
            }

            // Clean dependent rows explicitly alongside cascade constraints.
            try CRUDHelpers.forEachChunk(resolvedItemKeys, size: Self.sqliteInChunkSize) { chunk in
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let args = StatementArguments(chunk)
                try db.execute(sql: "DELETE FROM fts_items WHERE item_key IN (\(placeholders))", arguments: args)
                try db.execute(sql: "DELETE FROM chunks WHERE item_key IN (\(placeholders))", arguments: args)
            }
            try CRUDHelpers.forEachChunk(attachmentKeys, size: Self.sqliteInChunkSize) { chunk in
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                try db.execute(
                    sql: "DELETE FROM attachment_index WHERE attachment_key IN (\(placeholders))",
                    arguments: StatementArguments(chunk)
                )
            }
            try CRUDHelpers.forEachChunk(resolvedItemKeys, size: Self.sqliteInChunkSize) { chunk in
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let args = StatementArguments(chunk)
                try db.execute(sql: "DELETE FROM annotations WHERE parent_item_key IN (\(placeholders))", arguments: args)
                try db.execute(sql: "DELETE FROM notes WHERE parent_item_key IN (\(placeholders))", arguments: args)
                try db.execute(sql: "DELETE FROM attachments WHERE parent_item_key IN (\(placeholders))", arguments: args)
                try db.execute(sql: "DELETE FROM collection_items WHERE item_key IN (\(placeholders))", arguments: args)
                try db.execute(sql: "DELETE FROM item_tags WHERE item_key IN (\(placeholders))", arguments: args)
                try db.execute(sql: "DELETE FROM items WHERE zotero_key IN (\(placeholders))", arguments: args)
            }

            try db.execute(
                sql: """
                DELETE FROM tags WHERE NOT EXISTS (
                    SELECT 1 FROM item_tags WHERE tag_name = tags.name
                )
                """
            )

            // Remove any pending outbox rows for the items and their children in chunked batches.
            try CRUDHelpers.forEachChunk(resolvedItemKeys, size: Self.sqliteInChunkSize) { chunk in
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                try db.execute(
                    sql: "DELETE FROM sync_outbox WHERE entity_type = 'item' AND entity_key IN (\(placeholders))",
                    arguments: StatementArguments(chunk)
                )
            }
            try CRUDHelpers.forEachChunk(attachmentKeys, size: Self.sqliteInChunkSize) { chunk in
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                try db.execute(
                    sql: "DELETE FROM sync_outbox WHERE entity_type = 'attachment' AND entity_key IN (\(placeholders))",
                    arguments: StatementArguments(chunk)
                )
            }
            try CRUDHelpers.forEachChunk(noteKeys, size: Self.sqliteInChunkSize) { chunk in
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                try db.execute(
                    sql: "DELETE FROM sync_outbox WHERE entity_type = 'note' AND entity_key IN (\(placeholders))",
                    arguments: StatementArguments(chunk)
                )
            }
            try CRUDHelpers.forEachChunk(annotationKeys, size: Self.sqliteInChunkSize) { chunk in
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                try db.execute(
                    sql: "DELETE FROM sync_outbox WHERE entity_type = 'annotation' AND entity_key IN (\(placeholders))",
                    arguments: StatementArguments(chunk)
                )
            }

            let tombstoneStatement = try db.makeStatement(
                sql: """
                INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, payload_json, created_at)
                VALUES ('item', ?, 'delete', ?, ?, ?)
                """
            )
            for target in targets where target.version > 0 {
                let payload = try StableJSON.string(
                    from: [
                        "itemType": target.itemType,
                        "key": target.itemKey,
                        "version": target.version,
                    ],
                    pretty: false
                )
                try tombstoneStatement.execute(
                    arguments: [target.itemKey, WriteToken.make(), payload, now]
                )
            }

            return (targets.map(\.folderRelPath), before)
        }

        for folderRelPath in folderRelPaths {
            try CRUDHelpers.trashItemFolderIfInsideLibrary(vaultRoot: vaultRoot, folderRelPath: folderRelPath)
        }
        try reconcileIncrementalProjection(before: beforeLinks, after: [])
        VaultChangeNotifier.shared.vaultDidChange()
    }

    /// Purges items that have remained in soft-delete trash for more than `olderThanDays`.
    @discardableResult
    public func purgeExpiredTrash(olderThanDays: Int = 30, now: Date = Date()) throws -> Int {
        try guardProductionVault()
        let cutoff = Int64(now.timeIntervalSince1970) - Int64(max(1, olderThanDays)) * 86_400
        let expiredKeys = try database.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT zotero_key FROM items WHERE trashed_at IS NOT NULL AND trashed_at <= ?",
                arguments: [cutoff]
            )
        }
        if !expiredKeys.isEmpty {
            try purgeItems(keys: expiredKeys)
        }
        return expiredKeys.count
    }

    /// Batch updates collections and tags for multiple items in a single transaction.
    public func batchOrganize(
        itemKeys: [String],
        addCollections: [String] = [],
        removeCollections: [String] = [],
        addTags: [String] = [],
        removeTags: [String] = []
    ) throws {
        try guardProductionVault()
        let targetKeys = CRUDHelpers.uniqueTrimmedStrings(itemKeys)
        guard !targetKeys.isEmpty else { return }
        let addCols = CRUDHelpers.uniqueTrimmedStrings(addCollections)
        let rmCols = CRUDHelpers.uniqueTrimmedStrings(removeCollections)
        let addTagNames = CRUDHelpers.uniqueTrimmedStrings(addTags)
        let rmTagNames = CRUDHelpers.uniqueTrimmedStrings(removeTags)
        guard !addCols.isEmpty || !rmCols.isEmpty || !addTagNames.isEmpty || !rmTagNames.isEmpty else { return }

        let now = Int64(Date().timeIntervalSince1970)
        let outcome = try database.write { db -> (
            affected: [(itemKey: String, folderRelPath: String)],
            collectionsChanged: Bool,
            beforeLinks: [CollectionProjectionLink],
            afterLinks: [CollectionProjectionLink]
        ) in
            let resolvedAddCols = try addCols.map { try Self.resolveCollectionKey($0, db: db) }
            let resolvedRmCols = try rmCols.map { try Self.resolveCollectionKey($0, db: db) }
            let hasCollectionMutations = !resolvedAddCols.isEmpty || !resolvedRmCols.isEmpty

            var resolvedItems: [(itemKey: String, folderRelPath: String)] = []
            resolvedItems.reserveCapacity(targetKeys.count)
            for rawKey in targetKeys {
                guard let itemKey = try Self.resolveItemKey(rawKey, db: db) else {
                    throw LibraryError.itemNotFound(rawKey)
                }
                guard let folderRelPath = try String.fetchOne(
                    db,
                    sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?",
                    arguments: [itemKey]
                ) else { continue }
                resolvedItems.append((itemKey, folderRelPath))
            }

            let allResolvedKeys = Set(resolvedItems.map(\.itemKey))
            let beforeLinks: [CollectionProjectionLink] = hasCollectionMutations
                ? try Self.projectionLinks(db, forItemKeys: allResolvedKeys)
                : []

            var changedItems: [(String, String)] = []
            var collectionsChanged = false

            for (itemKey, folderRelPath) in resolvedItems {
                var changed = false

                for colKey in resolvedAddCols {
                    let count = try Int.fetchOne(
                        db,
                        sql: "SELECT COUNT(*) FROM collection_items WHERE collection_key = ? AND item_key = ?",
                        arguments: [colKey, itemKey]
                    ) ?? 0
                    if count == 0 {
                        try db.execute(
                            sql: "INSERT INTO collection_items (collection_key, item_key) VALUES (?, ?)",
                            arguments: [colKey, itemKey]
                        )
                        changed = true
                        collectionsChanged = true
                    }
                }
                for colKey in resolvedRmCols {
                    try db.execute(
                        sql: "DELETE FROM collection_items WHERE collection_key = ? AND item_key = ?",
                        arguments: [colKey, itemKey]
                    )
                    if db.changesCount > 0 {
                        changed = true
                        collectionsChanged = true
                    }
                }
                for tag in addTagNames {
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
                for tag in rmTagNames {
                    try db.execute(
                        sql: "DELETE FROM item_tags WHERE item_key = ? AND tag_name = ?",
                        arguments: [itemKey, tag]
                    )
                    if db.changesCount > 0 { changed = true }
                }
                if changed {
                    try Self.syncItemSnapshot(db, itemKey: itemKey)
                    try Self.refreshSearchIndex(db, itemKey: itemKey)
                    let payload = try String.fetchOne(
                        db,
                        sql: "SELECT raw_zotero_json FROM items WHERE zotero_key = ?",
                        arguments: [itemKey]
                    ) ?? "{}"
                    try Self.markDirty(
                        db,
                        entityType: OutboxEntityType.item.rawValue,
                        entityKey: itemKey,
                        table: "items",
                        payload: payload,
                        now: now
                    )
                    changedItems.append((itemKey, folderRelPath))
                }
            }
            if !rmTagNames.isEmpty {
                try db.execute(sql: "DELETE FROM tags WHERE NOT EXISTS (SELECT 1 FROM item_tags WHERE tag_name = tags.name)")
            }
            let afterLinks: [CollectionProjectionLink] = collectionsChanged
                ? try Self.projectionLinks(db, forItemKeys: allResolvedKeys)
                : []
            return (changedItems, collectionsChanged, beforeLinks, afterLinks)
        }

        if !outcome.affected.isEmpty {
            for (itemKey, folderRelPath) in outcome.affected {
                if let folderURL = try? VaultLayout(root: vaultRoot).url(relativePath: folderRelPath),
                   FileManager.default.fileExists(atPath: folderURL.storagePath) {
                    try? writeMeta(itemKey: itemKey)
                }
            }
            if outcome.collectionsChanged {
                try reconcileIncrementalProjection(before: outcome.beforeLinks, after: outcome.afterLinks)
            }
            VaultChangeNotifier.shared.vaultDidChange()
        }
    }

    /// Renames a tag across the entire library, merging cleanly into `to` if it already exists.
    public func renameTag(from oldTag: String, to newTag: String) throws {
        try guardProductionVault()
        let source = oldTag.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = newTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty, !target.isEmpty else {
            throw LibraryError.invalidArgument("标签名称不能为空")
        }
        guard source != target else { return }

        let now = Int64(Date().timeIntervalSince1970)
        let affected = try database.write { db -> [(itemKey: String, folderRelPath: String)] in
            let itemRows = try Row.fetchAll(
                db,
                sql: """
                SELECT it.item_key, it.tag_type, i.folder_rel_path
                FROM item_tags it
                JOIN items i ON i.zotero_key = it.item_key
                WHERE it.tag_name = ?
                """,
                arguments: [source]
            )
            guard !itemRows.isEmpty else {
                try db.execute(sql: "DELETE FROM tags WHERE name = ?", arguments: [source])
                return []
            }
            try db.execute(sql: "INSERT OR IGNORE INTO tags (name) VALUES (?)", arguments: [target])
            var updated: [(String, String)] = []
            for row in itemRows {
                let itemKey: String = row["item_key"]
                let tagType: Int = row["tag_type"]
                let folderRelPath: String = row["folder_rel_path"]
                try db.execute(
                    sql: "INSERT OR IGNORE INTO item_tags (item_key, tag_name, tag_type) VALUES (?, ?, ?)",
                    arguments: [itemKey, target, tagType]
                )
                try db.execute(
                    sql: "DELETE FROM item_tags WHERE item_key = ? AND tag_name = ?",
                    arguments: [itemKey, source]
                )
                try Self.syncItemSnapshot(db, itemKey: itemKey)
                try Self.refreshSearchIndex(db, itemKey: itemKey)
                let payload = try String.fetchOne(
                    db,
                    sql: "SELECT raw_zotero_json FROM items WHERE zotero_key = ?",
                    arguments: [itemKey]
                ) ?? "{}"
                try Self.markDirty(
                    db,
                    entityType: OutboxEntityType.item.rawValue,
                    entityKey: itemKey,
                    table: "items",
                    payload: payload,
                    now: now
                )
                updated.append((itemKey, folderRelPath))
            }
            try db.execute(sql: "DELETE FROM tags WHERE name = ? AND NOT EXISTS (SELECT 1 FROM item_tags WHERE tag_name = tags.name)", arguments: [source])
            return updated
        }

        if !affected.isEmpty {
            for (itemKey, folderRelPath) in affected {
                if let folderURL = try? VaultLayout(root: vaultRoot).url(relativePath: folderRelPath),
                   FileManager.default.fileExists(atPath: folderURL.storagePath) {
                    try? writeMeta(itemKey: itemKey)
                }
            }
            VaultChangeNotifier.shared.vaultDidChange()
        }
    }

    /// Removes a tag from all items in the library and deletes the tag record.
    public func deleteTag(_ tag: String) throws {
        try guardProductionVault()
        let cleaned = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            throw LibraryError.invalidArgument("标签名称不能为空")
        }

        let now = Int64(Date().timeIntervalSince1970)
        let affected = try database.write { db -> [(itemKey: String, folderRelPath: String)] in
            let itemRows = try Row.fetchAll(
                db,
                sql: """
                SELECT it.item_key, i.folder_rel_path
                FROM item_tags it
                JOIN items i ON i.zotero_key = it.item_key
                WHERE it.tag_name = ?
                """,
                arguments: [cleaned]
            )
            try db.execute(sql: "DELETE FROM item_tags WHERE tag_name = ?", arguments: [cleaned])
            try db.execute(sql: "DELETE FROM tags WHERE name = ?", arguments: [cleaned])

            var updated: [(String, String)] = []
            for row in itemRows {
                let itemKey: String = row["item_key"]
                let folderRelPath: String = row["folder_rel_path"]
                try Self.syncItemSnapshot(db, itemKey: itemKey)
                try Self.refreshSearchIndex(db, itemKey: itemKey)
                let payload = try String.fetchOne(
                    db,
                    sql: "SELECT raw_zotero_json FROM items WHERE zotero_key = ?",
                    arguments: [itemKey]
                ) ?? "{}"
                try Self.markDirty(
                    db,
                    entityType: OutboxEntityType.item.rawValue,
                    entityKey: itemKey,
                    table: "items",
                    payload: payload,
                    now: now
                )
                updated.append((itemKey, folderRelPath))
            }
            return updated
        }

        if !affected.isEmpty {
            for (itemKey, folderRelPath) in affected {
                if let folderURL = try? VaultLayout(root: vaultRoot).url(relativePath: folderRelPath),
                   FileManager.default.fileExists(atPath: folderURL.storagePath) {
                    try? writeMeta(itemKey: itemKey)
                }
            }
            VaultChangeNotifier.shared.vaultDidChange()
        }
    }

    /// Permanently deletes an item and all its child records, trashes its vault folder, reprojects collections, and updates sync_outbox.
    public func purgeItem(key: String) throws {
        try guardProductionVault()
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LibraryError.itemNotFound(key)
        }
        try purgeItems(keys: [trimmed])
    }

    /// Maximum size accepted for imported local file attachments (200 MB).
    public static let maxAttachmentFileBytes: Int64 = 200 * 1024 * 1024

    /// Copies a local PDF into the item's folder, records its attachment row, and queues a Zotero attachment upsert.
    public func attachLocalPDF(itemKey: String, sourceURL: URL) throws -> String {
        try attachLocalFile(itemKey: itemKey, sourceURL: sourceURL, title: nil)
    }

    /// Copies any local file (PDF, slides, images, archives, etc.) into the item's folder,
    /// records its attachment row, and queues an attachment upsert for cloud sync.
    public func attachLocalFile(
        itemKey: String,
        sourceURL: URL,
        title: String? = nil,
        projectSymlinks: Bool = true
    ) throws -> String {
        try guardProductionVault()
        guard sourceURL.isFileURL else {
            throw LibraryError.invalidArgument("无效的本地文件路径")
        }
        var isDirectory: ObjCBool = false
        let sourcePath = sourceURL.storagePath
        guard FileManager.default.fileExists(atPath: sourcePath, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              FileManager.default.isReadableFile(atPath: sourcePath) else {
            throw LibraryError.invalidArgument("找不到或无法读取指定的本地文件")
        }

        let sourceAttrs = try FileManager.default.attributesOfItem(atPath: sourcePath)
        let sourceSize = (sourceAttrs[.size] as? NSNumber)?.int64Value ?? 0
        if sourceSize > Self.maxAttachmentFileBytes {
            let mb = sourceSize / (1024 * 1024)
            throw LibraryError.invalidArgument("单个附件不能超过 200 MB（当前约 \(mb) MB）")
        }

        let contentType = CRUDHelpers.inferredContentType(for: sourceURL)
        let isPDFFile = LibraryStore.isPDF(contentType: contentType, filename: sourceURL.lastPathComponent)

        let context = try database.read { db -> (itemKey: String, folderRelPath: String, existingFilenames: Set<String>, attachmentKey: String) in
            guard let resolvedItemKey = try Self.resolveItemKey(itemKey, db: db) else {
                throw LibraryError.itemNotFound(itemKey)
            }
            guard let folderRelPath = try String.fetchOne(
                db,
                sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?",
                arguments: [resolvedItemKey]
            ) else {
                throw LibraryError.itemNotFound(itemKey)
            }
            let existing = try String.fetchAll(
                db,
                sql: "SELECT filename FROM attachments WHERE parent_item_key = ?",
                arguments: [resolvedItemKey]
            )
            let newKey = try CRUDHelpers.allocateUniqueKey(db)
            return (resolvedItemKey, folderRelPath, Set(existing.map { $0.lowercased() }), newKey)
        }

        let folderURL = try VaultLayout(root: vaultRoot).url(relativePath: context.folderRelPath)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)

        let destinationFilename = isPDFFile
            ? CRUDHelpers.choosePDFFilename(
                sourceURL: sourceURL,
                attachmentKey: context.attachmentKey,
                folderURL: folderURL,
                existingLowercased: context.existingFilenames
            )
            : CRUDHelpers.chooseAttachmentFilename(
                sourceURL: sourceURL,
                attachmentKey: context.attachmentKey,
                folderURL: folderURL,
                existingLowercased: context.existingFilenames
            )
        let destinationURL = folderURL.appendingPathComponent(destinationFilename)

        if sourceURL.standardizedFileURL.storagePath != destinationURL.standardizedFileURL.storagePath {
            let partialURL = folderURL.appendingPathComponent(".\(destinationFilename).\(UUID().uuidString).partial")
            defer {
                if FileManager.default.fileExists(atPath: partialURL.storagePath) {
                    try? FileManager.default.removeItem(at: partialURL)
                }
            }
            try FileManager.default.copyItem(at: sourceURL, to: partialURL)
            try FileManager.default.moveItem(at: partialURL, to: destinationURL)
        }

        let sha256 = try ContentHash.sha256Hex(file: destinationURL)
        let attributes = try FileManager.default.attributesOfItem(atPath: destinationURL.storagePath)
        let sizeBytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let pageCount: Int? = isPDFFile ? {
            let rawPages = PDFDocument(url: destinationURL)?.pageCount
            return (rawPages ?? 0) > 0 ? rawPages : nil
        }() : nil

        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawName = sourceURL.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachmentTitle = !trimmedTitle.isEmpty ? trimmedTitle : (rawName.isEmpty ? destinationFilename : rawName)
        let relPath = "\(context.folderRelPath)/\(destinationFilename)"
        let now = Int64(Date().timeIntervalSince1970)

        let payloadObject: [String: Any] = [
            "collections": [String](),
            "contentType": contentType,
            "filename": destinationFilename,
            "itemType": "attachment",
            "key": context.attachmentKey,
            "linkMode": "imported_file",
            "parentItem": context.itemKey,
            "relations": [String: String](),
            "tags": [Any](),
            "title": attachmentTitle,
            "version": 0,
        ]
        let payload = try StableJSON.string(from: payloadObject, pretty: false)

        let shouldProject = isPDFFile && projectSymlinks
        let projectionDiff: (before: [CollectionProjectionLink], after: [CollectionProjectionLink])
        do {
            projectionDiff = try database.write { db in
                let before = shouldProject
                    ? try Self.projectionLinks(db, forItemKeys: [context.itemKey])
                    : []
                try db.execute(
                    sql: """
                    INSERT INTO attachments (
                        zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes,
                        page_count, local_state, zotero_link_mode, version, sync_state, updated_at, title, url
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'present', 'imported_file', 0, 'dirty', ?, ?, NULL)
                    """,
                    arguments: [
                        context.attachmentKey,
                        context.itemKey,
                        destinationFilename,
                        contentType,
                        relPath,
                        sha256,
                        sizeBytes,
                        pageCount,
                        now,
                        attachmentTitle,
                    ]
                )
                try Self.markDirty(
                    db,
                    entityType: OutboxEntityType.attachment.rawValue,
                    entityKey: context.attachmentKey,
                    table: "attachments",
                    payload: payload,
                    now: now
                )
                let after = shouldProject
                    ? try Self.projectionLinks(db, forItemKeys: [context.itemKey])
                    : []
                return (before, after)
            }
        } catch {
            if sourceURL.standardizedFileURL.storagePath != destinationURL.standardizedFileURL.storagePath {
                try? FileManager.default.removeItem(at: destinationURL)
            }
            throw error
        }

        try writeMeta(itemKey: context.itemKey)
        if shouldProject {
            try reconcileIncrementalProjection(before: projectionDiff.before, after: projectionDiff.after)
        }
        VaultChangeNotifier.shared.vaultDidChange()
        return context.attachmentKey
    }

    /// Attaches an external web URL (`linked_url`) to an item and queues metadata sync.
    public func addLinkAttachment(itemKey: String, url rawURL: String, title: String? = nil) throws -> String {
        try guardProductionVault()
        guard let parsed = ExternalURLPolicy.webURL(rawURL),
              let host = parsed.host else {
            throw LibraryError.invalidArgument("请输入有效的 http:// 或 https:// 链接")
        }
        let normalizedURL = parsed.absoluteString
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedTitle = !trimmedTitle.isEmpty ? trimmedTitle : host
        let now = Int64(Date().timeIntervalSince1970)

        let created = try database.write { db -> (itemKey: String, attachmentKey: String) in
            guard let resolvedItemKey = try Self.resolveItemKey(itemKey, db: db) else {
                throw LibraryError.itemNotFound(itemKey)
            }
            let attachmentKey = try CRUDHelpers.allocateUniqueKey(db)
            let payloadObject: [String: Any] = [
                "collections": [String](),
                "contentType": "text/uri-list",
                "itemType": "attachment",
                "key": attachmentKey,
                "linkMode": "linked_url",
                "parentItem": resolvedItemKey,
                "relations": [String: String](),
                "tags": [Any](),
                "title": resolvedTitle,
                "url": normalizedURL,
                "version": 0,
            ]
            let payload = try StableJSON.string(from: payloadObject, pretty: false)
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes,
                    page_count, local_state, zotero_link_mode, version, sync_state, updated_at, title, url
                ) VALUES (?, ?, '', 'text/uri-list', '', NULL, NULL, NULL, 'present', 'linked_url', 0, 'dirty', ?, ?, ?)
                """,
                arguments: [
                    attachmentKey,
                    resolvedItemKey,
                    now,
                    resolvedTitle,
                    normalizedURL,
                ]
            )
            try Self.markDirty(
                db,
                entityType: OutboxEntityType.attachment.rawValue,
                entityKey: attachmentKey,
                table: "attachments",
                payload: payload,
                now: now
            )
            return (resolvedItemKey, attachmentKey)
        }

        try writeMeta(itemKey: created.itemKey)
        VaultChangeNotifier.shared.vaultDidChange()
        return created.attachmentKey
    }

    /// Updates an attachment's display title without renaming the underlying file on disk.
    public func renameAttachment(attachmentKey: String, title: String) throws {
        try guardProductionVault()
        let trimmedKey = attachmentKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw LibraryError.invalidArgument("请指定附件")
        }
        guard !trimmedTitle.isEmpty else {
            throw LibraryError.invalidArgument("附件名称不能为空")
        }
        let now = Int64(Date().timeIntervalSince1970)

        let parentItemKey = try database.write { db -> String in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT parent_item_key, filename, content_type, zotero_link_mode, url, version
                FROM attachments WHERE zotero_key = ?
                """,
                arguments: [trimmedKey]
            ) else {
                throw LibraryError.invalidArgument("找不到这个附件")
            }
            let parentKey: String = row["parent_item_key"]
            let filename: String = row["filename"]
            let contentType: String = row["content_type"]
            let linkMode: String = row["zotero_link_mode"]
            let url: String? = row["url"]
            let version: Int = row["version"]

            var payloadObject: [String: Any] = [
                "collections": [String](),
                "contentType": contentType,
                "itemType": "attachment",
                "key": trimmedKey,
                "linkMode": linkMode,
                "parentItem": parentKey,
                "relations": [String: String](),
                "tags": [Any](),
                "title": trimmedTitle,
                "version": version,
            ]
            if !filename.isEmpty { payloadObject["filename"] = filename }
            if let url, !url.isEmpty { payloadObject["url"] = url }
            let payload = try StableJSON.string(from: payloadObject, pretty: false)

            try db.execute(
                sql: "UPDATE attachments SET title = ?, updated_at = ? WHERE zotero_key = ?",
                arguments: [trimmedTitle, now, trimmedKey]
            )
            try Self.markDirty(
                db,
                entityType: OutboxEntityType.attachment.rawValue,
                entityKey: trimmedKey,
                table: "attachments",
                payload: payload,
                now: now
            )
            return parentKey
        }

        try writeMeta(itemKey: parentItemKey)
        VaultChangeNotifier.shared.vaultDidChange()
    }

    /// Sets a PDF attachment belonging to `itemKey` as the item's explicit primary PDF.
    public func setPrimaryAttachment(itemKey: String, attachmentKey: String) throws {
        try guardProductionVault()
        let trimmedAtt = attachmentKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAtt.isEmpty else {
            throw LibraryError.invalidArgument("请指定附件")
        }
        let now = Int64(Date().timeIntervalSince1970)

        let primaryResult = try database.write { db -> (
            itemKey: String,
            beforeLinks: [CollectionProjectionLink],
            afterLinks: [CollectionProjectionLink]
        ) in
            guard let itemKeyResolved = try Self.resolveItemKey(itemKey, db: db) else {
                throw LibraryError.itemNotFound(itemKey)
            }
            guard let attRow = try Row.fetchOne(
                db,
                sql: "SELECT parent_item_key, filename, content_type FROM attachments WHERE zotero_key = ?",
                arguments: [trimmedAtt]
            ) else {
                throw LibraryError.invalidArgument("找不到这个附件")
            }
            let parent: String = attRow["parent_item_key"]
            let filename: String = attRow["filename"]
            let contentType: String = attRow["content_type"]
            guard parent == itemKeyResolved else {
                throw LibraryError.invalidArgument("该附件不属于当前文献")
            }
            guard LibraryStore.isPDF(contentType: contentType, filename: filename) else {
                throw LibraryError.invalidArgument("只有 PDF 附件可以设为主附件")
            }
            guard let rawJSON = try String.fetchOne(
                db,
                sql: "SELECT raw_zotero_json FROM items WHERE zotero_key = ?",
                arguments: [itemKeyResolved]
            ) else {
                throw LibraryError.itemNotFound(itemKeyResolved)
            }
            let before = try Self.projectionLinks(db, forItemKeys: [itemKeyResolved])
            try db.execute(
                sql: "UPDATE items SET primary_attachment_key = ?, updated_at = ? WHERE zotero_key = ?",
                arguments: [trimmedAtt, now, itemKeyResolved]
            )
            try Self.markDirty(
                db,
                entityType: OutboxEntityType.item.rawValue,
                entityKey: itemKeyResolved,
                table: "items",
                payload: rawJSON,
                now: now
            )
            let after = try Self.projectionLinks(db, forItemKeys: [itemKeyResolved])
            return (itemKeyResolved, before, after)
        }

        try writeMeta(itemKey: primaryResult.itemKey)
        try reconcileIncrementalProjection(before: primaryResult.beforeLinks, after: primaryResult.afterLinks)
        VaultChangeNotifier.shared.vaultDidChange()
    }

    /// Deletes an attachment, trashes its local file if present, cleans child rows, and updates sync_outbox.
    public func deleteAttachment(attachmentKey: String) throws {
        try guardProductionVault()
        let trimmed = attachmentKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LibraryError.invalidArgument("请指定附件")
        }
        let now = Int64(Date().timeIntervalSince1970)

        let deleted = try database.write { db -> (
            parentItemKey: String,
            relPath: String,
            isPDF: Bool,
            beforeLinks: [CollectionProjectionLink],
            afterLinks: [CollectionProjectionLink]
        ) in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT parent_item_key, rel_path, version, filename, content_type FROM attachments WHERE zotero_key = ?",
                arguments: [trimmed]
            ) else {
                throw LibraryError.invalidArgument("找不到这个附件")
            }
            let parentItemKey: String = row["parent_item_key"]
            let relPath: String = row["rel_path"]
            let version: Int = row["version"]
            let filename: String = row["filename"]
            let contentType: String = row["content_type"]
            let isPDF = !relPath.isEmpty && Self.isPDF(contentType: contentType, filename: filename)
            let beforeLinks = isPDF ? try Self.projectionLinks(db, forItemKeys: [parentItemKey]) : []

            let annotationKeys = try String.fetchAll(
                db,
                sql: "SELECT zotero_key FROM annotations WHERE attachment_key = ?",
                arguments: [trimmed]
            )

            try db.execute(sql: "DELETE FROM attachment_index WHERE attachment_key = ?", arguments: [trimmed])
            try db.execute(sql: "DELETE FROM chunks WHERE attachment_key = ?", arguments: [trimmed])
            try db.execute(sql: "DELETE FROM annotations WHERE attachment_key = ?", arguments: [trimmed])
            try db.execute(sql: "DELETE FROM attachments WHERE zotero_key = ?", arguments: [trimmed])

            if try db.columns(in: "items").contains(where: { $0.name == "primary_attachment_key" }),
               let parentRow = try Row.fetchOne(
                   db,
                   sql: "SELECT primary_attachment_key, raw_zotero_json FROM items WHERE zotero_key = ?",
                   arguments: [parentItemKey]
               ),
               (parentRow["primary_attachment_key"] as String?) == trimmed {
                let parentRaw: String = parentRow["raw_zotero_json"]
                try db.execute(
                    sql: "UPDATE items SET primary_attachment_key = NULL, updated_at = ? WHERE zotero_key = ?",
                    arguments: [now, parentItemKey]
                )
                try Self.markDirty(
                    db,
                    entityType: OutboxEntityType.item.rawValue,
                    entityKey: parentItemKey,
                    table: "items",
                    payload: parentRaw,
                    now: now
                )
            }

            for annotationKey in annotationKeys {
                try db.execute(
                    sql: "DELETE FROM sync_outbox WHERE entity_type = 'annotation' AND entity_key = ?",
                    arguments: [annotationKey]
                )
            }
            try db.execute(
                sql: "DELETE FROM sync_outbox WHERE entity_type = 'attachment' AND entity_key = ?",
                arguments: [trimmed]
            )

            if version > 0 {
                let payload = try StableJSON.string(
                    from: [
                        "itemType": "attachment",
                        "key": trimmed,
                        "version": version,
                    ],
                    pretty: false
                )
                try db.execute(
                    sql: """
                    INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, payload_json, created_at)
                    VALUES ('attachment', ?, 'delete', ?, ?, ?)
                    """,
                    arguments: [trimmed, WriteToken.make(), payload, now]
                )
            }

            let afterLinks = isPDF ? try Self.projectionLinks(db, forItemKeys: [parentItemKey]) : []
            return (parentItemKey, relPath, isPDF, beforeLinks, afterLinks)
        }

        if !deleted.relPath.isEmpty,
           case .allowed(let fileURL) = PDFByteRange.resolve(vaultRoot: vaultRoot, relativePath: deleted.relPath),
           FileManager.default.fileExists(atPath: fileURL.storagePath) {
            try CRUDHelpers.trashOrRemove(at: fileURL)
        }

        if let folderRelPath = try? database.read({ db in
            try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [deleted.parentItemKey])
        }), let folderURL = try? VaultLayout(root: vaultRoot).url(relativePath: folderRelPath),
           FileManager.default.fileExists(atPath: folderURL.storagePath) {
            try writeMeta(itemKey: deleted.parentItemKey)
        }
        if deleted.isPDF {
            try reconcileIncrementalProjection(before: deleted.beforeLinks, after: deleted.afterLinks)
        }
        VaultChangeNotifier.shared.vaultDidChange()
    }

    /// Resolves an attachment's local file URL inside `vaultRoot` via `PDFByteRange.resolve` if it exists on disk.
    public func attachmentFileURL(attachmentKey: String) throws -> URL? {
        let trimmed = attachmentKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let relPath: String? = try database.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT rel_path FROM attachments WHERE zotero_key = ?",
                arguments: [trimmed]
            )
        }
        guard let relPath, !relPath.isEmpty else { return nil }
        guard case .allowed(let resolved) = PDFByteRange.resolve(vaultRoot: vaultRoot, relativePath: relPath) else {
            return nil
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.storagePath, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return nil
        }
        return resolved
    }

    /// Resolves an item's local vault folder URL inside `vaultRoot` if it exists on disk.
    public func itemFolderURL(itemKey: String) throws -> URL? {
        let trimmed = itemKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let folderRelPath: String? = try database.read { db in
            guard let resolvedKey = try Self.resolveItemKey(trimmed, db: db) else { return nil }
            return try String.fetchOne(
                db,
                sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?",
                arguments: [resolvedKey]
            )
        }
        guard let folderRelPath, !folderRelPath.isEmpty else { return nil }
        let url = try VaultLayout(root: vaultRoot).url(relativePath: folderRelPath)
        guard FileManager.default.fileExists(atPath: url.storagePath) else { return nil }
        return url
    }

    /// Creates a new collection (optionally under `parentKey`) and queues a Zotero upsert.
    public func createCollection(name: String, parentKey: String?) throws -> CreatedCollectionInfo {
        try guardProductionVault()
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw LibraryError.invalidArgument("分类名称不能为空")
        }
        let now = Int64(Date().timeIntervalSince1970)

        let info = try database.write { db -> CreatedCollectionInfo in
            let resolvedParentKey: String?
            if let rawParent = parentKey?.trimmingCharacters(in: .whitespacesAndNewlines), !rawParent.isEmpty {
                guard let found = try String.fetchOne(
                    db,
                    sql: "SELECT zotero_key FROM collections WHERE zotero_key = ? COLLATE NOCASE",
                    arguments: [rawParent]
                ) else {
                    throw LibraryError.collectionNotFound(rawParent)
                }
                resolvedParentKey = found
            } else {
                resolvedParentKey = nil
            }

            let key = try CRUDHelpers.allocateUniqueKey(db)
            let parentValue: Any = resolvedParentKey ?? false
            let payloadObject: [String: Any] = [
                "key": key,
                "name": trimmedName,
                "parentCollection": parentValue,
                "relations": [String: String](),
                "version": 0,
            ]
            let payload = try StableJSON.string(from: payloadObject, pretty: false)

            try db.execute(
                sql: """
                INSERT INTO collections (
                    zotero_key, parent_key, name, version, sync_state, last_synced_json, updated_at
                ) VALUES (?, ?, ?, 0, 'dirty', NULL, ?)
                """,
                arguments: [key, resolvedParentKey, trimmedName, now]
            )
            try Self.markDirty(
                db,
                entityType: OutboxEntityType.collection.rawValue,
                entityKey: key,
                table: "collections",
                payload: payload,
                now: now
            )

            return CreatedCollectionInfo(key: key, name: trimmedName, parentKey: resolvedParentKey)
        }

        VaultChangeNotifier.shared.vaultDidChange()
        return info
    }

    /// Renames an existing collection, updates affected symlinks, and queues a Zotero upsert preserving version and parentCollection.
    public func renameCollection(key: String, name: String) throws {
        try guardProductionVault()
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw LibraryError.collectionNotFound(key)
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw LibraryError.invalidArgument("分类名称不能为空")
        }
        let now = Int64(Date().timeIntervalSince1970)

        let (beforeLinks, afterLinks) = try database.write { db -> ([CollectionProjectionLink], [CollectionProjectionLink]) in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT zotero_key, parent_key, version FROM collections WHERE zotero_key = ? COLLATE NOCASE",
                arguments: [trimmedKey]
            ) else {
                throw LibraryError.collectionNotFound(key)
            }
            let resolvedKey: String = row["zotero_key"]
            let parentKey: String? = row["parent_key"]
            let version: Int = row["version"]

            let allCollections = try Self.fetchCollections(db)
            var childrenByParent: [String: [String]] = [:]
            for col in allCollections {
                if let p = col.parentKey {
                    childrenByParent[p, default: []].append(col.key)
                }
            }
            var subtreeKeys = Set<String>()
            var stack = [resolvedKey]
            while let current = stack.popLast() {
                guard subtreeKeys.insert(current).inserted else { continue }
                stack.append(contentsOf: childrenByParent[current] ?? [])
            }

            let affectedItemKeys = try Self.itemKeys(inCollectionKeys: subtreeKeys, db: db)
            let before = try Self.projectionLinks(db, forItemKeys: affectedItemKeys)

            let parentValue: Any = parentKey ?? false
            let payloadObject: [String: Any] = [
                "key": resolvedKey,
                "name": trimmedName,
                "parentCollection": parentValue,
                "relations": [String: String](),
                "version": version,
            ]
            let payload = try StableJSON.string(from: payloadObject, pretty: false)

            try db.execute(
                sql: "UPDATE collections SET name = ? WHERE zotero_key = ?",
                arguments: [trimmedName, resolvedKey]
            )
            try Self.markDirty(
                db,
                entityType: OutboxEntityType.collection.rawValue,
                entityKey: resolvedKey,
                table: "collections",
                payload: payload,
                now: now
            )

            let after = try Self.projectionLinks(db, forItemKeys: affectedItemKeys)
            return (before, after)
        }

        try reconcileIncrementalProjection(before: beforeLinks, after: afterLinks)
        VaultChangeNotifier.shared.vaultDidChange()
    }

    /// Deletes a collection and all its descendants (items remain in library), updates affected symlinks, and updates sync_outbox.
    public func deleteCollection(key: String) throws {
        try guardProductionVault()
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw LibraryError.collectionNotFound(key)
        }
        let now = Int64(Date().timeIntervalSince1970)

        let (beforeLinks, afterLinks) = try database.write { db -> ([CollectionProjectionLink], [CollectionProjectionLink]) in
            guard let rootKey = try String.fetchOne(
                db,
                sql: "SELECT zotero_key FROM collections WHERE zotero_key = ? COLLATE NOCASE",
                arguments: [trimmedKey]
            ) else {
                throw LibraryError.collectionNotFound(key)
            }

            let rows = try Row.fetchAll(db, sql: "SELECT zotero_key, parent_key, version FROM collections")
            var childrenByParent: [String: [String]] = [:]
            var versionsByKey: [String: Int] = [:]
            for row in rows {
                let colKey: String = row["zotero_key"]
                let parentKey: String? = row["parent_key"]
                let version: Int = row["version"]
                versionsByKey[colKey] = version
                if let parentKey {
                    childrenByParent[parentKey, default: []].append(colKey)
                }
            }

            var toDelete: [String] = []
            var visited = Set<String>()
            var stack = [rootKey]
            while let current = stack.popLast() {
                guard visited.insert(current).inserted else { continue }
                toDelete.append(current)
                stack.append(contentsOf: childrenByParent[current] ?? [])
            }

            let affectedItemKeys = try Self.itemKeys(inCollectionKeys: Set(toDelete), db: db)
            let before = try Self.projectionLinks(db, forItemKeys: affectedItemKeys)

            // Delete leaves first so parent_key references unwind cleanly.
            for colKey in toDelete.reversed() {
                try db.execute(
                    sql: "DELETE FROM collection_items WHERE collection_key = ?",
                    arguments: [colKey]
                )
                try db.execute(
                    sql: "DELETE FROM collections WHERE zotero_key = ?",
                    arguments: [colKey]
                )
                try db.execute(
                    sql: "DELETE FROM sync_outbox WHERE entity_type = 'collection' AND entity_key = ?",
                    arguments: [colKey]
                )
                let version = versionsByKey[colKey] ?? 0
                if version > 0 {
                    let payload = try StableJSON.string(
                        from: [
                            "key": colKey,
                            "version": version,
                        ],
                        pretty: false
                    )
                    try db.execute(
                        sql: """
                        INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, payload_json, created_at)
                        VALUES ('collection', ?, 'delete', ?, ?, ?)
                        """,
                        arguments: [colKey, WriteToken.make(), payload, now]
                    )
                }
            }

            let after = try Self.projectionLinks(db, forItemKeys: affectedItemKeys)
            return (before, after)
        }

        try reconcileIncrementalProjection(before: beforeLinks, after: afterLinks)
        VaultChangeNotifier.shared.vaultDidChange()
    }

    /// Unified ingest entry point for DOI, arXiv ID, URL, or local PDF path.
    public static func ingestSourceIntoVault(
        vaultRoot: URL,
        source: String,
        collectionKeys: [String],
        tags: [String],
        allowLocalFiles: Bool = true
    ) async throws -> IngestedItemSummary {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        try VaultWriteGuard.refuse(vaultRoot)

        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LibraryError.invalidArgument("请输入 DOI、arXiv ID、URL 或本地 PDF 路径")
        }

        let parsedSource = try IngestSource.parse(trimmed, allowLocalFiles: allowLocalFiles)
        let service = IngestService(transport: URLSessionHTTPTransport(hostValidator: .live))
        let candidate = try await service.fetch(parsedSource)

        var downloadedURL: URL?
        if case .remote(let remote) = candidate.pdf {
            let tmpDir = vaultRoot
                .appendingPathComponent(".quillore", isDirectory: true)
                .appendingPathComponent("tmp", isDirectory: true)
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            let destination = tmpDir.appendingPathComponent("\(UUID().uuidString).pdf")
            let downloaded = try await service.downloadPDF(from: remote, to: destination)
            downloadedURL = downloaded.url
        }
        defer {
            if let downloadedURL {
                try? FileManager.default.removeItem(at: downloadedURL)
            }
        }

        let localPDF: URL?
        if let downloadedURL {
            localPDF = downloadedURL
        } else if case .local(let url) = candidate.pdf {
            localPDF = url
        } else {
            localPDF = nil
        }

        let archiver = IngestArchiver(vaultRoot: vaultRoot)
        let result = try archiver.archive(
            candidate,
            localPDF: localPDF,
            collections: collectionKeys,
            tags: tags,
            options: IngestArchiveOptions()
        )
        if !result.duplicate || result.attachedToExisting {
            VaultChangeNotifier.shared.vaultDidChange()
        }
        return IngestedItemSummary(
            itemKey: result.key,
            title: result.title,
            duplicate: result.duplicate
        )
    }

    func guardProductionVault() throws {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        try VaultWriteGuard.refuse(vaultRoot)
    }
}

struct PreparedCreateItem: Sendable {
    let itemType: String
    let title: String
    let creators: [LibraryCreator]
    let creatorsJSON: String
    let firstAuthor: String?
    let year: Int?
    let effectiveDateRaw: String?
    let venue: String?
    let publisher: String?
    let pages: String?
    let volume: String?
    let issue: String?
    let place: String?
    let doi: String?
    let arxivID: String?
    let url: String?
    let abstract: String?
    let cleanedTags: [String]

    func zoteroObject(itemKey: String, resolvedCollections: [String]) -> [String: Any] {
        var object: [String: Any] = [
            "collections": resolvedCollections,
            "creators": creators.map(CRUDHelpers.zoteroCreatorDictionary),
            "itemType": itemType,
            "key": itemKey,
            "relations": [String: String](),
            "tags": cleanedTags.map { ["tag": $0, "type": 0] as [String: Any] },
            "title": title,
            "version": 0,
        ]
        if let effectiveDateRaw { object["date"] = effectiveDateRaw }
        if let doi { object["DOI"] = doi }
        if let url { object["url"] = url }
        if let abstract { object["abstractNote"] = abstract }
        if let publisher { object["publisher"] = publisher }
        if let pages { object["pages"] = pages }
        if let volume { object["volume"] = volume }
        if let issue { object["issue"] = issue }
        if let place { object["place"] = place }
        if let venue {
            let venueKey = ZoteroItemSchema.venueFieldKey(for: itemType)
            if venueKey != "publisher" || object["publisher"] == nil {
                object[venueKey] = venue
            }
        }
        if let arxivID, ZoteroItemSchema.allows(field: "archiveID", itemType: itemType) {
            object["archiveID"] = "arXiv:\(arxivID)"
        }
        return ZoteroItemSchema.sanitizeItemObject(object, itemType: itemType)
    }
}

enum CRUDHelpers {
    static let primaryVenueKeys = ["publicationTitle", "proceedingsTitle", "repository"]

    static func forEachChunk<T>(_ elements: [T], size: Int, _ body: ([T]) throws -> Void) rethrows {
        guard !elements.isEmpty, size > 0 else { return }
        var offset = 0
        while offset < elements.count {
            let end = min(offset + size, elements.count)
            try body(Array(elements[offset..<end]))
            offset = end
        }
    }

    static func prepareCreateItem(_ input: CreateItemInput) throws -> PreparedCreateItem {
        let title = input.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            throw LibraryError.invalidArgument("文献标题不能为空")
        }
        let rawType = input.itemType.trimmingCharacters(in: .whitespacesAndNewlines)
        let itemType = rawType.isEmpty ? "journalArticle" : rawType

        let creators = parseAuthors(input.authors)
        let creatorsJSON = try LibraryCreator.jsonText(creators)
        let firstAuthor = (creators.first { $0.creatorType == "author" } ?? creators.first)?.familyName

        let dateRawInput = trimmedNonEmpty(input.dateRaw)
        let explicitYear = input.year.flatMap { $0 > 0 ? $0 : nil }
        let year = explicitYear ?? PublicationYear.parse(dateRawInput)
        let effectiveDateRaw = dateRawInput ?? year.map(String.init)

        let venue = trimmedNonEmpty(input.venue)
        let publisher = trimmedNonEmpty(input.publisher)
        let pages = trimmedNonEmpty(input.pages)
        let volume = trimmedNonEmpty(input.volume)
        let issue = trimmedNonEmpty(input.issue)
        let place = trimmedNonEmpty(input.place)
        let doi = trimmedNonEmpty(input.doi)
            .map(IngestText.trimDOI)
            .flatMap(IngestIdentity.doi)
        let url = trimmedNonEmpty(input.url)
        let arxivID = IngestIdentity.arxiv(trimmedNonEmpty(input.arxivID))
            ?? ArxivIdentifier.parse(url: url, doi: doi, extra: nil, archiveID: nil)
        let abstract = trimmedNonEmpty(input.abstract)
        let cleanedTags = uniqueTrimmedStrings(input.tags)

        return PreparedCreateItem(
            itemType: itemType,
            title: title,
            creators: creators,
            creatorsJSON: creatorsJSON,
            firstAuthor: firstAuthor,
            year: year,
            effectiveDateRaw: effectiveDateRaw,
            venue: venue,
            publisher: publisher,
            pages: pages,
            volume: volume,
            issue: issue,
            place: place,
            doi: doi,
            arxivID: arxivID,
            url: url,
            abstract: abstract,
            cleanedTags: cleanedTags
        )
    }

    static func trimmedNonEmpty(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func uniqueTrimmedStrings(_ values: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in values {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || !seen.insert(trimmed).inserted { continue }
            result.append(trimmed)
        }
        return result
    }

    static func parseAuthors(_ authors: [String]) -> [LibraryCreator] {
        authors.compactMap { raw -> LibraryCreator? in
            guard let person = IngestNames.person(raw) else { return nil }
            return LibraryCreator(
                firstName: person.firstName,
                lastName: person.lastName,
                name: person.name ?? "",
                creatorType: person.creatorType
            )
        }
    }

    static func zoteroCreatorDictionary(_ creator: LibraryCreator) -> [String: Any] {
        if !creator.name.isEmpty && creator.firstName.isEmpty && creator.lastName.isEmpty {
            return ["creatorType": creator.creatorType, "name": creator.name]
        }
        return [
            "creatorType": creator.creatorType,
            "firstName": creator.firstName,
            "lastName": creator.lastName,
        ]
    }

    static func mutableZoteroObject(from rawJSON: String) -> [String: Any] {
        guard let data = rawJSON.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        if let inner = parsed["data"] as? [String: Any] {
            return inner
        }
        return parsed
    }

    static func applyOptionalStringField(_ value: String?, key: String, to object: inout [String: Any]) {
        guard let value else { return }
        if let cleaned = trimmedNonEmpty(value) {
            object[key] = cleaned
        } else {
            object.removeValue(forKey: key)
        }
    }

    static func allocateUniqueKey(_ db: Database) throws -> String {
        let generator = ZoteroKeyGenerator()
        for _ in 0..<64 {
            let key = generator.nextKey()
            guard ZoteroKey.isValid(key) else { continue }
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
            if used == 0 {
                return key
            }
        }
        throw LibraryError.invalidArgument("无法分配唯一的 Zotero 键")
    }

    static func choosePDFFilename(
        sourceURL: URL,
        attachmentKey: String,
        folderURL: URL,
        existingLowercased: Set<String>
    ) -> String {
        func isAvailable(_ name: String) -> Bool {
            let lower = name.lowercased()
            if VaultPath.reservedSidecarFileNames.contains(lower) { return false }
            if existingLowercased.contains(lower) { return false }
            return !FileManager.default.fileExists(atPath: folderURL.appendingPathComponent(name).storagePath)
        }

        if isAvailable("paper.pdf") {
            return "paper.pdf"
        }

        var sanitized = VaultPath.sanitizeFileName(sourceURL.lastPathComponent)
        if sanitized.isEmpty {
            sanitized = "attachment.pdf"
        } else if !sanitized.lowercased().hasSuffix(".pdf") {
            sanitized += ".pdf"
        }
        if isAvailable(sanitized) {
            return sanitized
        }

        let ns = sanitized as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension.isEmpty ? "pdf" : ns.pathExtension
        let baseStem = stem.isEmpty ? "attachment" : stem
        let keyed = "\(baseStem)-\(attachmentKey).\(ext)"
        if isAvailable(keyed) {
            return keyed
        }
        var suffix = 2
        while true {
            let candidate = "\(baseStem)-\(attachmentKey)-\(suffix).\(ext)"
            if isAvailable(candidate) {
                return candidate
            }
            suffix += 1
        }
    }

    static func inferredContentType(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" { return "application/pdf" }
        if !ext.isEmpty, let mime = UTType(filenameExtension: ext)?.preferredMIMEType, !mime.isEmpty {
            return mime
        }
        return "application/octet-stream"
    }

    static func chooseAttachmentFilename(
        sourceURL: URL,
        attachmentKey: String,
        folderURL: URL,
        existingLowercased: Set<String>
    ) -> String {
        func isAvailable(_ name: String) -> Bool {
            let lower = name.lowercased()
            if VaultPath.reservedSidecarFileNames.contains(lower) { return false }
            if existingLowercased.contains(lower) { return false }
            return !FileManager.default.fileExists(atPath: folderURL.appendingPathComponent(name).storagePath)
        }

        var sanitized = VaultPath.sanitizeFileName(sourceURL.lastPathComponent)
        if sanitized.isEmpty {
            let ext = sourceURL.pathExtension.lowercased()
            sanitized = ext.isEmpty ? "attachment" : "attachment.\(ext)"
        }
        if isAvailable(sanitized) {
            return sanitized
        }

        let ns = sanitized as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension
        let baseStem = stem.isEmpty ? "attachment" : stem
        var suffix = 2
        while true {
            let candidate = ext.isEmpty ? "\(baseStem)-\(suffix)" : "\(baseStem)-\(suffix).\(ext)"
            if isAvailable(candidate) {
                return candidate
            }
            suffix += 1
        }
    }

    static func trashItemFolderIfInsideLibrary(vaultRoot: URL, folderRelPath: String) throws {
        let trimmed = folderRelPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try VaultPath.validateVaultRelativePath(trimmed)

        let layout = VaultLayout(root: vaultRoot)
        let libraryDir = layout.libraryDirectoryURL.standardizedFileURL.resolvingSymlinksInPath()
        let folderURL = try layout.url(relativePath: trimmed)
        let resolvedFolder = folderURL.standardizedFileURL.resolvingSymlinksInPath()
        let libraryPrefix = libraryDir.storagePath.hasSuffix("/") ? libraryDir.storagePath : libraryDir.storagePath + "/"
        guard resolvedFolder.storagePath.hasPrefix(libraryPrefix) else {
            return
        }
        guard FileManager.default.fileExists(atPath: folderURL.storagePath) else {
            return
        }
        try trashOrRemove(at: folderURL)
    }

    static func trashOrRemove(at url: URL) throws {
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFeatureUnsupportedError {
            try FileManager.default.removeItem(at: url)
        }
    }
}
