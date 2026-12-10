import Foundation

/// Opens `zotero.sqlite` without writing beside the source.
///
/// The first attempt is `mode=ro&immutable=1`. If Zotero holds a lock and that
/// open fails, the database and an existing `-wal` are copied into a temporary
/// directory and the copy is read instead.
final class ZoteroDatabaseOpener {
    let connection: SQLiteReadOnly
    private let temporaryDirectory: URL?

    private init(connection: SQLiteReadOnly, temporaryDirectory: URL?) {
        self.connection = connection
        self.temporaryDirectory = temporaryDirectory
    }

    static func open(path: String) throws -> ZoteroDatabaseOpener {
        if let immutable = try? SQLiteReadOnly.openImmutable(path: path) {
            return ZoteroDatabaseOpener(connection: immutable, temporaryDirectory: nil)
        }
        return try openCopy(of: path)
    }

    func dispose() {
        connection.close()
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    private static func openCopy(of path: String) throws -> ZoteroDatabaseOpener {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "quillore-zotero-copy-\(UUID().uuidString)",
            isDirectory: true
        )
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent("zotero.sqlite")
            try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: destination)
            let wal = path + "-wal"
            if FileManager.default.fileExists(atPath: wal) {
                try FileManager.default.copyItem(
                    at: URL(fileURLWithPath: wal),
                    to: directory.appendingPathComponent("zotero.sqlite-wal")
                )
            }
            let connection = try SQLiteReadOnly.openReadOnly(path: destination.path)
            return ZoteroDatabaseOpener(connection: connection, temporaryDirectory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}
