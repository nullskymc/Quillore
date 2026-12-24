import Foundation
import GRDB

public enum SyncConflictResolutionStrategy: String, Codable, Sendable {
    case keepLocal
    case keepRemote
    case merged
}

public struct SyncConflictEntry: Codable, Equatable, Sendable {
    public var id: String
    public var kind: String
    public var entityKey: String
    public var itemKey: String
    public var title: String
    public var localSummary: String
    public var remoteSummary: String
    public var localContent: String
    public var remoteContent: String
    public var updatedAt: Int64

    public init(
        id: String,
        kind: String,
        entityKey: String,
        itemKey: String,
        title: String,
        localSummary: String,
        remoteSummary: String,
        localContent: String,
        remoteContent: String,
        updatedAt: Int64
    ) {
        self.id = id
        self.kind = kind
        self.entityKey = entityKey
        self.itemKey = itemKey
        self.title = title
        self.localSummary = localSummary
        self.remoteSummary = remoteSummary
        self.localContent = localContent
        self.remoteContent = remoteContent
        self.updatedAt = updatedAt
    }
}

public enum SyncConflictResolver {
    private static let backfilledKey = "note_conflicts_backfilled"

    private struct NoteConflictKey: Hashable, Sendable {
        var itemKey: String
        var fileName: String
    }

    public static func count(vaultRoot: URL) -> Int {
        guard let store = try? LibraryStore.shared(vaultRoot: vaultRoot) else { return 0 }
        return (try? store.database.read { db in
            try Int.fetchOne(
                db,
                sql: """
                SELECT
                    (SELECT COUNT(*) FROM sync_outbox WHERE last_error LIKE 'conflict:%') +
                    (SELECT COUNT(*) FROM (
                        SELECT nc.item_key AS item_key
                        FROM note_conflicts nc
                        JOIN items i ON i.zotero_key = nc.item_key
                        WHERE i.trashed_at IS NULL
                        UNION
                        SELECT n.parent_item_key AS item_key
                        FROM notes n
                        JOIN items i ON i.zotero_key = n.parent_item_key
                        WHERE n.sync_state = 'conflict'
                          AND i.trashed_at IS NULL
                    ))
                """
            ) ?? 0
        }) ?? 0
    }

    static func backfillIfNeeded(store: LibraryStore) throws {
        let alreadyBackfilled = try store.database.read { db -> Bool in
            let value = try String.fetchOne(
                db,
                sql: "SELECT value FROM sync_state WHERE key = ?",
                arguments: [backfilledKey]
            )
            return value == "1"
        }
        if alreadyBackfilled {
            return
        }

        let discovered = try scanNoteConflictsOnDisk(store: store)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        try store.database.write { db in
            for (conflictKey, updatedAt) in discovered {
                try db.execute(
                    sql: """
                    INSERT INTO note_conflicts (item_key, file_name, updated_at)
                    VALUES (?, ?, ?)
                    ON CONFLICT(item_key, file_name) DO UPDATE SET updated_at = excluded.updated_at
                    """,
                    arguments: [conflictKey.itemKey, conflictKey.fileName, updatedAt]
                )
            }
            try db.execute(
                sql: """
                INSERT INTO sync_state (key, value, updated_at)
                VALUES (?, '1', ?)
                ON CONFLICT(key) DO UPDATE SET value = '1', updated_at = excluded.updated_at
                """,
                arguments: [backfilledKey, nowMs]
            )
        }
    }

    public static func reconcile(vaultRoot: URL) throws {
        let store = try LibraryStore.shared(vaultRoot: vaultRoot)
        try reconcile(store: store)
    }

    static func reconcile(store: LibraryStore) throws {
        let onDisk = try scanNoteConflictsOnDisk(store: store)
        let existing: Set<NoteConflictKey> = try store.database.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT item_key, file_name FROM note_conflicts")
            return Set(rows.map { NoteConflictKey(itemKey: $0["item_key"], fileName: $0["file_name"]) })
        }

        let toDelete = existing.subtracting(onDisk.keys)
        let toUpsert = onDisk.filter { !existing.contains($0.key) }
        if toDelete.isEmpty && toUpsert.isEmpty {
            return
        }

