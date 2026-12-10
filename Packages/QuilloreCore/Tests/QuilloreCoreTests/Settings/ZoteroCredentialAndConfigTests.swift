import Foundation
import XCTest
@testable import QuilloreCore

/// Keychain tests use `InMemoryKeychain` or a service name that is not the real
/// `com.nullskymc.quillore.zotero` account. Nothing here calls the Zotero API.
final class ZoteroCredentialAndConfigTests: XCTestCase {
    private let apiKey = "QUILLORETESTKEY000000001"
    private let replacementKey = "QUILLORETESTKEY000000002"

    func testMaskHidesAllButTheLastFourCharacters() {
        XCTAssertEqual(apiKey.count, 24)
        XCTAssertEqual(ZoteroAPIKeyFormat.mask(apiKey), "••••••••0001")
        XCTAssertFalse(ZoteroAPIKeyFormat.mask(apiKey).contains("QUILLORE"))
        XCTAssertFalse(ZoteroAPIKeyFormat.isValid("short"))
        XCTAssertFalse(ZoteroAPIKeyFormat.isValid(apiKey + "x"))
        XCTAssertFalse(ZoteroAPIKeyFormat.isValid("QUILLORETESTKEY00000000é"))
        XCTAssertTrue(ZoteroAPIKeyFormat.isValid(apiKey))
    }

    func testSavedKeyRoundTripsThroughTheExistingReaderAndCanBeReplaced() async throws {
        let keychain = InMemoryKeychain()
        let center = makeCenter(keychain: keychain, transport: ScriptedHTTPTransport([
            .init(status: 200, text: keyBody(userID: "42", username: "ada")),
            .init(status: 200, text: keyBody(userID: "99", username: "grace")),
        ]))

        let first = try await center.verifyAndSave(apiKey: "  \(apiKey)\n")
        XCTAssertEqual(first.userID, "42")
        XCTAssertEqual(first.username, "ada")
        XCTAssertEqual(first.maskedKey, "••••••••0001")
        XCTAssertEqual(first.permissions, ZoteroLibraryAccess(library: true, files: true, notes: true, write: true))
        XCTAssertEqual(first.warnings, [])

        let provider = KeychainPersonalKeyAuthProvider(keychain: keychain)
        let stored = try await provider.credentials()
        XCTAssertEqual(stored, ZoteroCredentials(userID: "42", apiKey: apiKey))
        XCTAssertEqual(try keychain.copyPassword(service: service, account: "username"), "ada")

        let replaced = try await center.verifyAndSave(apiKey: replacementKey)
        XCTAssertEqual(replaced.userID, "99")
        XCTAssertEqual(replaced.maskedKey, "••••••••0002")
        let updated = try await provider.credentials()
        XCTAssertEqual(updated, ZoteroCredentials(userID: "99", apiKey: replacementKey))
        XCTAssertEqual(try keychain.copyPassword(service: service, account: "username"), "grace")

        let local = try center.status()
        XCTAssertEqual(local.connected, true)
        XCTAssertEqual(local.userID, "99")
        XCTAssertEqual(local.username, "grace")
        XCTAssertEqual(local.maskedKey, "••••••••0002")
        XCTAssertEqual(local.permissions, ZoteroLibraryAccess(library: true, files: true, notes: true, write: true))
        XCTAssertEqual(local.warnings, [])
        let encoded = String(decoding: try QuilloreJSON.encode(local), as: UTF8.self)
        XCTAssertFalse(encoded.contains(replacementKey))
        XCTAssertFalse(encoded.contains(apiKey))
    }

