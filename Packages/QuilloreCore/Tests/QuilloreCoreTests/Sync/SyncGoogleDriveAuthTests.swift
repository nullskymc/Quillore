import Foundation
import XCTest
@testable import QuilloreCore

final class SyncGoogleDriveAuthTests: XCTestCase {
    func testPKCEVerifierCharsetAndOfficialChallenge() throws {
        let alphabet = Set(GoogleDrivePKCE.allowedCharacters)
        for length in [GoogleDrivePKCE.minimumVerifierLength, 64, GoogleDrivePKCE.maximumVerifierLength] {
            let verifier = try GoogleDrivePKCE.makeVerifier(count: length)
            XCTAssertEqual(verifier.count, length)
            XCTAssertTrue(verifier.allSatisfy { alphabet.contains($0) })
        }
        XCTAssertThrowsError(try GoogleDrivePKCE.makeVerifier(count: 42)) { error in
            guard case GoogleDriveAuthError.invalidVerifierLength(42) = error else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual((error as? GoogleDriveAuthError)?.exitCode, 2)
        }
        XCTAssertThrowsError(try GoogleDrivePKCE.makeVerifier(count: 129))

        // Always-zero words must still finish. Base64url(0x00…) is "A" repeated.
        // The old `Int.random(in:using:)` path rejected 0 forever for a 66-symbol alphabet.
        var zeros = RepeatingGenerator(value: 0)
        let generated = try GoogleDrivePKCE.makeVerifier(count: 64, using: &zeros)
        XCTAssertEqual(generated, String(repeating: "A", count: 64))

        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        XCTAssertEqual(
            GoogleDrivePKCE.challengeS256(verifier: verifier),
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        )
        let samples = try (0..<8).map { _ in try GoogleDrivePKCE.makeVerifier() }
        XCTAssertEqual(Set(samples).count, samples.count)
    }

