import Foundation
import GRDB

struct PullApplyOutcome: Sendable {
    var collections = 0
    var items = 0
    var attachments = 0
    var notes = 0
    var annotations = 0
    var deleted = 0
    var conflicts: [ZoteroSyncConflictRecord] = []
    var affectedItemKeys = Set<String>()
    var trashed: [VaultTrashRequest] = []
    var noteConflicts: [VaultNoteConflictFile] = []
    var libraryVersion = 0
}

extension LibraryStore {
    func zoteroLibraryVersion() throws -> Int {
        try database.read { db in
            let value = try String.fetchOne(
                db,
                sql: "SELECT value FROM sync_state WHERE key = 'zotero_library_version'"
            )
            return Int(value ?? "") ?? 0
        }
    }

    /// Upserts one pull into `library.sqlite` in a single write transaction.
    ///
    /// Zotero `md5` is stored in `attachments.remote_etag` when that column is empty and no blob
    /// backend owns the row. `mtime` has no column and is not persisted.
    func applyZoteroPull(_ result: ZoteroPullResult, now: Date) throws -> PullApplyOutcome {
        let timestamp = Int64(now.timeIntervalSince1970)
        return try database.write { db in
            var outcome = PullApplyOutcome()
            outcome.libraryVersion = result.libraryVersion
            outcome.deleted = result.deletedCollections.count + result.deletedItems.count + result.deletedTags.count
            let deletedItems = Set(result.deletedItems)
            let deletedCollections = Set(result.deletedCollections)

            let collections = ZoteroRemote.parseCollections(result.collections).filter { !deletedCollections.contains($0.key) }
            for collection in orderCollections(collections) {
                let parentExists = try collection.parentKey.map { key in
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM collections WHERE zotero_key = ?", arguments: [key]) ?? 0
                } ?? 1
                try upsertCollection(collection, parentAllowed: parentExists > 0, now: now, timestamp: timestamp, db: db, outcome: &outcome)
            }

            let objects = result.items.map(ZoteroRemote.parseObject)
            for object in objects {
                guard let data = object.data, !deletedItems.contains(data.key) else { continue }
                switch data.itemType {
                case "attachment", "note", "annotation":
                    continue
                default:
                    try upsertItem(data, now: now, timestamp: timestamp, db: db, outcome: &outcome)
                }
            }
            let attachments = objects.compactMap { object -> RemoteData? in
                guard let data = object.data, data.itemType == "attachment", !deletedItems.contains(data.key) else { return nil }
                if let parent = data.parentKey, deletedItems.contains(parent) { return nil }
                return data
            }
            for parent in Set(attachments.compactMap(\.parentKey)).sorted() {
                let group = attachments.filter { $0.parentKey == parent }
                try upsertAttachmentGroup(group, parent: parent, timestamp: timestamp, db: db, outcome: &outcome)
            }
            for object in objects {
                guard let data = object.data, !deletedItems.contains(data.key) else { continue }
                if data.itemType == "note" {
                    if deletedItems.contains(data.parentKey ?? "") { continue }
                    try upsertNote(data, now: now, timestamp: timestamp, db: db, outcome: &outcome)
                }
            }
            for object in objects {
                guard let data = object.data, !deletedItems.contains(data.key) else { continue }
                if data.itemType == "annotation" {
                    try upsertAnnotation(data, timestamp: timestamp, db: db, outcome: &outcome)
                }
            }

            for key in result.deletedItems {
                try deleteRemoteItem(key, now: now, db: db, outcome: &outcome)
            }
            for key in result.deletedCollections where !deletedItems.contains(key) {
                try deleteRemoteCollection(key, db: db, outcome: &outcome)
            }
            for name in result.deletedTags {
                let affected = try String.fetchAll(
                    db,
                    sql: "SELECT item_key FROM item_tags WHERE tag_name = ?",
                    arguments: [name]
                )
                outcome.affectedItemKeys.formUnion(affected)
                try db.execute(sql: "DELETE FROM item_tags WHERE tag_name = ?", arguments: [name])
                try db.execute(sql: "DELETE FROM tags WHERE name = ?", arguments: [name])
            }
            for key in outcome.affectedItemKeys {
                let exists = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items WHERE zotero_key = ?", arguments: [key]) ?? 0
                if exists == 0 {
                    try db.execute(sql: "DELETE FROM fts_items WHERE item_key = ?", arguments: [key])
                } else {
                    try LibraryStore.refreshSearchIndex(db, itemKey: key)
                }
            }
            try db.execute(
                sql: """
                INSERT INTO sync_state (key, value, updated_at) VALUES ('zotero_library_version', ?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
                """,
                arguments: [String(result.libraryVersion), timestamp]
            )
            return outcome
        }
    }

    func applyPushSuccess(_ report: ZoteroPushReport, now: Date) throws {
        let timestamp = Int64(now.timeIntervalSince1970)
        try database.write { db in
            for sent in report.sent {
                let table: String
                switch sent.entityType {
                case "collection": table = "collections"
                case "note": table = "notes"
                case "attachment": table = "attachments"
                case "annotation": table = "annotations"
                default: table = "items"
                }
                try db.execute(
                    sql: "UPDATE \(table) SET version = ?, sync_state = 'synced', updated_at = ? WHERE zotero_key = ?",
                    arguments: [sent.version, timestamp, sent.entityKey]
                )
                if table == "items" {
                    try db.execute(
                        sql: "UPDATE items SET last_synced_json = raw_zotero_json WHERE zotero_key = ?",
                        arguments: [sent.entityKey]
                    )
                } else if table == "notes" {
                    let html = try String.fetchOne(db, sql: "SELECT html_raw FROM notes WHERE zotero_key = ?", arguments: [sent.entityKey]) ?? ""
                    let payload = try StableJSON.string(from: ["note": html, "version": sent.version], pretty: false)
                    try db.execute(
                        sql: "UPDATE notes SET last_synced_json = ? WHERE zotero_key = ?",
                        arguments: [payload, sent.entityKey]
                    )
                } else if table == "collections" {
                    let name = try String.fetchOne(db, sql: "SELECT name FROM collections WHERE zotero_key = ?", arguments: [sent.entityKey]) ?? ""
                    let payload = try StableJSON.string(from: ["key": sent.entityKey, "name": name, "version": sent.version], pretty: false)
                    try db.execute(
                        sql: "UPDATE collections SET last_synced_json = ? WHERE zotero_key = ?",
                        arguments: [payload, sent.entityKey]
                    )
                }
            }
            if let version = report.remoteLibraryVersion {
                let currentText = try String.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = 'zotero_library_version'")
                let current = Int(currentText ?? "") ?? 0
                if version > current {
                    try db.execute(
                        sql: """
                        INSERT INTO sync_state (key, value, updated_at) VALUES ('zotero_library_version', ?, ?)
                        ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
                        """,
                        arguments: [String(version), timestamp]
                    )
                }
            }
        }
    }
}

