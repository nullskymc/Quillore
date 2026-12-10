import Foundation

struct ZoteroSourceLibrary {
    struct Creator {
        var firstName: String
        var lastName: String
        var fieldMode: Int
        var creatorType: String
        var orderIndex: Int
    }

    struct Item {
        var itemID: Int
        var key: String
        var itemType: String
        var dateAdded: String?
        var dateModified: String?
        var version: Int
        var fields: [String: String]
        var creators: [Creator]
        var tags: [(name: String, type: Int)]
        var collectionKeys: [String]
        var relations: [String: [String]]
    }

    struct Attachment {
        var itemID: Int
        var key: String
        var parentKey: String?
        var linkMode: Int
        var contentType: String?
        var path: String?
        var dateAdded: String?
        var dateModified: String?
        var version: Int
        var deleted: Bool
        var title: String?
        var url: String?
    }

    struct Note {
        var key: String
        var parentKey: String?
        var html: String
        var dateAdded: String?
        var dateModified: String?
        var version: Int
        var deleted: Bool
    }

    struct Collection {
        var key: String
        var name: String
        var parentKey: String?
        var version: Int
        var relations: [String: [String]]
        var deleted: Bool
    }

    var collections: [Collection]
    var items: [Item]
    var attachments: [Attachment]
    var notes: [Note]
    var trashedCount: Int
    var trashedKeys: Set<String>
    var libraryVersion: String?
    var userID: String?
}

