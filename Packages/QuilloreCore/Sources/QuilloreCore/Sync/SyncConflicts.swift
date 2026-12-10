import Foundation
import GRDB

public enum SyncConflictChoice: String, Codable, Sendable, Equatable {
    case keepLocal
    case takeRemote
}

public struct SyncConflictField: Codable, Equatable, Sendable {
    public var field: String
    public var localValue: String
    public var remoteValue: String

    public init(field: String, localValue: String, remoteValue: String) {
        self.field = field
        self.localValue = localValue
        self.remoteValue = remoteValue
    }
}

public struct SyncConflictRecord: Codable, Equatable, Sendable {
    public var id: Int64
    public var entityType: String
    public var entityKey: String
    public var title: String
    public var fields: [SyncConflictField]

    public init(id: Int64, entityType: String, entityKey: String, title: String, fields: [SyncConflictField]) {
        self.id = id
        self.entityType = entityType
        self.entityKey = entityKey
        self.title = title
        self.fields = fields
    }
}

public struct SyncNoteConflictFile: Codable, Equatable, Sendable {
    public var name: String
    public var path: String

    public init(name: String, path: String) {
        self.name = name
        self.path = path
    }
}

public struct SyncConflictList: Codable, Equatable, Sendable {
    public var conflicts: [SyncConflictRecord]
    public var noteFiles: [SyncNoteConflictFile]

    public init(conflicts: [SyncConflictRecord], noteFiles: [SyncNoteConflictFile]) {
        self.conflicts = conflicts
        self.noteFiles = noteFiles
    }
}

public enum SyncConflictError: Error, Equatable, Sendable, CustomStringConvertible {
    case vaultMissing
    case unreadable
    case notFound
    case notAConflict

    public var category: String {
        switch self {
        case .vaultMissing: return "vault"
        case .unreadable: return "unexpected"
        case .notFound, .notAConflict: return "notFound"
        }
    }

    public var description: String {
        switch self {
        case .vaultMissing: return "尚未连接文献库"
        case .unreadable: return "无法读取冲突"
        case .notFound: return "找不到这条冲突"
        case .notAConflict: return "这条记录已经不是冲突"
        }
    }
}

/// Reads `sync_outbox` rows whose `last_error` starts with `conflict:`.
///
/// The engine stores a `ZoteroConflictPayload` JSON after that prefix when a push
/// cannot be merged (`ZoteroSyncEngine.recover`). Older rows store a short token
/// such as `conflict:deleted`. Field pairs come from `scalarConflicts` (and note
/// or tag pairs when those are present). A missing remote value is the sentence
/// 「远端版本已更新」.
///
/// `keepLocal` clears `last_error` and `attempts`, and writes the remote object
/// version into `payload_json` (wrapper `version` and `bodyJSON.version`). The next
/// push sends `If-Unmodified-Since-Version` from that version (`mutation(for:)`),
/// so the local body is retried against the version that caused the 412.
///
/// `takeRemote` deletes the outbox row and sets the entity `sync_state` to
/// `synced` with `version` 0. Pull overwrites a row that is not `dirty` or
/// `conflict`. Because pull is incremental on `zotero_library_version`, the cursor
/// is moved back to `remoteVersion - 1` when the conflict JSON includes one, so
/// the next pull includes the object and replaces the local row.
public enum SyncConflicts {
    public static let remoteUnavailable = "远端版本已更新"

    public static func list(vaultRoot: URL) throws -> SyncConflictList {
        let store = try open(vaultRoot)
        let entries = try SyncOutbox(database: store.database).conflicts()
        let records = try store.database.read { db in
            entries.map { record($0, db: db) }
        }
        return SyncConflictList(conflicts: records, noteFiles: noteFiles(vaultRoot: store.vaultRoot))
    }

