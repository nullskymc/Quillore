import XCTest
@testable import QuilloreCore

final class SyncCommandSupportTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    func testSyncAndDoctorUseTheLocalBlobStore() throws {
        let root = try SyncTestDirectory.make()
        roots.append(root)
        let empty = try SyncLocalOperations.sync(path: root.path)
        XCTAssertEqual(empty.backend, "local")
        XCTAssertEqual(empty.objectCount, 0)

        let store = try LocalBlobStore(directory: root)
        let file = root.appendingPathComponent("source.txt")
        try Data("hello".utf8).write(to: file)
        let sha = try ContentHash.sha256Hex(file: file)
        _ = try store.putSynchronously(localURL: file, objectKey: "library/paper.pdf", contentType: "application/pdf", sha256: sha)
        let doctor = try SyncLocalOperations.doctor(path: root.path)
        XCTAssertEqual(doctor.backend, "local")
        XCTAssertEqual(doctor.objectCount, 1)
    }

    func testMissingPathAndProductionVaultAreNotCreated() throws {
        let missing = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("QuilloreSync-missing-\(UUID().uuidString)", isDirectory: true)
        XCTAssertThrowsError(try SyncLocalOperations.sync(path: missing.path)) { error in
            guard case SyncCommandError.pathDoesNotExist(let path) = error else {
                return XCTFail("\(error)")
            }
            XCTAssertTrue(path.contains("QuilloreSync-missing-"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))

        let vault = VaultGuard.productionVaultPath
        let existed = FileManager.default.fileExists(atPath: vault)
        try VaultGuard.withEnabled(true) {
            XCTAssertThrowsError(try SyncLocalOperations.doctor(path: vault)) { error in
                XCTAssertEqual(
                    error as? SyncCommandError,
                    .refusedProductionVault(vault)
                )
                XCTAssertEqual((error as? LocalizedError)?.errorDescription, "Refusing to create \(vault)")
            }
            XCTAssertThrowsError(try SyncLocalOperations.sync(path: vault + "/library"))
        }
        if !existed {
            XCTAssertFalse(FileManager.default.fileExists(atPath: vault))
        }
    }
}
