import XCTest
@testable import QuilloreCore

final class SyncZoteroAuthTests: XCTestCase {
    func testPersonalKeyServiceAndInMemoryCredentials() async throws {
        XCTAssertEqual(KeychainPersonalKeyAuthProvider.keychainService, "com.nullskymc.quillore.zotero")
        XCTAssertEqual(KeychainPersonalKeyAuthProvider.userIDAccount, "userID")
        XCTAssertEqual(KeychainPersonalKeyAuthProvider.apiKeyAccount, "Zotero-API-Key")

        let fake = InMemoryPersonalKeyAuthProvider(userID: "42", apiKey: "test-api-key")
        let credentials = try await fake.credentials()
        XCTAssertEqual(credentials.userID, "42")
        XCTAssertEqual(credentials.apiKey, "test-api-key")

        let keychain = InMemoryKeychain(items: [
            .init(service: KeychainPersonalKeyAuthProvider.keychainService, account: "userID", value: "42"),
            .init(service: KeychainPersonalKeyAuthProvider.keychainService, account: "Zotero-API-Key", value: "test-api-key"),
        ])
        let provider = KeychainPersonalKeyAuthProvider(keychain: keychain)
        let stored = try await provider.credentials()
        XCTAssertEqual(stored, credentials)
    }

    func testMissingKeychainItemThrowsWithoutWriting() async {
        let provider = KeychainPersonalKeyAuthProvider(keychain: InMemoryKeychain())
        do {
            _ = try await provider.credentials()
            XCTFail("expected a missing keychain item")
        } catch let error as ZoteroAuthError {
            XCTAssertEqual(error, .missingKeychainItem(service: "com.nullskymc.quillore.zotero", account: "userID"))
        } catch {
            XCTFail("\(error)")
        }
    }

    func testWriteTokenIs32HexAndStableForTheSameGenerator() {
        var first = RepeatGenerator(value: 0xA1)
        var second = RepeatGenerator(value: 0xA1)
        let token = ZoteroWriteToken.generate(using: &first)
        XCTAssertEqual(token, ZoteroWriteToken.generate(using: &second))
        XCTAssertEqual(token.count, 32)
        XCTAssertTrue(ZoteroWriteToken.isValid(token))
        XCTAssertFalse(ZoteroWriteToken.isValid("short"))
    }
}

private struct RepeatGenerator: RandomNumberGenerator {
    var value: UInt64
    mutating func next() -> UInt64 { value }
}