// MARK: - Remote objects

private struct RemoteObject {
    var key: String
    var version: Int
    var data: RemoteData?
    var raw: String
}

private struct RemoteData {
    var key: String
    var version: Int
    var itemType: String
    var fields: [String: Any]
    var raw: String
    var parentKey: String? {
        ZoteroRemote.string(fields["parentItem"])
    }
}

private enum ZoteroRemote {
    static func parseCollections(_ objects: [ZoteroFetchedObject]) -> [RemoteCollection] {
        objects.compactMap { object in
            guard let json = jsonObject(object.rawJSON) else { return nil }
            let data = dataDictionary(json)
            let key = string(data["key"]) ?? object.key
            guard !key.isEmpty else { return nil }
            let name = string(data["name"]) ?? "Untitled"
            return RemoteCollection(
                key: key,
                name: name,
                parentKey: parentKey(data["parentCollection"]),
                version: int(data["version"]) ?? object.version,
                raw: canonical(data)
            )
        }
    }

    static func parseObject(_ object: ZoteroFetchedObject) -> RemoteObject {
        guard let json = jsonObject(object.rawJSON) else {
            return RemoteObject(key: object.key, version: object.version, data: nil, raw: object.rawJSON)
        }
        let data = dataDictionary(json)
        let key = string(data["key"]) ?? object.key
        let version = int(data["version"]) ?? object.version
        var fields = data
        fields["key"] = key
        fields["version"] = version
        let itemType = string(fields["itemType"]) ?? "journalArticle"
        fields["itemType"] = itemType
        let remote = RemoteData(key: key, version: version, itemType: itemType, fields: fields, raw: canonical(fields))
        return RemoteObject(key: key, version: version, data: remote, raw: remote.raw)
    }

    static func string(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func decodedString(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        return HTMLEntities.nonEmptyDecoded(text)
    }

    static func int(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }

    static func stringArray(_ value: Any?) -> [String] {
        value as? [String] ?? []
    }

    static func parentKey(_ value: Any?) -> String? {
        guard let text = string(value), text != "false" else { return nil }
        return text
    }

    static func creators(_ value: Any?) -> [LibraryCreator] {
        guard let rows = value as? [[String: Any]] else { return [] }
        return rows.map { row in
            LibraryCreator(
                firstName: string(row["firstName"]) ?? "",
                lastName: string(row["lastName"]) ?? "",
                name: string(row["name"]) ?? "",
                creatorType: string(row["creatorType"]) ?? "author"
            )
        }
    }

    static func tags(_ value: Any?) -> [(name: String, type: Int)] {
        guard let rows = value as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let name = string(row["tag"]) else { return nil }
            return (name, int(row["type"]) ?? 0)
        }
    }

    static func linkMode(_ value: Any?) -> String {
        if let text = string(value)?.lowercased() {
            switch text {
            case "0", "imported_file": return "imported_file"
            case "1", "imported_url": return "imported_url"
            case "2", "linked_file": return "linked_file"
            case "3", "linked_url": return "linked_url"
            default: return text
            }
        }
        switch int(value) ?? 3 {
        case 0: return "imported_file"
        case 1: return "imported_url"
        case 2: return "linked_file"
        default: return "linked_url"
        }
    }

    static func modified(_ fields: [String: Any], fallback: Date) -> Date {
        guard let text = string(fields["dateModified"]) else { return fallback }
        if let parsed = SyncTime.parseInternetDate(text) { return parsed }
        let seconds = ZoteroTime.unixSeconds(text)
        if seconds > 0 { return Date(timeIntervalSince1970: TimeInterval(seconds)) }
        return fallback
    }

    static func venue(_ fields: [String: Any]) -> String? {
        ZoteroVenue.extract(from: fields)
    }

    static func snapshot(_ fields: [String: Any], note: String, modified: Date) -> ItemFieldSnapshot {
        ItemFieldSnapshot(
            title: decodedString(fields["title"]) ?? decodedString(fields["name"]) ?? "",
            year: PublicationYear.parse(string(fields["date"])).map(String.init),
            doi: string(fields["DOI"]),
            venue: venue(fields),
            tags: tags(fields["tags"]).map(\.name),
            noteMarkdown: note,
            modifiedAt: modified
        )
    }
}

private struct RemoteCollection {
    var key: String
    var name: String
    var parentKey: String?
    var version: Int
    var raw: String
}

private func jsonObject(_ text: String) -> [String: Any]? {
    guard let data = text.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
    }
    return object
}

private func dataDictionary(_ object: [String: Any]) -> [String: Any] {
    if let data = object["data"] as? [String: Any] {
        var copy = data
        if ZoteroRemote.string(copy["key"]) == nil, let key = ZoteroRemote.string(object["key"]) {
            copy["key"] = key
        }
        if copy["version"] == nil, let version = ZoteroRemote.int(object["version"]) {
            copy["version"] = version
        }
        return copy
    }
    return object
}

private func canonical(_ object: [String: Any]) -> String {
    (try? StableJSON.string(from: object, pretty: false)) ?? "{}"
}

