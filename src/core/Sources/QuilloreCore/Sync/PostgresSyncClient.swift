import Foundation

// MARK: - Defaults

public enum PostgresSyncDefaults {
    public static let defaultEndpoint = QuilloreServiceDefaults.postgresSyncDefaultEndpoint
}

// MARK: - Errors

public enum PostgresSyncError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    case invalidEndpoint(String)
    case httpStatus(Int, String)
    case invalidResponse(String)
    case missingToken
    case authExchangeFailed(Int, String)
    case unauthorizedOAuthClient

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .invalidEndpoint(let value):
            return "Invalid PostgreSQL sync endpoint: \(value)"
        case .httpStatus(let code, let body):
            return "PostgreSQL sync HTTP \(code): \(body)"
        case .invalidResponse(let detail):
            return "Invalid PostgreSQL sync response: \(detail)"
        case .missingToken:
            return "PostgreSQL sync JWT token is not configured"
        case .authExchangeFailed(let code, let body):
            return "Google OAuth sync login failed (HTTP \(code)): \(body)"
        case .unauthorizedOAuthClient:
            return "SyncServer rejected this Google OAuth client (client_id_not_allowed). To sync, switch to Quillore's built-in Google sign-in, add your custom client ID to ALLOWED_GOOGLE_CLIENT_IDS on a self-hosted SyncServer, or configure a static sync token."
        }
    }
}

// MARK: - Token Providers

public protocol PostgresSyncTokenProvider: Sendable {
    var authMode: String { get }
    func bearerToken(forceRefresh: Bool) async throws -> String
}

public struct StaticPostgresSyncTokenProvider: PostgresSyncTokenProvider {
    public let authMode: String = "token"
    private let token: String

