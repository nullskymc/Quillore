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
    public static func count(vaultRoot: URL) -> Int {
        guard let list = try? list(vaultRoot: vaultRoot) else { return 0 }
        return list.count
    }

    public static func list(vaultRoot: URL) throws -> [SyncConflictEntry] {
        let store = try LibraryStore.shared(vaultRoot: vaultRoot)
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

        let itemFolders: [(key: String, title: String, folderRelPath: String, hasConflictFlag: Bool)] = try store.database.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT i.zotero_key, i.title, i.folder_rel_path,
                       EXISTS(SELECT 1 FROM notes n WHERE n.parent_item_key = i.zotero_key AND n.sync_state = 'conflict') AS has_flag
                FROM items i
                WHERE i.trashed_at IS NULL
                ORDER BY i.zotero_key
                """
            )
            return rows.map { row in
                (
                    key: row["zotero_key"],
                    title: row["title"],
                    folderRelPath: row["folder_rel_path"],
                    hasConflictFlag: ((row["has_flag"] as? Int) ?? 0) != 0
                )
            }
        }

        let layout = VaultLayout(root: store.vaultRoot)
        let fm = FileManager.default
        for item in itemFolders {
            guard !item.folderRelPath.isEmpty,
                  let folderURL = try? layout.url(relativePath: item.folderRelPath),
                  let children = try? fm.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else {
                continue
            }
            let conflictFiles = children
                .filter { $0.lastPathComponent.hasPrefix("notes.conflict-") && $0.pathExtension == "md" }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }

            if conflictFiles.isEmpty && !item.hasConflictFlag {
                continue
            }

            let localMarkdown = (try? loadLocalNotesText(database: store.database, itemKey: item.key, folderURL: folderURL)) ?? ""
            if let file = conflictFiles.first {
                let rawRemote = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                let remoteMarkdown = stripConflictBanner(rawRemote)
                let attrs = try? fm.attributesOfItem(atPath: file.path)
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
