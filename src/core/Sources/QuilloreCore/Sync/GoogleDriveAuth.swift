import CryptoKit
import Foundation

public enum GoogleDriveOAuth {
    /// Files this app creates or that the user opens with it. The Drive site can still
    /// browse `QuilloreLibrary/`; files dropped in by another client stay invisible here.
    public static let driveFileScope = "https://www.googleapis.com/auth/drive.file"
    public static let authorizationEndpoint = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    public static let tokenEndpoint = URL(string: "https://oauth2.googleapis.com/token")!
    public static let revokeEndpoint = URL(string: "https://oauth2.googleapis.com/revoke")!
    /// Desktop OAuth client shipped with Quillore. Not a secret. Token exchange goes through the broker.
    public static let builtInClientId = QuilloreServiceDefaults.googleDriveBuiltInClientId
    public static let brokerTokenEndpoint = QuilloreServiceDefaults.googleDriveBrokerTokenEndpoint
    public static let relayHost = QuilloreServiceDefaults.googleDriveRelayHost
    /// Overrides only the built-in broker URL. Custom clients still talk to Google directly.
    public static let tokenEndpointEnvironmentVariable = "QUILLORE_GDRIVE_TOKEN_ENDPOINT"
    public static let defaultLoopbackTimeout: TimeInterval = 300
    public static let refreshLeeway: TimeInterval = 60
    public static let rootFolderName = QuilloreServiceDefaults.googleDriveRootFolderName
    public static let rootPropertyKey = "quillore_root"
    public static let rootPropertyValue = "1"

    /// Built-in broker address, unless `QUILLORE_GDRIVE_TOKEN_ENDPOINT` names an http(s) URL.
    public static func tokenEndpointForBuiltInMode() -> URL {
        guard let pointer = getenv(tokenEndpointEnvironmentVariable) else {
            return brokerTokenEndpoint
        }
        let raw = String(cString: pointer).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host?.isEmpty == false else {
            return brokerTokenEndpoint
        }
        return url
    }

    public static func nonEmpty(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A saved client id that is not the built-in desktop client.
    public static func isCustomClientId(_ clientId: String?) -> Bool {
        guard let clientId = nonEmpty(clientId) else { return false }
        return clientId != builtInClientId
    }

    public static func mode(storedClientId: String?) -> GoogleDriveClientMode {
        isCustomClientId(storedClientId) ? .custom : .builtIn
    }

    /// Login and refresh share this choice. A non-empty saved client id other than the built-in id
    /// is custom mode (Google's token endpoint plus the saved secret). Everything else is built-in
    /// mode (built-in client id, broker, no client secret). An explicit configuration is used only
    /// when the credential store has no custom client, so tests and direct callers can name their own.
    public static func resolve(
        storedClientId: String?,
        storedClientSecret: String?,
        explicit: GoogleDriveOAuthConfiguration
    ) -> GoogleDriveResolvedOAuth {
        if let stored = nonEmpty(storedClientId), isCustomClientId(stored) {
            return GoogleDriveResolvedOAuth(
                mode: .custom,
                clientId: stored,
                clientSecret: nonEmpty(storedClientSecret),
                tokenEndpoint: tokenEndpoint,
                relaysThroughBroker: false
            )
        }
        if let configured = nonEmpty(explicit.clientId), isCustomClientId(configured) {
            return GoogleDriveResolvedOAuth(
                mode: .custom,
                clientId: configured,
                clientSecret: nonEmpty(explicit.clientSecret),
                tokenEndpoint: explicit.tokenEndpoint,
                relaysThroughBroker: false
            )
        }
        return GoogleDriveResolvedOAuth(
            mode: .builtIn,
            clientId: builtInClientId,
            clientSecret: nil,
            tokenEndpoint: tokenEndpointForBuiltInMode(),
            relaysThroughBroker: true
        )
    }

    public static func resolve(
        keychain: any KeychainStore,
        service: String = GoogleDriveBlobStore.keychainService,
        explicit: GoogleDriveOAuthConfiguration = .builtIn
    ) throws -> GoogleDriveResolvedOAuth {
        let storedId = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientId)
        let storedSecret = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret)
        return resolve(storedClientId: storedId, storedClientSecret: storedSecret, explicit: explicit)
    }

    /// Stores a custom OAuth client. Switching away from the client that issued the current
    /// session drops access and refresh tokens so the next login matches the new client.
    public static func saveCustomClient(
        clientId: String,
        clientSecret: String?,
        keychain: any KeychainStore,
        service: String = GoogleDriveBlobStore.keychainService
    ) throws -> GoogleDriveClientUpdate {
        let clientID = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty else { throw GoogleDriveAuthError.missingClientID }
        if !isCustomClientId(clientID) {
            return try clearCustomClient(keychain: keychain, service: service)
        }
        let previous = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientId)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let existingSecret = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret) ?? ""
        let secret = clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if secret.isEmpty && (existingSecret.isEmpty || previous != clientID) {
            throw GoogleDriveAuthError.missingClientID
        }
        let session = try hasSession(keychain: keychain, service: service)
        let relogin = previous != clientID && session
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.clientId, value: clientID)
        if !secret.isEmpty {
            try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret, value: secret)
        }
        if relogin {
            try clearSession(keychain: keychain, service: service)
        }
        return GoogleDriveClientUpdate(mode: .custom, reloginRequired: relogin)
    }

    /// Drops a custom client id and secret. Tokens stay when the current session was issued
    /// by the built-in client; a custom session is removed and needs a new login.
    public static func clearCustomClient(
        keychain: any KeychainStore,
        service: String = GoogleDriveBlobStore.keychainService
    ) throws -> GoogleDriveClientUpdate {
        let previous = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientId)
        let session = try hasSession(keychain: keychain, service: service)
        let relogin = isCustomClientId(previous) && session
        try keychain.deletePassword(service: service, account: GoogleDriveKeychainAccount.clientId)
        try keychain.deletePassword(service: service, account: GoogleDriveKeychainAccount.clientSecret)
        if relogin {
            try clearSession(keychain: keychain, service: service)
        }
        return GoogleDriveClientUpdate(mode: .builtIn, reloginRequired: relogin)
    }

    private static func hasSession(keychain: any KeychainStore, service: String) throws -> Bool {
        let refresh = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken) ?? ""
        let access = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.accessToken) ?? ""
        return !refresh.isEmpty || !access.isEmpty
    }

    private static func clearSession(keychain: any KeychainStore, service: String) throws {
        try keychain.deletePassword(service: service, account: GoogleDriveKeychainAccount.accessToken)
        try keychain.deletePassword(service: service, account: GoogleDriveKeychainAccount.refreshToken)
        try keychain.deletePassword(service: service, account: GoogleDriveKeychainAccount.accessTokenExpiresAt)
        try keychain.deletePassword(service: service, account: GoogleDriveKeychainAccount.rootFolderId)
        try keychain.deletePassword(service: service, account: GoogleDriveKeychainAccount.accountEmail)
        try keychain.deletePassword(service: service, account: GoogleDriveKeychainAccount.accountName)
    }
}