    public static func resolve(vaultRoot: URL, id: Int64, choice: SyncConflictChoice) throws -> SyncConflictList {
        let store = try open(vaultRoot)
        try store.database.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM sync_outbox WHERE id = ?", arguments: [id]) else {
                throw SyncConflictError.notFound
            }
            let lastError: String? = row["last_error"]
            guard let lastError, lastError.hasPrefix("conflict:") else {
                throw SyncConflictError.notAConflict
            }
            let entityType: String = row["entity_type"]
            let entityKey: String = row["entity_key"]
            let payloadJSON: String? = row["payload_json"]
            switch choice {
            case .keepLocal:
                let remoteVersion = decoded(lastError)?.remoteVersion
                let updated = remoteVersion.map { payloadWithVersion(payloadJSON, version: $0) } ?? payloadJSON
                try db.execute(
                    sql: "UPDATE sync_outbox SET attempts = 0, last_error = NULL, payload_json = ? WHERE id = ?",
                    arguments: [updated, id]
                )
            case .takeRemote:
                try db.execute(sql: "DELETE FROM sync_outbox WHERE id = ?", arguments: [id])
                try markSynced(db, entityType: entityType, entityKey: entityKey)
                if let remoteVersion = decoded(lastError)?.remoteVersion, remoteVersion > 0 {
                    try rewindLibraryVersion(db, to: remoteVersion - 1)
                }
            }
        }
        return try list(vaultRoot: store.vaultRoot)
    }

    private static func open(_ vaultRoot: URL) throws -> LibraryStore {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncConflictError.vaultMissing
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: vaultRoot.standardizedFileURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw SyncConflictError.vaultMissing
        }
        do {
            return try LibraryStore(vaultRoot: vaultRoot)
        } catch {
            throw SyncConflictError.unreadable
        }
    }

    private static func record(_ entry: OutboxEntry, db: Database) -> SyncConflictRecord {
        let decoded = entry.lastError.flatMap(decoded)
        let title = title(entry: entry, decoded: decoded, db: db)
        return SyncConflictRecord(
            id: entry.id,
            entityType: entry.entityType,
            entityKey: entry.entityKey,
            title: title,
            fields: fields(decoded)
        )
    }

    private static func title(entry: OutboxEntry, decoded: DecodedConflict?, db: Database) -> String {
        if let title = nonEmpty(decoded?.localTitle) { return title }
        let sql: String
        switch entry.entityType {
        case "collection":
            sql = "SELECT name FROM collections WHERE zotero_key = ?"
        case "note":
            sql = "SELECT COALESCE(NULLIF(title, ''), '笔记') FROM notes WHERE zotero_key = ?"
        case "attachment":
            sql = "SELECT COALESCE(NULLIF(title, ''), NULLIF(filename, ''), zotero_key) FROM attachments WHERE zotero_key = ?"
        case "annotation":
            sql = "SELECT COALESCE(NULLIF(annotation_type, ''), '批注') FROM annotations WHERE zotero_key = ?"
        default:
            sql = "SELECT title FROM items WHERE zotero_key = ?"
        }
        if let stored = try? String.fetchOne(db, sql: sql, arguments: [entry.entityKey]), let title = nonEmpty(stored) {
            return title
        }
        return entry.entityKey
    }

    private static func fields(_ decoded: DecodedConflict?) -> [SyncConflictField] {
        guard let decoded else {
            return [SyncConflictField(field: "同步", localValue: "", remoteValue: remoteUnavailable)]
        }
        var fields: [SyncConflictField] = []
        for conflict in decoded.scalars {
            fields.append(SyncConflictField(
                field: label(conflict.field),
                localValue: display(conflict.local),
                remoteValue: conflict.remote ?? remoteUnavailable
            ))
        }
        if decoded.hasTagConflict {
            fields.append(SyncConflictField(
                field: "标签",
                localValue: display(decoded.localTags),
                remoteValue: decoded.remoteTags ?? remoteUnavailable
            ))
        }
        if decoded.hasNoteConflict {
            fields.append(SyncConflictField(
                field: "笔记",
                localValue: clip(decoded.localNote ?? ""),
                remoteValue: decoded.remoteNote.map(clip) ?? remoteUnavailable
            ))
        }
        if fields.isEmpty {
            fields.append(SyncConflictField(field: "同步", localValue: display(decoded.localTitle), remoteValue: remoteUnavailable))
        }
        return fields
    }

    private static func label(_ field: String) -> String {
        switch field {
        case "title": return "题名"
        case "year": return "年份"
        case "doi": return "DOI"
        case "venue": return "来源"
        default: return field
        }
    }

    private static func decoded(_ lastError: String) -> DecodedConflict? {
        let json = String(lastError.dropFirst("conflict:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard json.hasPrefix("{"), let data = json.data(using: .utf8),
              let payload = try? SyncJSON.decoder().decode(ZoteroConflictPayload.self, from: data) else {
            return nil
        }
        let remoteTags = tags(in: payload.remoteRawJSON)
        return DecodedConflict(
            localTitle: payload.local?.title,
            scalars: payload.scalarConflicts,
            hasTagConflict: !payload.tagConflicts.isEmpty,
            localTags: payload.local?.tags.sorted().joined(separator: ", "),
            remoteTags: remoteTags,
            hasNoteConflict: payload.noteConflictFileName != nil || payload.noteRemoteMarkdown != nil,
            localNote: payload.noteCurrentMarkdown,
            remoteNote: payload.noteRemoteMarkdown,
            remoteVersion: version(in: payload.remoteRawJSON)
        )
    }

    private static func version(in raw: String) -> Int? {
        guard let object = jsonObject(raw) else { return nil }
        if let version = intValue(object["version"]), version > 0 { return version }
        if let data = object["data"] as? [String: Any], let version = intValue(data["version"]), version > 0 {
            return version
        }
        return nil
    }

    private static func tags(in raw: String) -> String? {
        guard let object = jsonObject(raw) else { return nil }
        let data = object["data"] as? [String: Any] ?? object
        guard let values = data["tags"] as? [Any] else { return nil }
        let names = values.compactMap { element -> String? in
            (element as? [String: Any])?["tag"] as? String
        }.sorted()
        return names.joined(separator: ", ")
    }

    /// Mirrors the version bump pull uses before a retry: wrapper `version` and the body object.
    private static func payloadWithVersion(_ payload: String?, version: Int) -> String? {
        guard let payload, var object = jsonObject(payload) else { return payload }
        object["version"] = version
        if let body = object["bodyJSON"] as? String, var bodyObject = jsonObject(body) {
            bodyObject["version"] = version
            if let text = canonical(bodyObject) {
                object["bodyJSON"] = text
            }
        }
        return canonical(object) ?? payload
    }

    private static func markSynced(_ db: Database, entityType: String, entityKey: String) throws {
        let table: String
        switch entityType {
        case "collection": table = "collections"
        case "attachment": table = "attachments"
        case "note": table = "notes"
        case "annotation": table = "annotations"
        default: table = "items"
        }
        guard ["collections", "items", "attachments", "notes", "annotations"].contains(table) else { return }
        try db.execute(
            sql: "UPDATE \(table) SET sync_state = 'synced', version = 0 WHERE zotero_key = ?",
            arguments: [entityKey]
        )
    }

    private static func rewindLibraryVersion(_ db: Database, to version: Int) throws {
        let target = max(0, version)
        let currentText = try String.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = 'zotero_library_version'")
        let current = currentText.flatMap(Int.init) ?? 0
        guard current > target else { return }
        let timestamp = Int64(Date().timeIntervalSince1970)
        try db.execute(
            sql: """
            INSERT INTO sync_state (key, value, updated_at) VALUES ('zotero_library_version', ?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
            """,
            arguments: [String(target), timestamp]
        )
    }

    private static func noteFiles(vaultRoot: URL) -> [SyncNoteConflictFile] {
        let root = vaultRoot.standardizedFileURL
        let library = root.appendingPathComponent("library", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: library,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        let prefix = library.path.hasSuffix("/") ? library.path : library.path + "/"
        var files: [SyncNoteConflictFile] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            guard name.hasPrefix("notes.conflict-"), name.hasSuffix(".md") else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(prefix) else { continue }
            files.append(SyncNoteConflictFile(name: name, path: path))
        }
        return files.sorted { $0.path < $1.path }
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func canonical(_ object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func display(_ value: String?) -> String {
        nonEmpty(value) ?? ""
    }

    private static func clip(_ text: String) -> String {
        if text.count <= 2000 { return text }
        return String(text.prefix(2000)) + "…"
    }

    private struct DecodedConflict {
        var localTitle: String?
        var scalars: [ScalarConflict]
        var hasTagConflict: Bool
        var localTags: String?
        var remoteTags: String?
        var hasNoteConflict: Bool
        var localNote: String?
        var remoteNote: String?
        var remoteVersion: Int?
    }
}
