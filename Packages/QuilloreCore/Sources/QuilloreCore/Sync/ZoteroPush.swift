import Foundation
import GRDB

/// Sanitizes pending outbox payloads against Zotero schema rules and attaches `base` and `local`
/// snapshots to M1 outbox rows so a 412 can be merged and retried.
func enrichOutboxSnapshots(store: LibraryStore) throws {
    let outbox = try SyncOutbox(database: store.database)
    var repairedItemKeys: [String] = []
    for row in try outbox.pending() {
        guard let payload = row.payloadJSON,
              let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            continue
        }
        let isWrapped = object["bodyJSON"] != nil || object["base"] != nil || object["local"] != nil
        if isWrapped {
            if var wrapper = try? SyncJSON.decoder().decode(OutboxMutationPayload.self, from: data),
               let bodyJSON = wrapper.bodyJSON,
               let bodyObject = jsonObject(bodyJSON) {
                let sanitized = ZoteroItemSchema.sanitizeOutboxObject(bodyObject, entityType: row.entityType)
                let sanitizedText = try StableJSON.string(from: sanitized, pretty: false)
                if sanitizedText != bodyJSON {
                    wrapper.bodyJSON = sanitizedText
                    let encoded = String(decoding: try SyncJSON.encoder().encode(wrapper), as: UTF8.self)
                    try outbox.replacePayload(id: row.id, payloadJSON: encoded)
                }
            }
        } else {
            let sanitized = ZoteroItemSchema.sanitizeOutboxObject(object, entityType: row.entityType)
            let sanitizedText = try StableJSON.string(from: sanitized, pretty: false)
            if let snapshots = try fieldSnapshots(store: store, row: row) {
                let version = jsonVersion(sanitized["version"])
                let wrapped = OutboxMutationPayload(
                    version: version,
                    bodyJSON: sanitizedText,
                    base: snapshots.base,
                    local: snapshots.local
                )
                let encoded = String(decoding: try SyncJSON.encoder().encode(wrapped), as: UTF8.self)
                try outbox.replacePayload(id: row.id, payloadJSON: encoded)
            } else if sanitizedText != payload {
                try outbox.replacePayload(id: row.id, payloadJSON: sanitizedText)
            }
        }
        if row.entityType == OutboxEntityType.item.rawValue,
           row.operation == OutboxOperation.upsert.rawValue,
           try repairStoredItemJSONIfNeeded(store: store, itemKey: row.entityKey) {
            repairedItemKeys.append(row.entityKey)
        }
    }
    for key in Set(repairedItemKeys) {
        try? store.writeMeta(itemKey: key)
    }
}