        try store.database.write { db in
            for conflictKey in toDelete {
                try db.execute(
                    sql: "DELETE FROM note_conflicts WHERE item_key = ? AND file_name = ?",
                    arguments: [conflictKey.itemKey, conflictKey.fileName]
                )
            }
            for (conflictKey, updatedAt) in toUpsert {
                try db.execute(
                    sql: """
                    INSERT INTO note_conflicts (item_key, file_name, updated_at)
                    VALUES (?, ?, ?)
                    ON CONFLICT(item_key, file_name) DO UPDATE SET updated_at = excluded.updated_at
                    """,
                    arguments: [conflictKey.itemKey, conflictKey.fileName, updatedAt]
                )
            }
        }
    }

    private static func scanNoteConflictsOnDisk(store: LibraryStore) throws -> [NoteConflictKey: Int64] {
        let items: [(key: String, folderRelPath: String)] = try store.database.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT zotero_key, folder_rel_path FROM items WHERE trashed_at IS NULL"
            )
            return rows.map { (key: $0["zotero_key"] as String, folderRelPath: ($0["folder_rel_path"] as String?) ?? "") }
        }

        let layout = VaultLayout(root: store.vaultRoot)
        let fm = FileManager.default
        var discovered: [NoteConflictKey: Int64] = [:]
        for item in items {
            guard !item.folderRelPath.isEmpty,
                  let folderURL = try? layout.url(relativePath: item.folderRelPath),
                  let children = try? fm.contentsOfDirectory(
                    at: folderURL,
                    includingPropertiesForKeys: [.contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                  ) else {
                continue
            }
            for child in children where isConflictFileName(child.lastPathComponent) {
                let attrs = try? fm.attributesOfItem(atPath: child.storagePath)
                let mtime = Int64((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970)
                discovered[NoteConflictKey(itemKey: item.key, fileName: child.lastPathComponent)] = mtime
            }
        }
        return discovered
    }

    private static func isConflictFileName(_ fileName: String) -> Bool {
        fileName.hasPrefix("notes.conflict-")
            && fileName.hasSuffix(".md")
            && !fileName.contains("/")
            && !fileName.contains("\\")
    }

    public static func list(vaultRoot: URL, reconcile shouldReconcile: Bool = false) throws -> [SyncConflictEntry] {
        let store = try LibraryStore.shared(vaultRoot: vaultRoot)
        if shouldReconcile {
            try reconcile(store: store)
        }
        let outbox = try SyncOutbox(database: store.database)
        let outboxConflicts = try outbox.conflicts()
        var entries: [SyncConflictEntry] = []

        for row in outboxConflicts {
            let title = (try? itemTitle(forEntityType: row.entityType, entityKey: row.entityKey, database: store.database))
                ?? row.entityKey
            let remoteMessage = row.lastError?.replacingOccurrences(of: "conflict:", with: "").trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            entries.append(SyncConflictEntry(
                id: "outbox:\(row.id)",
                kind: "outbox",
                entityKey: row.entityKey,
                itemKey: row.entityType == "item" ? row.entityKey : "",
                title: title,
                localSummary: "\(row.entityType) \(row.operation)",
                remoteSummary: remoteMessage,
                localContent: row.payloadJSON ?? "{}",
                remoteContent: remoteMessage,
                updatedAt: row.createdAt
            ))
        }

        let (indexedByItem, candidateItems): ([String: [String]], [(key: String, title: String, folderRelPath: String, hasConflictFlag: Bool)]) = try store.database.read { db in
            var indexed: [String: [String]] = [:]
            let conflictRows = try Row.fetchAll(
                db,
                sql: """
                SELECT nc.item_key, nc.file_name
                FROM note_conflicts nc
                JOIN items i ON i.zotero_key = nc.item_key
                WHERE i.trashed_at IS NULL
                ORDER BY nc.item_key ASC, nc.file_name DESC
                """
            )
            for row in conflictRows {
                let itemKey: String = row["item_key"]
                let fileName: String = row["file_name"]
                indexed[itemKey, default: []].append(fileName)
            }

            let rows = try Row.fetchAll(
                db,
                sql: """
                WITH candidate_keys(item_key) AS (
                    SELECT nc.item_key FROM note_conflicts nc
                    UNION
                    SELECT n.parent_item_key FROM notes n WHERE n.sync_state = 'conflict'
                )
                SELECT i.zotero_key, i.title, i.folder_rel_path,
                       EXISTS(SELECT 1 FROM notes n WHERE n.parent_item_key = i.zotero_key AND n.sync_state = 'conflict') AS has_flag
                FROM candidate_keys ck
                JOIN items i ON i.zotero_key = ck.item_key
                WHERE i.trashed_at IS NULL
                ORDER BY i.zotero_key
                """
            )
            let candidates = rows.map { row in
                (
                    key: row["zotero_key"] as String,
                    title: (row["title"] as String?) ?? "",
                    folderRelPath: (row["folder_rel_path"] as String?) ?? "",
                    hasConflictFlag: ((row["has_flag"] as Int?) ?? 0) != 0
                )
            }
            return (indexed, candidates)
        }

        let layout = VaultLayout(root: store.vaultRoot)
        let fm = FileManager.default
        var staleRows: [NoteConflictKey] = []
        var discoveredRows: [(key: NoteConflictKey, updatedAt: Int64)] = []

        for item in candidateItems {
            let folderURL: URL? = item.folderRelPath.isEmpty ? nil : (try? layout.url(relativePath: item.folderRelPath))

            var existingFiles: [URL] = []
            if let indexedFiles = indexedByItem[item.key] {
                for fileName in indexedFiles {
                    guard let folderURL, isConflictFileName(fileName) else {
                        staleRows.append(NoteConflictKey(itemKey: item.key, fileName: fileName))
                        continue
                    }
                    let fileURL = folderURL.appendingPathComponent(fileName)
                    if fm.fileExists(atPath: fileURL.storagePath) {
                        existingFiles.append(fileURL)
                    } else {
                        staleRows.append(NoteConflictKey(itemKey: item.key, fileName: fileName))
                    }
                }
            }

            if existingFiles.isEmpty && item.hasConflictFlag,
               let folderURL,
               let children = try? fm.contentsOfDirectory(
                   at: folderURL,
                   includingPropertiesForKeys: [.contentModificationDateKey],
                   options: [.skipsHiddenFiles]
               ) {
                let found = children
                    .filter { isConflictFileName($0.lastPathComponent) }
                    .sorted { $0.lastPathComponent > $1.lastPathComponent }
                for file in found {
                    existingFiles.append(file)
                    let attrs = try? fm.attributesOfItem(atPath: file.storagePath)
                    let mtime = Int64((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970)
                    discoveredRows.append((NoteConflictKey(itemKey: item.key, fileName: file.lastPathComponent), mtime))
                }
            }

            if existingFiles.isEmpty && !item.hasConflictFlag {
                continue
            }

            let localMarkdown: String
            if let folderURL {
                localMarkdown = (try? loadLocalNotesText(database: store.database, itemKey: item.key, folderURL: folderURL)) ?? ""
            } else {
                localMarkdown = ""
            }

            if let file = existingFiles.first {
                guard let rawRemote = try? String(contentsOf: file, encoding: .utf8) else {
                    staleRows.append(NoteConflictKey(itemKey: item.key, fileName: file.lastPathComponent))
                    continue
                }
                let remoteMarkdown = stripConflictBanner(rawRemote)
                let attrs = try? fm.attributesOfItem(atPath: file.storagePath)
                let mtime = Int64((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970)
                entries.append(SyncConflictEntry(
                    id: "note:\(item.key):\(file.lastPathComponent)",
                    kind: "note",
                    entityKey: item.key,
                    itemKey: item.key,
                    title: item.title,
                    localSummary: "local notes.md",
                    remoteSummary: file.lastPathComponent,
                    localContent: localMarkdown,
                    remoteContent: remoteMarkdown,
                    updatedAt: mtime
                ))
            } else if item.hasConflictFlag {
                entries.append(SyncConflictEntry(
                    id: "note:\(item.key):",
                    kind: "note",
                    entityKey: item.key,
                    itemKey: item.key,
                    title: item.title,
                    localSummary: "local notes.md",
                    remoteSummary: "sync_state = conflict",
                    localContent: localMarkdown,
                    remoteContent: localMarkdown,
                    updatedAt: Int64(Date().timeIntervalSince1970)
                ))
            }
        }

        if !staleRows.isEmpty || !discoveredRows.isEmpty {
            let staleToDelete = staleRows
            let newlyDiscovered = discoveredRows
            try? store.database.write { db in
                for stale in staleToDelete {
                    try db.execute(
                        sql: "DELETE FROM note_conflicts WHERE item_key = ? AND file_name = ?",
                        arguments: [stale.itemKey, stale.fileName]
                    )
                }
                for discovered in newlyDiscovered {
                    try db.execute(
                        sql: """
                        INSERT INTO note_conflicts (item_key, file_name, updated_at)
                        VALUES (?, ?, ?)
                        ON CONFLICT(item_key, file_name) DO UPDATE SET updated_at = excluded.updated_at
                        """,
                        arguments: [discovered.key.itemKey, discovered.key.fileName, discovered.updatedAt]
                    )
                }
            }
        }

        return entries
    }

    public static func resolve(
        vaultRoot: URL,
        id: String,
        strategy: SyncConflictResolutionStrategy,
        mergedContent: String? = nil
    ) throws {
        if id.hasPrefix("outbox:") {
            let rawID = String(id.dropFirst("outbox:".count))
            guard let rowID = Int64(rawID) else {
                throw LibraryError.invalidArgument("无效的冲突条目标识: \(id)")
            }
            let store = try LibraryStore.shared(vaultRoot: vaultRoot)
            let outbox = try SyncOutbox(database: store.database)
            switch strategy {
            case .keepRemote:
                try outbox.markSent(id: rowID)
            case .keepLocal:
                _ = try outbox.rotateWriteToken(id: rowID)
                try store.database.write { db in
                    try db.execute(sql: "UPDATE sync_outbox SET last_error = NULL WHERE id = ?", arguments: [rowID])
                }
            case .merged:
                if let mergedContent, !mergedContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try outbox.replacePayload(id: rowID, payloadJSON: mergedContent)
                }
                _ = try outbox.rotateWriteToken(id: rowID)
                try store.database.write { db in
                    try db.execute(sql: "UPDATE sync_outbox SET last_error = NULL WHERE id = ?", arguments: [rowID])
                }
            }
            return
        }

        guard id.hasPrefix("note:") else {
            throw LibraryError.invalidArgument("未知的冲突标识: \(id)")
        }
        let remainder = String(id.dropFirst("note:".count))
        let parts = remainder.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let itemKey = parts.first.map(String.init), ZoteroKey.isValid(itemKey) else {
            throw LibraryError.invalidArgument("无效的文献冲突标识: \(id)")
        }
        let fileName = parts.count > 1 ? String(parts[1]) : ""

        let store = try LibraryStore.shared(vaultRoot: vaultRoot)
        let folderRelPath: String = try store.database.read { db in
            guard let rel = try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [itemKey]) else {
                throw LibraryError.itemNotFound(itemKey)
            }
            return rel
        }
        let layout = VaultLayout(root: store.vaultRoot)
        let folderURL = try layout.url(relativePath: folderRelPath)
        let fm = FileManager.default

        let chosenText: String
        switch strategy {
        case .keepLocal:
            chosenText = (try? loadLocalNotesText(database: store.database, itemKey: itemKey, folderURL: folderURL)) ?? ""
        case .keepRemote:
            if !fileName.isEmpty {
                let conflictURL = folderURL.appendingPathComponent(fileName)
                let raw = (try? String(contentsOf: conflictURL, encoding: .utf8)) ?? ""
                chosenText = stripConflictBanner(raw)
            } else {
                chosenText = (try? loadLocalNotesText(database: store.database, itemKey: itemKey, folderURL: folderURL)) ?? ""
            }
        case .merged:
            chosenText = mergedContent ?? ((try? loadLocalNotesText(database: store.database, itemKey: itemKey, folderURL: folderURL)) ?? "")
        }

        let cleanBlocks = NoteText.parseNotesFile(chosenText)
        let now = Int64(Date().timeIntervalSince1970)
        try store.database.write { db in
            if strategy != .keepLocal {
                try db.execute(sql: "DELETE FROM notes WHERE parent_item_key = ?", arguments: [itemKey])
                var seenKeys = Set<String>()
                for (idx, block) in cleanBlocks.enumerated() {
                    var noteKey = block.key.trimmingCharacters(in: .whitespacesAndNewlines)
                    if noteKey.isEmpty || seenKeys.contains(noteKey) || !ZoteroKey.isValid(noteKey) {
                        noteKey = try allocateNoteKey(db, avoiding: seenKeys)
                    }
                    seenKeys.insert(noteKey)
                    let html = NoteText.html(from: block.markdown)
                    let title = NoteText.title(from: block.markdown) ?? ""
                    try db.execute(
                        sql: """
                        INSERT INTO notes (
                            zotero_key, parent_item_key, title, markdown, html_raw, version, sync_state,
                            last_synced_json, updated_at
                        ) VALUES (?, ?, ?, ?, ?, 0, 'dirty', NULL, ?)
                        """,
                        arguments: [noteKey, itemKey, title, block.markdown, html, now + Int64(idx)]
                    )
                }
            } else {
                try db.execute(
                    sql: "UPDATE notes SET sync_state = 'dirty', updated_at = ? WHERE parent_item_key = ?",
                    arguments: [now, itemKey]
                )
            }
            if !fileName.isEmpty {
                try db.execute(
                    sql: "DELETE FROM note_conflicts WHERE item_key = ? AND file_name = ?",
                    arguments: [itemKey, fileName]
                )
            } else {
                try db.execute(
                    sql: "DELETE FROM note_conflicts WHERE item_key = ?",
                    arguments: [itemKey]
                )
            }
            try LibraryStore.refreshSearchIndex(db, itemKey: itemKey)
        }

        try store.writeNotesFile(itemKey: itemKey)

        if !fileName.isEmpty {
            let conflictURL = folderURL.appendingPathComponent(fileName)
            if fm.fileExists(atPath: conflictURL.path) {
                try? fm.removeItem(at: conflictURL)
            }
        } else if let allFiles = try? fm.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil) {
            for f in allFiles where f.lastPathComponent.hasPrefix("notes.conflict-") && f.pathExtension == "md" {
                try? fm.removeItem(at: f)
            }
        }
    }

    private static func allocateNoteKey(_ db: Database, avoiding seen: Set<String>) throws -> String {
        let generator = ZoteroKeyGenerator()
        for _ in 0..<64 {
            let k = generator.nextKey()
            if seen.contains(k) { continue }
            let count = try Int.fetchOne(
                db,
                sql: "SELECT (SELECT COUNT(*) FROM notes WHERE zotero_key = ?) + (SELECT COUNT(*) FROM items WHERE zotero_key = ?)",
                arguments: [k, k]
            ) ?? 1
            if count == 0 { return k }
        }
        return generator.nextKey()
    }

    private static func loadLocalNotesText(database: DatabaseStore, itemKey: String, folderURL: URL) throws -> String {
        let notesURL = folderURL.appendingPathComponent("notes.md")
        if FileManager.default.fileExists(atPath: notesURL.path),
           let disk = try? String(contentsOf: notesURL, encoding: .utf8),
           !disk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return disk
        }
        return try database.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT zotero_key, markdown FROM notes WHERE parent_item_key = ? ORDER BY updated_at ASC, zotero_key ASC",
                arguments: [itemKey]
            )
            return NoteText.notesFile(notes: rows.map { ($0["zotero_key"], $0["markdown"]) })
        }
    }

    private static func stripConflictBanner(_ raw: String) -> String {
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if let first = lines.first, first.trimmingCharacters(in: .whitespaces).hasPrefix("<!-- quillore-conflict:") {
            return lines.dropFirst().joined(separator: "\n")
        }
        return raw
    }

    private static func itemTitle(forEntityType type: String, entityKey: String, database: DatabaseStore) throws -> String? {
        try database.read { db in
            switch type {
            case "item":
                return try String.fetchOne(db, sql: "SELECT title FROM items WHERE zotero_key = ?", arguments: [entityKey])
            case "collection":
                return try String.fetchOne(db, sql: "SELECT name FROM collections WHERE zotero_key = ?", arguments: [entityKey])
            case "note":
                return try String.fetchOne(db, sql: "SELECT title FROM notes WHERE zotero_key = ?", arguments: [entityKey])
            default:
                return entityKey
            }
        }
    }
}