private func orderCollections(_ collections: [RemoteCollection]) -> [RemoteCollection] {
    let keys = Set(collections.map(\.key))
    var remaining = collections
    var ordered: [RemoteCollection] = []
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

// MARK: - Upserts

private func upsertCollection(
    _ collection: RemoteCollection,
    parentAllowed: Bool,
    now: Date,
    timestamp: Int64,
    db: Database,
    outcome: inout PullApplyOutcome
) throws {
    let parent = parentAllowed ? collection.parentKey : nil
    if let row = try Row.fetchOne(
        db,
        sql: "SELECT name, version, sync_state, last_synced_json, updated_at FROM collections WHERE zotero_key = ?",
        arguments: [collection.key]
    ) {
        let state: String = row["sync_state"]
        if state == "dirty" || state == "conflict" {
            let updated: Int64 = row["updated_at"]
            let localDate = Date(timeIntervalSince1970: TimeInterval(updated))
            let baseName = jsonObject(row["last_synced_json"] ?? "")?["name"] as? String ?? (row["name"] as String)
            let localName: String = row["name"]
            let merged = ThreeWayMerge.mergeScalar(
                field: "name",
                base: baseName,
                local: localName,
                remote: collection.name,
                localModifiedAt: localDate,
                remoteModifiedAt: now
            )
            let name = merged.value ?? collection.name
            try db.execute(
                sql: """
                UPDATE collections
                SET name = ?, parent_key = ?, version = ?, sync_state = ?, last_synced_json = ?, updated_at = ?
                WHERE zotero_key = ?
                """,
                arguments: [
                    name,
                    parent,
                    collection.version,
                    merged.conflict == nil && localName == baseName ? "synced" : (merged.conflict == nil ? "dirty" : "conflict"),
                    collection.raw,
                    timestamp,
                    collection.key,
                ]
            )
            if let conflict = merged.conflict {
                outcome.conflicts.append(ZoteroSyncConflictRecord(
                    entityType: "collection",
                    entityKey: collection.key,
                    field: "name",
                    message: "kept \(conflict.kept ?? ""); recorded \(conflict.recorded ?? "")"
                ))
                try markOutboxConflict(db, entityType: "collection", entityKey: collection.key, message: "name")
            }
        } else {
            try db.execute(
                sql: """
                UPDATE collections
                SET name = ?, parent_key = ?, version = ?, sync_state = 'synced', last_synced_json = ?, updated_at = ?
                WHERE zotero_key = ?
                """,
                arguments: [collection.name, parent, collection.version, collection.raw, timestamp, collection.key]
            )
        }
    } else {
        try db.execute(
            sql: """
            INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, last_synced_json, updated_at)
            VALUES (?, ?, ?, ?, 'synced', ?, ?)
            """,
            arguments: [collection.key, parent, collection.name, collection.version, collection.raw, timestamp]
        )
    }
    outcome.collections += 1
}

private func upsertItem(
    _ data: RemoteData,
    now: Date,
    timestamp: Int64,
    db: Database,
    outcome: inout PullApplyOutcome
) throws {
    let creators = ZoteroRemote.creators(data.fields["creators"])
    let author = (creators.first { $0.creatorType == "author" } ?? creators.first)?.familyName
    let title = ZoteroRemote.decodedString(data.fields["title"]) ?? "Untitled"
    let year = PublicationYear.parse(ZoteroRemote.string(data.fields["date"]))
    let remoteTags = ZoteroRemote.tags(data.fields["tags"])
    let remoteCollections = ZoteroRemote.stringArray(data.fields["collections"])
    let remoteModified = ZoteroRemote.modified(data.fields, fallback: now)
    let creatorsJSON = try LibraryCreator.jsonText(creators)
    let cite = CiteKey.preferred(
        extra: ZoteroRemote.string(data.fields["extra"]),
        citationKeyField: ZoteroRemote.string(data.fields["citationKey"]),
        authorLastName: author,
        year: year,
        title: title
    )

    if let row = try Row.fetchOne(
        db,
        sql: """
        SELECT title, year, doi, venue, sync_state, last_synced_json, folder_rel_path, updated_at, cite_key
        FROM items WHERE zotero_key = ?
        """,
        arguments: [data.key]
    ) {
        let state: String = row["sync_state"]
        let folder: String = row["folder_rel_path"]
        if state == "dirty" || state == "conflict" {
            try mergeDirtyItem(
                data: data,
                row: row,
                creatorsJSON: creatorsJSON,
                remoteTags: remoteTags,
                remoteCollections: remoteCollections,
                remoteModified: remoteModified,
                timestamp: timestamp,
                db: db,
                outcome: &outcome
            )
        } else {
            let existingCite: String? = row["cite_key"]
            try db.execute(
                sql: """
                UPDATE items SET
                    item_type = ?, title = ?, creators_json = ?, year = ?, date_raw = ?, venue = ?, doi = ?,
                    arxiv_id = ?, url = ?, abstract = ?, cite_key = COALESCE(cite_key, ?), extra = ?,
                    raw_zotero_json = ?, version = ?, sync_state = 'synced', last_synced_json = ?, updated_at = ?
                WHERE zotero_key = ?
                """,
                arguments: [
                    data.itemType,
                    title,
                    creatorsJSON,
                    year,
                    ZoteroRemote.string(data.fields["date"]),
                    ZoteroRemote.venue(data.fields),
                    ZoteroRemote.string(data.fields["DOI"]),
                    ArxivIdentifier.parse(
                        url: ZoteroRemote.string(data.fields["url"]),
                        doi: ZoteroRemote.string(data.fields["DOI"]),
                        extra: ZoteroRemote.string(data.fields["extra"]),
                        archiveID: ZoteroRemote.string(data.fields["archiveID"])
                    ),
                    ZoteroRemote.string(data.fields["url"]),
                    ZoteroRemote.decodedString(data.fields["abstractNote"]),
                    existingCite == nil ? try uniqueCiteKey(db, preferred: cite, owner: data.key) : cite,
                    ZoteroRemote.string(data.fields["extra"]),
                    data.raw,
                    data.version,
                    data.raw,
                    timestamp,
                    data.key,
                ]
            )
            try replaceMemberships(db, itemKey: data.key, collections: remoteCollections)
            try replaceTags(db, itemKey: data.key, tags: remoteTags)
            try db.execute(sql: "DELETE FROM sync_outbox WHERE entity_type = 'item' AND entity_key = ?", arguments: [data.key])
        }
    } else {
        let folder = VaultPath.libraryFolderRelativePath(year: year, firstAuthorLastName: author, title: title, zoteroKey: data.key)
        let created = ZoteroTime.unixSeconds(ZoteroRemote.string(data.fields["dateAdded"]))
        try db.execute(
            sql: """
            INSERT INTO items (
                zotero_key, item_type, title, creators_json, year, date_raw, venue, doi, arxiv_id, url,
                abstract, cite_key, folder_rel_path, extra, raw_zotero_json, version, sync_state,
                last_synced_json, created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'synced', ?, ?, ?)
            """,
            arguments: [
                data.key,
                data.itemType,
                title,
                creatorsJSON,
                year,
                ZoteroRemote.string(data.fields["date"]),
                ZoteroRemote.venue(data.fields),
                ZoteroRemote.string(data.fields["DOI"]),
                ArxivIdentifier.parse(
                    url: ZoteroRemote.string(data.fields["url"]),
                    doi: ZoteroRemote.string(data.fields["DOI"]),
                    extra: ZoteroRemote.string(data.fields["extra"]),
                    archiveID: ZoteroRemote.string(data.fields["archiveID"])
                ),
                ZoteroRemote.string(data.fields["url"]),
                ZoteroRemote.decodedString(data.fields["abstractNote"]),
                try uniqueCiteKey(db, preferred: cite, owner: data.key),
                folder,
                ZoteroRemote.string(data.fields["extra"]),
                data.raw,
                data.version,
                data.raw,
                created == 0 ? timestamp : created,
                timestamp,
            ]
        )
        try replaceMemberships(db, itemKey: data.key, collections: remoteCollections)
        try replaceTags(db, itemKey: data.key, tags: remoteTags)
    }
    outcome.items += 1
    outcome.affectedItemKeys.insert(data.key)
}

private func mergeDirtyItem(
    data: RemoteData,
    row: Row,
    creatorsJSON: String,
    remoteTags: [(name: String, type: Int)],
    remoteCollections: [String],
    remoteModified: Date,
    timestamp: Int64,
    db: Database,
    outcome: inout PullApplyOutcome
) throws {
    let updated: Int64 = row["updated_at"]
    let localDate = Date(timeIntervalSince1970: TimeInterval(updated))
    let localTags = try String.fetchAll(db, sql: "SELECT tag_name FROM item_tags WHERE item_key = ? ORDER BY tag_name", arguments: [data.key])
    let localCollections = try String.fetchAll(db, sql: "SELECT collection_key FROM collection_items WHERE item_key = ?", arguments: [data.key])
    let year: Int? = row["year"]
    let local = ItemFieldSnapshot(
        title: HTMLEntities.decode(row["title"]),
        year: year.map(String.init),
        doi: row["doi"],
        venue: (row["venue"] as String?).flatMap(HTMLEntities.nonEmptyDecoded),
        tags: localTags,
        modifiedAt: localDate
    )
    let baseJSON: String? = row["last_synced_json"]
    let baseFields = baseJSON.flatMap(jsonObject).map(dataDictionary) ?? [:]
    let base = ZoteroRemote.snapshot(baseFields, note: "", modified: ZoteroRemote.modified(baseFields, fallback: localDate))
    let remote = ZoteroRemote.snapshot(data.fields, note: "", modified: remoteModified)
    let merge = ThreeWayMerge.mergeFields(base: base, local: local, remote: remote, now: remoteModified)
    let tagMerge = ThreeWayMerge.mergeCollections(
        base: Set(ZoteroRemote.stringArray(baseFields["collections"])),
        local: Set(localCollections),
        remote: Set(remoteCollections)
    )
    var fields = data.fields
    if let title = merge.title { fields["title"] = title }
    if let year = merge.year { fields["date"] = year }
    if let doi = merge.doi { fields["DOI"] = doi }
    if let venue = merge.venue {
        let venueKey = ZoteroItemSchema.venueFieldKey(for: data.itemType)
        fields[venueKey] = venue
    }
    fields = ZoteroItemSchema.sanitizeItemObject(fields, itemType: data.itemType)
    let keptTags = merge.tags.retained.sorted()
    fields["tags"] = keptTags.map { name in
        ["tag": name, "type": remoteTags.first { $0.name == name }?.type ?? 0]
    }
    let keptCollections = tagMerge.retained.sorted()
    fields["collections"] = keptCollections
    fields["version"] = data.version
    let mergedRaw = canonical(fields)
    let title = merge.title ?? remote.title
    let mergedYear = merge.year.flatMap { Int($0) } ?? PublicationYear.parse(ZoteroRemote.string(data.fields["date"]))
    let hasConflict = !merge.scalarConflicts.isEmpty || !merge.tags.conflicts.isEmpty || !tagMerge.conflicts.isEmpty
    let remoteMatchesBase = base.title == remote.title && base.year == remote.year && base.doi == remote.doi
        && base.venue == remote.venue && base.tagSet == remote.tagSet
        && Set(ZoteroRemote.stringArray(baseFields["collections"])) == Set(remoteCollections)
    let synced = !hasConflict && local.title == base.title && local.year == base.year && local.doi == base.doi
        && local.venue == base.venue && local.tagSet == base.tagSet && Set(localCollections) == Set(ZoteroRemote.stringArray(baseFields["collections"]))
    let syncState = hasConflict ? "conflict" : (synced ? "synced" : "dirty")
    try db.execute(
        sql: """
        UPDATE items SET
            title = ?, creators_json = ?, year = ?, date_raw = ?, venue = ?, doi = ?,
            raw_zotero_json = ?, version = ?, sync_state = ?, updated_at = ?
        WHERE zotero_key = ?
        """,
        arguments: [
            title,
            creatorsJSON,
            mergedYear,
            ZoteroRemote.string(fields["date"]),
            merge.venue ?? ZoteroRemote.venue(data.fields),
            merge.doi,
            synced ? data.raw : mergedRaw,
            data.version,
            syncState,
            timestamp,
            data.key,
        ]
    )
    if synced {
        try db.execute(sql: "UPDATE items SET last_synced_json = ? WHERE zotero_key = ?", arguments: [data.raw, data.key])
        try replaceMemberships(db, itemKey: data.key, collections: remoteCollections)
        try replaceTags(db, itemKey: data.key, tags: remoteTags)
        try db.execute(sql: "DELETE FROM sync_outbox WHERE entity_type = 'item' AND entity_key = ?", arguments: [data.key])
    } else {
        try replaceMemberships(db, itemKey: data.key, collections: keptCollections)
        let typed = keptTags.map { name in
            (name, remoteTags.first { $0.name == name }?.type ?? 0)
        }
        try replaceTags(db, itemKey: data.key, tags: typed)
        if hasConflict {
            for conflict in merge.scalarConflicts {
                outcome.conflicts.append(ZoteroSyncConflictRecord(
                    entityType: "item",
                    entityKey: data.key,
                    field: conflict.field,
                    message: "kept \(conflict.kept ?? ""); recorded \(conflict.recorded ?? "")"
                ))
            }
            for conflict in merge.tags.conflicts + tagMerge.conflicts {
                outcome.conflicts.append(ZoteroSyncConflictRecord(
                    entityType: "item",
                    entityKey: data.key,
                    field: "tags",
                    message: "membership conflict on \(conflict.tag)"
                ))
            }
            try markOutboxConflict(db, entityType: "item", entityKey: data.key, message: mergedRaw)
        } else if !remoteMatchesBase {
            try replacePendingPayload(db, entityType: "item", entityKey: data.key, payload: mergedRaw, version: data.version, timestamp: timestamp)
        } else {
            try bumpPendingVersion(db, entityType: "item", entityKey: data.key, version: data.version)
        }
    }
}

private func upsertAttachmentGroup(_ group: [RemoteData], parent: String, timestamp: Int64, db: Database, outcome: inout PullApplyOutcome) throws {
    guard !parent.isEmpty else { return }
    let parentExists = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items WHERE zotero_key = ?", arguments: [parent]) ?? 0
    guard parentExists > 0 else { return }
    let folder = try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [parent]) ?? ""
    let placements = try attachmentPlacements(group, parent: parent, folder: folder, db: db)
    for data in group {
        let linkMode = ZoteroRemote.linkMode(data.fields["linkMode"])
        let contentType = ZoteroRemote.string(data.fields["contentType"])
            ?? (linkMode == "linked_url" ? "text/html" : "application/octet-stream")
        let title = ZoteroRemote.string(data.fields["title"])
        let url = ZoteroRemote.string(data.fields["url"])
        let md5 = ZoteroRemote.string(data.fields["md5"])
        let linkedPath = linkMode == "linked_file" ? ZoteroRemote.string(data.fields["path"]) : nil
        let placed = placements[data.key] ?? (filename: data.key + ".bin", relPath: folder.isEmpty ? data.key + ".bin" : folder + "/" + data.key + ".bin")
        let existing = try Row.fetchOne(
            db,
            sql: "SELECT filename, rel_path, local_state, sync_state, remote_etag, remote_backend FROM attachments WHERE zotero_key = ?",
            arguments: [data.key]
        )
    if let existing {
        let state: String = existing["sync_state"]
        if state == "dirty" || state == "conflict" {
            outcome.conflicts.append(ZoteroSyncConflictRecord(
                entityType: "attachment",
                entityKey: data.key,
                field: "attachment",
                message: "unpushed local attachment edit"
            ))
            try markOutboxConflict(db, entityType: "attachment", entityKey: data.key, message: "attachment")
            continue
        }
        let localState: String = existing["local_state"]
        let etag: String? = existing["remote_etag"]
        let backend: String? = existing["remote_backend"]
        let storedETag = etag ?? (backend == nil ? md5 : nil)
        try db.execute(
            sql: """
            UPDATE attachments SET
                filename = ?, content_type = ?, rel_path = ?, local_state = ?, remote_etag = COALESCE(remote_etag, ?),
                zotero_link_mode = ?, version = ?, sync_state = 'synced', updated_at = ?, title = ?, url = ?, linked_path = ?
            WHERE zotero_key = ?
            """,
            arguments: [
                placed.filename,
                contentType,
                placed.relPath,
                localState == "present" ? "present" : "missing",
                storedETag,
                linkMode,
                data.version,
                timestamp,
                title,
                url,
                linkedPath,
                data.key,
            ]
        )
    } else {
        try db.execute(
            sql: """
            INSERT INTO attachments (
                zotero_key, parent_item_key, filename, content_type, rel_path, local_state, remote_etag,
                zotero_link_mode, version, sync_state, updated_at, title, url, linked_path
            ) VALUES (?, ?, ?, ?, ?, 'missing', ?, ?, ?, 'synced', ?, ?, ?, ?)
            """,
            arguments: [data.key, parent, placed.filename, contentType, placed.relPath, md5, linkMode, data.version, timestamp, title, url, linkedPath]
        )
    }
        outcome.attachments += 1
        outcome.affectedItemKeys.insert(parent)
    }
}

