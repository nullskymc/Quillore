import Foundation
import GRDB

/// SQLite library at `.quillore/library.sqlite`.
///
/// Every connection uses WAL, `foreign_keys = ON`, and a 5 second busy timeout.
/// `applySchema()` installs the vault DDL (12 tables, FTS5 `fts_items` and
/// `fts_chunks`, and `chunks.embedding`) and gates migrations with `PRAGMA user_version`.
public final class DatabaseStore: Sendable {
    /// Schema version 3 adds `note_conflicts` and `idx_notes_sync_state` for SQLite-indexed
    /// conflict counting. Schema version 4 adds `cache_versions` and chunk/trash generation
    /// triggers so existing vaults from v1/v2/v3 migrate idempotently on open. Schema version 5
    /// normalizes legacy `attachments.local_state = 'local'` rows to `'present'`.
    public static let schemaVersion: Int = 5

    public let path: URL
    private let databasePool: DatabasePool
    private let writeCounter = WriteGenerationCounter()

    /// Monotonically increasing counter incremented after every committed `write(_:)` transaction.
    public var writeGeneration: UInt64 {
        writeCounter.current
    }

    public convenience init(path: URL) throws {
        try self.init(path: path, sqlObserver: nil)
    }

    internal init(path: URL, sqlObserver: (@Sendable (String) -> Void)?) throws {
        self.path = path
        let parent = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let effectiveSQLObserver = sqlObserver ?? Self.registeredSQLObserver(for: path)

        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        configuration.busyMode = .timeout(5)
        configuration.prepareDatabase { database in
            if !database.configuration.readonly {
                try database.execute(sql: "PRAGMA journal_mode = WAL")
            }
            try database.execute(sql: "PRAGMA foreign_keys = ON")
            try database.execute(sql: "PRAGMA busy_timeout = 5000")
            database.add(function: Self.makeUnicodeLowerFunction())
            if let effectiveSQLObserver {
                database.trace { event in
                    effectiveSQLObserver(event.description)
                }
            }
        }
        databasePool = try DatabasePool(path: path.storagePath, configuration: configuration)
    }

    private static func makeUnicodeLowerFunction() -> DatabaseFunction {
        DatabaseFunction(
            "quillore_lower",
            argumentCount: 1,
            pure: true
        ) { dbValues -> (any DatabaseValueConvertible)? in
            guard let value = dbValues.first, let text = String.fromDatabaseValue(value) else {
                return nil
            }
            return text.lowercased()
        }
    }

    /// Creates the documented schema if it is missing. Existing tables are left in place.
    /// Returns immediately without a write transaction when `PRAGMA user_version` is already up to date.
    public func applySchema() throws {
        let currentVersion = try read { database in
            try Int.fetchOne(database, sql: "PRAGMA user_version") ?? 0
        }
        if currentVersion >= Self.schemaVersion {
            return
        }
        try write { database in
            let versionInWrite = try Int.fetchOne(database, sql: "PRAGMA user_version") ?? 0
            if versionInWrite >= Self.schemaVersion {
                return
            }
            for statement in Self.schemaStatements {
                try database.execute(sql: statement)
            }
            for (table, column, definition) in Self.addedColumns where try !database.columns(in: table).contains(where: { $0.name == column }) {
                try database.execute(sql: "ALTER TABLE \(table) ADD COLUMN \(column) \(definition)")
            }
            for statement in Self.postMigrationStatements {
                try database.execute(sql: statement)
            }
            try database.execute(sql: "PRAGMA user_version = \(Self.schemaVersion)")
        }
    }

    /// Columns added after the first vaults were written. `applySchema()` adds any that are missing.
    static let addedColumns: [(table: String, column: String, definition: String)] = [
        ("attachments", "title", "TEXT"),
        ("attachments", "url", "TEXT"),
        ("attachments", "linked_path", "TEXT"),
        ("items", "starred", "INTEGER NOT NULL DEFAULT 0"),
        ("items", "read_status", "TEXT"),
        ("items", "trashed_at", "INTEGER"),
        ("items", "cover_annotation_key", "TEXT"),
        ("items", "primary_attachment_key", "TEXT"),
        ("attachments", "last_read_page", "INTEGER"),
        ("attachments", "last_read_scale", "REAL"),
        ("attachments", "last_read_zoom_mode", "TEXT"),
        ("attachments", "last_read_dest_y", "REAL"),
        ("attachments", "auto_crop", "INTEGER"),
        ("attachments", "local_mtime", "INTEGER"),
    ]