public enum GoogleDriveClientMode: String, Sendable, Equatable, Codable {
    case builtIn
    case custom
}

public struct GoogleDriveResolvedOAuth: Sendable, Equatable {
    public var mode: GoogleDriveClientMode
    public var clientId: String
    public var clientSecret: String?
    public var tokenEndpoint: URL
    public var relaysThroughBroker: Bool

    public init(mode: GoogleDriveClientMode, clientId: String, clientSecret: String?, tokenEndpoint: URL, relaysThroughBroker: Bool) {
        self.mode = mode
        self.clientId = clientId
        self.clientSecret = clientSecret
        self.tokenEndpoint = tokenEndpoint
        self.relaysThroughBroker = relaysThroughBroker
    }

    public func oauthConfiguration(template: GoogleDriveOAuthConfiguration = GoogleDriveOAuthConfiguration(clientId: "")) -> GoogleDriveOAuthConfiguration {
        GoogleDriveOAuthConfiguration(
            clientId: clientId,
            clientSecret: clientSecret,
            scope: template.scope,
            authorizationEndpoint: template.authorizationEndpoint,
            tokenEndpoint: tokenEndpoint,
            revokeEndpoint: template.revokeEndpoint,
            apiBaseURL: template.apiBaseURL,
            uploadBaseURL: template.uploadBaseURL,
            loopbackTimeout: template.loopbackTimeout
        )
    }
}

public struct GoogleDriveClientUpdate: Sendable, Equatable {
    public var mode: GoogleDriveClientMode
    public var reloginRequired: Bool

    public init(mode: GoogleDriveClientMode, reloginRequired: Bool) {
        self.mode = mode
        self.reloginRequired = reloginRequired
    }
}

/// Accounts in `GoogleDriveBlobStore.keychainService` (`com.nullskymc.quillore.gdrive`).
public enum GoogleDriveKeychainAccount {
    public static let accessToken = "accessToken"
    public static let rootFolderId = "rootFolderId"
    public static let refreshToken = "refreshToken"
    public static let accessTokenExpiresAt = "accessTokenExpiresAt"
    public static let clientId = "clientId"
    public static let clientSecret = "clientSecret"
    public static let accountEmail = "accountEmail"
    public static let accountName = "accountName"
}

public struct GoogleDriveOAuthConfiguration: Sendable, Equatable {
    public var clientId: String
    public var clientSecret: String?
    public var scope: String
    public var authorizationEndpoint: URL
    public var tokenEndpoint: URL
    public var revokeEndpoint: URL
    public var apiBaseURL: URL
    public var uploadBaseURL: URL
    public var loopbackTimeout: TimeInterval