private func attachmentPlacements(
    _ group: [RemoteData],
    parent: String,
    folder: String,
    db: Database
) throws -> [String: (filename: String, relPath: String)] {
    struct Candidate {
        var key: String
        var filename: String
        var contentType: String
        var linkMode: String
        var dateAdded: String
        var locked: (filename: String, relPath: String)?
    }
    let incomingKeys = Set(group.map(\.key))
    var candidates: [Candidate] = group.map { data in
        let linkMode = ZoteroRemote.linkMode(data.fields["linkMode"])
        let linkedName = linkMode == "linked_file"
            ? ZoteroRemote.string(data.fields["path"]).map { ($0 as NSString).lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 }
            : nil
        let filename = ZoteroRemote.string(data.fields["filename"])
            ?? linkedName
            ?? ZoteroRemote.string(data.fields["title"])
            ?? (data.key + ".bin")
        return Candidate(
            key: data.key,
            filename: filename,
            contentType: ZoteroRemote.string(data.fields["contentType"]) ?? "application/octet-stream",
            linkMode: linkMode,
            dateAdded: ZoteroRemote.string(data.fields["dateAdded"]) ?? "",
            locked: nil
        )
    }
    let stored = try Row.fetchAll(
        db,
        sql: "SELECT zotero_key, filename, rel_path, content_type, zotero_link_mode FROM attachments WHERE parent_item_key = ?",
        arguments: [parent]
    )
    for row in stored {
        let key: String = row["zotero_key"]
        let name: String = row["filename"]
        let rel: String = row["rel_path"]
        let linkMode: String = row["zotero_link_mode"]
        let locked: (filename: String, relPath: String)? = rel.isEmpty && linkMode != "linked_url" ? nil : (name, rel)
        if let index = candidates.firstIndex(where: { $0.key == key }) {
            if locked != nil {
                candidates[index].locked = locked
            }
        } else if !incomingKeys.contains(key) {
            candidates.append(Candidate(
                key: key,
                filename: name,
                contentType: row["content_type"],
                linkMode: linkMode,
                dateAdded: name == "paper.pdf" ? "" : "9999",
                locked: locked
            ))
        }
    }
    let pdfs = candidates.filter {
        $0.linkMode != "linked_url" && LibraryStore.isPDF(contentType: $0.contentType, filename: $0.filename == "paper.pdf" ? "paper.pdf" : $0.filename)
    }.sorted { lhs, rhs in
        let leftPaper = lhs.filename == "paper.pdf" || lhs.locked?.filename == "paper.pdf"
        let rightPaper = rhs.filename == "paper.pdf" || rhs.locked?.filename == "paper.pdf"
        if leftPaper != rightPaper { return leftPaper }
        if lhs.dateAdded != rhs.dateAdded { return lhs.dateAdded < rhs.dateAdded }
        return lhs.key < rhs.key
    }
    let primary = pdfs.first?.key
    var requests: [VaultPath.AttachmentFileRequest] = []
    if primary != nil {
        requests.append(VaultPath.AttachmentFileRequest(key: "", filename: "paper.pdf"))
    }
    for candidate in candidates where candidate.key != primary && candidate.locked == nil {
        requests.append(VaultPath.AttachmentFileRequest(key: candidate.key, filename: candidate.filename))
    }
    let located = VaultPath.attachmentLocations(itemFolderRelativePath: folder, attachments: requests)
    var result: [String: (filename: String, relPath: String)] = [:]
    for candidate in candidates where incomingKeys.contains(candidate.key) {
        if let locked = candidate.locked {
            result[candidate.key] = locked
            continue
        }
        if candidate.linkMode == "linked_url" {
            let name = VaultPath.sanitizeFileName(candidate.filename)
            result[candidate.key] = (name.isEmpty ? candidate.key + ".url" : name, "")
            continue
        }
        if candidate.key == primary {
            result[candidate.key] = ("paper.pdf", folder + "/paper.pdf")
            continue
        }
        if let match = located.first(where: { $0.key == candidate.key }) {
            result[candidate.key] = (match.fileName, match.relativePath)
        }
    }
    return result
}