    private static let readObserverLock = NSLock()
    nonisolated(unsafe) private static var readObserver: (@Sendable (URL) -> Void)?

    private static let sqlObserverLock = NSLock()
    nonisolated(unsafe) private static var sqlObserversByPath: [String: @Sendable (String) -> Void] = [:]

    static func registerSQLObserver(for databaseURL: URL, _ observer: @escaping @Sendable (String) -> Void) {
        let key = LibraryStorePath.normalized(databaseURL)
        sqlObserverLock.lock()
        sqlObserversByPath[key] = observer
        sqlObserverLock.unlock()
    }

    static func unregisterSQLObserver(for databaseURL: URL) {
        let key = LibraryStorePath.normalized(databaseURL)
        sqlObserverLock.lock()
        sqlObserversByPath.removeValue(forKey: key)
        sqlObserverLock.unlock()
    }

    private static func registeredSQLObserver(for databaseURL: URL) -> (@Sendable (String) -> Void)? {
        let key = LibraryStorePath.normalized(databaseURL)
        sqlObserverLock.lock()
        let observer = sqlObserversByPath[key]
        sqlObserverLock.unlock()
        return observer
    }

    static func setReadObserver(_ observer: (@Sendable (URL) -> Void)?) {
        readObserverLock.lock()
        readObserver = observer
        readObserverLock.unlock()
    }

    private func notifyReadObserver() {
        Self.readObserverLock.lock()
        let observer = Self.readObserver
        Self.readObserverLock.unlock()
        observer?(path)
    }

    /// Runs `body` inside a read transaction on `library.sqlite`.
    public func read<T>(_ body: (Database) throws -> T) throws -> T {
        notifyReadObserver()
        return try databasePool.read(body)
    }

    /// Reads the current chunk generation counter from `cache_versions`.
    public func chunkGeneration() throws -> Int64 {
        try read { database in
            try Self.chunkGeneration(in: database)
        }
    }

    /// Reads the current chunk generation counter within an active SQLite transaction.
    public static func chunkGeneration(in database: Database) throws -> Int64 {
        try Int64.fetchOne(
            database,
            sql: "SELECT generation FROM cache_versions WHERE name = 'chunks'"
        ) ?? 0
    }

    /// Runs `body` inside a single write transaction on `library.sqlite`, retrying on `SQLITE_BUSY` / `SQLITE_LOCKED`.
    public func write<T>(_ body: (Database) throws -> T) throws -> T {
        let result = try Self.withBusyRetry {
            try databasePool.write(body)
        }
        writeCounter.increment()
        return result
    }

    static func withBusyRetry<T>(
        maxRetries: Int = 5,
        initialDelaySeconds: TimeInterval = 0.05,
        _ operation: () throws -> T
    ) throws -> T {
        var attempt = 0
        var delay = initialDelaySeconds
        while true {
            do {
                return try operation()
            } catch let dbError as DatabaseError
                where (dbError.resultCode == .SQLITE_BUSY || dbError.resultCode == .SQLITE_LOCKED) && attempt < maxRetries {
                attempt += 1
                Thread.sleep(forTimeInterval: delay)
                delay *= 2
            }
        }
    }