enum ZoteroLibraryReader {
    static func read(databasePath: String) throws -> ZoteroSourceLibrary {
        let opened = try ZoteroDatabaseOpener.open(path: databasePath)
        defer { opened.dispose() }
        let db = opened.connection
        let tables = try db.tableNames()
        for required in ["items", "itemTypes", "itemAttachments", "collections"] where !tables.contains(required) {
            throw ZoteroMigrationError.schema("missing table \(required)")
        }

        let itemColumns = try columns(db, "items")
        let collectionColumns = try columns(db, "collections")
        let deletedItemIDs = try idSet(db, table: "deletedItems", column: "itemID", tables: tables)
        let deletedCollectionIDs = try idSet(db, table: "deletedCollections", column: "collectionID", tables: tables)
        let userLibraryIDs = try userLibraries(db, tables: tables)

        var itemsByID: [Int: MutableItem] = [:]
        let itemRows = try db.query("""
        SELECT i.itemID, i.key, t.typeName, \(sql(itemColumns, "dateAdded", "i")), \(sql(itemColumns, "dateModified", "i")), \(sql(itemColumns, "version", "i")), \(sql(itemColumns, "libraryID", "i"))
        FROM items i
        JOIN itemTypes t ON t.itemTypeID = i.itemTypeID
        """)
        for row in itemRows {
            guard let idText = row[0], let itemID = Int(idText), let key = row[1], let typeName = row[2] else { continue }
            let libraryID = row[6].flatMap(Int.init)
            if let userLibraryIDs, let libraryID, !userLibraryIDs.contains(libraryID) { continue }
            if userLibraryIDs != nil, libraryID == nil { continue }
            itemsByID[itemID] = MutableItem(
                itemID: itemID,
                key: key,
                itemType: typeName,
                dateAdded: row[3],
                dateModified: row[4],
                version: Int(row[5] ?? "") ?? 0,
                deleted: deletedItemIDs.contains(itemID)
            )
        }

        if tables.contains("itemData"), tables.contains("fields"), tables.contains("itemDataValues") {
            let fieldRows = try db.query("""
            SELECT d.itemID, f.fieldName, v.value
            FROM itemData d
            JOIN fields f ON f.fieldID = d.fieldID
            JOIN itemDataValues v ON v.valueID = d.valueID
            """)
            for row in fieldRows {
                guard let id = row[0].flatMap(Int.init), let name = row[1], var item = itemsByID[id] else { continue }
                item.fields[name] = row[2] ?? ""
                itemsByID[id] = item
            }
        }

        if tables.contains("itemCreators"), tables.contains("creators"), tables.contains("creatorTypes") {
            let creatorColumns = try columns(db, "creators")
            let first = creatorColumns.contains("firstName") ? "c.firstName" : "NULL"
            let last = creatorColumns.contains("lastName") ? "c.lastName" : "NULL"
            let mode = creatorColumns.contains("fieldMode") ? "c.fieldMode" : "0"
            let creatorRows = try db.query("""
            SELECT ic.itemID, \(first), \(last), \(mode), ct.creatorType, ic.orderIndex
            FROM itemCreators ic
            JOIN creators c ON c.creatorID = ic.creatorID
            JOIN creatorTypes ct ON ct.creatorTypeID = ic.creatorTypeID
            """)
            for row in creatorRows {
                guard let id = row[0].flatMap(Int.init), var item = itemsByID[id] else { continue }
                item.creators.append(ZoteroSourceLibrary.Creator(
                    firstName: row[1] ?? "",
                    lastName: row[2] ?? "",
                    fieldMode: Int(row[3] ?? "") ?? 0,
                    creatorType: row[4] ?? "author",
                    orderIndex: Int(row[5] ?? "") ?? 0
                ))
                itemsByID[id] = item
            }
        }

        if tables.contains("itemTags"), tables.contains("tags") {
            let tagRows = try db.query("""
            SELECT it.itemID, t.name, it.type
            FROM itemTags it
            JOIN tags t ON t.tagID = it.tagID
            """)
            for row in tagRows {
                guard let id = row[0].flatMap(Int.init), let name = row[1], var item = itemsByID[id] else { continue }
                item.tags.append((name: name, type: Int(row[2] ?? "") ?? 0))
                itemsByID[id] = item
            }
        }

        var collectionIDToKey: [Int: String] = [:]
        var collections: [ZoteroSourceLibrary.Collection] = []
        if collectionColumns.contains("key") {
            let parentSelect = collectionColumns.contains("parentCollectionID") ? "c.parentCollectionID" : "NULL"
            let versionSelect = collectionColumns.contains("version") ? "c.version" : "0"
            let librarySelect = collectionColumns.contains("libraryID") ? "c.libraryID" : "NULL"
            let nameColumn = collectionColumns.contains("collectionName") ? "c.collectionName" : "c.name"
            let collectionRows = try db.query("""
            SELECT c.collectionID, c.key, \(nameColumn), \(parentSelect), \(versionSelect), \(librarySelect)
            FROM collections c
            """)
            for row in collectionRows {
                guard let id = row[0].flatMap(Int.init), let key = row[1] else { continue }
                let libraryID = row[5].flatMap(Int.init)
                if let userLibraryIDs, let libraryID, !userLibraryIDs.contains(libraryID) { continue }
                collectionIDToKey[id] = key
            }
            for row in collectionRows {
                guard let id = row[0].flatMap(Int.init), let key = row[1], let name = row[2] else { continue }
                let libraryID = row[5].flatMap(Int.init)
                if let userLibraryIDs, let libraryID, !userLibraryIDs.contains(libraryID) { continue }
                let parentKey = row[3].flatMap(Int.init).flatMap { collectionIDToKey[$0] }
                collections.append(ZoteroSourceLibrary.Collection(
                    key: key,
                    name: name,
                    parentKey: parentKey,
                    version: Int(row[4] ?? "") ?? 0,
                    relations: [:],
                    deleted: deletedCollectionIDs.contains(id)
                ))
            }
        }

        if tables.contains("collectionItems") {
            let links = try db.query("""
            SELECT ci.collectionID, ci.itemID
            FROM collectionItems ci
            """)
            for row in links {
                guard let collectionID = row[0].flatMap(Int.init),
                      let itemID = row[1].flatMap(Int.init),
                      let collectionKey = collectionIDToKey[collectionID],
                      var item = itemsByID[itemID] else { continue }
                item.collectionKeys.append(collectionKey)
                itemsByID[itemID] = item
            }
        }

        if tables.contains("itemRelations"), tables.contains("relationPredicates") {
            let relations = try db.query("""
            SELECT r.itemID, p.predicate, r.object
            FROM itemRelations r
            JOIN relationPredicates p ON p.predicateID = r.predicateID
            """)
            for row in relations {
                guard let itemID = row[0].flatMap(Int.init),
                      let predicate = row[1],
                      let object = row[2],
                      var item = itemsByID[itemID] else { continue }
                item.relations[predicate, default: []].append(object)
                itemsByID[itemID] = item
            }
        }

        if tables.contains("collectionRelations"), tables.contains("relationPredicates") {
            let relations = try db.query("""
            SELECT r.collectionID, p.predicate, r.object
            FROM collectionRelations r
            JOIN relationPredicates p ON p.predicateID = r.predicateID
            """)
            var grouped: [String: [String: [String]]] = [:]
            for row in relations {
                guard let collectionID = row[0].flatMap(Int.init),
                      let key = collectionIDToKey[collectionID],
                      let predicate = row[1],
                      let object = row[2] else { continue }
                grouped[key, default: [:]][predicate, default: []].append(object)
            }
            collections = collections.map { collection in
                var copy = collection
                copy.relations = grouped[collection.key] ?? [:]
                return copy
            }
        }

        var attachments: [ZoteroSourceLibrary.Attachment] = []
        let attachmentRows = try db.query("""
        SELECT a.itemID, i.key, p.key, a.linkMode, a.contentType, a.path
        FROM itemAttachments a
        JOIN items i ON i.itemID = a.itemID
        LEFT JOIN items p ON p.itemID = a.parentItemID
        """)
        for row in attachmentRows {
            guard let itemID = row[0].flatMap(Int.init), let key = row[1], let item = itemsByID[itemID] else { continue }
            attachments.append(ZoteroSourceLibrary.Attachment(
                itemID: itemID,
                key: key,
                parentKey: row[2],
                linkMode: Int(row[3] ?? "") ?? -1,
                contentType: row[4],
                path: row[5],
                dateAdded: item.dateAdded,
                dateModified: item.dateModified,
                version: item.version,
                deleted: item.deleted,
                title: Self.nonEmpty(item.fields["title"]),
                url: Self.nonEmpty(item.fields["url"])
            ))
        }

        var notes: [ZoteroSourceLibrary.Note] = []
        if tables.contains("itemNotes") {
            let noteRows = try db.query("""
            SELECT n.itemID, n.parentItemID, n.note
            FROM itemNotes n
            """)
            for row in noteRows {
                guard let itemID = row[0].flatMap(Int.init), let item = itemsByID[itemID] else { continue }
                let parentKey = row[1].flatMap(Int.init).flatMap { itemsByID[$0]?.key }
                notes.append(ZoteroSourceLibrary.Note(
                    key: item.key,
                    parentKey: parentKey,
                    html: row[2] ?? "",
                    dateAdded: item.dateAdded,
                    dateModified: item.dateModified,
                    version: item.version,
                    deleted: item.deleted
                ))
            }
        }

        let bibliographic = itemsByID.values
            .filter { item in
                !item.deleted && !["attachment", "note", "annotation"].contains(item.itemType)
            }
            .map { item in
                ZoteroSourceLibrary.Item(
                    itemID: item.itemID,
                    key: item.key,
                    itemType: item.itemType,
                    dateAdded: item.dateAdded,
                    dateModified: item.dateModified,
                    version: item.version,
                    fields: item.fields,
                    creators: item.creators.sorted { lhs, rhs in
                        if lhs.orderIndex != rhs.orderIndex { return lhs.orderIndex < rhs.orderIndex }
                        return lhs.lastName < rhs.lastName
                    },
                    tags: item.tags.sorted { $0.name < $1.name },
                    collectionKeys: Array(Set(item.collectionKeys)).sorted(),
                    relations: item.relations
                )
            }
            .sorted { $0.key < $1.key }

        let liveCollections = collections.filter { !$0.deleted }.sorted { $0.key < $1.key }
        let libraryVersion = try libraryVersion(db, tables: tables, columns: try columns(db, "libraries", present: tables.contains("libraries")))
        let userID = try userID(db, tables: tables)

        return ZoteroSourceLibrary(
            collections: liveCollections,
            items: bibliographic,
            attachments: attachments.sorted { $0.key < $1.key },
            notes: notes.sorted { $0.key < $1.key },
            trashedCount: itemsByID.values.filter(\.deleted).count,
            trashedKeys: Set(itemsByID.values.filter(\.deleted).map(\.key)),
            libraryVersion: libraryVersion,
            userID: userID
        )
    }