private func upsertNote(
    _ data: RemoteData,
    now: Date,
    timestamp: Int64,
    db: Database,
    outcome: inout PullApplyOutcome
) throws {
    guard let parent = data.parentKey else { return }
    let parentExists = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items WHERE zotero_key = ?", arguments: [parent]) ?? 0
    guard parentExists > 0 else { return }
    let html = ZoteroRemote.string(data.fields["note"]) ?? ""
    let markdown = NoteText.markdown(from: html)
    let title = ZoteroRemote.string(data.fields["title"]) ?? NoteText.title(from: markdown)
    let remoteModified = ZoteroRemote.modified(data.fields, fallback: now)
    if let row = try Row.fetchOne(
        db,
        sql: "SELECT markdown, sync_state, last_synced_json, updated_at FROM notes WHERE zotero_key = ?",
        arguments: [data.key]
    ) {
        let state: String = row["sync_state"]
        if state == "dirty" || state == "conflict" {
            let updated: Int64 = row["updated_at"]
            let localMarkdown: String = row["markdown"]
            let baseHTML = jsonObject(row["last_synced_json"] ?? "").flatMap { object in
                ZoteroRemote.string(dataDictionary(object)["note"])
            }
            let baseMarkdown = NoteText.markdown(from: baseHTML ?? "")
            switch ThreeWayMerge.mergeNotes(base: baseMarkdown, local: localMarkdown, remote: markdown, now: remoteModified) {
            case .resolved(let text):
                let resolvedHTML = text == markdown ? html : NoteText.html(from: text)
                let resolvedTitle = NoteText.title(from: text) ?? title
                try db.execute(
                    sql: """
                    UPDATE notes SET title = ?, markdown = ?, html_raw = ?, version = ?, sync_state = 'synced',
                        last_synced_json = ?, updated_at = ?
                    WHERE zotero_key = ?
                    """,
                    arguments: [resolvedTitle, text, resolvedHTML, data.version, data.raw, timestamp, data.key]
                )
                try db.execute(sql: "DELETE FROM sync_outbox WHERE entity_type = 'note' AND entity_key = ?", arguments: [data.key])
            case .conflict(let conflict):
                try db.execute(
                    sql: "UPDATE notes SET version = ?, sync_state = 'conflict', updated_at = ? WHERE zotero_key = ?",
                    arguments: [data.version, timestamp, data.key]
                )
                outcome.noteConflicts.append(VaultNoteConflictFile(
                    itemKey: parent,
                    fileName: conflict.conflictFileName,
                    body: conflict.conflictFileBody
                ))
                outcome.conflicts.append(ZoteroSyncConflictRecord(
                    entityType: "note",
                    entityKey: data.key,
                    field: "notes",
                    message: "kept local notes.md; wrote \(conflict.conflictFileName)"
                ))
                try markOutboxConflict(db, entityType: "note", entityKey: data.key, message: conflict.conflictFileName)
            }
        } else {
            try db.execute(
                sql: """
                UPDATE notes SET title = ?, markdown = ?, html_raw = ?, version = ?, sync_state = 'synced',
                    last_synced_json = ?, updated_at = ?
                WHERE zotero_key = ?
                """,
                arguments: [title, markdown, html, data.version, data.raw, timestamp, data.key]
            )
        }
    } else {
        try db.execute(
            sql: """
            INSERT INTO notes (
                zotero_key, parent_item_key, title, markdown, html_raw, version, sync_state, last_synced_json, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, 'synced', ?, ?)
            """,
            arguments: [data.key, parent, title, markdown, html, data.version, data.raw, timestamp]
        )
    }
    outcome.notes += 1
    outcome.affectedItemKeys.insert(parent)
}

