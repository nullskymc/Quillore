import Foundation
import GRDB

public enum OutboxEntityType: String, Sendable, Equatable, CaseIterable {
    case item
    case collection
    case attachment
    case note
    case annotation
}

public enum OutboxOperation: String, Sendable, Equatable, CaseIterable {
    case upsert
    case delete
}

public enum OutboxMark: String, Sendable, Equatable {
    case pending
    case conflict
}

public struct OutboxEntry: Sendable, Equatable {
    public let id: Int64
    public let entityType: String
    public let entityKey: String
    public let operation: String
    public let writeToken: String
    public let payloadJSON: String?
    public let attempts: Int
    public let lastError: String?
    public let createdAt: Int64

    public var mark: OutboxMark {
        if let lastError, lastError.hasPrefix("conflict:") {
            return .conflict
        }
        return .pending
    }

    public init(
        id: Int64,
        entityType: String,
        entityKey: String,
        operation: String,
        writeToken: String,
        payloadJSON: String?,
        attempts: Int,
        lastError: String?,
        createdAt: Int64
    ) {
        self.id = id
        self.entityType = entityType
        self.entityKey = entityKey
        self.operation = operation
        self.writeToken = writeToken
        self.payloadJSON = payloadJSON
        self.attempts = attempts
        self.lastError = lastError
        self.createdAt = createdAt
    }
}

public enum SyncOutboxError: Error, Equatable, Sendable, CustomStringConvertible {
    case notFound(Int64)
    case invalidEntityType(String)
    case invalidOperation(String)
    case invalidWriteToken(String)
    case refusedProductionVault(String)

    public var description: String {
        switch self {
        case .notFound(let id):
            return "Outbox row \(id) was not found"
        case .invalidEntityType(let value):
            return "Invalid outbox entity type \(value)"
        case .invalidOperation(let value):
            return "Invalid outbox operation \(value)"
        case .invalidWriteToken(let value):
            return "Write token must be 32 hex characters, got \(value)"
        case .refusedProductionVault(let path):
            return "Refusing to create \(path)"
        }
    }
}

/// Mutation queue stored in `library.sqlite`'s `sync_outbox` table.
///
/// Rows use the same columns M1 writes from `LibraryStore.markDirty`:
/// `entity_type`, `entity_key`, `operation`, `write_token`, `payload_json`, `created_at`.
/// `payload_json` is either a Zotero data object (M1) or an `OutboxMutationPayload` wrapper.
public final class SyncOutbox: Sendable {
    public let databaseURL: URL
    private let database: DatabaseStore

    /// Opens `.quillore/library.sqlite` (or creates that schema at `databaseURL`).
    public init(databaseURL: URL) throws {
        try Self.refuseProduction(databaseURL)
        let store = try DatabaseStore(path: databaseURL)
        try store.applySchema()
        self.databaseURL = databaseURL
        self.database = store
    }

    /// Uses the vault database `LibraryStore` already opened.
    public init(database: DatabaseStore) throws {
        try Self.refuseProduction(database.path)
        self.databaseURL = database.path
        self.database = database
    }

    public func enqueue(
        entityType: String,
        entityKey: String,
        operation: String,
        payloadJSON: String? = nil,
        writeToken: String? = nil,
        createdAt: Int64? = nil
    ) throws -> OutboxEntry {
        guard OutboxEntityType(rawValue: entityType) != nil else {
            throw SyncOutboxError.invalidEntityType(entityType)
        }
        guard OutboxOperation(rawValue: operation) != nil else {
            throw SyncOutboxError.invalidOperation(operation)
        }
        let token: String
        if let writeToken {
            guard ZoteroWriteToken.isValid(writeToken) else {
                throw SyncOutboxError.invalidWriteToken(writeToken)
            }
            token = writeToken
        } else {
            token = ZoteroWriteToken.generate()
        }
        let timestamp = createdAt ?? Int64(Date().timeIntervalSince1970)
        return try database.write { db in
            try db.execute(
                sql: """
                INSERT INTO sync_outbox (
                    entity_type, entity_key, operation, write_token, payload_json, attempts, last_error, created_at
                ) VALUES (?, ?, ?, ?, ?, 0, NULL, ?)
                """,
                arguments: [entityType, entityKey, operation, token, payloadJSON, timestamp]
            )
            return OutboxEntry(
                id: db.lastInsertedRowID,
                entityType: entityType,
                entityKey: entityKey,
                operation: operation,
                writeToken: token,
                payloadJSON: payloadJSON,
                attempts: 0,
                lastError: nil,
                createdAt: timestamp
            )
        }
    }