private func repairStoredItemJSONIfNeeded(store: LibraryStore, itemKey: String) throws -> Bool {
    try store.database.write { db in
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT item_type, raw_zotero_json, extra, venue FROM items WHERE zotero_key = ?",
            arguments: [itemKey]
        ) else {
            return false
        }
        let itemType: String = row["item_type"]
        let rawJSON: String = row["raw_zotero_json"]
        guard let object = jsonObject(rawJSON) else { return false }
        let sanitized = ZoteroItemSchema.sanitizeItemObject(object, itemType: itemType)
        let sanitizedJSON = try StableJSON.string(from: sanitized, pretty: false)
        guard sanitizedJSON != rawJSON else { return false }
        let existingExtra: String? = row["extra"]
        let extraText = (sanitized["extra"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedExtra = (extraText?.isEmpty == false ? extraText : nil) ?? existingExtra
        let resolvedVenue = ZoteroVenue.extract(from: sanitized) ?? (row["venue"] as String?)
        try db.execute(
            sql: "UPDATE items SET raw_zotero_json = ?, extra = ?, venue = ? WHERE zotero_key = ?",
            arguments: [sanitizedJSON, resolvedExtra, resolvedVenue, itemKey]
        )
        return true
    }
}

private func fieldSnapshots(store: LibraryStore, row: OutboxEntry) throws -> (base: ItemFieldSnapshot, local: ItemFieldSnapshot)? {
    try store.database.read { db in
        switch row.entityType {
        case OutboxEntityType.note.rawValue:
            guard let note = try Row.fetchOne(
                db,
                sql: "SELECT title, markdown, last_synced_json, updated_at FROM notes WHERE zotero_key = ?",
                arguments: [row.entityKey]
            ) else {
                return nil
            }
            let updated: Int64 = note["updated_at"]
            let modified = Date(timeIntervalSince1970: TimeInterval(updated))
            let localMarkdown: String = note["markdown"]
            let title: String = note["title"] ?? ""
            let last: String? = note["last_synced_json"]
            let baseMarkdown = noteMarkdown(from: last) ?? ""
            return (
                ItemFieldSnapshot(title: title, noteMarkdown: baseMarkdown, modifiedAt: modified),
                ItemFieldSnapshot(title: title, noteMarkdown: localMarkdown, modifiedAt: modified)
            )
        case OutboxEntityType.item.rawValue:
            guard let item = try Row.fetchOne(
                db,
                sql: """
                SELECT title, year, doi, venue, last_synced_json, updated_at
                FROM items WHERE zotero_key = ?
                """,
                arguments: [row.entityKey]
            ) else {
                return nil
            }
            let updated: Int64 = item["updated_at"]
            let modified = Date(timeIntervalSince1970: TimeInterval(updated))
            let year: Int? = item["year"]
            let tags = try String.fetchAll(
                db,
                sql: "SELECT tag_name FROM item_tags WHERE item_key = ? ORDER BY tag_name",
                arguments: [row.entityKey]
            )
            let local = ItemFieldSnapshot(
                title: HTMLEntities.decode(item["title"]),
                year: year.map(String.init),
                doi: item["doi"],
                venue: (item["venue"] as String?).flatMap(HTMLEntities.nonEmptyDecoded),
                tags: tags,
                modifiedAt: modified
            )
            let base = snapshot(from: item["last_synced_json"], fallback: local)
            return (base, local)
        case OutboxEntityType.collection.rawValue:
            guard let collection = try Row.fetchOne(
                db,
                sql: "SELECT name, last_synced_json, updated_at FROM collections WHERE zotero_key = ?",
                arguments: [row.entityKey]
            ) else {
                return nil
            }
            let updated: Int64 = collection["updated_at"]
            let modified = Date(timeIntervalSince1970: TimeInterval(updated))
            let name: String = collection["name"]
            let local = ItemFieldSnapshot(title: name, modifiedAt: modified)
            let baseName = jsonObject(collection["last_synced_json"])?["name"] as? String ?? name
            let base = ItemFieldSnapshot(title: baseName, modifiedAt: modified)
            return (base, local)
        default:
            return nil
        }
    }
}

private func snapshot(from raw: String?, fallback: ItemFieldSnapshot) -> ItemFieldSnapshot {
    guard let raw, let object = jsonObject(raw) else { return fallback }
    let fields = object["data"] as? [String: Any] ?? object
    let date = fields["date"] as? String
    let tags = (fields["tags"] as? [[String: Any]])?.compactMap { $0["tag"] as? String } ?? fallback.tags
    return ItemFieldSnapshot(
        title: (fields["title"] as? String).map(HTMLEntities.decode) ?? fallback.title,
        year: PublicationYear.parse(date).map(String.init) ?? fallback.year,
        doi: (fields["DOI"] as? String) ?? fallback.doi,
        venue: ZoteroVenue.extract(from: fields) ?? fallback.venue,
        tags: tags,
        noteMarkdown: fallback.noteMarkdown,
        modifiedAt: fallback.modifiedAt
    )
}

private func noteMarkdown(from raw: String?) -> String? {
    guard let raw, let object = jsonObject(raw) else { return nil }
    let fields = object["data"] as? [String: Any] ?? object
    guard let html = fields["note"] as? String else { return nil }
    return NoteText.markdown(from: html)
}

private func jsonObject(_ text: String?) -> [String: Any]? {
    guard let text, let data = text.data(using: .utf8) else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
}

private func jsonVersion(_ value: Any?) -> Int {
    if let int = value as? Int { return int }
    if let number = value as? NSNumber { return number.intValue }
    return 0
}
