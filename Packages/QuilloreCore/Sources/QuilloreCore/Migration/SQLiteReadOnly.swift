import Darwin
import Foundation

/// One immutable, read-only SQLite connection opened through the system library.
///
/// The connection string is `file:<path>?mode=ro&immutable=1`, so SQLite does not
/// create a lock, journal, `-wal`, or `-shm` beside the source database.
final class SQLiteReadOnly {
    private let api: SQLiteAPI
    private var db: OpaquePointer?

    static func openImmutable(path: String) throws -> SQLiteReadOnly {
        try open(path: immutableURI(path: path), flags: 0x0000_0001 | 0x0000_0040)
    }

    /// Read-only open of a private copy. WAL siblings next to that copy are visible.
    /// Does not use `immutable=1`, which would ignore a copied `-wal`.
    static func openReadOnly(path: String) throws -> SQLiteReadOnly {
        try open(path: path, flags: 0x0000_0001)
    }

    private static func open(path: String, flags: Int32) throws -> SQLiteReadOnly {
        let api = try SQLiteAPI.load()
        var handle: OpaquePointer?
        let code = path.withCString { pointer in
            api.open(pointer, &handle, flags, nil)
        }
        guard code == 0, let handle else {
            let message = handle.flatMap { api.message($0) } ?? "sqlite3_open_v2 failed (\(code))"
            if let handle {
                _ = api.close(handle)
            }
            throw ZoteroMigrationError.sqlite(message)
        }

        let connection = SQLiteReadOnly(api: api, db: handle)
        do {
            try connection.exec("PRAGMA query_only = ON")
            try connection.exec("PRAGMA temp_store = MEMORY")
        } catch {
            connection.close()
            throw error
        }
        return connection
    }

    private init(api: SQLiteAPI, db: OpaquePointer) {
        self.api = api
        self.db = db
    }

    deinit {
        close()
    }

    func close() {
        guard let db else { return }
        _ = api.close(db)
        self.db = nil
    }

    func tableNames() throws -> Set<String> {
        let rows = try query("SELECT name FROM sqlite_master WHERE type = 'table'")
        return Set(rows.compactMap(\.first).compactMap { $0 })
    }

    func queryInt(_ sql: String) throws -> Int {
        guard let text = try query(sql).first?.first ?? nil, let value = Int(text) else {
            throw ZoteroMigrationError.sqlite("expected an integer result")
        }
        return value
    }

    func query(_ sql: String) throws -> [[String?]] {
        guard let db else {
            throw ZoteroMigrationError.sqlite("connection is closed")
        }
        var statement: OpaquePointer?
        let prepareCode = sql.withCString { pointer in
            api.prepare(db, pointer, -1, &statement, nil)
        }
        guard prepareCode == 0, let statement else {
            throw ZoteroMigrationError.sqlite(api.message(db) ?? "sqlite3_prepare_v2 failed (\(prepareCode))")
        }
        defer { _ = api.finalize(statement) }

        var rows: [[String?]] = []
        while true {
            let stepCode = api.step(statement)
            if stepCode == 100 { // SQLITE_ROW
                let count = Int(api.columnCount(statement))
                var row: [String?] = []
                row.reserveCapacity(count)
                for column in 0..<Int32(count) {
                    if let text = api.columnText(statement, column) {
                        row.append(String(cString: text))
                    } else {
                        row.append(nil)
                    }
                }
                rows.append(row)
            } else if stepCode == 101 { // SQLITE_DONE
                return rows
            } else {
                throw ZoteroMigrationError.sqlite(api.message(db) ?? "sqlite3_step failed (\(stepCode))")
            }
        }
    }

    private func exec(_ sql: String) throws {
        guard let db else {
            throw ZoteroMigrationError.sqlite("connection is closed")
        }
        var errorPointer: UnsafeMutablePointer<CChar>?
        let code = sql.withCString { pointer in
            api.exec(db, pointer, nil, nil, &errorPointer)
        }
        guard code == 0 else {
            let message = errorPointer.map { String(cString: $0) } ?? api.message(db) ?? "sqlite3_exec failed (\(code))"
            if let errorPointer {
                api.free(UnsafeMutableRawPointer(errorPointer))
            }
            throw ZoteroMigrationError.sqlite(message)
        }
    }

    private static func immutableURI(path: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "/-_.")
        let encoded = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        return "file://\(encoded)?mode=ro&immutable=1"
    }
}

private struct SQLiteAPI: @unchecked Sendable {
    let open: @convention(c) (
        UnsafePointer<CChar>?,
        UnsafeMutablePointer<OpaquePointer?>?,
        Int32,
        UnsafePointer<CChar>?
    ) -> Int32
    let close: @convention(c) (OpaquePointer?) -> Int32
    let errmsg: @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>?
    let prepare: @convention(c) (
        OpaquePointer?,
        UnsafePointer<CChar>?,
        Int32,
        UnsafeMutablePointer<OpaquePointer?>?,
        UnsafeMutablePointer<UnsafePointer<CChar>?>?
    ) -> Int32
    let step: @convention(c) (OpaquePointer?) -> Int32
    let finalize: @convention(c) (OpaquePointer?) -> Int32
    let columnCount: @convention(c) (OpaquePointer?) -> Int32
    let columnText: @convention(c) (OpaquePointer?, Int32) -> UnsafePointer<UInt8>?
    let exec: @convention(c) (
        OpaquePointer?,
        UnsafePointer<CChar>?,
        (@convention(c) (UnsafeMutableRawPointer?, Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32)?,
        UnsafeMutableRawPointer?,
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
    ) -> Int32
    let free: @convention(c) (UnsafeMutableRawPointer?) -> Void

    func message(_ db: OpaquePointer?) -> String? {
        guard let text = errmsg(db) else { return nil }
        let value = String(cString: text)
        return value.isEmpty ? nil : value
    }

    static func load() throws -> SQLiteAPI {
        let handle = dlopen("/usr/lib/libsqlite3.dylib", RTLD_NOW) ?? dlopen("libsqlite3.dylib", RTLD_NOW)
        guard let handle else {
            let detail = dlerror().map { String(cString: $0) } ?? "dlopen failed"
            throw ZoteroMigrationError.sqlite("unable to load libsqlite3.dylib: \(detail)")
        }
        // The handle stays mapped so the function pointers remain valid.
        return SQLiteAPI(
            open: try symbol(handle, "sqlite3_open_v2"),
            close: try symbol(handle, "sqlite3_close"),
            errmsg: try symbol(handle, "sqlite3_errmsg"),
            prepare: try symbol(handle, "sqlite3_prepare_v2"),
            step: try symbol(handle, "sqlite3_step"),
            finalize: try symbol(handle, "sqlite3_finalize"),
            columnCount: try symbol(handle, "sqlite3_column_count"),
            columnText: try symbol(handle, "sqlite3_column_text"),
            exec: try symbol(handle, "sqlite3_exec"),
            free: try symbol(handle, "sqlite3_free")
        )
    }

    private static func symbol<T>(_ handle: UnsafeMutableRawPointer, _ name: String) throws -> T {
        guard let pointer = dlsym(handle, name) else {
            let detail = dlerror().map { String(cString: $0) } ?? name
            throw ZoteroMigrationError.sqlite("missing sqlite symbol \(name): \(detail)")
        }
        return unsafeBitCast(pointer, to: T.self)
    }
}