    public init(
        clientId: String,
        clientSecret: String? = nil,
        scope: String = GoogleDriveOAuth.driveFileScope,
        authorizationEndpoint: URL = GoogleDriveOAuth.authorizationEndpoint,
        tokenEndpoint: URL = GoogleDriveOAuth.tokenEndpoint,
        revokeEndpoint: URL = GoogleDriveOAuth.revokeEndpoint,
        apiBaseURL: URL = URL(string: "https://www.googleapis.com")!,
        uploadBaseURL: URL = URL(string: "https://www.googleapis.com/upload")!,
        loopbackTimeout: TimeInterval = GoogleDriveOAuth.defaultLoopbackTimeout
    ) {
        self.clientId = clientId
        self.clientSecret = clientSecret
        self.scope = scope
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.revokeEndpoint = revokeEndpoint
        self.apiBaseURL = apiBaseURL
        self.uploadBaseURL = uploadBaseURL
        self.loopbackTimeout = loopbackTimeout
    }

    /// Built-in desktop client. `clientSecret` stays nil; the broker adds it. Revoke still uses Google.
    public static var builtIn: GoogleDriveOAuthConfiguration {
        GoogleDriveOAuthConfiguration(
            clientId: GoogleDriveOAuth.builtInClientId,
            clientSecret: nil,
            tokenEndpoint: GoogleDriveOAuth.tokenEndpointForBuiltInMode()
        )
    }
}

public enum GoogleDrivePKCE {
    public static let minimumVerifierLength = 43
    public static let maximumVerifierLength = 128
    public static let allowedCharacters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    public static func makeVerifier(count: Int = 64) throws -> String {
        var generator = SystemRandomNumberGenerator()
        return try makeVerifier(count: count, using: &generator)
    }

    public static func makeVerifier(count: Int = 64, using generator: inout some RandomNumberGenerator) throws -> String {
        guard (minimumVerifierLength...maximumVerifierLength).contains(count) else {
            throw GoogleDriveAuthError.invalidVerifierLength(count)
        }
        // RFC 7636: 32+ octets of entropy, then base64url. A fixed number of
        // generator words is consumed. `Int.random(in:using:)` rejection-samples
        // and never returns if every word falls in the rejected residue
        // (a generator that always yields 0 does that for a 66-character alphabet).
        let byteCount = (count * 6 + 7) / 8
        var bytes = [UInt8]()
        bytes.reserveCapacity(byteCount)
        while bytes.count < byteCount {
            var word = generator.next()
            for _ in 0..<8 {
                if bytes.count == byteCount { break }
                bytes.append(UInt8(truncatingIfNeeded: word))
                word >>= 8
            }
        }
        let encoded = GoogleDriveBase64URL.encode(Data(bytes))
        return String(encoded.prefix(count))
    }

    /// BASE64URL(SHA256(ASCII(verifier))), without padding. RFC 7636 S256.
    public static func challengeS256(verifier: String) -> String {
        GoogleDriveBase64URL.encode(Data(SHA256.hash(data: Data(verifier.utf8))))
    }
}

public struct GoogleDriveAuthorizationRequest: Sendable, Equatable {
    public var url: URL
    public var redirectURI: String
    public var codeVerifier: String
    public var codeChallenge: String
    public var state: String

    public static func make(
        clientId: String,
        redirectURI: String,
        scope: String = GoogleDriveOAuth.driveFileScope,
        codeVerifier: String,
        state: String,
        authorizationEndpoint: URL = GoogleDriveOAuth.authorizationEndpoint
    ) throws -> GoogleDriveAuthorizationRequest {
        let challenge = GoogleDrivePKCE.challengeS256(verifier: codeVerifier)
        guard var components = URLComponents(url: authorizationEndpoint, resolvingAgainstBaseURL: false) else {
            throw GoogleDriveAuthError.loopbackFailed("Could not build the authorization URL")
        }
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        guard let url = components.url else {
            throw GoogleDriveAuthError.loopbackFailed("Could not build the authorization URL")
        }
        return GoogleDriveAuthorizationRequest(
            url: url,
            redirectURI: redirectURI,
            codeVerifier: codeVerifier,
            codeChallenge: challenge,
            state: state
        )
    }
}

public typealias GoogleDriveBrowserOpener = @Sendable (URL) async throws -> Void

public struct GoogleDriveAuthStatus: Sendable, Equatable {
    public var hasRefreshToken: Bool
    public var hasAccessToken: Bool
    public var accessTokenExpiresAt: Date?
    public var rootFolderId: String?
    public var clientId: String?

    public init(
        hasRefreshToken: Bool,
        hasAccessToken: Bool,
        accessTokenExpiresAt: Date?,
        rootFolderId: String?,
        clientId: String?
    ) {
        self.hasRefreshToken = hasRefreshToken
        self.hasAccessToken = hasAccessToken
        self.accessTokenExpiresAt = accessTokenExpiresAt
        self.rootFolderId = rootFolderId
        self.clientId = clientId
    }

    public var isAuthenticated: Bool { hasRefreshToken }
}

public struct GoogleDriveLoginResult: Sendable, Equatable {
    public var expiresAt: Date
    public var rootFolderId: String
    public var scope: String