    func testAuthorizationURLCarriesPKCEParameters() throws {
        let request = try GoogleDriveAuthorizationRequest.make(
            clientId: "client-from-caller",
            redirectURI: "http://127.0.0.1:8765/",
            codeVerifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
            state: "state-value",
            authorizationEndpoint: URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        )
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map {
            ($0.name, $0.value ?? "")
        })
        XCTAssertEqual(items["client_id"], "client-from-caller")
        XCTAssertEqual(items["redirect_uri"], "http://127.0.0.1:8765/")
        XCTAssertEqual(items["response_type"], "code")
        XCTAssertEqual(items["scope"], GoogleDriveOAuth.driveFileScope)
        XCTAssertEqual(items["access_type"], "offline")
        XCTAssertEqual(items["prompt"], "consent")
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["code_challenge"], "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        XCTAssertEqual(items["state"], "state-value")
        XCTAssertNil(items["client_secret"])
        XCTAssertFalse(request.url.absoluteString.contains("client-secret"))
        XCTAssertEqual(GoogleDriveBlobStore.keychainService, "com.nullskymc.quillore.gdrive")
        XCTAssertEqual(GoogleDriveKeychainAccount.accessToken, "accessToken")
        XCTAssertEqual(GoogleDriveKeychainAccount.rootFolderId, "rootFolderId")
    }

    func testLoopbackAcceptsMatchingState() async throws {
        let server = GoogleDriveLoopbackServer(expectedState: "state-ok", timeout: 5)
        let endpoint = try await server.start()
        let waiter = Task { try await server.waitForCallback() }
        let favicon = URL(string: endpoint.uri + "favicon.ico")!
        let faviconResponse = try await URLSession.shared.data(from: favicon).1 as? HTTPURLResponse
        XCTAssertEqual(faviconResponse?.statusCode, 404)
        let callback = URL(string: endpoint.uri + "?code=auth-code&state=state-ok")!
        let (data, response) = try await URLSession.shared.data(from: callback)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("可以关闭"))
        let code = try await waiter.value
        XCTAssertEqual(code, "auth-code")
    }

    func testLoopbackRejectsWrongStateAndAccessDenied() async throws {
        let mismatch = GoogleDriveLoopbackServer(expectedState: "expected-state", timeout: 5)
        let mismatchEndpoint = try await mismatch.start()
        let mismatchWaiter = Task { try await mismatch.waitForCallback() }
        let wrong = URL(string: mismatchEndpoint.uri + "?code=abc&state=other-state")!
        let (wrongBody, wrongResponse) = try await URLSession.shared.data(from: wrong)
        XCTAssertEqual((wrongResponse as? HTTPURLResponse)?.statusCode, 400)
        XCTAssertTrue(String(decoding: wrongBody, as: UTF8.self).contains("校验失败"))
        do {
            _ = try await mismatchWaiter.value
            XCTFail("expected state mismatch")
        } catch GoogleDriveAuthError.stateMismatch {
            XCTAssertEqual(GoogleDriveAuthError.stateMismatch.exitCode, 3)
        }

        let denied = GoogleDriveLoopbackServer(expectedState: "expected-state", timeout: 5)
        let deniedEndpoint = try await denied.start()
        let deniedWaiter = Task { try await denied.waitForCallback() }
        let deniedURL = URL(string: deniedEndpoint.uri + "?error=access_denied&state=expected-state")!
        let (deniedBody, deniedResponse) = try await URLSession.shared.data(from: deniedURL)
        XCTAssertEqual((deniedResponse as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: deniedBody, as: UTF8.self).contains("取消"))
        do {
            _ = try await deniedWaiter.value
            XCTFail("expected access denied")
        } catch GoogleDriveAuthError.accessDenied {
            XCTAssertEqual(GoogleDriveAuthError.accessDenied.exitCode, 3)
        }
    }

    func testLoopbackTimesOut() async throws {
        let server = GoogleDriveLoopbackServer(expectedState: "state-ok", timeout: 0.3)
        _ = try await server.start()
        do {
            _ = try await server.waitForCallback()
            XCTFail("expected timeout")
        } catch GoogleDriveAuthError.timedOut {
            XCTAssertEqual(GoogleDriveAuthError.timedOut.exitCode, 5)
        }
    }

    func testBuiltInLoginExchangesCodeAtBroker() async throws {
        unsetenv(GoogleDriveOAuth.tokenEndpointEnvironmentVariable)
        let keychain = InMemoryKeychain()
        let service = testService()
        let clock = FixedSyncClock(instant: Date(timeIntervalSince1970: 1_700_000_000))
        let capture = AuthCapture()
        let transport = ClosureHTTP { request in
            capture.add(request)
            if request.url.host == GoogleDriveOAuth.brokerTokenEndpoint.host {
                return tokenJSON(access: "ya29.builtin", expiresIn: 3600, refresh: "1//builtin")
            }
            if request.method == "GET" {
                return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
            }
            return HTTPResponse(statusCode: 200, body: Data(#"{"id":"root-builtin"}"#.utf8))
        }
        let authenticator = GoogleDriveAuthenticator(
            configuration: GoogleDriveOAuthConfiguration(
                clientId: " ",
                clientSecret: "should-not-send",
                tokenEndpoint: URL(string: "https://oauth.test/token")!,
                apiBaseURL: URL(string: "https://drive.test")!,
                uploadBaseURL: URL(string: "https://drive.test/upload")!,
                loopbackTimeout: 5
            ),
            keychain: keychain,
            transport: transport,
            openURL: { url in
                capture.setAuthURL(url)
                try await completeLoopbackLogin(url)
            },
            clock: clock,
            service: service
        )
        let result = try await authenticator.login()
        XCTAssertEqual(result.rootFolderId, "root-builtin")
        let authURL = try XCTUnwrap(capture.authURL)
        let authItems = queryItems(authURL)
        XCTAssertEqual(authItems["client_id"], GoogleDriveOAuth.builtInClientId)
        let tokenRequest = try XCTUnwrap(capture.requests.first { $0.method == "POST" && $0.url.host == GoogleDriveOAuth.brokerTokenEndpoint.host })
        XCTAssertEqual(tokenRequest.url, GoogleDriveOAuth.brokerTokenEndpoint)
        let fields = formFields(tokenRequest.body ?? Data())
        XCTAssertEqual(fields["grant_type"], "authorization_code")
        XCTAssertEqual(fields["client_id"], GoogleDriveOAuth.builtInClientId)
        XCTAssertNil(fields["client_secret"])
        XCTAssertFalse(String(decoding: tokenRequest.body ?? Data(), as: UTF8.self).contains("client_secret"))
        XCTAssertEqual(fields["code"], "auth-code")
        assertLoopbackRedirect(try XCTUnwrap(fields["redirect_uri"]))
        XCTAssertEqual(fields["redirect_uri"], authItems["redirect_uri"])
        let verifier = try XCTUnwrap(fields["code_verifier"])
        XCTAssertFalse(verifier.isEmpty)
        XCTAssertEqual(GoogleDrivePKCE.challengeS256(verifier: verifier), authItems["code_challenge"])
        XCTAssertEqual(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientId), GoogleDriveOAuth.builtInClientId)
        XCTAssertEqual(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken), "1//builtin")
        XCTAssertNil(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret))
        XCTAssertTrue(capture.requests.allSatisfy { $0.url.host != "oauth2.googleapis.com" })
    }

    func testCustomLoginUsesGoogleAndStoredSecret() async throws {
        let keychain = InMemoryKeychain()
        let service = testService()
        let clock = FixedSyncClock(instant: Date(timeIntervalSince1970: 1_700_000_000))
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.clientId, value: "custom-client.apps.googleusercontent.com")
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret, value: "custom-secret")
        let capture = AuthCapture()
        let transport = ClosureHTTP { request in
            capture.add(request)
            if request.url.host == "oauth2.googleapis.com" {
                return tokenJSON(access: "ya29.custom", expiresIn: 3600, refresh: "1//custom")
            }
            if request.method == "GET" {
                return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
            }
            return HTTPResponse(statusCode: 200, body: Data(#"{"id":"root-custom"}"#.utf8))
        }
        var configuration = GoogleDriveOAuthConfiguration.builtIn
        configuration.apiBaseURL = URL(string: "https://drive.test")!
        configuration.uploadBaseURL = URL(string: "https://drive.test/upload")!
        configuration.loopbackTimeout = 5
        let authenticator = GoogleDriveAuthenticator(
            configuration: configuration,
            keychain: keychain,
            transport: transport,
            openURL: { url in
                try await completeLoopbackLogin(url)
            },
            clock: clock,
            service: service
        )
        _ = try await authenticator.login()
        let tokenRequest = try XCTUnwrap(capture.requests.first { $0.url.host == "oauth2.googleapis.com" })
        XCTAssertEqual(tokenRequest.url, GoogleDriveOAuth.tokenEndpoint)
        let fields = formFields(tokenRequest.body ?? Data())
        XCTAssertEqual(fields["grant_type"], "authorization_code")
        XCTAssertEqual(fields["client_id"], "custom-client.apps.googleusercontent.com")
        XCTAssertEqual(fields["client_secret"], "custom-secret")
        assertLoopbackRedirect(try XCTUnwrap(fields["redirect_uri"]))
        XCTAssertFalse(capture.requests.contains { $0.url.host == GoogleDriveOAuth.brokerTokenEndpoint.host })
        XCTAssertEqual(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret), "custom-secret")
    }

    func testLoginStoresTokensAndCreatesRootFolder() async throws {
        let keychain = InMemoryKeychain()
        let service = testService()
        let clock = FixedSyncClock(instant: Date(timeIntervalSince1970: 1_700_000_000))
        let capture = AuthCapture()
        let transport = ClosureHTTP { request in
            capture.add(request)
            if request.url.host == "oauth.test" {
                let json = #"{"access_token":"ya29.test","expires_in":3600,"refresh_token":"1//refresh","scope":"https://www.googleapis.com/auth/drive.file","token_type":"Bearer"}"#
                return HTTPResponse(statusCode: 200, body: Data(json.utf8))
            }
            if request.method == "GET" {
                return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
            }
            return HTTPResponse(statusCode: 200, body: Data(#"{"id":"root-1","name":"QuilloreLibrary"}"#.utf8))
        }
        let authenticator = GoogleDriveAuthenticator(
            configuration: GoogleDriveOAuthConfiguration(
                clientId: "test-client",
                clientSecret: "test-secret",
                authorizationEndpoint: URL(string: "https://oauth.test/auth")!,
                tokenEndpoint: URL(string: "https://oauth.test/token")!,
                revokeEndpoint: URL(string: "https://oauth.test/revoke")!,
                apiBaseURL: URL(string: "https://drive.test")!,
                uploadBaseURL: URL(string: "https://drive.test/upload")!,
                loopbackTimeout: 5
            ),
            keychain: keychain,
            transport: transport,
            openURL: { url in
                capture.setAuthURL(url)
                let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
                let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
                var callback = try XCTUnwrap(URLComponents(string: items["redirect_uri"] ?? ""))
                callback.queryItems = [
                    URLQueryItem(name: "code", value: "auth-code"),
                    URLQueryItem(name: "state", value: items["state"]),
                ]
                let (data, response) = try await URLSession.shared.data(from: try XCTUnwrap(callback.url))
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
                XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("可以关闭"))
            },
            clock: clock,
            service: service
        )
        let result = try await authenticator.login()
        XCTAssertEqual(result.rootFolderId, "root-1")
        XCTAssertEqual(result.expiresAt, clock.instant.addingTimeInterval(3600))
        XCTAssertEqual(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.accessToken), "ya29.test")
        XCTAssertEqual(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken), "1//refresh")
        XCTAssertEqual(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientId), "test-client")
        XCTAssertEqual(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret), "test-secret")
        XCTAssertEqual(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.rootFolderId), "root-1")
        let status = try await authenticator.status()
        XCTAssertTrue(status.isAuthenticated)
        XCTAssertEqual(status.clientId, "test-client")
        XCTAssertEqual(status.rootFolderId, "root-1")

        let authURL = try XCTUnwrap(capture.authURL)
        let authItems = Dictionary(uniqueKeysWithValues: (URLComponents(url: authURL, resolvingAgainstBaseURL: false)?.queryItems ?? []).map {
            ($0.name, $0.value ?? "")
        })
        XCTAssertEqual(authItems["client_id"], "test-client")
        XCTAssertEqual(authItems["scope"], GoogleDriveOAuth.driveFileScope)
        XCTAssertEqual(authItems["code_challenge_method"], "S256")
        let tokenRequest = try XCTUnwrap(capture.requests.first { $0.url.host == "oauth.test" })
        let fields = formFields(tokenRequest.body ?? Data())
        XCTAssertEqual(fields["grant_type"], "authorization_code")
        XCTAssertEqual(fields["code"], "auth-code")
        XCTAssertEqual(fields["client_id"], "test-client")
        XCTAssertEqual(fields["client_secret"], "test-secret")
        XCTAssertEqual(fields["redirect_uri"], authItems["redirect_uri"])
        let verifier = try XCTUnwrap(fields["code_verifier"])
        XCTAssertEqual(GoogleDrivePKCE.challengeS256(verifier: verifier), authItems["code_challenge"])
        let create = try XCTUnwrap(capture.requests.first { $0.method == "POST" && $0.url.host == "drive.test" })
        let createText = String(decoding: create.body ?? Data(), as: UTF8.self)
        XCTAssertTrue(createText.contains("QuilloreLibrary"))
        XCTAssertTrue(createText.contains("quillore_root"))
        let list = try XCTUnwrap(capture.requests.first { $0.method == "GET" })
        XCTAssertTrue(list.url.absoluteString.contains("quillore_root"))
        XCTAssertTrue(capture.requests.allSatisfy { $0.url.host == "oauth.test" || $0.url.host == "drive.test" })

        let beforeLogout = capture.requests.count
        try await authenticator.logout()
        XCTAssertEqual(capture.requests.count, beforeLogout)
        let signedOut = try await authenticator.status()
        XCTAssertFalse(signedOut.isAuthenticated)
        XCTAssertNil(signedOut.rootFolderId)
        XCTAssertNil(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken))
        XCTAssertNil(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret))
    }

    func testEnsureRootFolderReusesMarkerAndStoredID() async throws {
        let keychain = InMemoryKeychain()
        let service = testService()
        let clock = FixedSyncClock(instant: Date(timeIntervalSince1970: 1_700_000_000))
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.accessToken, value: "ya29.cached")
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken, value: "refresh")
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.clientId, value: "test-client")
        try keychain.setPassword(
            service: service,
            account: GoogleDriveKeychainAccount.accessTokenExpiresAt,
            value: String(clock.instant.addingTimeInterval(3_600).timeIntervalSince1970)
        )
        let capture = AuthCapture()
        let transport = ClosureHTTP { request in
            capture.add(request)
            return HTTPResponse(statusCode: 200, body: Data(#"{"files":[{"id":"folder-9","name":"Renamed"}]}"#.utf8))
        }
        let authenticator = GoogleDriveAuthenticator(
            configuration: testOAuthConfiguration(),
            keychain: keychain,
            transport: transport,
            openURL: { _ in },
            clock: clock,
            service: service
        )
        let found = try await authenticator.ensureRootFolder()
        XCTAssertEqual(found, "folder-9")
        XCTAssertEqual(capture.requests.count, 1)
        XCTAssertTrue(capture.requests[0].url.absoluteString.contains("quillore_root"))
        XCTAssertFalse(capture.requests.contains { $0.method == "POST" })
        let again = try await authenticator.ensureRootFolder()
        XCTAssertEqual(again, "folder-9")
        XCTAssertEqual(capture.requests.count, 1)
    }

    func testLogoutCanRevokeThenDropsLocalTokens() async throws {
        let keychain = InMemoryKeychain()
        let service = testService()
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken, value: "1//refresh")
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.accessToken, value: "ya29.test")
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.rootFolderId, value: "root-1")
        let capture = AuthCapture()
        let transport = ClosureHTTP { request in
            capture.add(request)
            return HTTPResponse(statusCode: 200)
        }
        let authenticator = GoogleDriveAuthenticator(
            configuration: testOAuthConfiguration(),
            keychain: keychain,
            transport: transport,
            openURL: { _ in },
            service: service
        )
        try await authenticator.logout(revokeRemoteToken: true)
        XCTAssertEqual(capture.requests.count, 1)
        XCTAssertEqual(capture.requests[0].url.host, "oauth.test")
        XCTAssertTrue(formFields(capture.requests[0].body ?? Data())["token"] == "1//refresh")
        XCTAssertNil(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken))
        XCTAssertNil(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.rootFolderId))
    }

    func testTokenRefreshLeewaySingleFlightAndInvalidGrant() async throws {
        let clock = FixedSyncClock(instant: Date(timeIntervalSince1970: 1_800_000_000))
        let fresh = try await makeTokenClient(clock: clock, expiresIn: 120, transport: ClosureHTTP { _ in
            XCTFail("token should still be fresh")
            throw URLError(.badServerResponse)
        })
        let cached = try await fresh.client.accessToken()
        XCTAssertEqual(cached, "ya29.cached")

        let boundary = try await makeTokenClient(clock: clock, expiresIn: 61, transport: ClosureHTTP { _ in
            XCTFail("61 seconds should not refresh")
            throw URLError(.badServerResponse)
        })
        let boundaryToken = try await boundary.client.accessToken()
        XCTAssertEqual(boundaryToken, "ya29.cached")

        let earlyCapture = AuthCapture()
        let early = try await makeTokenClient(clock: clock, expiresIn: 60, transport: ClosureHTTP { request in
            earlyCapture.add(request)
            return tokenJSON(access: "ya29.new", expiresIn: 3600)
        })
        let earlyToken = try await early.client.accessToken()
        XCTAssertEqual(earlyToken, "ya29.new")
        let refreshFields = formFields(earlyCapture.requests[0].body ?? Data())
        XCTAssertEqual(refreshFields["grant_type"], "refresh_token")
        XCTAssertEqual(refreshFields["client_id"], "test-client")
        XCTAssertEqual(refreshFields["client_secret"], "test-secret")
        XCTAssertEqual(refreshFields["refresh_token"], "1//refresh")
        XCTAssertEqual(try early.keychain.copyPassword(service: early.service, account: GoogleDriveKeychainAccount.accessToken), "ya29.new")

        let forcedCapture = AuthCapture()
        let forced = try await makeTokenClient(clock: clock, expiresIn: 3_600, transport: ClosureHTTP { request in
            forcedCapture.add(request)
            return tokenJSON(access: "ya29.forced", expiresIn: 3600)
        })
        let forcedToken = try await forced.client.forceRefresh()
        XCTAssertEqual(forcedToken, "ya29.forced")
        XCTAssertEqual(forcedCapture.requests.count, 1)

        let concurrentCapture = AuthCapture()
        let concurrent = try await makeTokenClient(clock: clock, expiresIn: -10, transport: ClosureHTTP { request in
            concurrentCapture.add(request)
            try await Task.sleep(nanoseconds: 150_000_000)
            return tokenJSON(access: "ya29.shared", expiresIn: 3600)
        })
        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<12 {
                group.addTask { try await concurrent.client.accessToken() }
            }
            var values: [String] = []
            for try await value in group {
                values.append(value)
            }
            return values
        }
        XCTAssertEqual(Set(tokens), ["ya29.shared"])
        XCTAssertEqual(concurrentCapture.requests.count, 1)

        let revokedCapture = AuthCapture()
        let revoked = try await makeTokenClient(clock: clock, expiresIn: -10, transport: ClosureHTTP { request in
            revokedCapture.add(request)
            return HTTPResponse(statusCode: 400, body: Data(#"{"error":"invalid_grant","error_description":"revoked"}"#.utf8))
        })
        do {
            _ = try await revoked.client.accessToken()
            XCTFail("expected reauthentication")
        } catch let error as GoogleDriveAuthError {
            guard case .reauthenticationRequired = error else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(error.exitCode, 3)
        }
        XCTAssertNil(try revoked.keychain.copyPassword(service: revoked.service, account: GoogleDriveKeychainAccount.accessToken))
        XCTAssertNil(try revoked.keychain.copyPassword(service: revoked.service, account: GoogleDriveKeychainAccount.refreshToken))
        XCTAssertNil(try revoked.keychain.copyPassword(service: revoked.service, account: GoogleDriveKeychainAccount.accessTokenExpiresAt))
        XCTAssertEqual(try revoked.keychain.copyPassword(service: revoked.service, account: GoogleDriveKeychainAccount.clientId), "test-client")
        XCTAssertEqual(try revoked.keychain.copyPassword(service: revoked.service, account: GoogleDriveKeychainAccount.rootFolderId), "root-kept")
        XCTAssertEqual(revokedCapture.requests.count, 1)
    }

    func testBuiltInRefreshUsesBrokerWithoutSecret() async throws {
        unsetenv(GoogleDriveOAuth.tokenEndpointEnvironmentVariable)
        let capture = AuthCapture()
        let clock = FixedSyncClock(instant: Date(timeIntervalSince1970: 1_800_000_000))
        let box = try await makeTokenClient(
            clock: clock,
            expiresIn: -10,
            transport: ClosureHTTP { request in
                capture.add(request)
                return tokenJSON(access: "ya29.refreshed", expiresIn: 3600)
            },
            clientId: GoogleDriveOAuth.builtInClientId,
            clientSecret: "stored-but-not-sent",
            configuredClientId: "caller-custom.apps.googleusercontent.com",
            configuredClientSecret: "caller-secret",
            configuredEndpoint: GoogleDriveOAuth.tokenEndpoint
        )
        let token = try await box.client.accessToken()
        XCTAssertEqual(token, "ya29.refreshed")
        let request = try XCTUnwrap(capture.requests.first)
        XCTAssertEqual(request.url, GoogleDriveOAuth.brokerTokenEndpoint)
        let fields = formFields(request.body ?? Data())
        XCTAssertEqual(fields["grant_type"], "refresh_token")
        XCTAssertEqual(fields["client_id"], GoogleDriveOAuth.builtInClientId)
        XCTAssertEqual(fields["refresh_token"], "1//refresh")
        XCTAssertNil(fields["client_secret"])
        XCTAssertFalse(String(decoding: request.body ?? Data(), as: UTF8.self).contains("client_secret"))
        XCTAssertFalse(String(decoding: request.body ?? Data(), as: UTF8.self).contains("stored-but-not-sent"))
    }

    func testStoredClientIdSelectsRefreshRoute() async throws {
        unsetenv(GoogleDriveOAuth.tokenEndpointEnvironmentVariable)
        let clock = FixedSyncClock(instant: Date(timeIntervalSince1970: 1_800_000_000))
        let customCapture = AuthCapture()
        let custom = try await makeTokenClient(
            clock: clock,
            expiresIn: -10,
            transport: ClosureHTTP { request in
                customCapture.add(request)
                return tokenJSON(access: "ya29.custom-refresh", expiresIn: 3600)
            },
            clientId: "custom-client.apps.googleusercontent.com",
            clientSecret: "custom-secret",
            configuredClientId: GoogleDriveOAuth.builtInClientId,
            configuredEndpoint: GoogleDriveOAuth.brokerTokenEndpoint
        )
        _ = try await custom.client.accessToken()
        let customRequest = try XCTUnwrap(customCapture.requests.first)
        XCTAssertEqual(customRequest.url, GoogleDriveOAuth.tokenEndpoint)
        let customFields = formFields(customRequest.body ?? Data())
        XCTAssertEqual(customFields["client_id"], "custom-client.apps.googleusercontent.com")
        XCTAssertEqual(customFields["client_secret"], "custom-secret")
        XCTAssertEqual(customFields["grant_type"], "refresh_token")

        let emptyCapture = AuthCapture()
        let empty = try await makeTokenClient(
            clock: clock,
            expiresIn: -10,
            transport: ClosureHTTP { request in
                emptyCapture.add(request)
                return tokenJSON(access: "ya29.empty-id", expiresIn: 3600)
            },
            clientId: nil,
            clientSecret: "orphan-secret",
            configuredClientId: "configured-custom.apps.googleusercontent.com",
            configuredClientSecret: "configured-secret",
            configuredEndpoint: GoogleDriveOAuth.tokenEndpoint
        )
        _ = try await empty.client.accessToken()
        let emptyRequest = try XCTUnwrap(emptyCapture.requests.first)
        XCTAssertEqual(emptyRequest.url, GoogleDriveOAuth.brokerTokenEndpoint)
        let emptyFields = formFields(emptyRequest.body ?? Data())
        XCTAssertEqual(emptyFields["client_id"], GoogleDriveOAuth.builtInClientId)
        XCTAssertNil(emptyFields["client_secret"])
    }

    func testBrokerOutageKeepsRefreshToken() async throws {
        let clock = FixedSyncClock(instant: Date(timeIntervalSince1970: 1_800_000_000))
        for status in [502, 429] {
            let box = try await makeTokenClient(
                clock: clock,
                expiresIn: -10,
                transport: ClosureHTTP { _ in
                    HTTPResponse(statusCode: status, body: Data("upstream unavailable".utf8))
                },
                clientId: GoogleDriveOAuth.builtInClientId,
                clientSecret: nil
            )
            do {
                _ = try await box.client.accessToken()
                XCTFail("expected broker outage for HTTP \(status)")
            } catch GoogleDriveAuthError.brokerUnavailable {
                XCTAssertEqual(GoogleDriveAuthError.brokerUnavailable.message, "令牌中转服务暂时不可用，稍后重试")
                XCTAssertEqual(GoogleDriveAuthError.brokerUnavailable.exitCode, 5)
            }
            XCTAssertEqual(try box.keychain.copyPassword(service: box.service, account: GoogleDriveKeychainAccount.refreshToken), "1//refresh")
            XCTAssertEqual(try box.keychain.copyPassword(service: box.service, account: GoogleDriveKeychainAccount.accessToken), "ya29.cached")
        }

        let offline = try await makeTokenClient(
            clock: clock,
            expiresIn: -10,
            transport: ClosureHTTP { _ in
                throw URLError(.cannotConnectToHost)
            },
            clientId: GoogleDriveOAuth.builtInClientId,
            clientSecret: nil
        )
        do {
            _ = try await offline.client.accessToken()
            XCTFail("expected broker network error")
        } catch GoogleDriveAuthError.brokerUnavailable {
            XCTAssertEqual(GoogleDriveAuthError.brokerUnavailable.message, "令牌中转服务暂时不可用，稍后重试")
        }
        XCTAssertEqual(try offline.keychain.copyPassword(service: offline.service, account: GoogleDriveKeychainAccount.refreshToken), "1//refresh")
        XCTAssertEqual(try offline.keychain.copyPassword(service: offline.service, account: GoogleDriveKeychainAccount.accessToken), "ya29.cached")
    }

    func testBrokerInvalidGrantRequiresReauthentication() async throws {
        let clock = FixedSyncClock(instant: Date(timeIntervalSince1970: 1_800_000_000))
        let box = try await makeTokenClient(
            clock: clock,
            expiresIn: -10,
            transport: ClosureHTTP { _ in
                HTTPResponse(statusCode: 400, body: Data(#"{"error":"invalid_grant","error_description":"revoked"}"#.utf8))
            },
            clientId: GoogleDriveOAuth.builtInClientId,
            clientSecret: nil
        )
        do {
            _ = try await box.client.accessToken()
            XCTFail("expected reauthentication")
        } catch let error as GoogleDriveAuthError {
            guard case .reauthenticationRequired = error else {
                return XCTFail("\(error)")
            }
        }
        XCTAssertNil(try box.keychain.copyPassword(service: box.service, account: GoogleDriveKeychainAccount.refreshToken))
        XCTAssertNil(try box.keychain.copyPassword(service: box.service, account: GoogleDriveKeychainAccount.accessToken))
        XCTAssertEqual(try box.keychain.copyPassword(service: box.service, account: GoogleDriveKeychainAccount.clientId), GoogleDriveOAuth.builtInClientId)
    }

    func testTokenEndpointEnvironmentOverride() async throws {
        let name = GoogleDriveOAuth.tokenEndpointEnvironmentVariable
        unsetenv(name)
        defer { unsetenv(name) }
        XCTAssertEqual(GoogleDriveOAuth.tokenEndpointForBuiltInMode(), GoogleDriveOAuth.brokerTokenEndpoint)
        XCTAssertEqual(GoogleDriveOAuthConfiguration.builtIn.tokenEndpoint, GoogleDriveOAuth.brokerTokenEndpoint)
        setenv(name, "https://relay.example.test/oauth/google/token", 1)
        let override = try XCTUnwrap(URL(string: "https://relay.example.test/oauth/google/token"))
        XCTAssertEqual(GoogleDriveOAuth.tokenEndpointForBuiltInMode(), override)
        XCTAssertEqual(GoogleDriveOAuthConfiguration.builtIn.clientId, GoogleDriveOAuth.builtInClientId)
        XCTAssertNil(GoogleDriveOAuthConfiguration.builtIn.clientSecret)
        XCTAssertEqual(GoogleDriveOAuthConfiguration.builtIn.tokenEndpoint, override)
        XCTAssertEqual(GoogleDriveOAuthConfiguration.builtIn.revokeEndpoint, GoogleDriveOAuth.revokeEndpoint)

        let capture = AuthCapture()
        let clock = FixedSyncClock(instant: Date(timeIntervalSince1970: 1_800_000_000))
        let box = try await makeTokenClient(
            clock: clock,
            expiresIn: -10,
            transport: ClosureHTTP { request in
                capture.add(request)
                return tokenJSON(access: "ya29.override", expiresIn: 3600)
            },
            clientId: GoogleDriveOAuth.builtInClientId,
            clientSecret: nil
        )
        _ = try await box.client.accessToken()
        let request = try XCTUnwrap(capture.requests.first)
        XCTAssertEqual(request.url, override)
        XCTAssertEqual(formFields(request.body ?? Data())["client_id"], GoogleDriveOAuth.builtInClientId)
        XCTAssertNil(formFields(request.body ?? Data())["client_secret"])

        let custom = GoogleDriveOAuth.resolve(
            storedClientId: "custom-client.apps.googleusercontent.com",
            storedClientSecret: "secret",
            explicit: .builtIn
        )
        XCTAssertEqual(custom.mode, .custom)
        XCTAssertEqual(custom.tokenEndpoint, GoogleDriveOAuth.tokenEndpoint)
        XCTAssertFalse(custom.relaysThroughBroker)
    }

    func testClearingCustomClientReturnsToBuiltInMode() async throws {
        let keychain = InMemoryKeychain()
        let service = testService()
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.clientId, value: "client-a.apps.googleusercontent.com")
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret, value: "secret-a")
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken, value: "1//old")
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.accessToken, value: "ya29.old")
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.rootFolderId, value: "root-old")
        let switched = try GoogleDriveOAuth.saveCustomClient(
            clientId: "client-b.apps.googleusercontent.com",
            clientSecret: "secret-b",
            keychain: keychain,
            service: service
        )
        XCTAssertEqual(switched.mode, .custom)
        XCTAssertTrue(switched.reloginRequired)
        XCTAssertNil(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken))
        XCTAssertNil(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.accessToken))
        XCTAssertNil(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.rootFolderId))
        XCTAssertEqual(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientId), "client-b.apps.googleusercontent.com")
        XCTAssertEqual(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret), "secret-b")

        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken, value: "1//custom")
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.accessToken, value: "ya29.custom")
        let cleared = try GoogleDriveOAuth.clearCustomClient(keychain: keychain, service: service)
        XCTAssertEqual(cleared.mode, .builtIn)
        XCTAssertTrue(cleared.reloginRequired)
        XCTAssertNil(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientId))
        XCTAssertNil(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret))
        XCTAssertNil(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken))
        let resolved = GoogleDriveOAuth.resolve(storedClientId: nil, storedClientSecret: nil, explicit: .builtIn)
        XCTAssertEqual(resolved.mode, .builtIn)
        XCTAssertEqual(resolved.clientId, GoogleDriveOAuth.builtInClientId)
        XCTAssertNil(resolved.clientSecret)
        XCTAssertTrue(resolved.relaysThroughBroker)

        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.clientId, value: GoogleDriveOAuth.builtInClientId)
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken, value: "1//keep")
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.accessToken, value: "ya29.keep")
        let kept = try GoogleDriveOAuth.clearCustomClient(keychain: keychain, service: service)
        XCTAssertEqual(kept.mode, .builtIn)
        XCTAssertFalse(kept.reloginRequired)
        XCTAssertEqual(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken), "1//keep")
        XCTAssertNil(try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientId))

        unsetenv(GoogleDriveOAuth.tokenEndpointEnvironmentVariable)
        let capture = AuthCapture()
        let clock = FixedSyncClock(instant: Date(timeIntervalSince1970: 1_800_000_000))
        try keychain.setPassword(
            service: service,
            account: GoogleDriveKeychainAccount.accessTokenExpiresAt,
            value: String(clock.instant.addingTimeInterval(-10).timeIntervalSince1970)
        )
        let client = GoogleDriveTokenClient(
            keychain: keychain,
            transport: ClosureHTTP { request in
                capture.add(request)
                return tokenJSON(access: "ya29.after-clear", expiresIn: 3600)
            },
            clientId: "custom-client.apps.googleusercontent.com",
            clientSecret: "should-not-send",
            tokenEndpoint: GoogleDriveOAuth.tokenEndpoint,
            clock: clock,
            service: service
        )
        _ = try await client.accessToken()
        let request = try XCTUnwrap(capture.requests.first)
        XCTAssertEqual(request.url, GoogleDriveOAuth.brokerTokenEndpoint)
        XCTAssertEqual(formFields(request.body ?? Data())["client_id"], GoogleDriveOAuth.builtInClientId)
        XCTAssertNil(formFields(request.body ?? Data())["client_secret"])
    }

    private func testService() -> String {
        "com.nullskymc.quillore.gdrive.tests.\(UUID().uuidString)"
    }

    private func testOAuthConfiguration() -> GoogleDriveOAuthConfiguration {
        GoogleDriveOAuthConfiguration(
            clientId: "test-client",
            clientSecret: "test-secret",
            tokenEndpoint: URL(string: "https://oauth.test/token")!,
            revokeEndpoint: URL(string: "https://oauth.test/revoke")!,
            apiBaseURL: URL(string: "https://drive.test")!
        )
    }

    private func makeTokenClient(
        clock: FixedSyncClock,
        expiresIn: TimeInterval,
        transport: any HTTPTransport,
        clientId: String? = "test-client",
        clientSecret: String? = "test-secret",
        configuredClientId: String? = nil,
        configuredClientSecret: String? = nil,
        configuredEndpoint: URL = URL(string: "https://oauth.test/token")!
    ) async throws -> (client: GoogleDriveTokenClient, keychain: InMemoryKeychain, service: String) {
        let keychain = InMemoryKeychain()
        let service = testService()
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.accessToken, value: "ya29.cached")
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken, value: "1//refresh")
        if let clientId, !clientId.isEmpty {
            try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.clientId, value: clientId)
        }
        if let clientSecret, !clientSecret.isEmpty {
            try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret, value: clientSecret)
        }
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.rootFolderId, value: "root-kept")
        try keychain.setPassword(
            service: service,
            account: GoogleDriveKeychainAccount.accessTokenExpiresAt,
            value: String(clock.instant.addingTimeInterval(expiresIn).timeIntervalSince1970)
        )
        let client = GoogleDriveTokenClient(
            keychain: keychain,
            transport: transport,
            clientId: configuredClientId,
            clientSecret: configuredClientSecret,
            tokenEndpoint: configuredEndpoint,
            clock: clock,
            service: service
        )
        return (client, keychain, service)
    }
}

