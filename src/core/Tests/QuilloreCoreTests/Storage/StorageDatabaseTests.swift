import GRDB
import XCTest
@testable import QuilloreCore

final class StorageDatabaseTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            LibraryStore.evictCached(vaultRoot: root)
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    func testApplySchemaAddsAttachmentTitleAndURLToAnOlderVault() throws {
        let databaseURL = try makeDatabaseURL()
        let old = try DatabaseQueue(path: databaseURL.storagePath)
        try old.write { database in
            try database.execute(
                sql: """
                CREATE TABLE attachments (
                    zotero_key TEXT PRIMARY KEY,
                    parent_item_key TEXT NOT NULL,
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
                    updated_at INTEGER NOT NULL
                )
                """
            )
            try database.execute(
                sql: "INSERT INTO attachments (zotero_key, parent_item_key, filename, rel_path, updated_at) VALUES ('AAAAAAAA', 'BBBBBBBB', 'paper.pdf', 'library/x/paper.pdf', 0)"
            )
        }
        try old.close()

        let store = try DatabaseStore(path: databaseURL)
        try store.applySchema()
        try store.applySchema()

        try store.read { database in
            let names = try Row.fetchAll(database, sql: "PRAGMA table_info(attachments)").map { $0["name"] as String }
            XCTAssertEqual(
                names.suffix(11),
                [
                    "last_accessed_at",
                    "updated_at",
                    "title",
                    "url",
                    "linked_path",
                    "last_read_page",
                    "last_read_scale",
                    "last_read_zoom_mode",
                    "last_read_dest_y",
                    "auto_crop",
                    "local_mtime",
                ]
            )
            XCTAssertEqual(try String.fetchOne(database, sql: "SELECT filename FROM attachments"), "paper.pdf")
        }
    }

    func testApplySchemaIsIdempotentAndInstallsDocumentedTables() throws {
        let databaseURL = try makeDatabaseURL()
        let store = try DatabaseStore(path: databaseURL)
        try store.applySchema()

        let reader = try DatabaseQueue(path: databaseURL.storagePath)
        try reader.write { database in
            try database.execute(
                sql: """
                INSERT INTO fts_items (item_key, title, creators, abstract, notes, tags)
                VALUES ('8WZPBSM7', 'Tent', 'Wang', 'adaptation', 'note', 'tta')
                """
            )
        }

        try store.applySchema()

        try reader.read { database in
            let journal = try String.fetchOne(database, sql: "PRAGMA journal_mode")
            XCTAssertEqual(journal?.lowercased(), "wal")

            let names = Set(try String.fetchAll(database, sql: "SELECT name FROM sqlite_master"))
            let tables = [
                "sync_state",
                "collections",
                "items",
                "collection_items",
                "tags",
                "item_tags",
                "attachments",
                "notes",
                "annotations",
                "chunks",
                "sync_outbox",
            ]
            for table in tables {
                XCTAssertTrue(names.contains(table), "missing table \(table)")
                let count = try Int.fetchOne(
                    database,
                    sql: "SELECT COUNT(*) FROM sqlite_master WHERE name = ? AND type = 'table'",
                    arguments: [table]
                )
                XCTAssertEqual(count, 1, table)
            }
            XCTAssertTrue(names.contains("fts_items"))

            let indexes = [
                "idx_items_year",
                "idx_items_cite_key",
                "idx_items_arxiv",
                "idx_collection_items_item",
                "idx_attachments_parent",
                "idx_attachments_sha256",
                "idx_notes_parent",
                "idx_annotations_attachment",
                "idx_annotations_parent",
                "idx_chunks_item",
                "idx_chunks_attachment",
            ]
            for index in indexes {
                XCTAssertTrue(names.contains(index), "missing index \(index)")
            }

            let expectedColumns: [String: [String]] = [
                "sync_state": ["key", "value", "updated_at"],
                "collections": ["zotero_key", "parent_key", "name", "version", "sync_state", "last_synced_json", "updated_at"],
                "items": [
                    "zotero_key", "item_type", "title", "creators_json", "year", "date_raw", "venue", "doi",
                    "arxiv_id", "url", "abstract", "cite_key", "folder_rel_path", "extra", "raw_zotero_json",
                    "version", "sync_state", "last_synced_json", "created_at", "updated_at",
                    "starred", "read_status", "trashed_at", "cover_annotation_key", "primary_attachment_key",
                ],
                "collection_items": ["collection_key", "item_key"],
                "tags": ["name"],
                "item_tags": ["item_key", "tag_name", "tag_type"],
                "attachments": [
                    "zotero_key", "parent_item_key", "filename", "content_type", "rel_path", "sha256",
                    "size_bytes", "page_count", "local_state", "remote_backend", "remote_object_key",
                    "remote_provider_id", "remote_etag", "zotero_link_mode", "version", "sync_state",
                    "last_accessed_at", "updated_at", "title", "url", "linked_path",
                    "last_read_page", "last_read_scale", "last_read_zoom_mode", "last_read_dest_y", "auto_crop",
                    "local_mtime",
                ],
                "notes": ["zotero_key", "parent_item_key", "title", "markdown", "html_raw", "version", "sync_state", "last_synced_json", "updated_at"],
                "annotations": [
                    "zotero_key", "attachment_key", "parent_item_key", "annotation_type", "color", "page_index",
                    "text", "comment", "position_json", "sort_index", "version", "sync_state", "last_synced_json",
                    "updated_at",
                ],
                "chunks": ["chunk_id", "item_key", "attachment_key", "attachment_sha256", "page_num", "chunk_index", "text_content", "embedding"],
                "sync_outbox": ["id", "entity_type", "entity_key", "operation", "write_token", "payload_json", "attempts", "last_error", "created_at"],
                "fts_items": ["item_key", "title", "creators", "abstract", "notes", "tags"],
            ]
            for (table, columns) in expectedColumns {
                let rows = try Row.fetchAll(database, sql: "PRAGMA table_info(\(table))")
                let actual = rows.compactMap { row -> String? in
                    let name: String? = row["name"]
                    return name
                }
                XCTAssertEqual(actual, columns, table)
            }

            let chunkRows = try Row.fetchAll(database, sql: "PRAGMA table_info(chunks)")
            let embedding = try XCTUnwrap(chunkRows.first { row in
                let name: String? = row["name"]
                return name == "embedding"
            })
            let embeddingType: String? = embedding["type"]
            let embeddingNotNull: Int64? = embedding["notnull"]
            XCTAssertEqual(embeddingType?.uppercased(), "BLOB")
            XCTAssertEqual(embeddingNotNull, 1)

            let ftsSQL = try String.fetchOne(
                database,
                sql: "SELECT sql FROM sqlite_master WHERE name = 'fts_items'"
            )
            XCTAssertTrue(ftsSQL?.contains("fts5") == true)
            XCTAssertTrue(ftsSQL?.contains("unicode61") == true)

            let match = try String.fetchOne(
                database,
                sql: "SELECT item_key FROM fts_items WHERE fts_items MATCH 'Tent'"
            )
            XCTAssertEqual(match, "8WZPBSM7")
        }
    }

    func testCollectionItemsAndParentIndexesUsedByQueryPlanner() throws {
        let databaseURL = try makeDatabaseURL()
        let store = try DatabaseStore(path: databaseURL)
        try store.applySchema()

        try store.read { database in
            let collectionPlan = try Row.fetchAll(
                database,
                sql: "EXPLAIN QUERY PLAN SELECT collection_key FROM collection_items WHERE item_key = ? ORDER BY collection_key",
                arguments: ["ITEMKEY1"]
            ).map { $0["detail"] as String }
            XCTAssertTrue(
                collectionPlan.contains { $0.contains("idx_collection_items_item") },
                "Expected idx_collection_items_item in query plan, got: \(collectionPlan)"
            )

            let notesPlan = try Row.fetchAll(
                database,
                sql: "EXPLAIN QUERY PLAN SELECT zotero_key FROM notes WHERE parent_item_key = ?",
                arguments: ["ITEMKEY1"]
            ).map { $0["detail"] as String }
            XCTAssertTrue(
                notesPlan.contains { $0.contains("idx_notes_parent") },
                "Expected idx_notes_parent in query plan, got: \(notesPlan)"
            )

            let annotationsPlan = try Row.fetchAll(
                database,
                sql: "EXPLAIN QUERY PLAN SELECT zotero_key FROM annotations WHERE parent_item_key = ? ORDER BY zotero_key",
                arguments: ["ITEMKEY1"]
            ).map { $0["detail"] as String }
            XCTAssertTrue(
                annotationsPlan.contains { $0.contains("idx_annotations_parent") },
                "Expected idx_annotations_parent in query plan, got: \(annotationsPlan)"
            )
        }
    }

    func testApplySchemaOnUpToDateVaultExecutesOnlyUserVersionReadAndZeroWrites() throws {
        let databaseURL = try makeDatabaseURL()
        let initial = try DatabaseStore(path: databaseURL)
        try initial.applySchema()
        XCTAssertEqual(initial.writeGeneration, 1)

        let recorder = SQLRecorder()
        let reopened = try DatabaseStore(path: databaseURL, sqlObserver: { sql in
            recorder.record(sql)
        })

        try reopened.applySchema()
        try reopened.applySchema()

        XCTAssertEqual(reopened.writeGeneration, 0)
        let statements = recorder.snapshot()
        let userVersionReads = statements.filter { $0.localizedCaseInsensitiveContains("PRAGMA user_version") && !$0.contains("=") }
        XCTAssertEqual(userVersionReads.count, 2, "Expected one PRAGMA user_version read per applySchema(), got: \(statements)")
        XCTAssertFalse(
            statements.contains { sql in
                let upper = sql.uppercased()
                return upper.contains("CREATE ")
                    || upper.contains("ALTER ")
                    || upper.contains("TABLE_INFO")
                    || upper.contains("BEGIN IMMEDIATE")
                    || upper.contains("PRAGMA USER_VERSION =")
            },
            "Expected zero DDL or write statements on an up-to-date vault, got: \(statements)"
        )
    }

    func testApplySchemaUpgradesOlderVaultFromZeroAndSetsUserVersion() throws {
        let databaseURL = try makeDatabaseURL()
        let legacy = try DatabaseQueue(path: databaseURL.storagePath)
        try legacy.write { database in
            try database.execute(sql: "PRAGMA user_version = 0")
            try database.execute(
                sql: """
                CREATE TABLE items (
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
                """
            )
        }
        try legacy.close()

        let store = try DatabaseStore(path: databaseURL)
        try store.applySchema()

        try store.read { database in
            let version = try Int.fetchOne(database, sql: "PRAGMA user_version")
            XCTAssertEqual(version, DatabaseStore.schemaVersion)

            let itemColumns = Set(try database.columns(in: "items").map(\.name))
            let attachmentColumns = Set(try database.columns(in: "attachments").map(\.name))
            for (table, column, _) in DatabaseStore.addedColumns {
                if table == "items" {
                    XCTAssertTrue(itemColumns.contains(column), "Missing upgraded column items.\(column)")
                } else if table == "attachments" {
                    XCTAssertTrue(attachmentColumns.contains(column), "Missing upgraded column attachments.\(column)")
                }
            }
        }
    }

    func testApplySchemaUpgradesV1AndV2VaultsWithCacheVersionsAndTriggers() throws {
        for legacyVersion in [1, 2] {
            let databaseURL = try makeDatabaseURL()
            let legacy = try DatabaseQueue(path: databaseURL.storagePath)
            try legacy.write { database in
                try database.execute(sql: "PRAGMA user_version = \(legacyVersion)")
                try database.execute(
                    sql: """
                    CREATE TABLE items (
                        zotero_key TEXT PRIMARY KEY,
                        item_type TEXT NOT NULL,
                        title TEXT NOT NULL,
                        year INTEGER,
                        arxiv_id TEXT,
                        cite_key TEXT,
                        folder_rel_path TEXT NOT NULL,
                        raw_zotero_json TEXT NOT NULL DEFAULT '{}',
                        created_at INTEGER NOT NULL,
                        updated_at INTEGER NOT NULL
                    )
                    """
                )
            }
            try legacy.close()

            let store = try DatabaseStore(path: databaseURL)
            try store.applySchema()

            XCTAssertEqual(try store.chunkGeneration(), 0)
            try store.read { database in
                let version = try Int.fetchOne(database, sql: "PRAGMA user_version")
                XCTAssertEqual(version, DatabaseStore.schemaVersion)
                let triggers = Set(try String.fetchAll(database, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger'"))
                XCTAssertTrue(triggers.contains("trg_chunks_gen_insert"))
                XCTAssertTrue(triggers.contains("trg_chunks_gen_update"))
                XCTAssertTrue(triggers.contains("trg_chunks_gen_delete"))
                XCTAssertTrue(triggers.contains("trg_items_trash_chunks_gen"))
            }
        }
    }

    func testApplySchemaNormalizesLegacyLocalAttachmentStateToPresent() throws {
        let databaseURL = try makeDatabaseURL()
        let initial = try DatabaseStore(path: databaseURL)
        try initial.applySchema()
        try initial.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at)
                VALUES ('ITM00001', 'preprint', 'Test Paper', 'library/2026_Test [ITM00001]', '{}', 1, 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path,
                    local_state, zotero_link_mode, version, sync_state, updated_at
                ) VALUES ('ATT00001', 'ITM00001', 'paper.pdf', 'application/pdf', 'library/2026_Test [ITM00001]/paper.pdf', 'local', 'imported_file', 1, 'synced', 1)
                """
            )
            try db.execute(sql: "PRAGMA user_version = 4")
        }

        let upgraded = try DatabaseStore(path: databaseURL)
        try upgraded.applySchema()

        try upgraded.read { db in
            let version = try Int.fetchOne(db, sql: "PRAGMA user_version")
            let state = try String.fetchOne(db, sql: "SELECT local_state FROM attachments WHERE zotero_key = 'ATT00001'")
            XCTAssertEqual(version, DatabaseStore.schemaVersion)
            XCTAssertEqual(state, "present")
        }
    }

    func testLibraryStoreSharedCachesPerVaultAndSharesAcrossConcurrentCallers() async throws {
        let vaultRoot = try makeVaultRoot()
        let unstandardizedRoot = vaultRoot
            .appendingPathComponent("subdir", isDirectory: true)
            .appendingPathComponent("..", isDirectory: true)

        let ids = try await withThrowingTaskGroup(of: ObjectIdentifier.self) { group in
            for idx in 0..<16 {
                let target = idx.isMultiple(of: 2) ? vaultRoot : unstandardizedRoot
                group.addTask {
                    let store = try LibraryStore.shared(vaultRoot: target)
                    return ObjectIdentifier(store)
                }
            }
            var collected: Set<ObjectIdentifier> = []
            for try await id in group {
                collected.insert(id)
            }
            return collected
        }
        XCTAssertEqual(ids.count, 1, "Concurrent callers for the same vault must share one LibraryStore instance")

        let cachedA = try LibraryStore.shared(vaultRoot: vaultRoot)
        let cachedB = try LibraryStore.shared(vaultRoot: unstandardizedRoot)
        XCTAssertTrue(cachedA === cachedB)

        LibraryStore.evictCached(vaultRoot: vaultRoot)
        let afterEvict = try LibraryStore.shared(vaultRoot: vaultRoot)
        XCTAssertFalse(cachedA === afterEvict)
    }

    func testLibraryStoreSharedInvalidatesWhenDatabaseFileIsReplacedOrDeleted() throws {
        let vaultRoot = try makeVaultRoot()
        let dbURL = vaultRoot
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")

        let first = try LibraryStore.shared(vaultRoot: vaultRoot)
        let second = try LibraryStore.shared(vaultRoot: vaultRoot)
        XCTAssertTrue(first === second)

        // Deleting library.sqlite invalidates the cached entry on next access.
        try removeSQLiteFiles(at: dbURL)
        let afterDelete = try LibraryStore.shared(vaultRoot: vaultRoot)
        XCTAssertFalse(first === afterDelete)

        // Replacing library.sqlite with a new file (different systemFileNumber / inode) invalidates the cache.
        let replacementRoot = try makeVaultRoot()
        _ = try LibraryStore(vaultRoot: replacementRoot)
        let replacementDB = replacementRoot
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        try removeSQLiteFiles(at: dbURL)
        try FileManager.default.copyItem(at: replacementDB, to: dbURL)

        let afterReplace = try LibraryStore.shared(vaultRoot: vaultRoot)
        XCTAssertFalse(afterDelete === afterReplace)
    }

    func testConsecutiveStoreLookupsZeroDDLAndLatency() throws {
        let vaultRoot = try makeVaultRoot()
        let primed = try LibraryStore.shared(vaultRoot: vaultRoot)
        let initialGeneration = primed.database.writeGeneration

        let iterations = 50
        let clock = ContinuousClock()

        let uncachedDuration = try clock.measure {
            for _ in 0..<iterations {
                let opened = try LibraryStore(vaultRoot: vaultRoot)
                XCTAssertEqual(opened.database.writeGeneration, 0)
            }
        }

        let sharedDuration = try clock.measure {
            for _ in 0..<iterations {
                let cached = try LibraryStore.shared(vaultRoot: vaultRoot)
                XCTAssertTrue(cached === primed)
                XCTAssertEqual(cached.database.writeGeneration, initialGeneration)
            }
        }

        XCTAssertLessThan(
            sharedDuration,
            uncachedDuration,
            "Expected 50 shared cache lookups (\(sharedDuration)) to be faster than 50 uncached opens (\(uncachedDuration))"
        )
    }

    func testDatabasePoolAllowsConcurrentReadsWithActiveWrite() throws {
        let databaseURL = try makeDatabaseURL()
        let store = try DatabaseStore(path: databaseURL)
        try store.applySchema()

        try store.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at)
                VALUES ('SEED0001', 'journalArticle', 'Seed Paper', 'library/SEED0001', '{}', 1, 1)
                """
            )
        }

        let writeEntered = DispatchSemaphore(value: 0)
        let allowWriteCommit = DispatchSemaphore(value: 0)
        let writeFinished = DispatchSemaphore(value: 0)
        let workerQueue = DispatchQueue(label: "quillore.test.dbpool.concurrency", attributes: .concurrent)

        let writeErrorBox = LockedBox<Error?>(nil)
        workerQueue.async {
            do {
                try store.write { db in
                    try db.execute(
                        sql: """
                        INSERT INTO items (zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at)
                        VALUES ('CONC0002', 'journalArticle', 'Concurrent Paper', 'library/CONC0002', '{}', 2, 2)
                        """
                    )
                    writeEntered.signal()
                    _ = allowWriteCommit.wait(timeout: .now() + 5)
                }
            } catch {
                writeErrorBox.set(error)
                writeEntered.signal()
            }
            writeFinished.signal()
        }

        XCTAssertEqual(
            writeEntered.wait(timeout: .now() + 5),
            .success,
            "Expected active write transaction to start"
        )

        let readerCount = 4
        let readGroup = DispatchGroup()
        let readCounts = LockedBox<[Int]>([])
        let readErrors = LockedBox<[Error]>([])

        for _ in 0..<readerCount {
            readGroup.enter()
            workerQueue.async {
                defer { readGroup.leave() }
                do {
                    let count = try store.read { db in
                        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items") ?? -1
                    }
                    readCounts.mutate { $0.append(count) }
                } catch {
                    readErrors.mutate { $0.append(error) }
                }
            }
        }

        // All readers must finish while the write transaction is still open (WAL concurrency).
        let readersResult = readGroup.wait(timeout: .now() + 5)
        allowWriteCommit.signal()
        let writerResult = writeFinished.wait(timeout: .now() + 5)

        XCTAssertEqual(readersResult, .success, "Concurrent reads must complete without blocking on an active write")
        XCTAssertEqual(writerResult, .success, "Active write transaction must finish cleanly")
        XCTAssertNil(writeErrorBox.get(), "Unexpected write error: \(String(describing: writeErrorBox.get()))")
        XCTAssertTrue(readErrors.get().isEmpty, "Unexpected read errors (e.g. SQLITE_BUSY): \(readErrors.get())")
        XCTAssertEqual(readCounts.get(), Array(repeating: 1, count: readerCount))

        let finalCount = try store.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items") ?? -1
        }
        XCTAssertEqual(finalCount, 2)
    }

    private func makeVaultRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuilloreStoreCache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let resolved = root.resolvingSymlinksInPath().storagePath
        XCTAssertFalse(resolved.contains("QuilloreVault"))
        XCTAssertFalse(resolved.contains("/Zotero"))
        return root
    }

    private func removeSQLiteFiles(at dbURL: URL) throws {
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let candidate = URL(fileURLWithPath: dbURL.storagePath + suffix)
            if fm.fileExists(atPath: candidate.storagePath) {
                try fm.removeItem(at: candidate)
            }
        }
    }

    private func makeDatabaseURL() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuilloreStorage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let resolved = root.resolvingSymlinksInPath().storagePath
        XCTAssertFalse(resolved.contains("QuilloreVault"))
        XCTAssertFalse(resolved.contains("/Zotero"))
        return root.appendingPathComponent("library.sqlite")
    }
}

private final class SQLRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var statements: [String] = []

    func record(_ sql: String) {
        lock.withLock {
            statements.append(sql)
        }
    }

    func snapshot() -> [String] {
        lock.withLock { statements }
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.withLock { value }
    }

    func set(_ newValue: Value) {
        lock.withLock { value = newValue }
    }

    func mutate(_ transform: (inout Value) -> Void) {
        lock.withLock {
            transform(&value)
        }
    }
}