    /// DDL from `docs/storage-and-vault.md` section 2, made idempotent with `IF NOT EXISTS`.
    static let schemaStatements: [String] = [
        """
        CREATE TABLE IF NOT EXISTS sync_state (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL,
            updated_at INTEGER NOT NULL
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS collections (
            zotero_key TEXT PRIMARY KEY,
            parent_key TEXT REFERENCES collections(zotero_key) ON DELETE SET NULL,
            name TEXT NOT NULL,
            version INTEGER NOT NULL DEFAULT 0,
            sync_state TEXT NOT NULL DEFAULT 'synced',
            last_synced_json TEXT,
            updated_at INTEGER NOT NULL
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS items (
            zotero_key TEXT PRIMARY KEY,
            item_type TEXT NOT NULL,
            title TEXT NOT NULL,
            creators_json TEXT NOT NULL DEFAULT '[]',
            year INTEGER,
            date_raw TEXT,
            venue TEXT,
            doi TEXT,
            arxiv_id TEXT,
            url TEXT,
            abstract TEXT,
            cite_key TEXT,
            folder_rel_path TEXT NOT NULL,
            extra TEXT,
            raw_zotero_json TEXT NOT NULL,
            version INTEGER NOT NULL DEFAULT 0,
            sync_state TEXT NOT NULL DEFAULT 'synced',
            last_synced_json TEXT,
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL
        )
        """,
        "CREATE INDEX IF NOT EXISTS idx_items_year ON items(year)",
        "CREATE INDEX IF NOT EXISTS idx_items_cite_key ON items(cite_key)",
        "CREATE INDEX IF NOT EXISTS idx_items_arxiv ON items(arxiv_id)",
        """
        CREATE TABLE IF NOT EXISTS collection_items (
            collection_key TEXT NOT NULL REFERENCES collections(zotero_key) ON DELETE CASCADE,
            item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
            PRIMARY KEY (collection_key, item_key)
        )
        """,
        "CREATE INDEX IF NOT EXISTS idx_collection_items_item ON collection_items(item_key)",
        """
        CREATE TABLE IF NOT EXISTS tags (
            name TEXT PRIMARY KEY
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS item_tags (
            item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
            tag_name TEXT NOT NULL REFERENCES tags(name) ON DELETE CASCADE,
            tag_type INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (item_key, tag_name)
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS attachments (
            zotero_key TEXT PRIMARY KEY,
            parent_item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
            filename TEXT NOT NULL,
            content_type TEXT NOT NULL DEFAULT 'application/pdf',
            rel_path TEXT NOT NULL,
            sha256 TEXT,
            size_bytes INTEGER,
            page_count INTEGER,
            local_state TEXT NOT NULL DEFAULT 'missing',
            remote_backend TEXT,
            remote_object_key TEXT,
            remote_provider_id TEXT,
            remote_etag TEXT,
            zotero_link_mode TEXT NOT NULL DEFAULT 'linked_url',
            version INTEGER NOT NULL DEFAULT 0,
            sync_state TEXT NOT NULL DEFAULT 'synced',
            last_accessed_at INTEGER,
            updated_at INTEGER NOT NULL,
            title TEXT,
            url TEXT
        )
        """,
        "CREATE INDEX IF NOT EXISTS idx_attachments_parent ON attachments(parent_item_key)",
        "CREATE INDEX IF NOT EXISTS idx_attachments_sha256 ON attachments(sha256)",
        """
        CREATE TABLE IF NOT EXISTS notes (
            zotero_key TEXT PRIMARY KEY,
            parent_item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
            title TEXT,
            markdown TEXT NOT NULL DEFAULT '',
            html_raw TEXT,
            version INTEGER NOT NULL DEFAULT 0,
            sync_state TEXT NOT NULL DEFAULT 'synced',
            last_synced_json TEXT,
            updated_at INTEGER NOT NULL
        )
        """,
        "CREATE INDEX IF NOT EXISTS idx_notes_parent ON notes(parent_item_key)",
        "CREATE INDEX IF NOT EXISTS idx_notes_sync_state ON notes(sync_state)",
        """
        CREATE TABLE IF NOT EXISTS annotations (
            zotero_key TEXT PRIMARY KEY,
            attachment_key TEXT NOT NULL REFERENCES attachments(zotero_key) ON DELETE CASCADE,
            parent_item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
            annotation_type TEXT NOT NULL,
            color TEXT NOT NULL DEFAULT '#ffd400',
            page_index INTEGER NOT NULL,
            text TEXT,
            comment TEXT,
            position_json TEXT NOT NULL,
            sort_index TEXT,
            version INTEGER NOT NULL DEFAULT 0,
            sync_state TEXT NOT NULL DEFAULT 'synced',
            last_synced_json TEXT,
            updated_at INTEGER NOT NULL
        )
        """,
        "CREATE INDEX IF NOT EXISTS idx_annotations_attachment ON annotations(attachment_key, page_index)",
        "CREATE INDEX IF NOT EXISTS idx_annotations_parent ON annotations(parent_item_key)",
        """
        CREATE TABLE IF NOT EXISTS chunks (
            chunk_id TEXT PRIMARY KEY,
            item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
            attachment_key TEXT NOT NULL REFERENCES attachments(zotero_key) ON DELETE CASCADE,
            attachment_sha256 TEXT NOT NULL,
            page_num INTEGER NOT NULL,
            chunk_index INTEGER NOT NULL,
            text_content TEXT NOT NULL,
            embedding BLOB NOT NULL
        )
        """,
        "CREATE INDEX IF NOT EXISTS idx_chunks_item ON chunks(item_key)",
        "CREATE INDEX IF NOT EXISTS idx_chunks_attachment ON chunks(attachment_key)",
        """
        CREATE TABLE IF NOT EXISTS attachment_index (
            attachment_key TEXT PRIMARY KEY REFERENCES attachments(zotero_key) ON DELETE CASCADE,
            content_sha256 TEXT NOT NULL,
            embedder_id TEXT NOT NULL,
            indexed_at INTEGER NOT NULL
        )
        """,
        """
        CREATE VIRTUAL TABLE IF NOT EXISTS fts_items USING fts5(
            item_key UNINDEXED,
            title,
            creators,
            abstract,
            notes,
            tags,
            tokenize = 'unicode61'
        )
        """,
        """
        CREATE VIRTUAL TABLE IF NOT EXISTS fts_chunks USING fts5(
            chunk_id UNINDEXED,
            item_key UNINDEXED,
            text_segmented,
            tokenize = 'unicode61'
        )
        """,
        """
        CREATE TRIGGER IF NOT EXISTS trg_chunks_after_delete
        AFTER DELETE ON chunks
        BEGIN
            DELETE FROM fts_chunks WHERE rowid = old.rowid;
        END
        """,
        """
        CREATE TABLE IF NOT EXISTS cache_versions (
            name TEXT PRIMARY KEY,
            generation INTEGER NOT NULL DEFAULT 0
        )
        """,
        "INSERT OR IGNORE INTO cache_versions (name, generation) VALUES ('chunks', 0)",
        """
        CREATE TRIGGER IF NOT EXISTS trg_chunks_gen_insert
        AFTER INSERT ON chunks
        BEGIN
            UPDATE cache_versions SET generation = generation + 1 WHERE name = 'chunks';
        END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS trg_chunks_gen_update
        AFTER UPDATE ON chunks
        BEGIN
            UPDATE cache_versions SET generation = generation + 1 WHERE name = 'chunks';
        END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS trg_chunks_gen_delete
        AFTER DELETE ON chunks
        BEGIN
            UPDATE cache_versions SET generation = generation + 1 WHERE name = 'chunks';
        END
        """,
        """
        CREATE TABLE IF NOT EXISTS sync_outbox (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            entity_type TEXT NOT NULL,
            entity_key TEXT NOT NULL,
            operation TEXT NOT NULL,
            write_token TEXT NOT NULL,
            payload_json TEXT,
            attempts INTEGER NOT NULL DEFAULT 0,
            last_error TEXT,
            created_at INTEGER NOT NULL
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS note_blob_sync (
            item_key TEXT PRIMARY KEY REFERENCES items(zotero_key) ON DELETE CASCADE,
            local_sha256 TEXT,
            synced_sha256 TEXT,
            synced_notes_json TEXT,
            remote_backend TEXT,
            remote_object_key TEXT,
            remote_provider_id TEXT,
            remote_etag TEXT,
            updated_at INTEGER NOT NULL
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS sync_entity_meta (
            entity_type TEXT NOT NULL,
            entity_key TEXT NOT NULL,
            hlc TEXT NOT NULL,
            deleted INTEGER NOT NULL DEFAULT 0,
            updated_at INTEGER NOT NULL,
            PRIMARY KEY (entity_type, entity_key)
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS note_conflicts (
            item_key TEXT NOT NULL REFERENCES items(zotero_key) ON DELETE CASCADE,
            file_name TEXT NOT NULL,
            updated_at INTEGER NOT NULL,
            PRIMARY KEY (item_key, file_name)
        )
        """,
    ]

    /// Statements that depend on columns added in `addedColumns` (such as `items.trashed_at`).
    static let postMigrationStatements: [String] = [
        """
        CREATE TRIGGER IF NOT EXISTS trg_items_trash_chunks_gen
        AFTER UPDATE OF trashed_at ON items
        WHEN (old.trashed_at IS NULL) != (new.trashed_at IS NULL)
        BEGIN
            UPDATE cache_versions SET generation = generation + 1 WHERE name = 'chunks';
        END
        """,
        "UPDATE attachments SET local_state = 'present' WHERE local_state = 'local'",
    ]
}

private final class WriteGenerationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    var current: UInt64 {
        lock.withLock { value }
    }

    func increment() {
        lock.withLock {
            value &+= 1
        }
    }
}

extension URL {
    /// Filesystem path without percent-encoding. Storage paths are passed to SQLite and POSIX calls.
    var storagePath: String {
        path(percentEncoded: false)
    }
}