    public init(token: String) {
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func bearerToken(forceRefresh: Bool) async throws -> String {
        guard !token.isEmpty else {
            throw PostgresSyncError.missingToken
        }
        return token
    }
}

/// Exchanges the user's existing Google Drive OAuth access token at `POST /auth/google`
/// for a short-lived PostgREST JWT scoped to `sub: "google:<permissionId>"`.
public actor GoogleOAuthPostgresTokenProvider: PostgresSyncTokenProvider {
    public nonisolated let authMode: String = "google"

    private let endpoint: URL
    private let origin: String
    private let googleTokens: any GoogleDriveAccessTokenProviding
    private let transport: any HTTPTransport
    private let keychain: (any KeychainStore)?
    private let expiryLeeway: TimeInterval
    private var cachedJWT: String?
    private var expiresAt: Date?
    private var loadedFromStore = false

    private var cacheAccount: String { "google-jwt:\(origin)" }

    private struct PersistedJWT: Codable {
        var endpoint: String
        var token: String
        var expiresAt: TimeInterval
    }

    public init(
        endpoint: URL,
        googleTokenProvider: any GoogleDriveAccessTokenProviding,
        transport: any HTTPTransport,
        keychain: (any KeychainStore)? = nil,
        expiryLeeway: TimeInterval = 120
    ) {
        let trimmed = endpoint.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let resolvedURL = URL(string: trimmed) ?? endpoint
        self.endpoint = resolvedURL
        self.origin = PostgresSyncClient.normalizedOrigin(for: resolvedURL)
        self.googleTokens = googleTokenProvider
        self.transport = transport
        self.keychain = keychain
        self.expiryLeeway = expiryLeeway
    }

    public func bearerToken(forceRefresh: Bool) async throws -> String {
        if !forceRefresh {
            if !loadedFromStore {
                loadPersistedJWTIfNeeded()
            }
            if let cachedJWT, let expiresAt, expiresAt.timeIntervalSinceNow > expiryLeeway {
                return cachedJWT
            }
        } else {
            clearCachedJWT()
        }
        let googleAccess = forceRefresh
            ? try await googleTokens.forceRefresh()
            : try await googleTokens.accessToken()

        let exchange = try await exchangeGoogleToken(googleAccess)
        if Self.isUnauthorizedClientResponse(exchange) {
            throw PostgresSyncError.unauthorizedOAuthClient
        }
        if exchange.statusCode == 401 && !forceRefresh {
            let refreshedGoogle = try await googleTokens.forceRefresh()
            let retry = try await exchangeGoogleToken(refreshedGoogle)
            return try decodeAndCache(retry)
        }
        return try decodeAndCache(exchange)
    }

    private static func isUnauthorizedClientResponse(_ response: HTTPResponse) -> Bool {
        guard response.statusCode == 403 || response.statusCode == 401 else {
            return false
        }
        struct ErrorReply: Decodable {
            var error: String?
        }
        guard let decoded = try? JSONDecoder().decode(ErrorReply.self, from: response.body) else {
            return false
        }
        return decoded.error == "client_id_not_allowed"
    }

    private func exchangeGoogleToken(_ googleAccessToken: String) async throws -> HTTPResponse {
        let url = endpoint.appendingPathComponent("auth/google")
        let request = HTTPRequest(
            method: "POST",
            url: url,
            headers: [
                "Authorization": "Bearer \(googleAccessToken)",
                "Accept": "application/json",
                "Content-Type": "application/json",
            ],
            body: Data("{}".utf8)
        )
        return try await transport.send(request)
    }

    private func decodeAndCache(_ response: HTTPResponse) throws -> String {
        if Self.isUnauthorizedClientResponse(response) {
            throw PostgresSyncError.unauthorizedOAuthClient
        }
        guard (200...299).contains(response.statusCode) else {
            let body = String(data: response.body, encoding: .utf8) ?? ""
            throw PostgresSyncError.authExchangeFailed(response.statusCode, body)
        }
        struct ExchangeReply: Decodable {
            var token: String
            var expiresIn: Int?
        }
        let decoded: ExchangeReply
        do {
            decoded = try JSONDecoder().decode(ExchangeReply.self, from: response.body)
        } catch {
            throw PostgresSyncError.invalidResponse("auth/google: \(error)")
        }
        let jwt = decoded.token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !jwt.isEmpty else {
            throw PostgresSyncError.invalidResponse("auth/google returned empty token")
        }
        let ttl = TimeInterval(max(60, decoded.expiresIn ?? 3600))
        let expiry = Date().addingTimeInterval(ttl)
        cachedJWT = jwt
        expiresAt = expiry
        loadedFromStore = true
        persistJWT(jwt, expiresAt: expiry)
        return jwt
    }

    private func loadPersistedJWTIfNeeded() {
        loadedFromStore = true
        guard let keychain,
              let raw = try? keychain.copyPassword(service: PostgresSyncCredentials.service, account: cacheAccount),
              let data = raw.data(using: .utf8),
              let record = try? JSONDecoder().decode(PersistedJWT.self, from: data),
              record.endpoint == origin,
              !record.token.isEmpty else {
            return
        }
        let expiry = Date(timeIntervalSince1970: record.expiresAt)
        guard expiry.timeIntervalSinceNow > expiryLeeway else {
            return
        }
        cachedJWT = record.token
        expiresAt = expiry
    }

    private func persistJWT(_ token: String, expiresAt: Date) {
        guard let keychain else { return }
        let record = PersistedJWT(
            endpoint: origin,
            token: token,
            expiresAt: expiresAt.timeIntervalSince1970
        )
        guard let data = try? JSONEncoder().encode(record),
              let raw = String(data: data, encoding: .utf8) else {
            return
        }
        try? keychain.setPassword(service: PostgresSyncCredentials.service, account: cacheAccount, value: raw)
    }

    private func clearCachedJWT() {
        cachedJWT = nil
        expiresAt = nil
        loadedFromStore = true
        guard let keychain else { return }
        try? keychain.deletePassword(service: PostgresSyncCredentials.service, account: cacheAccount)
    }
}

// MARK: - Wire DTOs (matching SyncServer/init/01_schema.sql)

public struct PostgresSyncStatus: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var latestSeq: Int64
    public var serverTimeMs: Int64
    public var userId: String?

    public init(schemaVersion: Int, latestSeq: Int64, serverTimeMs: Int64, userId: String? = nil) {
        self.schemaVersion = schemaVersion
        self.latestSeq = latestSeq
        self.serverTimeMs = serverTimeMs
        self.userId = userId
    }
}

public struct PostgresCollectionRow: Codable, Equatable, Sendable {
    public var zotero_key: String
    public var parent_key: String?
    public var name: String
    public var updated_at: Int64
    public var deleted_at: Int64?
    public var updated_by: String
    public var seq: Int64
}