    public init(expiresAt: Date, rootFolderId: String, scope: String) {
        self.expiresAt = expiresAt
        self.rootFolderId = rootFolderId
        self.scope = scope
    }
}

public enum GoogleDriveAuthError: Error, Equatable, Sendable, CustomStringConvertible {
    case reauthenticationRequired(String)
    case accessDenied
    case stateMismatch
    case timedOut
    case missingAuthorizationCode
    case authorizationFailed(code: String, description: String)
    case missingClientID
    case invalidVerifierLength(Int)
    case invalidTokenResponse(String)
    case tokenRequestFailed(status: Int, detail: String)
    /// Broker returned 429/502, or the broker could not be reached. Saved tokens stay put.
    case brokerUnavailable
    case loopbackFailed(String)
    case rootFolderFailed(String)

    /// CLI: 2 usage, 3 authentication, 5 network, 1 anything else.
    public var exitCode: Int32 {
        switch self {
        case .invalidVerifierLength:
            return 2
        case .reauthenticationRequired, .accessDenied, .stateMismatch, .missingAuthorizationCode, .authorizationFailed, .missingClientID:
            return 3
        case .timedOut, .tokenRequestFailed, .loopbackFailed, .rootFolderFailed, .brokerUnavailable:
            return 5
        case .invalidTokenResponse:
            return 1
        }
    }

    public var message: String {
        switch self {
        case .reauthenticationRequired(let detail):
            if detail.isEmpty {
                return "Google Drive 需要重新登录"
            }
            return "Google Drive 需要重新登录：\(detail)"
        case .accessDenied:
            return "Google Drive 授权已取消"
        case .stateMismatch:
            return "Google Drive 登录校验失败"
        case .timedOut:
            return "Google Drive 登录超时"
        case .missingAuthorizationCode:
            return "Google Drive 登录回调缺少授权码"
        case .authorizationFailed(let code, let description):
            if description.isEmpty {
                return "Google Drive 授权失败：\(code)"
            }
            return "Google Drive 授权失败：\(code) \(description)"
        case .missingClientID:
            return "缺少 Google OAuth client id"
        case .invalidVerifierLength(let count):
            return "PKCE code_verifier 长度必须在 43 到 128 之间，当前为 \(count)"
        case .invalidTokenResponse(let detail):
            return "Google 令牌响应无效：\(detail)"
        case .tokenRequestFailed(let status, let detail):
            if detail.isEmpty {
                return "Google 令牌请求失败（HTTP \(status)）"
            }
            return "Google 令牌请求失败（HTTP \(status)）：\(detail)"
        case .brokerUnavailable:
            return "令牌中转服务暂时不可用，稍后重试"
        case .loopbackFailed(let detail):
            return "无法完成本地登录回调：\(detail)"
        case .rootFolderFailed(let detail):
            return "无法准备 QuilloreLibrary 文件夹：\(detail)"
        }
    }

    public var description: String { message }
}

public protocol GoogleDriveAccessTokenProviding: Sendable {
    /// Access token that is still valid for at least the refresh leeway.
    func accessToken() async throws -> String
    /// Drops the cached access token and fetches another one. Used after HTTP 401.
    func forceRefresh() async throws -> String
}

public struct GoogleDriveStaticAccessToken: GoogleDriveAccessTokenProviding {
    public var token: String

    public init(token: String) {
        self.token = token
    }

    public func accessToken() async throws -> String { token }

    public func forceRefresh() async throws -> String { token }
}

struct GoogleDriveGrantedToken: Sendable, Equatable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date
    var scope: String?
}

enum GoogleDriveForm {
    static func encode(_ fields: [(String, String)]) -> Data {
        let body = fields.map { key, value in
            "\(percent(key))=\(percent(value))"
        }.joined(separator: "&")
        return Data(body.utf8)
    }

