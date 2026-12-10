import XCTest
@testable import QuilloreCore

final class SyncLocalBlobStoreTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    func testPutGetListAndIdempotentSameBytes() async throws {
        let store = try makeStore()
        let file = try writeFile("paper-bytes", named: "source.pdf")
        let sha = try ContentHash.sha256Hex(file: file)
        let key = "library/2021_Wang_Tent [8WZPBSM7]/paper.pdf"
        var progress: [BlobTransferProgress] = []
        let box = ProgressBox()
        let first = try await store.put(localURL: file, objectKey: key, contentType: "application/pdf", sha256: sha) { value in
            box.append(value)
        }
        let second = try await store.put(localURL: file, objectKey: key, contentType: "application/pdf", sha256: sha, onProgress: nil)
        XCTAssertEqual(first.sha256, sha)
        XCTAssertEqual(second.sha256, sha)
        XCTAssertEqual(first.etag, sha)
        XCTAssertNil(first.providerId)
        progress = box.values
        XCTAssertEqual(progress.last?.bytesCompleted, progress.last?.totalBytes)

        let listed = try await store.list(prefix: "library/2021")
        XCTAssertEqual(listed.map(\.objectKey), [key])
        let names = try FileManager.default.contentsOfDirectory(atPath: store.objectsDirectoryURL.path)
        XCTAssertEqual(names, [sha])
        XCTAssertFalse(names.contains { $0.contains("paper") || $0.contains("QuilloreVault") })

        let destination = roots[0].appendingPathComponent("out.pdf")
        let fetched = try await store.get(objectKey: key, providerId: nil, to: destination, onProgress: nil)
        XCTAssertEqual(fetched.objectKey, key)
        let text = try String(contentsOf: destination, encoding: .utf8)
        XCTAssertEqual(text, "paper-bytes")
        let head = try await store.head(objectKey: key, providerId: nil)
        XCTAssertEqual(head?.sha256, sha)
    }

    func testSameBytesUnderTwoKeysShareOneHashFile() async throws {
        let store = try makeStore()
        let file = try writeFile("same", named: "a.bin")
        let sha = try ContentHash.sha256Hex(file: file)
        _ = try await store.put(localURL: file, objectKey: "library/a.bin", contentType: "application/octet-stream", sha256: sha, onProgress: nil)
        _ = try await store.put(localURL: file, objectKey: sha, contentType: "application/octet-stream", sha256: sha, onProgress: nil)
        let names = try FileManager.default.contentsOfDirectory(atPath: store.objectsDirectoryURL.path)
        XCTAssertEqual(names, [sha])
        let listed = try await store.list(prefix: "")
        XCTAssertEqual(Set(listed.map(\.objectKey)), ["library/a.bin", sha])
    }

    func testMissingGetThrowsAndHeadIsNil() async throws {
        let store = try makeStore()
        let destination = roots[0].appendingPathComponent("missing.pdf")
        do {
            _ = try await store.get(objectKey: "missing-key", providerId: nil, to: destination, onProgress: nil)
            XCTFail("expected missing blob")
        } catch let error as BlobStoreError {
            XCTAssertEqual(error, .objectNotFound(objectKey: "missing-key"))
        }
        let head = try await store.head(objectKey: "missing-key", providerId: nil)
        XCTAssertNil(head)
        try await store.delete(objectKey: "missing-key", providerId: nil)
    }

    func testReplaceDeleteMoveAndRejectBadKey() async throws {
        let store = try makeStore()
        let first = try writeFile("one", named: "one.txt")
        let second = try writeFile("two", named: "two.txt")
        let sha1 = try ContentHash.sha256Hex(file: first)
        let sha2 = try ContentHash.sha256Hex(file: second)
        _ = try await store.put(localURL: first, objectKey: "library/old.txt", contentType: "text/plain", sha256: sha1, onProgress: nil)
        _ = try await store.put(localURL: second, objectKey: "library/old.txt", contentType: "text/plain", sha256: sha2, onProgress: nil)
        let names = try FileManager.default.contentsOfDirectory(atPath: store.objectsDirectoryURL.path)
        XCTAssertEqual(names, [sha2])
        let moved = try await store.move(from: "library/old.txt", providerId: nil, to: "library/new.txt")
        XCTAssertEqual(moved.sha256, sha2)
        let destination = roots[0].appendingPathComponent("moved.txt")
        _ = try await store.get(objectKey: "library/new.txt", providerId: nil, to: destination, onProgress: nil)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "two")
        let missingOld = try await store.stat(objectKey: "library/old.txt", providerId: nil)
        XCTAssertNil(missingOld)
        try await store.delete(objectKey: "library/new.txt", providerId: nil)
        let afterDelete = try await store.stat(objectKey: "library/new.txt", providerId: nil)
        XCTAssertNil(afterDelete)

        do {
            _ = try await store.put(localURL: first, objectKey: "../escape", contentType: "text/plain", sha256: sha1, onProgress: nil)
            XCTFail("expected invalid key")
        } catch let error as BlobStoreError {
            XCTAssertEqual(error, .invalidObjectKey("../escape"))
        }
    }

    func testChecksumMismatchDoesNotStore() async throws {
        let store = try makeStore()
        let file = try writeFile("aaa", named: "bad.txt")
        do {
            _ = try await store.put(localURL: file, objectKey: "library/bad.txt", contentType: "text/plain", sha256: ContentHash.sha256Hex(data: Data("bbb".utf8)), onProgress: nil)
            XCTFail("expected checksum mismatch")
        } catch let error as BlobStoreError {
            guard case .checksumMismatch = error else {
                return XCTFail("\(error)")
            }
        }
        let listed = try await store.list(prefix: "")
        XCTAssertTrue(listed.isEmpty)
    }

    func testRefusesToCreateProductionVault() throws {
        let path = VaultGuard.productionVaultPath
        let existed = FileManager.default.fileExists(atPath: path)
        try VaultGuard.withEnabled(true) {
            XCTAssertThrowsError(try LocalBlobStore(directory: URL(fileURLWithPath: path))) { error in
                guard case BlobStoreError.refusedProductionVault = error else {
                    return XCTFail("\(error)")
                }
            }
        }
        if !existed {
            XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        }
    }

    private func makeStore() throws -> LocalBlobStore {
        let root = try SyncTestDirectory.make()
        roots.append(root)
        return try LocalBlobStore(directory: root.appendingPathComponent("blobs", isDirectory: true))
    }

    private func writeFile(_ text: String, named name: String) throws -> URL {
        let url = roots[0].appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }
}

private final class ProgressBox: @unchecked Sendable {
    var values: [BlobTransferProgress] = []
    func append(_ value: BlobTransferProgress) { values.append(value) }
}