public struct PostgresItemRow: Codable, Equatable, Sendable {
    public var zotero_key: String
    public var item_type: String
    public var title: String
    public var creators_json: VaultJSONValue
    public var year: Int?
    public var date_raw: String?
    public var venue: String?
    public var doi: String?
    public var arxiv_id: String?
    public var url: String?
    public var abstract: String?
    public var cite_key: String?
    public var folder_rel_path: String
    public var extra: String?
    public var raw_zotero_json: VaultJSONValue
    public var starred: Bool
    public var read_status: String?
    public var trashed_at: Int64?
    public var cover_annotation_key: String?
    public var primary_attachment_key: String?
    public var collection_keys: [String]
    public var tags: [VaultJSONValue]
    public var created_at: Int64
    public var updated_at: Int64
    public var deleted_at: Int64?
    public var updated_by: String
    public var seq: Int64
}

public struct PostgresAttachmentRow: Codable, Equatable, Sendable {
    public var zotero_key: String
    public var parent_item_key: String
    public var filename: String
    public var content_type: String
    public var rel_path: String
    public var sha256: String?
    public var size_bytes: Int64?
    public var page_count: Int?
    public var remote_backend: String?
    public var remote_object_key: String?
    public var remote_provider_id: String?
    public var remote_etag: String?
    public var zotero_link_mode: String
    public var title: String?
    public var url: String?
    public var linked_path: String?
    public var last_read_page: Int?
    public var last_read_scale: Double?
    public var last_read_zoom_mode: String?
    public var last_read_dest_y: Double?
    public var auto_crop: Bool?
    public var updated_at: Int64
    public var deleted_at: Int64?
    public var updated_by: String
    public var seq: Int64
}

public struct PostgresNoteRow: Codable, Equatable, Sendable {
    public var zotero_key: String
    public var parent_item_key: String
    public var title: String?
    public var markdown: String
    public var html_raw: String?
    public var updated_at: Int64
    public var deleted_at: Int64?
    public var updated_by: String
    public var seq: Int64
}

public struct PostgresAnnotationRow: Codable, Equatable, Sendable {
    public var zotero_key: String
    public var attachment_key: String
    public var parent_item_key: String
    public var annotation_type: String
    public var color: String
    public var page_index: Int
    public var text: String?
    public var comment: String?
    public var position_json: VaultJSONValue
    public var sort_index: String?
    public var updated_at: Int64
    public var deleted_at: Int64?
    public var updated_by: String
    public var seq: Int64
}

public struct PostgresSyncChanges: Codable, Equatable, Sendable {
    public var collections: [PostgresCollectionRow]
    public var items: [PostgresItemRow]
    public var attachments: [PostgresAttachmentRow]
    public var notes: [PostgresNoteRow]
    public var annotations: [PostgresAnnotationRow]

    public init(
        collections: [PostgresCollectionRow] = [],
        items: [PostgresItemRow] = [],
        attachments: [PostgresAttachmentRow] = [],
        notes: [PostgresNoteRow] = [],
        annotations: [PostgresAnnotationRow] = []
    ) {
        self.collections = collections
        self.items = items
        self.attachments = attachments
        self.notes = notes
        self.annotations = annotations
    }
}

public struct PostgresSyncPullResponse: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var sinceSeq: Int64
    public var nextSeq: Int64
    public var hasMore: Bool
    public var changes: PostgresSyncChanges
}

public struct PostgresSyncMutation: Encodable, Equatable, Sendable {
    public var entity: String
    public var key: String
    public var baseSeq: Int64
    public var updatedAt: Int64
    public var deletedAt: Int64?
    public var payload: [String: VaultJSONValue]

    public init(
        entity: String,
        key: String,
        baseSeq: Int64,
        updatedAt: Int64,
        deletedAt: Int64? = nil,
        payload: [String: VaultJSONValue] = [:]
    ) {
        self.entity = entity
        self.key = key
        self.baseSeq = baseSeq
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.payload = payload
    }

