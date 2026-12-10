import Foundation
import GRDB
import Testing
@testable import QuilloreCore

@Suite("Empty library")
struct EmptyLibraryTests {
    @Test func createEmptyLibraryOpensAsAVault() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "quillore-empty-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        try EmptyLibrary.create(at: root)

        let snapshot = VaultInspector.inspect(root.path)
        #expect(snapshot.exists)
        #expect(snapshot.isVault)
        #expect(snapshot.cachePolicy == "full")
        #expect(snapshot.activeBlobBackend == nil)

        let store = try LibraryStore(vaultRoot: root)
        let items = try store.database.read { database in
            try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM items") ?? -1
        }
        #expect(items == 0)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("library").path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("collections").path))
    }

    @Test func createEmptyLibraryRejectsANonEmptyDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "quillore-occupied-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: marker)

        #expect(throws: ZoteroMigrationError.vaultNotEmpty(root.standardizedFileURL.path)) {
            try EmptyLibrary.create(at: root)
        }
        #expect(try Data(contentsOf: marker) == Data("keep".utf8))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".quillore/library.sqlite").path))
    }

    @Test func vaultGuardBlocksOnlyWhenEnabled() throws {
        let vault = URL(fileURLWithPath: VaultGuard.productionVaultPath, isDirectory: true)
        let existed = FileManager.default.fileExists(atPath: vault.path)

        try VaultGuard.withEnabled(false) {
            #expect(!VaultGuard.isProductionVault(path: VaultGuard.productionVaultPath))
            #expect(!VaultGuard.isProductionVault(url: vault))
            #expect(!VaultWriteGuard.isForbidden(vault))
        }

        try VaultGuard.withEnabled(true) {
            #expect(VaultGuard.isProductionVault(path: VaultGuard.productionVaultPath))
            #expect(VaultGuard.isProductionVault(url: vault.appendingPathComponent("library")))
            #expect(VaultWriteGuard.isForbidden(vault))
            #expect(throws: BlobStoreError.refusedProductionVault(VaultGuard.productionVaultPath)) {
                _ = try LocalBlobStore(directory: vault)
            }
        }

        if !existed {
            #expect(!FileManager.default.fileExists(atPath: vault.path))
        }
    }
}
