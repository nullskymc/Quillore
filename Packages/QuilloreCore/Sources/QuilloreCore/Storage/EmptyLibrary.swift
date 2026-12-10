import Foundation

/// Creates a Quillore vault with the documented directories, `config.json`, and `library.sqlite`.
public enum EmptyLibrary {
    /// `root` must not exist, or must be an empty directory. An existing library is refused.
    public static func create(at root: URL) throws {
        try requireAbsentOrEmpty(root)
        try VaultLayout(root: root).prepare()
    }

    public static func isAbsentOrEmpty(_ root: URL) -> Bool {
        (try? requireAbsentOrEmpty(root)) != nil
    }

    static func requireAbsentOrEmpty(_ vault: URL) throws {
        var isDirectory: ObjCBool = false
        let path = vault.standardizedFileURL.path
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return }
        guard isDirectory.boolValue else {
            throw ZoteroMigrationError.vaultNotEmpty(path)
        }
        let database = vault
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        if FileManager.default.fileExists(atPath: database.storagePath) {
            throw ZoteroMigrationError.vaultAlreadyExists(database.storagePath)
        }
        let contents = try FileManager.default.contentsOfDirectory(atPath: path).filter { $0 != ".DS_Store" }
        if !contents.isEmpty {
            throw ZoteroMigrationError.vaultNotEmpty(path)
        }
    }
}