    public func pending() throws -> [OutboxEntry] {
        try fetch(sql: """
        SELECT * FROM sync_outbox
        WHERE last_error IS NULL OR last_error NOT LIKE 'conflict:%'
        ORDER BY id
        """)
    }

    public func conflicts() throws -> [OutboxEntry] {
        try fetch(sql: """
        SELECT * FROM sync_outbox
        WHERE last_error LIKE 'conflict:%'
        ORDER BY id
        """)
    }

    public func entry(id: Int64) throws -> OutboxEntry? {
        try database.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM sync_outbox WHERE id = ?", arguments: [id]).first.map(Self.entry(from:))
        }
    }

    /// Successful writes leave the queue.
    public func markSent(id: Int64) throws {
        try database.write { db in
            try db.execute(sql: "DELETE FROM sync_outbox WHERE id = ?", arguments: [id])
            if db.changesCount == 0 {
                throw SyncOutboxError.notFound(id)
            }
        }
    }

    /// HTTP 412 that could not be merged and retried. The row stays so neither edit is dropped.
    public func markConflict(id: Int64, detail: String) throws {
        let stored = detail.hasPrefix("conflict:") ? detail : "conflict:" + detail
        try database.write { db in
            try db.execute(
                sql: "UPDATE sync_outbox SET attempts = attempts + 1, last_error = ? WHERE id = ?",
                arguments: [stored, id]
            )
            if db.changesCount == 0 {
                throw SyncOutboxError.notFound(id)
            }
        }
    }

    public func recordFailure(id: Int64, message: String) throws {
        var stored = message.isEmpty ? "write failed" : message
        if stored.hasPrefix("conflict:") {
            stored = "error: " + stored
        }
        try database.write { db in
            try db.execute(
                sql: "UPDATE sync_outbox SET attempts = attempts + 1, last_error = ? WHERE id = ?",
                arguments: [stored, id]
            )
            if db.changesCount == 0 {
                throw SyncOutboxError.notFound(id)
            }
        }
    }

    /// Replaces `payload_json` without touching the write token. Used to attach merge snapshots before push.
    public func replacePayload(id: Int64, payloadJSON: String) throws {
        try database.write { db in
            try db.execute(
                sql: "UPDATE sync_outbox SET payload_json = ? WHERE id = ?",
                arguments: [payloadJSON, id]
            )
            if db.changesCount == 0 {
                throw SyncOutboxError.notFound(id)
            }
        }
    }

    /// Generates and persists a fresh write token before retrying a batch/item whose previous token was consumed.
    public func rotateWriteToken(id: Int64) throws -> String {
        let token = ZoteroWriteToken.generate()
        try database.write { db in
            try db.execute(
                sql: "UPDATE sync_outbox SET write_token = ? WHERE id = ?",
                arguments: [token, id]
            )
            if db.changesCount == 0 {
                throw SyncOutboxError.notFound(id)
            }
        }
        return token
    }

    public func tableNames() throws -> [String] {
        try database.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name"
            )
        }
    }

    private func fetch(sql: String) throws -> [OutboxEntry] {
        try database.read { db in
            try Row.fetchAll(db, sql: sql).map(Self.entry(from:))
        }
    }

    private static func entry(from row: Row) -> OutboxEntry {
        OutboxEntry(
            id: row["id"],
            entityType: row["entity_type"],
            entityKey: row["entity_key"],
            operation: row["operation"],
            writeToken: row["write_token"],
            payloadJSON: row["payload_json"],
            attempts: row["attempts"],
            lastError: row["last_error"],
            createdAt: row["created_at"]
        )
    }

    private static func refuseProduction(_ url: URL) throws {
        let parents = [
            url,
            url.deletingLastPathComponent(),
            url.deletingLastPathComponent().deletingLastPathComponent(),
        ]
        if parents.contains(where: { VaultGuard.isProductionVault(url: $0) }) {
            throw SyncOutboxError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
    }
}