    private struct MutableItem {
        var itemID: Int
        var key: String
        var itemType: String
        var dateAdded: String?
        var dateModified: String?
        var version: Int
        var deleted: Bool
        var fields: [String: String] = [:]
        var creators: [ZoteroSourceLibrary.Creator] = []
        var tags: [(name: String, type: Int)] = []
        var collectionKeys: [String] = []
        var relations: [String: [String]] = [:]
    }

    private static func columns(_ db: SQLiteReadOnly, _ table: String, present: Bool = true) throws -> Set<String> {
        guard present else { return [] }
        let rows = try db.query("PRAGMA table_info(\(table))")
        return Set(rows.compactMap { $0.count > 1 ? $0[1] : nil })
    }

    private static func sql(_ columns: Set<String>, _ name: String, _ alias: String) -> String {
        columns.contains(name) ? "\(alias).\(name)" : "NULL"
    }

    private static func idSet(_ db: SQLiteReadOnly, table: String, column: String, tables: Set<String>) throws -> Set<Int> {
        guard tables.contains(table) else { return [] }
        let rows = try db.query("SELECT \(column) FROM \(table)")
        return Set(rows.compactMap { row in
            guard let text = row.first ?? nil else { return nil }
            return Int(text)
        })
    }

    private static func userLibraries(_ db: SQLiteReadOnly, tables: Set<String>) throws -> Set<Int>? {
        guard tables.contains("libraries") else { return nil }
        let libraryColumns = try columns(db, "libraries")
        guard libraryColumns.contains("type"), libraryColumns.contains("libraryID") else { return nil }
        let rows = try db.query("SELECT libraryID FROM libraries WHERE type = 'user'")
        return Set(rows.compactMap { row in
            guard let text = row.first ?? nil else { return nil }
            return Int(text)
        })
    }

    private static func libraryVersion(_ db: SQLiteReadOnly, tables: Set<String>, columns: Set<String>) throws -> String? {
        guard tables.contains("libraries"), columns.contains("version"), columns.contains("type") else { return nil }
        let rows = try db.query("SELECT version FROM libraries WHERE type = 'user' LIMIT 1")
        return rows.first?.first ?? nil
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func userID(_ db: SQLiteReadOnly, tables: Set<String>) throws -> String? {
        guard tables.contains("settings") else { return nil }
        let rows = try db.query("SELECT value FROM settings WHERE setting = 'account' AND key = 'userID' LIMIT 1")
        guard let value = rows.first?.first ?? nil, !value.isEmpty else { return nil }
        return value
    }
}