    static func percent(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

enum GoogleDriveTokenHTTP {
    struct Payload: Decodable {
        var access_token: String?
        var expires_in: Int?
        var refresh_token: String?
        var scope: String?
        var error: String?
        var error_description: String?
    }

    static func request(
        endpoint: URL,
        fields: [(String, String)],
        transport: any HTTPTransport,
        clock: any SyncClock,
        relaysThroughBroker: Bool = false
    ) async throws -> GoogleDriveGrantedToken {
        let response: HTTPResponse
        do {
            response = try await transport.send(HTTPRequest(
                method: "POST",
                url: endpoint,
                headers: ["Content-Type": "application/x-www-form-urlencoded"],
                body: GoogleDriveForm.encode(fields)
            ))
        } catch {
            if relaysThroughBroker {
                throw GoogleDriveAuthError.brokerUnavailable
            }
            throw error
        }
        if relaysThroughBroker && (response.statusCode == 429 || response.statusCode == 502) {
            throw GoogleDriveAuthError.brokerUnavailable
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: response.body) else {
            throw GoogleDriveAuthError.invalidTokenResponse(truncateDetail(response.body))
        }
        if payload.error == "invalid_grant" {
            throw GoogleDriveAuthError.reauthenticationRequired(payload.error_description ?? "invalid_grant")
        }
        guard response.statusCode == 200, let accessToken = payload.access_token, !accessToken.isEmpty else {
            throw GoogleDriveAuthError.tokenRequestFailed(status: response.statusCode, detail: truncateDetail(response.body))
        }
        let expiresIn = payload.expires_in ?? 3600
        return GoogleDriveGrantedToken(
            accessToken: accessToken,
            refreshToken: payload.refresh_token,
            expiresAt: clock.now().addingTimeInterval(TimeInterval(expiresIn)),
            scope: payload.scope
        )
    }
}

/// Refreshes one Drive account. Concurrent callers share a single in-flight refresh.
public actor GoogleDriveTokenClient: GoogleDriveAccessTokenProviding {
    private let keychain: any KeychainStore
    private let transport: any HTTPTransport
    private let clock: any SyncClock
    private let service: String
    private let refreshLeeway: TimeInterval
    private var cachedToken: String?
    private var cachedExpiry: Date?
    private var refreshTask: Task<String, Error>?

    public init(
        keychain: any KeychainStore,
        transport: any HTTPTransport,
        clientId: String? = nil,
        clientSecret: String? = nil,
        tokenEndpoint: URL = GoogleDriveOAuth.tokenEndpoint,
        clock: any SyncClock = SystemSyncClock(),
        service: String = GoogleDriveBlobStore.keychainService,
        refreshLeeway: TimeInterval = GoogleDriveOAuth.refreshLeeway
    ) {
        self.keychain = keychain
        self.transport = transport
        self.clock = clock
        // Refresh follows the client id stored with the refresh token, not these arguments.
        _ = (clientId, clientSecret, tokenEndpoint)
        self.service = service
        self.refreshLeeway = refreshLeeway
    }

    public func accessToken() async throws -> String {
        if let token = try usableCachedToken() {
            return token
        }
        return try await refreshSingleFlight()
    }

    public func forceRefresh() async throws -> String {
        cachedToken = nil
        cachedExpiry = nil
        return try await refreshSingleFlight()
    }

    private func refreshSingleFlight() async throws -> String {
        if let refreshTask {
            return try await refreshTask.value
        }
        let task = Task { try await self.performRefresh() }
        refreshTask = task
        do {
            let token = try await task.value
            refreshTask = nil
            return token
        } catch {
            refreshTask = nil
            throw error
        }
    }

    private func usableCachedToken() throws -> String? {
        let now = clock.now()
        if let cachedToken, let cachedExpiry, cachedExpiry.timeIntervalSince(now) > refreshLeeway {
            return cachedToken
        }
        guard let token = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.accessToken), !token.isEmpty else {
            return nil
        }
        guard let raw = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.accessTokenExpiresAt),
              let seconds = Double(raw) else {
            cachedToken = token
            cachedExpiry = nil
            return nil
        }
        let expiry = Date(timeIntervalSince1970: seconds)
        cachedToken = token
        cachedExpiry = expiry
        if expiry.timeIntervalSince(now) > refreshLeeway {
            return token
        }
        return nil
    }

    private func performRefresh() async throws -> String {
        let refresh = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken) ?? ""
        if refresh.isEmpty {
            if let token = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.accessToken), !token.isEmpty {
                cachedToken = token
                cachedExpiry = Date.distantFuture
                return token
            }
            throw GoogleDriveAuthError.reauthenticationRequired("缺少 refresh token，需要重新登录")
        }
        let target = try refreshTarget()
        do {
            let granted = try await GoogleDriveTokenHTTP.request(
                endpoint: target.endpoint,
                fields: target.fields(refreshToken: refresh),
                transport: transport,
                clock: clock,
                relaysThroughBroker: target.broker
            )
            try store(granted, keepingRefreshToken: refresh)
            return granted.accessToken
        } catch let error as GoogleDriveAuthError {
            if case .reauthenticationRequired = error {
                try? clearTokens()
            }
            throw error
        }
    }

    private func store(_ granted: GoogleDriveGrantedToken, keepingRefreshToken refresh: String) throws {
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.accessToken, value: granted.accessToken)
        try keychain.setPassword(
            service: service,
            account: GoogleDriveKeychainAccount.accessTokenExpiresAt,
            value: String(granted.expiresAt.timeIntervalSince1970)
        )
        if let rotated = granted.refreshToken, !rotated.isEmpty {
            try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken, value: rotated)
        } else if !refresh.isEmpty {
            try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken, value: refresh)
        }
        cachedToken = granted.accessToken
        cachedExpiry = granted.expiresAt
    }

    private func clearTokens() throws {
        try keychain.deletePassword(service: service, account: GoogleDriveKeychainAccount.accessToken)
        try keychain.deletePassword(service: service, account: GoogleDriveKeychainAccount.refreshToken)
        try keychain.deletePassword(service: service, account: GoogleDriveKeychainAccount.accessTokenExpiresAt)
        cachedToken = nil
        cachedExpiry = nil
    }

    /// The saved client id is the client that issued the refresh token.
    /// Built-in (or absent) uses the broker and sends no secret. Any other id uses Google and the saved secret.
    private func refreshTarget() throws -> RefreshTarget {
        let storedId = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientId)
        if let storedId = GoogleDriveOAuth.nonEmpty(storedId), GoogleDriveOAuth.isCustomClientId(storedId) {
            let storedSecret = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret)
            return RefreshTarget(
                clientId: storedId,
                clientSecret: GoogleDriveOAuth.nonEmpty(storedSecret),
                endpoint: GoogleDriveOAuth.tokenEndpoint,
                broker: false
            )
        }
        return RefreshTarget(
            clientId: GoogleDriveOAuth.builtInClientId,
            clientSecret: nil,
            endpoint: GoogleDriveOAuth.tokenEndpointForBuiltInMode(),
            broker: true
        )
    }
}

