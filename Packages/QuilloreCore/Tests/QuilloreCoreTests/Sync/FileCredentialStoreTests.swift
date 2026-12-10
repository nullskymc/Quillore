import Darwin
import Foundation
import XCTest
@testable import QuilloreCore

final class FileCredentialStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-credentials-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("quillore", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
    }

    private func mode(_ url: URL) -> mode_t {
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        return info.st_mode & 0o777
    }

    func testRoundTripCreatesPrivateFileAndDirectory() throws {
        let store = FileCredentialStore(directory: directory)
        XCTAssertNil(try store.copyPassword(service: "svc", account: "a"))
        try store.setPassword(service: "svc", account: "a", value: "one")
        try store.setPassword(service: "svc", account: "b", value: "two")
        try store.setPassword(service: "other", account: "a", value: "three")

        let reopened = FileCredentialStore(directory: directory)
        XCTAssertEqual(try reopened.copyPassword(service: "svc", account: "a"), "one")
        XCTAssertEqual(try reopened.copyPassword(service: "svc", account: "b"), "two")
        XCTAssertEqual(try reopened.copyPassword(service: "other", account: "a"), "three")
        XCTAssertEqual(mode(store.fileURL), 0o600)
        XCTAssertEqual(mode(directory), 0o700)

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any])
        XCTAssertEqual(object["version"] as? Int, 1)
        let services = try XCTUnwrap(object["services"] as? [String: [String: String]])
        XCTAssertEqual(services["svc"], ["a": "one", "b": "two"])
    }

    func testReplaceAndDeleteDropEmptyServices() throws {
        let store = FileCredentialStore(directory: directory)
        try store.setPassword(service: "svc", account: "a", value: "one")
        try store.setPassword(service: "svc", account: "a", value: "uno")
        XCTAssertEqual(try store.copyPassword(service: "svc", account: "a"), "uno")
        try store.deletePassword(service: "svc", account: "a")
        try store.deletePassword(service: "svc", account: "missing")
        XCTAssertNil(try store.copyPassword(service: "svc", account: "a"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any])
        XCTAssertEqual((object["services"] as? [String: Any])?.isEmpty, true)
    }

    func testLooseModesAreTightened() throws {
        let store = FileCredentialStore(directory: directory)
        try store.setPassword(service: "svc", account: "a", value: "one")
        XCTAssertEqual(chmod(store.fileURL.path, 0o644), 0)
        XCTAssertEqual(chmod(directory.path, 0o755), 0)
        XCTAssertEqual(try store.copyPassword(service: "svc", account: "a"), "one")
        XCTAssertEqual(mode(store.fileURL), 0o600)
        XCTAssertEqual(mode(directory), 0o700)
    }

    func testInvalidJSONIsAnError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: directory.appendingPathComponent(FileCredentialStore.fileName))
        let store = FileCredentialStore(directory: directory)
        XCTAssertThrowsError(try store.copyPassword(service: "svc", account: "a")) { error in
            XCTAssertTrue(error is FileCredentialStoreError)
        }
    }

    func testConcurrentWritersKeepEveryAccount() throws {
        let store = FileCredentialStore(directory: directory)
        DispatchQueue.concurrentPerform(iterations: 40) { index in
            try? FileCredentialStore(directory: directory).setPassword(service: "svc", account: "a\(index)", value: "\(index)")
        }
        for index in 0..<40 {
            XCTAssertEqual(try store.copyPassword(service: "svc", account: "a\(index)"), "\(index)")
        }
    }

    func testMigratingStoreImportsLegacyOnceAndDeleteClearsBoth() throws {
        let legacy = InMemoryKeychain(items: [
            .init(service: "com.nullskymc.quillore.zotero", account: "userID", value: "123"),
        ])
        let primary = FileCredentialStore(directory: directory)
        let store = MigratingCredentialStore(primary: primary, legacy: legacy)

        XCTAssertEqual(try store.copyPassword(service: "com.nullskymc.quillore.zotero", account: "userID"), "123")
        XCTAssertEqual(try primary.copyPassword(service: "com.nullskymc.quillore.zotero", account: "userID"), "123")

        try store.setPassword(service: "com.nullskymc.quillore.zotero", account: "username", value: "ada")
        XCTAssertNil(try legacy.copyPassword(service: "com.nullskymc.quillore.zotero", account: "username"))

        try store.deletePassword(service: "com.nullskymc.quillore.zotero", account: "userID")
        XCTAssertNil(try legacy.copyPassword(service: "com.nullskymc.quillore.zotero", account: "userID"))
        XCTAssertNil(try store.copyPassword(service: "com.nullskymc.quillore.zotero", account: "userID"))
    }

    func testPersonalKeyProviderReadsFromTheFileStore() async throws {
        let primary = FileCredentialStore(directory: directory)
        try primary.setPassword(service: KeychainPersonalKeyAuthProvider.keychainService, account: KeychainPersonalKeyAuthProvider.userIDAccount, value: "42")
        try primary.setPassword(service: KeychainPersonalKeyAuthProvider.keychainService, account: KeychainPersonalKeyAuthProvider.apiKeyAccount, value: "secret")
        let provider = KeychainPersonalKeyAuthProvider(keychain: MigratingCredentialStore(primary: primary, legacy: InMemoryKeychain()))
        let credentials = try await provider.credentials()
        XCTAssertEqual(credentials, ZoteroCredentials(userID: "42", apiKey: "secret"))
    }
}
