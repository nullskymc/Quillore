import Foundation
import GRDB

/// Clears legacy Zotero note outbox rows (notes now sync via BlobStore) and rebases clean
/// HTTP 412 item/collection conflicts (where `scalarConflicts` and `tagConflicts` are empty)
/// onto the latest remote/local version with a fresh write token so they push automatically.
func reconcileOutboxBeforePush(store: LibraryStore) throws {
    try store.database.write { db in
        try db.execute(sql: "DELETE FROM sync_outbox WHERE entity_type = 'note'")
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT id, entity_type, entity_key, payload_json, last_error
            FROM sync_outbox
            WHERE last_error LIKE 'conflict:%' AND entity_type IN ('item', 'collection')
            ORDER BY id
            """
        )
        for row in rows {
            let id: Int64 = row["id"]
            let entityType: String = row["entity_type"]
            let entityKey: String = row["entity_key"]
            let payloadJSON: String? = row["payload_json"]
            guard let lastError = row["last_error"] as String?, lastError.hasPrefix("conflict:") else { continue }
            let jsonText = String(lastError.dropFirst("conflict:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard jsonText.hasPrefix("{"), let data = jsonText.data(using: .utf8),
                  let conflict = try? SyncJSON.decoder().decode(ZoteroConflictPayload.self, from: data) else {
                continue
            }
            guard conflict.statusCode == 412,
                  conflict.scalarConflicts.isEmpty,
                  conflict.tagConflicts.isEmpty,
                  conflict.noteConflictFileName == nil,
                  conflict.noteRemoteMarkdown == nil,
                  !conflict.annotationNeedsConfirmation else {
                continue
            }
            guard let remoteObject = jsonObject(conflict.remoteRawJSON),
                  let remoteVersion = extractedVersion(from: remoteObject),
                  remoteVersion > 0 else {
                continue
            }
            let table = entityType == "collection" ? "collections" : "items"
            let dbVersion = try Int.fetchOne(
                db,
                sql: "SELECT version FROM \(table) WHERE zotero_key = ?",
                arguments: [entityKey]
            ) ?? 0
            let targetVersion = max(remoteVersion, dbVersion)
            let updatedPayload = payloadWithUpdatedVersion(payloadJSON, version: targetVersion)
            try db.execute(
                sql: "UPDATE sync_outbox SET attempts = 0, last_error = NULL, write_token = ?, payload_json = ? WHERE id = ?",
                arguments: [ZoteroWriteToken.generate(), updatedPayload, id]
            )
            try db.execute(
                sql: "UPDATE \(table) SET sync_state = 'dirty' WHERE zotero_key = ? AND sync_state = 'conflict'",
                arguments: [entityKey]
            )
        }
    }
}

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
        let dbItemVersion: Int? = row.entityType == OutboxEntityType.item.rawValue
            ? try store.database.read { db in
                try Int.fetchOne(db, sql: "SELECT version FROM items WHERE zotero_key = ?", arguments: [row.entityKey])
            }
            : nil
        let isWrapped = object["bodyJSON"] != nil || object["base"] != nil || object["local"] != nil
        if isWrapped {
            if var wrapper = try? SyncJSON.decoder().decode(OutboxMutationPayload.self, from: data),
               let bodyJSON = wrapper.bodyJSON,
               let bodyObject = jsonObject(bodyJSON) {
                var sanitized = ZoteroItemSchema.sanitizeOutboxObject(bodyObject, entityType: row.entityType)
                var changed = false
                if let dbItemVersion, dbItemVersion > wrapper.version {
                    wrapper.version = dbItemVersion
                    changed = true
                }
                if let dbItemVersion, dbItemVersion > jsonVersion(sanitized["version"]) {
                    sanitized["version"] = dbItemVersion
                    changed = true
                }
                let sanitizedText = try StableJSON.string(from: sanitized, pretty: false)
                if sanitizedText != bodyJSON {
                    wrapper.bodyJSON = sanitizedText
                    changed = true
                }
                if changed {
                    let encoded = String(decoding: try SyncJSON.encoder().encode(wrapper), as: UTF8.self)
                    try outbox.replacePayload(id: row.id, payloadJSON: encoded)
                }
            }
        } else {
            var sanitized = ZoteroItemSchema.sanitizeOutboxObject(object, entityType: row.entityType)
            if let dbItemVersion, dbItemVersion > jsonVersion(sanitized["version"]) {
                sanitized["version"] = dbItemVersion
            }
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
            sql: "SELECT item_type, raw_zotero_json, extra, venue, version FROM items WHERE zotero_key = ?",
            arguments: [itemKey]
        ) else {
            return false
        }
        let itemType: String = row["item_type"]
        let rawJSON: String = row["raw_zotero_json"]
        let dbVersion: Int = row["version"]
        guard let object = jsonObject(rawJSON) else { return false }
        var sanitized = ZoteroItemSchema.sanitizeItemObject(object, itemType: itemType)
        if dbVersion > jsonVersion(sanitized["version"]) {
            sanitized["version"] = dbVersion
        }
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
    if let text = value as? String { return Int(text) ?? 0 }
    return 0
}

private func extractedVersion(from object: [String: Any]) -> Int? {
    let top = jsonVersion(object["version"])
    if top > 0 { return top }
    if let data = object["data"] as? [String: Any] {
        let inner = jsonVersion(data["version"])
        if inner > 0 { return inner }
    }
    return nil
}

private func payloadWithUpdatedVersion(_ payload: String?, version: Int) -> String? {
    guard let payload, var object = jsonObject(payload) else { return payload }
    object["version"] = version
    if let body = object["bodyJSON"] as? String, var bodyObject = jsonObject(body),
       let updatedBody = try? StableJSON.string(from: {
           bodyObject["version"] = version
           return bodyObject
       }(), pretty: false) {
        object["bodyJSON"] = updatedBody
    }
    return (try? StableJSON.string(from: object, pretty: false)) ?? payload
}