private struct RefreshTarget: Sendable {
    var clientId: String
    var clientSecret: String?
    var endpoint: URL
    var broker: Bool

    func fields(refreshToken: String) -> [(String, String)] {
        var fields = [
            ("client_id", clientId),
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
        ]
        if let clientSecret, !clientSecret.isEmpty {
            fields.append(("client_secret", clientSecret))
        }
        return fields
    }
}

/// OAuth 2.0 PKCE for Drive. The browser step is injected so this library does not link AppKit.
public actor GoogleDriveAuthenticator {
    private let configuration: GoogleDriveOAuthConfiguration
    private let keychain: any KeychainStore
    private let transport: any HTTPTransport
    private let openURL: GoogleDriveBrowserOpener
    private let sleeper: any RetrySleeper
    private let clock: any SyncClock
    private let service: String
    private var tokens: GoogleDriveTokenClient?

    public init(
        configuration: GoogleDriveOAuthConfiguration,
        keychain: any KeychainStore,
        transport: any HTTPTransport,
        openURL: @escaping GoogleDriveBrowserOpener,
        sleeper: any RetrySleeper = ImmediateRetrySleeper(),
        clock: any SyncClock = SystemSyncClock(),
        service: String = GoogleDriveBlobStore.keychainService
    ) {
        self.configuration = configuration
        self.keychain = keychain
        self.transport = transport
        self.openURL = openURL
        self.sleeper = sleeper
        self.clock = clock
        self.service = service
    }

    public static func production(
        configuration: GoogleDriveOAuthConfiguration,
        transport: any HTTPTransport,
        openURL: @escaping GoogleDriveBrowserOpener,
        sleeper: any RetrySleeper = ImmediateRetrySleeper(),
        clock: any SyncClock = SystemSyncClock()
    ) -> GoogleDriveAuthenticator {
        GoogleDriveAuthenticator(
            configuration: configuration,
            keychain: QuilloreCredentials.production(),
            transport: transport,
            openURL: openURL,
            sleeper: sleeper,
            clock: clock
        )
    }

    public func login() async throws -> GoogleDriveLoginResult {
        let storedId = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientId)
        let storedSecret = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret)
        let resolved = GoogleDriveOAuth.resolve(storedClientId: storedId, storedClientSecret: storedSecret, explicit: configuration)
        let clientId = resolved.clientId
        let verifier = try GoogleDrivePKCE.makeVerifier()
        let state = try GoogleDrivePKCE.makeVerifier(count: GoogleDrivePKCE.minimumVerifierLength)
        let server = GoogleDriveLoopbackServer(expectedState: state, timeout: configuration.loopbackTimeout)
        let redirect = try await server.start()
        let authorization = try GoogleDriveAuthorizationRequest.make(
            clientId: clientId,
            redirectURI: redirect.uri,
            scope: configuration.scope,
            codeVerifier: verifier,
            state: state,
            authorizationEndpoint: configuration.authorizationEndpoint
        )
        async let callback = server.waitForCallback()
        var openerError: Error?
        do {
            try await openURL(authorization.url)
        } catch {
            openerError = error
            server.cancel()
        }
        let code: String
        do {
            code = try await callback
        } catch {
            if let openerError { throw openerError }
            throw error
        }
        if let openerError { throw openerError }
        let granted = try await exchange(code: code, verifier: verifier, redirectURI: redirect.uri, resolved: resolved)
        guard let refreshToken = granted.refreshToken, !refreshToken.isEmpty else {
            throw GoogleDriveAuthError.reauthenticationRequired("授权响应没有 refresh token")
        }
        try persist(granted, refreshToken: refreshToken, clientId: clientId, clientSecret: resolved.clientSecret)
        let root = try await ensureRootFolder()
        return GoogleDriveLoginResult(
            expiresAt: granted.expiresAt,
            rootFolderId: root,
            scope: granted.scope ?? configuration.scope
        )
    }

    /// Fetches the signed-in Google account email and display name from Drive's `about` endpoint
    /// and caches them in the credential store. Non-fatal when offline.
    public func fetchUserProfile() async -> (email: String?, displayName: String?) {
        let tokenProvider = makeTokenProvider()
        guard let token = try? await tokenProvider.accessToken(),
              let url = URL(string: "https://www.googleapis.com/drive/v3/about?fields=user(emailAddress,displayName)") else {
            return (nil, nil)
        }
        guard let response = try? await transport.send(HTTPRequest(
            method: "GET",
            url: url,
            headers: ["Authorization": "Bearer \(token)", "Accept": "application/json"]
        )), response.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              let user = root["user"] as? [String: Any] else {
            return (nil, nil)
        }
        let email = (user["emailAddress"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (user["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanEmail = email.flatMap { $0.isEmpty ? nil : $0 }
        let cleanName = name.flatMap { $0.isEmpty ? nil : $0 }
        if let cleanEmail {
            try? keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.accountEmail, value: cleanEmail)
        }
        if let cleanName {
            try? keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.accountName, value: cleanName)
        }
        return (cleanEmail, cleanName)
    }

    /// Deletes saved Drive credentials. Remote revoke is off unless `revokeRemoteToken` is true.
    public func logout(revokeRemoteToken: Bool = false) async throws {
        let refresh = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken)
        let access = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.accessToken)
        try deleteAllAccounts()
        tokens = nil
        guard revokeRemoteToken else { return }
        let token = [refresh, access].compactMap { $0 }.first { !$0.isEmpty }
        guard let token else { return }
        let response = try await transport.send(HTTPRequest(
            method: "POST",
            url: configuration.revokeEndpoint,
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: GoogleDriveForm.encode([("token", token)])
        ))
        guard response.statusCode == 200 else {
            throw GoogleDriveAuthError.tokenRequestFailed(status: response.statusCode, detail: truncateDetail(response.body))
        }
    }

    public func status() throws -> GoogleDriveAuthStatus {
        let refresh = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken) ?? ""
        let access = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.accessToken) ?? ""
        let expiryRaw = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.accessTokenExpiresAt)
        let root = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.rootFolderId) ?? ""
        let client = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientId) ?? ""
        let expiry = expiryRaw.flatMap { Double($0) }.map { Date(timeIntervalSince1970: $0) }
        return GoogleDriveAuthStatus(
            hasRefreshToken: !refresh.isEmpty,
            hasAccessToken: !access.isEmpty,
            accessTokenExpiresAt: expiry,
            rootFolderId: root.isEmpty ? nil : root,
            clientId: client.isEmpty ? nil : client
        )
    }

    public func makeTokenProvider() -> GoogleDriveTokenClient {
        if let tokens { return tokens }
        let created = GoogleDriveTokenClient(
            keychain: keychain,
            transport: transport,
            clientId: configuration.clientId,
            clientSecret: configuration.clientSecret,
            tokenEndpoint: configuration.tokenEndpoint,
            clock: clock,
            service: service
        )
        tokens = created
        return created
    }

    /// Uses a stored root id, otherwise the folder this app marked with `quillore_root=1`.
    public func ensureRootFolder() async throws -> String {
        if let existing = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.rootFolderId), !existing.isEmpty {
            return existing
        }
        let provider = makeTokenProvider()
        let token = try await provider.accessToken()
        do {
            return try await findOrCreateRoot(token: token)
        } catch let error as GoogleDriveAuthError {
            guard isUnauthorized(error) else { throw error }
            let refreshed = try await provider.forceRefresh()
            return try await findOrCreateRoot(token: refreshed)
        }
    }

    public func makeBlobStore(
        transport storeTransport: (any HTTPTransport)? = nil,
        sleeper storeSleeper: (any RetrySleeper)? = nil,
        transfer: GoogleDriveTransferOptions = .standard
    ) async throws -> GoogleDriveBlobStore {
        let root = try await ensureRootFolder()
        let provider = makeTokenProvider()
        let drive = GoogleDriveConfiguration(
            accessToken: "",
            rootFolderId: root,
            apiBaseURL: configuration.apiBaseURL,
            uploadBaseURL: configuration.uploadBaseURL
        )
        return try GoogleDriveBlobStore(
            configuration: drive,
            transport: storeTransport ?? transport,
            sleeper: storeSleeper ?? sleeper,
            tokenProvider: provider,
            transfer: transfer,
            clock: clock
        )
    }

    private func isUnauthorized(_ error: GoogleDriveAuthError) -> Bool {
        if case .tokenRequestFailed(let status, _) = error, status == 401 {
            return true
        }
        return false
    }

    private func exchange(code: String, verifier: String, redirectURI: String, resolved: GoogleDriveResolvedOAuth) async throws -> GoogleDriveGrantedToken {
        var fields = [
            ("code", code),
            ("client_id", resolved.clientId),
            ("redirect_uri", redirectURI),
            ("grant_type", "authorization_code"),
            ("code_verifier", verifier),
        ]
        if let secret = resolved.clientSecret, !secret.isEmpty {
            fields.append(("client_secret", secret))
        }
        return try await GoogleDriveTokenHTTP.request(
            endpoint: resolved.tokenEndpoint,
            fields: fields,
            transport: transport,
            clock: clock,
            relaysThroughBroker: resolved.relaysThroughBroker
        )
    }

    private func persist(_ granted: GoogleDriveGrantedToken, refreshToken: String, clientId: String, clientSecret: String?) throws {
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.accessToken, value: granted.accessToken)
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken, value: refreshToken)
        try keychain.setPassword(
            service: service,
            account: GoogleDriveKeychainAccount.accessTokenExpiresAt,
            value: String(granted.expiresAt.timeIntervalSince1970)
        )
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.clientId, value: clientId)
        if let secret = GoogleDriveOAuth.nonEmpty(clientSecret) {
            try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret, value: secret)
        } else {
            try keychain.deletePassword(service: service, account: GoogleDriveKeychainAccount.clientSecret)
        }
        tokens = nil
    }

    private func deleteAllAccounts() throws {
        for account in [
            GoogleDriveKeychainAccount.accessToken,
            GoogleDriveKeychainAccount.refreshToken,
            GoogleDriveKeychainAccount.accessTokenExpiresAt,
            GoogleDriveKeychainAccount.clientId,
            GoogleDriveKeychainAccount.clientSecret,
            GoogleDriveKeychainAccount.rootFolderId,
            GoogleDriveKeychainAccount.accountEmail,
            GoogleDriveKeychainAccount.accountName,
        ] {
            try keychain.deletePassword(service: service, account: account)
        }
    }

    private func findOrCreateRoot(token: String) async throws -> String {
        if let found = try await searchRoot(token: token) {
            try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.rootFolderId, value: found)
            return found
        }
        let created = try await createRoot(token: token)
        try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.rootFolderId, value: created)
        return created
    }

    private func searchRoot(token: String) async throws -> String? {
        let query = "mimeType = 'application/vnd.google-apps.folder' and appProperties has { key='\(GoogleDriveOAuth.rootPropertyKey)' and value='\(GoogleDriveOAuth.rootPropertyValue)' } and trashed = false"
        let url = try driveURL(path: "", query: [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "fields", value: "files(id,name,appProperties)"),
            URLQueryItem(name: "pageSize", value: "10"),
            URLQueryItem(name: "spaces", value: "drive"),
        ])
        let response = try await drive(method: "GET", url: url, token: token, body: nil)
        guard let object = try JSONSerialization.jsonObject(with: response) as? [String: Any] else {
            throw GoogleDriveAuthError.rootFolderFailed("Drive 文件列表不是 JSON")
        }
        let files = object["files"] as? [[String: Any]] ?? []
        if let id = files.first?["id"] as? String, !id.isEmpty {
            return id
        }
        return nil
    }

    private func createRoot(token: String) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: [
            "name": GoogleDriveOAuth.rootFolderName,
            "mimeType": "application/vnd.google-apps.folder",
            "appProperties": [
                GoogleDriveOAuth.rootPropertyKey: GoogleDriveOAuth.rootPropertyValue,
            ],
        ], options: [.sortedKeys])
        let url = try driveURL(path: "", query: [
            URLQueryItem(name: "fields", value: "id,name,appProperties"),
        ])
        let response = try await drive(
            method: "POST",
            url: url,
            token: token,
            body: body,
            contentType: "application/json; charset=UTF-8"
        )
        guard let object = try JSONSerialization.jsonObject(with: response) as? [String: Any],
              let id = object["id"] as? String, !id.isEmpty else {
            throw GoogleDriveAuthError.rootFolderFailed("Drive 没有返回文件夹 id")
        }
        return id
    }

    private func drive(method: String, url: URL, token: String, body: Data?, contentType: String? = nil) async throws -> Data {
        var headers = ["Authorization": "Bearer \(token)"]
        if let contentType {
            headers["Content-Type"] = contentType
        }
        let client = ResilientHTTPClient(transport: transport, sleeper: sleeper, policy: .blob)
        let response = try await client.send(HTTPRequest(method: method, url: url, headers: headers, body: body))
        if response.statusCode == 401 {
            throw GoogleDriveAuthError.tokenRequestFailed(status: 401, detail: truncateDetail(response.body))
        }
        guard response.statusCode == 200 || response.statusCode == 201 else {
            throw GoogleDriveAuthError.rootFolderFailed("HTTP \(response.statusCode) \(truncateDetail(response.body))")
        }
        return response.body
    }

    private func driveURL(path: String, query: [URLQueryItem]) throws -> URL {
        let base = configuration.apiBaseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let suffix = path.isEmpty ? "/drive/v3/files" : "/drive/v3/files/\(path)"
        guard var components = URLComponents(string: base + suffix) else {
            throw GoogleDriveAuthError.rootFolderFailed("Invalid Drive URL")
        }
        if !query.isEmpty {
            components.queryItems = query
        }
        guard let url = components.url else {
            throw GoogleDriveAuthError.rootFolderFailed("Invalid Drive URL")
        }
        return url
    }
}