    func testDisconnectRemovesAllThreeAccounts() async throws {
        let keychain = InMemoryKeychain()
        let center = makeCenter(keychain: keychain, transport: ScriptedHTTPTransport([
            .init(status: 200, text: keyBody(userID: "42", username: "ada")),
        ]))
        _ = try await center.verifyAndSave(apiKey: apiKey)
        let transport = ScriptedHTTPTransport([])
        let disconnecting = makeCenter(keychain: keychain, transport: transport)
        try disconnecting.disconnect()
        XCTAssertTrue(transport.recorded().isEmpty)
        XCTAssertNil(try keychain.copyPassword(service: service, account: "userID"))
        XCTAssertNil(try keychain.copyPassword(service: service, account: "Zotero-API-Key"))
        XCTAssertNil(try keychain.copyPassword(service: service, account: "username"))
        let provider = KeychainPersonalKeyAuthProvider(keychain: keychain)
        do {
            _ = try await provider.credentials()
            XCTFail("expected the saved key to be gone")
        } catch let error as ZoteroAuthError {
            XCTAssertEqual(error, .missingKeychainItem(service: service, account: "userID"))
        }
        let status = try disconnecting.status()
        XCTAssertEqual(status, .disconnected)
    }

    func testVerifySendsZoteroHeadersAndParsesNumericUserID() async throws {
        let transport = ScriptedHTTPTransport([
            .init(status: 200, text: keyBody(userID: 4758291, username: "ada", displayName: "Ada Lovelace")),
        ])
        let center = makeCenter(keychain: InMemoryKeychain(), transport: transport)
        let snapshot = try await center.verify(apiKey: apiKey)
        XCTAssertEqual(snapshot.userID, "4758291")
        XCTAssertEqual(snapshot.displayName, "Ada Lovelace")
        XCTAssertEqual(snapshot.maskedKey, "••••••••0001")
        let request = try XCTUnwrap(transport.recorded().first)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.url.absoluteString, "https://api.zotero.org/keys/current")
        XCTAssertEqual(request.header("Zotero-API-Key"), apiKey)
        XCTAssertEqual(request.header("Zotero-API-Version"), "3")
        XCTAssertNil(request.body)
        XCTAssertFalse(request.url.absoluteString.contains(apiKey))
    }

    func testMalformedKeyDoesNotSendOrSave() async throws {
        let keychain = InMemoryKeychain()
        let transport = ScriptedHTTPTransport([])
        let center = makeCenter(keychain: keychain, transport: transport)
        do {
            _ = try await center.verifyAndSave(apiKey: "not-a-key")
            XCTFail("expected a format error")
        } catch let error as ZoteroCredentialError {
            XCTAssertEqual(error, .invalidFormat)
            XCTAssertEqual(error.exitCode, 2)
            XCTAssertEqual(error.category, "invalidFormat")
        }
        XCTAssertTrue(transport.recorded().isEmpty)
        XCTAssertEqual(try center.status(), .disconnected)
    }

    func testRejectedAndUnderprivilegedKeysDoNotSaveUnlessLibraryIsPresent() async throws {
        let forbidden = try await refusal(status: 403, body: "no", equals: .invalidKey)
        XCTAssertEqual(forbidden.exitCode, 3)
        XCTAssertEqual(forbidden.message, "Key 无效或已被撤销")

        let noLibrary = try await refusal(
            status: 200,
            body: keyBody(userID: "7", username: "ada", library: false),
            equals: .insufficientAccess
        )
        XCTAssertEqual(noLibrary.message, "该 Key 无权访问个人文献库")

        let missingAccess = try await refusal(
            status: 200,
            body: #"{"userID":7,"username":"ada"}"#,
            equals: .insufficientAccess
        )
        XCTAssertEqual(missingAccess, .insufficientAccess)
    }

    func testPartialPermissionsSaveWithWarnings() async throws {
        let keychain = InMemoryKeychain()
        let center = makeCenter(keychain: keychain, transport: ScriptedHTTPTransport([
            .init(status: 200, text: keyBody(userID: "7", username: "ada", files: false, notes: false, write: false)),
        ]))
        let snapshot = try await center.verifyAndSave(apiKey: apiKey)
        XCTAssertEqual(snapshot.warnings, [
            ZoteroCredentialCenter.writeWarning,
            ZoteroCredentialCenter.notesWarning,
            ZoteroCredentialCenter.filesWarning,
        ])
        XCTAssertEqual(try keychain.copyPassword(service: service, account: "Zotero-API-Key"), apiKey)
        let encoded = String(decoding: try QuilloreJSON.encode(snapshot), as: UTF8.self)
        XCTAssertFalse(encoded.contains(apiKey))
        XCTAssertTrue(encoded.contains("无法双向同步修改"))
        XCTAssertTrue(encoded.contains("无法同步笔记"))
        XCTAssertTrue(encoded.contains("无法读取 Zotero 存储的附件"))
    }

    func testRateLimitAndNetworkFailuresDoNotSave() async throws {
        let limited = try await refusal(
            status: 429,
            body: "slow down",
            headers: ["Retry-After": "12", "Backoff": "9"],
            equals: .rateLimited(retryAfterSeconds: 12)
        )
        XCTAssertEqual(limited.exitCode, 5)
        XCTAssertEqual(limited.message, "Zotero 暂时限制了请求，请在 12 秒后重试")

        let backedOff = try await refusal(
            status: 503,
            body: "unavailable",
            headers: ["Backoff": "7"],
            equals: .rateLimited(retryAfterSeconds: 7)
        )
        XCTAssertEqual(backedOff.message, "Zotero 暂时限制了请求，请在 7 秒后重试")

        let keychain = InMemoryKeychain()
        let center = makeCenter(keychain: keychain, transport: FailingHTTPTransport())
        do {
            _ = try await center.verifyAndSave(apiKey: apiKey)
            XCTFail("expected a network error")
        } catch let error as ZoteroCredentialError {
            XCTAssertEqual(error, .network)
            XCTAssertEqual(error.message, "无法连接 Zotero")
            XCTAssertEqual(error.exitCode, 5)
        }
        XCTAssertEqual(try center.status(), .disconnected)
    }

    func testUnexpectedStatusAndEmptyUsername() async throws {
        let unexpected = try await refusal(status: 500, body: "boom", equals: .unexpected("Zotero 返回了无法处理的响应（HTTP 500）"))
        XCTAssertEqual(unexpected.exitCode, 1)
        XCTAssertFalse(unexpected.message.contains(apiKey))

        let keychain = InMemoryKeychain()
        try keychain.setPassword(service: service, account: "username", value: "stale")
        let center = makeCenter(keychain: keychain, transport: ScriptedHTTPTransport([
            .init(status: 200, text: #"{"userID":"5","access":{"user":{"library":true,"files":true,"notes":true,"write":true}}}"#),
        ]))
        let snapshot = try await center.verifyAndSave(apiKey: apiKey)
        XCTAssertNil(snapshot.username)
        XCTAssertNil(try keychain.copyPassword(service: service, account: "username"))
    }

    func testStoredVerificationUsesTheSavedKeyAndSkipsTheNetworkWhenLoggedOut() async throws {
        let keychain = InMemoryKeychain()
        let idle = ScriptedHTTPTransport([])
        let loggedOut = makeCenter(keychain: keychain, transport: idle)
        let absent = try await loggedOut.verifyStored()
        XCTAssertEqual(absent, .disconnected)
        XCTAssertTrue(idle.recorded().isEmpty)

        let transport = ScriptedHTTPTransport([
            .init(status: 200, text: keyBody(userID: "42", username: "ada")),
            .init(status: 200, text: keyBody(userID: "42", username: "ada", displayName: "Ada")),
        ])
        let center = makeCenter(keychain: keychain, transport: transport)
        _ = try await center.verifyAndSave(apiKey: apiKey)
        let verified = try await center.verifyStored()
        XCTAssertEqual(verified.displayName, "Ada")
        XCTAssertEqual(verified.permissions?.library, true)
        XCTAssertEqual(transport.recorded().count, 2)
        XCTAssertEqual(transport.recorded().last?.header("Zotero-API-Key"), apiKey)
    }

    func testAuthorizationHeadersComeFromTheProvider() async throws {
        let provider = InMemoryPersonalKeyAuthProvider(userID: "42", apiKey: apiKey)
        let authorization = try await provider.authorization()
        XCTAssertEqual(authorization.userID, "42")
        XCTAssertEqual(authorization.headers["Zotero-API-Key"], apiKey)
        XCTAssertEqual(authorization.headers["Zotero-API-Version"], "3")
    }

    func testCredentialExitCodes() {
        XCTAssertEqual(ZoteroCredentialError.invalidFormat.exitCode, 2)
        XCTAssertEqual(ZoteroCredentialError.invalidKey.exitCode, 3)
        XCTAssertEqual(ZoteroCredentialError.insufficientAccess.exitCode, 3)
        XCTAssertEqual(ZoteroCredentialError.rateLimited(retryAfterSeconds: nil).exitCode, 5)
        XCTAssertEqual(ZoteroCredentialError.network.exitCode, 5)
        XCTAssertEqual(ZoteroCredentialError.unexpected("x").exitCode, 1)
        XCTAssertEqual(ZoteroCredentialError.rateLimited(retryAfterSeconds: nil).message, "Zotero 暂时不可用，请稍后重试")
    }

    func testUserConfigPreservesUnknownFieldsAndWritesAtomically() throws {
        let root = try makeTempDirectory()
        let directory = root.appendingPathComponent("missing").appendingPathComponent("quillore")
        let store = QuilloreUserConfigStore(directory: directory)
        let original = """
        {
          "extra": {"keep": true},
          "theme": "paper",
          "vaultRoot": "/old/library",
          "flags": ["a", "b"]
        }
        """
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(original.utf8).write(to: store.fileURL)

        let library = root.appendingPathComponent("library")
        let expected = QuilloreUserConfigStore.absolutePath(library.path + "/nested/../")
        try store.setVaultRoot(library.path + "/nested/../")
        let data = try Data(contentsOf: store.fileURL)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["vaultRoot"] as? String, expected)
        XCTAssertEqual(object["theme"] as? String, "paper")
        XCTAssertEqual(object["flags"] as? [String], ["a", "b"])
        let extra = try XCTUnwrap(object["extra"] as? [String: Any])
        XCTAssertEqual(extra["keep"] as? Bool, true)
        XCTAssertEqual(try store.vaultRoot(), expected)

        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(names, ["config.json"])
        XCTAssertTrue(data.last == 0x0A)
    }

    func testUserConfigCreatesAFileAndRefusesANonObject() throws {
        let root = try makeTempDirectory()
        let store = QuilloreUserConfigStore(directory: root.appendingPathComponent("fresh"))
        XCTAssertNil(try store.vaultRoot())
        try store.setVaultRoot("/Volumes/Example/Library")
        XCTAssertEqual(try store.vaultRoot(), "/Volumes/Example/Library")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL.path))

        let broken = QuilloreUserConfigStore(directory: root.appendingPathComponent("broken"))
        try FileManager.default.createDirectory(at: broken.directory, withIntermediateDirectories: true)
        let payload = Data("[1, 2]".utf8)
        try payload.write(to: broken.fileURL)
        XCTAssertThrowsError(try broken.setVaultRoot("/tmp/elsewhere")) { error in
            XCTAssertEqual(error as? QuilloreUserConfigError, .invalidDocument)
        }
        XCTAssertEqual(try Data(contentsOf: broken.fileURL), payload)
    }

    func testVaultProbeReadsPolicyWithoutModifyingTheVault() throws {
        XCTAssertEqual(VaultInspector.inspect(nil), .unset)
        XCTAssertEqual(VaultInspector.inspect("   "), .unset)

        let root = try makeTempDirectory()
        let missing = VaultInspector.inspect(root.appendingPathComponent("absent").path)
        XCTAssertEqual(missing.exists, false)
        XCTAssertEqual(missing.isVault, false)
        XCTAssertNotNil(missing.path)

        let plain = root.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        let plainSnapshot = VaultInspector.inspect(plain.path)
        XCTAssertEqual(plainSnapshot.exists, true)
        XCTAssertEqual(plainSnapshot.isVault, false)
        XCTAssertNil(plainSnapshot.cachePolicy)
        XCTAssertNil(plainSnapshot.activeBlobBackend)

        let vault = root.appendingPathComponent("vault")
        let quillore = vault.appendingPathComponent(".quillore")
        try FileManager.default.createDirectory(at: quillore, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: quillore.appendingPathComponent("library.sqlite").path, contents: Data())
        let configURL = quillore.appendingPathComponent("config.json")
        let config = Data(#"{"vaultRoot":".","cachePolicy":"on_demand","activeBlobBackend":"s3","note":"leave me"}"#.utf8)
        try config.write(to: configURL)
        let snapshot = VaultInspector.inspect(vault.path + "/")
        XCTAssertEqual(snapshot, VaultSnapshot(
            path: QuilloreUserConfigStore.absolutePath(vault.path),
            exists: true,
            isVault: true,
            cachePolicy: "on_demand",
            activeBlobBackend: "s3"
        ))
        XCTAssertEqual(try Data(contentsOf: configURL), config)
    }

    func testExternalLinksAllowOnlyTheHostList() {
        XCTAssertEqual(
            ExternalURLPolicy.allowedURL(" https://www.zotero.org/settings/keys/new ")?.absoluteString,
            "https://www.zotero.org/settings/keys/new"
        )
        XCTAssertNotNil(ExternalURLPolicy.allowedURL("https://zotero.org/users/1"))
        XCTAssertNotNil(ExternalURLPolicy.allowedURL("https://arXiv.org/abs/2106.00000"))
        XCTAssertNotNil(ExternalURLPolicy.allowedURL("https://doi.org/10.0000/example"))
        XCTAssertNil(ExternalURLPolicy.allowedURL("http://www.zotero.org/settings/keys/new"))
        XCTAssertNil(ExternalURLPolicy.allowedURL("https://evil.zotero.org/keys"))
        XCTAssertNil(ExternalURLPolicy.allowedURL("https://www.zotero.org.evil.com/"))
        XCTAssertNil(ExternalURLPolicy.allowedURL("https://user:secret@www.zotero.org/keys"))
        XCTAssertNil(ExternalURLPolicy.allowedURL("https://export.arxiv.org/abs/1"))
        XCTAssertNil(ExternalURLPolicy.allowedURL("javascript:alert(1)"))
    }

    func testURLSessionTransportForwardsTheRequestWithoutCaching() async throws {
        let box = RequestBox()
        SettingsStubURLProtocol.handler = { request in
            box.request = request
            let url = request.url ?? URL(string: "https://127.0.0.1:9/unused")!
            let response = HTTPURLResponse(url: url, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: ["Backoff": "3"])!
            return (response, Data("ok".utf8))
        }
        defer { SettingsStubURLProtocol.handler = nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SettingsStubURLProtocol.self]
        let transport = URLSessionHTTPTransport(configuration: configuration, timeout: 20)
        let response = try await transport.send(HTTPRequest(
            method: "POST",
            url: URL(string: "https://127.0.0.1:9/unused")!,
            headers: [
                "Zotero-API-Key": apiKey,
                "Zotero-API-Version": "3",
            ],
            body: Data("body".utf8)
        ))
        XCTAssertEqual(response.statusCode, 204)
        XCTAssertEqual(response.header("Backoff"), "3")
        XCTAssertEqual(response.body, Data("ok".utf8))
        let request = try XCTUnwrap(box.request)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Zotero-API-Key"), apiKey)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Zotero-API-Version"), "3")
        XCTAssertEqual(request.httpBody ?? bodyData(of: request), Data("body".utf8))
        XCTAssertEqual(transport.session.configuration.timeoutIntervalForRequest, 20)
        XCTAssertNil(transport.session.configuration.urlCache)
        XCTAssertEqual(transport.session.configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)

        let production = URLSessionHTTPTransport()
        XCTAssertEqual(production.session.configuration.timeoutIntervalForRequest, 20)
        XCTAssertEqual(production.session.configuration.timeoutIntervalForResource, URLSessionHTTPTransport.defaultResourceTimeout)
        XCTAssertNil(production.session.configuration.connectionProxyDictionary)
        XCTAssertNil(production.session.configuration.urlCache)
    }

    func testSecurityKeychainRoundTripUsesAnIsolatedService() throws {
        let isolated = "com.nullskymc.quillore.zotero.tests.\(UUID().uuidString)"
        XCTAssertNotEqual(isolated, KeychainPersonalKeyAuthProvider.keychainService)
        let keychain = SecurityKeychain()
        defer {
            try? keychain.deletePassword(service: isolated, account: "userID")
            try? keychain.deletePassword(service: isolated, account: "Zotero-API-Key")
            try? keychain.deletePassword(service: isolated, account: "username")
        }
        do {
            try keychain.setPassword(service: isolated, account: "userID", value: "7")
            try keychain.setPassword(service: isolated, account: "Zotero-API-Key", value: apiKey)
            try keychain.setPassword(service: isolated, account: "username", value: "ada")
        } catch let error as ZoteroAuthError {
            if case .keychainStatus(let status) = error, Self.skippableKeychainStatuses.contains(status) {
                throw XCTSkip("Keychain is unavailable in this process (\(status))")
            }
            throw error
        }
        XCTAssertEqual(try keychain.copyPassword(service: isolated, account: "userID"), "7")
        XCTAssertEqual(try keychain.copyPassword(service: isolated, account: "Zotero-API-Key"), apiKey)
        try keychain.setPassword(service: isolated, account: "userID", value: "8")
        XCTAssertEqual(try keychain.copyPassword(service: isolated, account: "userID"), "8")
        try keychain.deletePassword(service: isolated, account: "userID")
        try keychain.deletePassword(service: isolated, account: "Zotero-API-Key")
        try keychain.deletePassword(service: isolated, account: "username")
        XCTAssertNil(try keychain.copyPassword(service: isolated, account: "userID"))
        XCTAssertNil(try keychain.copyPassword(service: isolated, account: "Zotero-API-Key"))
        XCTAssertNil(try keychain.copyPassword(service: isolated, account: "username"))
    }

    private var service: String { KeychainPersonalKeyAuthProvider.keychainService }

    private func makeCenter(keychain: InMemoryKeychain, transport: any HTTPTransport) -> ZoteroCredentialCenter {
        ZoteroCredentialCenter(keychain: keychain, service: service, transport: transport)
    }

    private func refusal(
        status: Int,
        body: String,
        headers: [String: String] = [:],
        equals expected: ZoteroCredentialError
    ) async throws -> ZoteroCredentialError {
        let keychain = InMemoryKeychain()
        let center = makeCenter(keychain: keychain, transport: ScriptedHTTPTransport([
            .init(status: status, headers: headers, text: body),
        ]))
        do {
            _ = try await center.verifyAndSave(apiKey: apiKey)
            XCTFail("expected \(expected)")
            return expected
        } catch let error as ZoteroCredentialError {
            XCTAssertEqual(error, expected)
            XCTAssertEqual(try center.status(), .disconnected)
            return error
        }
    }

    private func keyBody(
        userID: Any,
        username: String,
        displayName: String? = nil,
        library: Bool = true,
        files: Bool = true,
        notes: Bool = true,
        write: Bool = true
    ) -> String {
        let user = userID is String ? "\"\(userID)\"" : "\(userID)"
        let name = displayName.map { ",\"displayName\":\"\($0)\"" } ?? ""
        return """
        {"key":"echoed-by-zotero","userID":\(user),"username":"\(username)"\(name),"access":{"user":{"library":\(library),"files":\(files),"notes":\(notes),"write":\(write)},"groups":{"all":{"library":true,"write":false}}}}
        """
    }

    private func makeTempDirectory() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("QuilloreAuth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    private func bodyData(of request: URLRequest) -> Data? {
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: 64)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private static let skippableKeychainStatuses: Set<Int> = [-128, -25291, -25293, -25308, -34018]
}

private final class FailingHTTPTransport: HTTPTransport, @unchecked Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        throw URLError(.timedOut)
    }
}

private final class RequestBox: @unchecked Sendable {
    var request: URLRequest?
}

private final class SettingsStubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (response, data) = handler(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
