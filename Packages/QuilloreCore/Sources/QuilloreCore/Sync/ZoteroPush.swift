import Foundation
import GRDB

/// Attaches `base` and `local` snapshots to M1 outbox rows so a 412 can be merged and retried.
func enrichOutboxSnapshots(store: LibraryStore) throws {
    let outbox = try SyncOutbox(database: store.database)
    for row in try outbox.pending() {
        guard let payload = row.payloadJSON,
              let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["bodyJSON"] == nil, object["base"] == nil, object["local"] == nil else {
            continue
        }
        guard let snapshots = try fieldSnapshots(store: store, row: row) else { continue }
        let version = jsonVersion(object["version"])
        let wrapped = OutboxMutationPayload(
            version: version,
            bodyJSON: payload,
            base: snapshots.base,
            local: snapshots.local
        )
        let encoded = String(decoding: try SyncJSON.encoder().encode(wrapped), as: UTF8.self)
        try outbox.replacePayload(id: row.id, payloadJSON: encoded)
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