private func upsertAnnotation(_ data: RemoteData, timestamp: Int64, db: Database, outcome: inout PullApplyOutcome) throws {
    guard let attachmentKey = data.parentKey else { return }
    guard let parentItem = try String.fetchOne(
        db,
        sql: "SELECT parent_item_key FROM attachments WHERE zotero_key = ?",
        arguments: [attachmentKey]
    ) else {
        return
    }
    let position = positionJSON(data.fields["annotationPosition"])
    let page = pageIndex(position)
    let type = ZoteroRemote.string(data.fields["annotationType"]) ?? "highlight"
    let color = ZoteroRemote.string(data.fields["annotationColor"]) ?? "#ffd400"
    let text = ZoteroRemote.string(data.fields["annotationText"])
    let comment = ZoteroRemote.string(data.fields["annotationComment"])
    let sort = ZoteroRemote.string(data.fields["annotationSortIndex"])
    let exists = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM annotations WHERE zotero_key = ?", arguments: [data.key]) ?? 0
    if exists > 0 {
        try db.execute(
            sql: """
            UPDATE annotations SET
                annotation_type = ?, color = ?, page_index = ?, text = ?, comment = ?, position_json = ?,
                sort_index = ?, version = ?, sync_state = 'synced', last_synced_json = ?, updated_at = ?
            WHERE zotero_key = ?
            """,
            arguments: [type, color, page, text, comment, position, sort, data.version, data.raw, timestamp, data.key]
        )
    } else {
        try db.execute(
            sql: """
            INSERT INTO annotations (
                zotero_key, attachment_key, parent_item_key, annotation_type, color, page_index, text, comment,
                position_json, sort_index, version, sync_state, last_synced_json, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'synced', ?, ?)
            """,
            arguments: [data.key, attachmentKey, parentItem, type, color, page, text, comment, position, sort, data.version, data.raw, timestamp]
        )
    }
    outcome.annotations += 1
    outcome.affectedItemKeys.insert(parentItem)
}