    enum CodingKeys: String, CodingKey {
        case entity
        case key
        case baseSeq
        case updatedAt
        case deletedAt
        case payload
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entity, forKey: .entity)
        try container.encode(key, forKey: .key)
        try container.encode(baseSeq, forKey: .baseSeq)
        try container.encode(updatedAt, forKey: .updatedAt)
        if let deletedAt {
            try container.encode(deletedAt, forKey: .deletedAt)
        } else {
            try container.encodeNil(forKey: .deletedAt)
        }
        try container.encode(payload, forKey: .payload)
    }
}

public struct PostgresSyncApplied: Codable, Equatable, Sendable {
    public var entity: String
    public var key: String
    public var seq: Int64
}

public struct PostgresSyncConflict: Codable, Equatable, Sendable {
    public var entity: String
    public var key: String
    public var reason: String
    public var serverRow: VaultJSONValue
}

public struct PostgresSyncPushResponse: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var serverSeq: Int64
    public var applied: [PostgresSyncApplied]
    public var conflicts: [PostgresSyncConflict]
}

// MARK: - Client

/// Thin HTTP client for the self-hosted PostgREST sync RPC endpoints (`/rpc/sync_{status,pull,push}`).
public final class PostgresSyncClient: Sendable {
    public let baseURL: URL
    public let authMode: String
    private let tokenProvider: any PostgresSyncTokenProvider
    private let client: ResilientHTTPClient

    public init(
        baseURL: URL,
        tokenProvider: any PostgresSyncTokenProvider,
        transport: any HTTPTransport,
        sleeper: any RetrySleeper = ImmediateRetrySleeper()
    ) {
        let trimmed = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.baseURL = URL(string: trimmed) ?? baseURL
        self.tokenProvider = tokenProvider
        self.authMode = tokenProvider.authMode
        self.client = ResilientHTTPClient(transport: transport, sleeper: sleeper, policy: .blob)
    }

    public convenience init(
        baseURL: URL,
        token: String,
        transport: any HTTPTransport,
        sleeper: any RetrySleeper = ImmediateRetrySleeper()
    ) {
        self.init(
            baseURL: baseURL,
            tokenProvider: StaticPostgresSyncTokenProvider(token: token),
            transport: transport,
            sleeper: sleeper
        )
    }

    public convenience init(
        endpoint: String,
        token: String,
        transport: any HTTPTransport,
        sleeper: any RetrySleeper = ImmediateRetrySleeper()
    ) throws {
        let url = try Self.parseEndpoint(endpoint)
        self.init(baseURL: url, token: token, transport: transport, sleeper: sleeper)
    }