private struct RepeatingGenerator: RandomNumberGenerator {
    var value: UInt64
    mutating func next() -> UInt64 { value }
}

private func tokenJSON(access: String, expiresIn: Int, refresh: String? = nil) -> HTTPResponse {
    let refreshField = refresh.map { #","refresh_token":"\#($0)""# } ?? ""
    let json = #"{"access_token":"\#(access)","expires_in":\#(expiresIn)\#(refreshField),"token_type":"Bearer"}"#
    return HTTPResponse(statusCode: 200, body: Data(json.utf8))
}

private func queryItems(_ url: URL) -> [String: String] {
    Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map {
        ($0.name, $0.value ?? "")
    })
}

private func assertLoopbackRedirect(_ redirect: String, file: StaticString = #filePath, line: UInt = #line) {
    let components = URLComponents(string: redirect)
    XCTAssertEqual(components?.scheme, "http", file: file, line: line)
    XCTAssertTrue(["127.0.0.1", "localhost", "::1"].contains(components?.host ?? ""), "redirect_uri \(redirect)", file: file, line: line)
    XCTAssertNotNil(components?.port, file: file, line: line)
}

private func completeLoopbackLogin(_ url: URL) async throws {
    let items = queryItems(url)
    var callback = try XCTUnwrap(URLComponents(string: items["redirect_uri"] ?? ""))
    callback.queryItems = [
        URLQueryItem(name: "code", value: "auth-code"),
        URLQueryItem(name: "state", value: items["state"]),
    ]
    let (data, response) = try await URLSession.shared.data(from: try XCTUnwrap(callback.url))
    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("可以关闭"))
}

private func formFields(_ body: Data) -> [String: String] {
    var fields: [String: String] = [:]
    for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
        let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { continue }
        let name = parts[0].removingPercentEncoding ?? parts[0]
        let value = parts[1].removingPercentEncoding ?? parts[1]
        fields[name] = value
    }
    return fields
}

private final class AuthCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storedURL: URL?
    private var storedRequests: [HTTPRequest] = []

    var authURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return storedURL
    }

    var requests: [HTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return storedRequests
    }

    func setAuthURL(_ url: URL) {
        lock.lock()
        storedURL = url
        lock.unlock()
    }

    func add(_ request: HTTPRequest) {
        lock.lock()
        storedRequests.append(request)
        lock.unlock()
    }
}

private final class ClosureHTTP: HTTPTransport, @unchecked Sendable {
    private let handler: @Sendable (HTTPRequest) async throws -> HTTPResponse

    init(_ handler: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse) {
        self.handler = handler
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await handler(request)
    }
}