private func deleteRemoteItem(_ key: String, now: Date, db: Database, outcome: inout PullApplyOutcome) throws {
    if let row = try Row.fetchOne(db, sql: "SELECT folder_rel_path, sync_state FROM items WHERE zotero_key = ?", arguments: [key]) {
        let state: String = row["sync_state"]
        if state == "dirty" || state == "conflict" {
            outcome.conflicts.append(ZoteroSyncConflictRecord(
                entityType: "item",
                entityKey: key,
                field: "deleted",
                message: "remote deleted an item with unpushed local edits"
            ))
            try markOutboxConflict(db, entityType: "item", entityKey: key, message: "deleted")
            return
        }
        let folder: String = row["folder_rel_path"]
        outcome.trashed.append(VaultTrashRequest(itemKey: key, folderRelativePath: folder))
        outcome.affectedItemKeys.insert(key)
        try db.execute(sql: "DELETE FROM fts_items WHERE item_key = ?", arguments: [key])
        try db.execute(sql: "DELETE FROM items WHERE zotero_key = ?", arguments: [key])
        try db.execute(sql: "DELETE FROM sync_outbox WHERE entity_key = ?", arguments: [key])
        return
    }
    if let row = try Row.fetchOne(db, sql: "SELECT parent_item_key, sync_state FROM notes WHERE zotero_key = ?", arguments: [key]) {
        try deleteChild(row: row, table: "notes", key: key, entityType: "note", db: db, outcome: &outcome)
        return
    }
    if let row = try Row.fetchOne(db, sql: "SELECT parent_item_key, sync_state FROM attachments WHERE zotero_key = ?", arguments: [key]) {
        try deleteChild(row: row, table: "attachments", key: key, entityType: "attachment", db: db, outcome: &outcome)
        return
    }
    if let row = try Row.fetchOne(db, sql: "SELECT parent_item_key, sync_state FROM annotations WHERE zotero_key = ?", arguments: [key]) {
        try deleteChild(row: row, table: "annotations", key: key, entityType: "annotation", db: db, outcome: &outcome)
    }
    _ = now
}

private func deleteChild(row: Row, table: String, key: String, entityType: String, db: Database, outcome: inout PullApplyOutcome) throws {
    let state: String = row["sync_state"]
    let parent: String = row["parent_item_key"]
    if state == "dirty" || state == "conflict" {
        outcome.conflicts.append(ZoteroSyncConflictRecord(
            entityType: entityType,
            entityKey: key,
            field: "deleted",
            message: "remote deleted \(entityType) with unpushed local edits"
        ))
        try markOutboxConflict(db, entityType: entityType, entityKey: key, message: "deleted")
        return
    }
    try db.execute(sql: "DELETE FROM \(table) WHERE zotero_key = ?", arguments: [key])
    try db.execute(sql: "DELETE FROM sync_outbox WHERE entity_type = ? AND entity_key = ?", arguments: [entityType, key])
    outcome.affectedItemKeys.insert(parent)
}