    public static func parseEndpoint(_ endpoint: String) throws -> URL {
        let cleaned = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              let schemeRange = cleaned.range(of: "://") else {
            throw PostgresSyncError.invalidEndpoint(endpoint)
        }
        let afterScheme = cleaned[schemeRange.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let rawAuthority = afterScheme[..<authorityEnd]
        guard !rawAuthority.contains("@") else {
            throw PostgresSyncError.invalidEndpoint(endpoint)
        }
        guard let components = URLComponents(string: cleaned),
              components.user == nil,
              components.password == nil,
              components.percentEncodedUser == nil,
              components.percentEncodedPassword == nil,
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty,
              let url = components.url else {
            throw PostgresSyncError.invalidEndpoint(endpoint)
        }
        let isHTTPS = scheme == "https"
        let isLoopbackHTTP = scheme == "http"
            && (host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]")
        guard isHTTPS || isLoopbackHTTP else {
            throw PostgresSyncError.invalidEndpoint(endpoint)
        }
        return url
    }

    public static func normalizedOrigin(for url: URL) -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        }
        let defaultPort = (scheme == "https") ? 443 : (scheme == "http" ? 80 : nil)
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        if let port = components.port, port != defaultPort {
            return "\(scheme)://\(formattedHost):\(port)"
        }
        return "\(scheme)://\(formattedHost)"
    }

    public static func normalizedOrigin(forEndpoint endpoint: String) throws -> String {
        normalizedOrigin(for: try parseEndpoint(endpoint))
    }

    public static func normalizedEndpointString(_ endpoint: String) throws -> String {
        let url = try parseEndpoint(endpoint)
        return url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    public static func isDefaultEndpoint(_ endpoint: String?) -> Bool {
        guard let endpoint else { return false }
        guard let normalized = try? normalizedEndpointString(endpoint) else { return false }
        return normalized.caseInsensitiveCompare(PostgresSyncDefaults.defaultEndpoint) == .orderedSame
    }

    /// Resolves a client for `endpoint`, preferring the user's existing Google Drive OAuth session
    /// (automatic JWT exchange via `/auth/google`) and falling back to a saved static JWT if any.
    public static func resolve(
        endpoint: String,
        keychain: any KeychainStore,
        transport: any HTTPTransport,
        sleeper: any RetrySleeper = ImmediateRetrySleeper(),
        manualTokenOverride: String? = nil
    ) async throws -> PostgresSyncClient? {
        let url = try parseEndpoint(endpoint)

        if let manual = manualTokenOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !manual.isEmpty {
            return PostgresSyncClient(baseURL: url, token: manual, transport: transport, sleeper: sleeper)
        }

        if let resolvedOAuth = try? GoogleDriveOAuth.resolve(keychain: keychain) {
            let authenticator = GoogleDriveAuthenticator(
                configuration: resolvedOAuth.oauthConfiguration(),
                keychain: keychain,
                transport: transport,
                openURL: { _ in
                    throw BlobStoreFactoryError.googleDriveNotSignedIn
                }
            )
            if let status = try? await authenticator.status(), status.hasRefreshToken {
                let googleProvider = await authenticator.makeTokenProvider()
                let provider = GoogleOAuthPostgresTokenProvider(
                    endpoint: url,
                    googleTokenProvider: googleProvider,
                    transport: transport,
                    keychain: keychain
                )
                return PostgresSyncClient(baseURL: url, tokenProvider: provider, transport: transport, sleeper: sleeper)
            }
        }

        if let staticToken = try PostgresSyncCredentials.loadToken(from: keychain, forEndpoint: url.absoluteString) {
            return PostgresSyncClient(baseURL: url, token: staticToken, transport: transport, sleeper: sleeper)
        }
        return nil
    }

    public func status() async throws -> PostgresSyncStatus {
        try await postRPC(path: "rpc/sync_status", body: EmptyRPCBody())
    }

    public func pull(sinceSeq: Int64, limit: Int = 500) async throws -> PostgresSyncPullResponse {
        struct PullBody: Encodable {
            var p_since_seq: Int64
            var p_limit: Int
        }
        return try await postRPC(
            path: "rpc/sync_pull",
            body: PullBody(p_since_seq: sinceSeq, p_limit: limit)
        )
    }

    public func push(deviceID: String, mutations: [PostgresSyncMutation]) async throws -> PostgresSyncPushResponse {
        struct PushBody: Encodable {
            var p_device_id: String
            var p_mutations: [PostgresSyncMutation]
        }
        return try await postRPC(
            path: "rpc/sync_push",
            body: PushBody(p_device_id: deviceID, p_mutations: mutations)
        )
    }

    private struct EmptyRPCBody: Encodable {}

    private func postRPC<Body: Encodable, Response: Decodable>(
        path: String,
        body: Body
    ) async throws -> Response {
        let url = baseURL.appendingPathComponent(path)
        let encoded = try JSONEncoder().encode(body)

        var response = try await sendAuthorized(url: url, encoded: encoded, forceRefresh: false)
        if response.statusCode == 401 && tokenProvider.authMode == "google" {
            response = try await sendAuthorized(url: url, encoded: encoded, forceRefresh: true)
        }
        guard (200...299).contains(response.statusCode) else {
            let text = String(data: response.body, encoding: .utf8) ?? ""
            throw PostgresSyncError.httpStatus(response.statusCode, text)
        }
        do {
            return try JSONDecoder().decode(Response.self, from: response.body)
        } catch {
            throw PostgresSyncError.invalidResponse(String(describing: error))
        }
    }

    private func sendAuthorized(url: URL, encoded: Data, forceRefresh: Bool) async throws -> HTTPResponse {
        let bearer = try await tokenProvider.bearerToken(forceRefresh: forceRefresh)
        guard !bearer.isEmpty else {
            throw PostgresSyncError.missingToken
        }
        let request = HTTPRequest(
            method: "POST",
            url: url,
            headers: [
                "Authorization": "Bearer \(bearer)",
                "Content-Type": "application/json",
                "Accept": "application/json",
            ],
            body: encoded
        )
        return try await client.send(request)
    }
}