private func deleteRemoteCollection(_ key: String, db: Database, outcome: inout PullApplyOutcome) throws {
    guard let state = try String.fetchOne(db, sql: "SELECT sync_state FROM collections WHERE zotero_key = ?", arguments: [key]) else {
        return
    }
    if state == "dirty" || state == "conflict" {
        outcome.conflicts.append(ZoteroSyncConflictRecord(
            entityType: "collection",
            entityKey: key,
            field: "deleted",
            message: "remote deleted a collection with unpushed local edits"
        ))
        try markOutboxConflict(db, entityType: "collection", entityKey: key, message: "deleted")
        return
    }
    let items = try String.fetchAll(db, sql: "SELECT item_key FROM collection_items WHERE collection_key = ?", arguments: [key])
    outcome.affectedItemKeys.formUnion(items)
    try db.execute(sql: "DELETE FROM collections WHERE zotero_key = ?", arguments: [key])
    try db.execute(sql: "DELETE FROM sync_outbox WHERE entity_type = 'collection' AND entity_key = ?", arguments: [key])
}

private func replaceMemberships(_ db: Database, itemKey: String, collections: [String]) throws {
    try db.execute(sql: "DELETE FROM collection_items WHERE item_key = ?", arguments: [itemKey])
    for key in collections {
        let exists = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM collections WHERE zotero_key = ?", arguments: [key]) ?? 0
        guard exists > 0 else { continue }
        try db.execute(
            sql: "INSERT OR IGNORE INTO collection_items (collection_key, item_key) VALUES (?, ?)",
            arguments: [key, itemKey]
        )
    }
}

private func replaceTags(_ db: Database, itemKey: String, tags: [(name: String, type: Int)]) throws {
    try db.execute(sql: "DELETE FROM item_tags WHERE item_key = ?", arguments: [itemKey])
    for tag in tags {
        try db.execute(sql: "INSERT OR IGNORE INTO tags (name) VALUES (?)", arguments: [tag.name])
        try db.execute(
            sql: "INSERT OR IGNORE INTO item_tags (item_key, tag_name, tag_type) VALUES (?, ?, ?)",
            arguments: [itemKey, tag.name, tag.type]
        )
    }
}

func uniqueCiteKey(_ db: Database, preferred: String, owner: String) throws -> String {
    let base = preferred.isEmpty ? "UnknownUntitled" : preferred
    var candidate = base
    var index = 0
    while true {
        let current = try String.fetchOne(db, sql: "SELECT zotero_key FROM items WHERE cite_key = ?", arguments: [candidate])
        if current == nil || current == owner { return candidate }
        candidate = base + citeSuffix(index)
        index += 1
        if index > 200 { return base + owner }
    }
}

private func citeSuffix(_ index: Int) -> String {
    let letters = Array("abcdefghijklmnopqrstuvwxyz")
    if index < letters.count { return String(letters[index]) }
    return "a\(index)"
}

private func markOutboxConflict(_ db: Database, entityType: String, entityKey: String, message: String) throws {
    let stored = message.hasPrefix("conflict:") ? message : "conflict:" + message
    try db.execute(
        sql: """
        UPDATE sync_outbox
        SET attempts = attempts + 1, last_error = ?
        WHERE entity_type = ? AND entity_key = ? AND (last_error IS NULL OR last_error NOT LIKE 'conflict:%')
        """,
        arguments: [stored, entityType, entityKey]
    )
}

private func replacePendingPayload(_ db: Database, entityType: String, entityKey: String, payload: String, version: Int, timestamp: Int64) throws {
    try db.execute(
        sql: """
        UPDATE sync_outbox SET payload_json = ?
        WHERE entity_type = ? AND entity_key = ? AND (last_error IS NULL OR last_error NOT LIKE 'conflict:%')
        """,
        arguments: [payloadWithVersion(payload, version: version), entityType, entityKey]
    )
    if db.changesCount == 0 {
        try db.execute(
            sql: """
            INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, payload_json, created_at)
            VALUES (?, ?, 'upsert', ?, ?, ?)
            """,
            arguments: [entityType, entityKey, ZoteroWriteToken.generate(), payloadWithVersion(payload, version: version), timestamp]
        )
    }
}

private func bumpPendingVersion(_ db: Database, entityType: String, entityKey: String, version: Int) throws {
    let rows = try Row.fetchAll(
        db,
        sql: """
        SELECT id, payload_json FROM sync_outbox
        WHERE entity_type = ? AND entity_key = ? AND (last_error IS NULL OR last_error NOT LIKE 'conflict:%')
        """,
        arguments: [entityType, entityKey]
    )
    for row in rows {
        let id: Int64 = row["id"]
        let payload: String = row["payload_json"] ?? "{}"
        try db.execute(
            sql: "UPDATE sync_outbox SET payload_json = ? WHERE id = ?",
            arguments: [payloadWithVersion(payload, version: version), id]
        )
    }
}

private func payloadWithVersion(_ payload: String, version: Int) -> String {
    guard var object = jsonObject(payload) else { return payload }
    object["version"] = version
    if let body = object["bodyJSON"] as? String, var bodyObject = jsonObject(body) {
        bodyObject["version"] = version
        object["bodyJSON"] = canonical(bodyObject)
    }
    return canonical(object)
}

private func positionJSON(_ value: Any?) -> String {
    if let text = value as? String {
        if jsonObject(text) != nil || (text.trimmingCharacters(in: .whitespaces).hasPrefix("{")) {
            return text
        }
        return text
    }
    if let object = value as? [String: Any] {
        return canonical(object)
    }
    return "{}"
}

private func pageIndex(_ position: String) -> Int {
    if let object = jsonObject(position), let page = ZoteroRemote.int(object["pageIndex"]) {
        return page
    }
    return 0
}
