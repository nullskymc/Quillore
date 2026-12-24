import AppKit
import Foundation
import QuilloreCore

struct LocalizedBridgeError: Error {
    var message: String
    var category: String
}

struct SearchQueryRequest: Sendable {
    var query: String
    var mode: String?
    var top: Int?
    var collectionKey: String?
    var tag: String?
    var year: Int?
    var yearSpec: String?

    init(_ params: [String: Any]) {
        query = params["query"] as? String ?? ""
        mode = params["mode"] as? String
        top = Self.int(params["top"])
        collectionKey = params["collectionKey"] as? String
        tag = params["tag"] as? String
        year = Self.int(params["year"])
        let rawSpec = (params["yearSpec"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        yearSpec = rawSpec.flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }
}

enum SearchBridge {
    static func query(_ request: SearchQueryRequest) async -> SettingsReply {
        guard let path = QuilloreVaultRoot.currentPath() else {
            return .failure(AppSearchError.noVault)
        }
        let mode = SearchMode(rawValue: request.mode ?? "") ?? .hybrid
        do {
            let response = try await QuilloreSearchService.shared.query(
                vaultRoot: URL(fileURLWithPath: path, isDirectory: true),
                query: request.query,
                mode: mode,
                top: request.top ?? 8,
                collectionKey: request.collectionKey,
                tag: request.tag,
                year: request.year,
                yearSpec: request.yearSpec
            )
            return .success(response)
        } catch {
            return .failure(error)
        }
    }
}

struct BlobDirectoryChoice: Encodable {
    var cancelled: Bool
    var path: String?
}

struct BlobSaveRequest: Sendable {
    var activeBlobBackend: String
    var cachePolicy: String
    var maxCacheGB: Double?
    var localBlobPath: String?
    var localBlobPathProvided: Bool
    var dismissLegacyLocalBlobPath: Bool
    var postgresSyncURL: String?
    var postgresSyncURLProvided: Bool
    var dismissLegacyPostgresSyncURL: Bool
    var postgresSyncToken: String?
    var clearPostgresToken: Bool

    init(_ params: [String: Any]) {
        activeBlobBackend = (params["activeBlobBackend"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "none"
        cachePolicy = (params["cachePolicy"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "full"
        maxCacheGB = Self.double(params["maxCacheGB"])
        localBlobPathProvided = params.keys.contains("localBlobPath")
        let path = (params["localBlobPath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        localBlobPath = path.flatMap { $0.isEmpty ? nil : $0 }
        dismissLegacyLocalBlobPath = (params["dismissLegacyLocalBlobPath"] as? Bool) ?? false
        postgresSyncURLProvided = params.keys.contains("postgresSyncURL")
        let pgURL = (params["postgresSyncURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        postgresSyncURL = pgURL.flatMap { $0.isEmpty ? nil : $0 }
        dismissLegacyPostgresSyncURL = (params["dismissLegacyPostgresSyncURL"] as? Bool) ?? false
        let pgToken = (params["postgresSyncToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        postgresSyncToken = pgToken.flatMap { $0.isEmpty ? nil : $0 }
        clearPostgresToken = (params["clearPostgresToken"] as? Bool) ?? false
    }

    private static func double(_ value: Any?) -> Double? {
        if value == nil || value is NSNull { return nil }
        if let number = value as? Double { return number }
        if let number = value as? Int { return Double(number) }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.doubleValue }
        if let text = value as? String, let number = Double(text) { return number }
        return nil
    }
}

struct BlobSettingsReply: Encodable, Sendable {
    var activeBlobBackend: String?
    var cachePolicy: String
    var maxCacheGB: Double
    var localBlobPath: String?
    var pendingLegacyLocalBlobPath: String?
    var postgresSyncURL: String?
    var pendingLegacyPostgresSyncURL: String?
    var postgresTokenConfigured: Bool
    var postgresAuthMode: String
}

struct PostgresSyncTestRequest: Sendable {
    var postgresSyncURL: String?
    var postgresSyncToken: String?

    init(_ params: [String: Any]) {
        let url = (params["postgresSyncURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        postgresSyncURL = url.flatMap { $0.isEmpty ? nil : $0 }
        let tok = (params["postgresSyncToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        postgresSyncToken = tok.flatMap { $0.isEmpty ? nil : $0 }
    }
}

struct PostgresSyncTestReply: Encodable, Sendable {
    var ok: Bool
    var schemaVersion: Int
    var latestSeq: Int64
    var serverTimeMs: Int64
    var userId: String?
    var authMode: String
}

struct GoogleClientRequest: Sendable {
    var clientId: String
    var clientSecret: String

    init(_ params: [String: Any]) {
        clientId = (params["clientId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        clientSecret = (params["clientSecret"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

enum BlobSettingsBridge {
    static func load() -> SettingsReply {
        guard let root = vault() else { return .failure(AppSearchError.noVault) }
        do {
            return .success(try reply(from: VaultBlobConfig.load(vaultRoot: root), vaultRoot: root))
        } catch {
            return .failure(error)
        }
    }

    static func save(_ request: BlobSaveRequest) -> SettingsReply {
        guard let root = vault() else { return .failure(AppSearchError.noVault) }
        let backend = request.activeBlobBackend
        guard ["none", "gdrive", "local"].contains(backend) else {
            return .failure(LocalizedBridgeError(message: "未知的附件存储方式", category: "invalidFormat"))
        }
        let policy = request.cachePolicy == "onDemand" ? "on_demand" : request.cachePolicy
        guard ["full", "on_demand"].contains(policy) else {
            return .failure(LocalizedBridgeError(message: "未知的缓存策略", category: "invalidFormat"))
        }
        if policy == "on_demand", let maxCache = request.maxCacheGB, maxCache < 0 {
            return .failure(LocalizedBridgeError(message: "缓存上限不能为负数", category: "invalidFormat"))
        }
        do {
            let keychain = QuilloreCredentials.production()
            let userConfig = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
            var activeEndpoint = try userConfig.resolvePostgresSyncURL(vaultRoot: root)
            if request.postgresSyncURLProvided {
                activeEndpoint = try userConfig.setPostgresSyncURL(request.postgresSyncURL)
            }
            if request.dismissLegacyPostgresSyncURL {
                try userConfig.dismissLegacyPostgresSyncURL(vaultRoot: root)
            }
            if request.clearPostgresToken {
                try PostgresSyncCredentials.deleteToken(forEndpoint: activeEndpoint, from: keychain)
            } else if let token = request.postgresSyncToken, !token.isEmpty {
                guard let targetEndpoint = activeEndpoint, !targetEndpoint.isEmpty else {
                    return .failure(LocalizedBridgeError(message: "请先填写 PostgreSQL 同步地址", category: "invalidFormat"))
                }
                try PostgresSyncCredentials.saveToken(token, forEndpoint: targetEndpoint, to: keychain)
            }
            if request.localBlobPathProvided {
                _ = try userConfig.setLocalBlobPath(backend == "local" ? request.localBlobPath : nil, forVaultRoot: root)
            }
            if request.dismissLegacyLocalBlobPath {
                try userConfig.dismissLegacyLocalBlobPath(vaultRoot: root)
            }
            let current = try VaultBlobConfig.load(vaultRoot: root)
            let settings = VaultBlobConfig(
                activeBlobBackend: backend == "none" ? nil : backend,
                cachePolicy: policy,
                maxCacheGB: request.maxCacheGB ?? current.maxCacheGB
            )
            try settings.save(vaultRoot: root)
            return .success(try reply(from: VaultBlobConfig.load(vaultRoot: root), vaultRoot: root))
        } catch {
            return .failure(error)
        }
    }

    static func testPostgres(_ request: PostgresSyncTestRequest) async -> SettingsReply {
        do {
            let keychain = QuilloreCredentials.production()
            let userConfig = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
            let savedURL: String?
            if let root = vault() {
                savedURL = try? userConfig.resolvePostgresSyncURL(vaultRoot: root)
            } else {
                savedURL = try? userConfig.postgresSyncURL()
            }
            guard let endpoint = request.postgresSyncURL ?? savedURL, !endpoint.isEmpty else {
                return .failure(LocalizedBridgeError(message: "请先填写 PostgreSQL 同步地址", category: "invalidFormat"))
            }
            guard let client = try await PostgresSyncClient.resolve(
                endpoint: endpoint,
                keychain: keychain,
                transport: URLSessionHTTPTransport(),
                manualTokenOverride: request.postgresSyncToken
            ) else {
                return .failure(LocalizedBridgeError(message: "请先登录 Google Drive 或填写 JWT Token", category: "invalidFormat"))
            }
            let status = try await client.status()
            return .success(PostgresSyncTestReply(
                ok: true,
                schemaVersion: status.schemaVersion,
                latestSeq: status.latestSeq,
                serverTimeMs: status.serverTimeMs,
                userId: status.userId,
                authMode: client.authMode
            ))
        } catch {
            return .failure(error)
        }
    }

    private static func reply(from config: VaultBlobConfig, vaultRoot: URL) throws -> BlobSettingsReply {
        let keychain = QuilloreCredentials.production()
        let userConfig = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
        let endpoint = try userConfig.resolvePostgresSyncURL(vaultRoot: vaultRoot)
        let pendingLegacy = try userConfig.pendingLegacyPostgresSyncURL(vaultRoot: vaultRoot)
        let localBlobPath = try userConfig.localBlobPath(forVaultRoot: vaultRoot)
        let pendingLegacyLocalBlob = try userConfig.pendingLegacyLocalBlobPath(vaultRoot: vaultRoot)
        let tokenSet = (try? PostgresSyncCredentials.loadToken(from: keychain, forEndpoint: endpoint)) != nil
        let hasGoogleRefresh = ((try? keychain.copyPassword(
            service: GoogleDriveBlobStore.keychainService,
            account: GoogleDriveKeychainAccount.refreshToken
        )) ?? "").isEmpty == false
        let authMode = hasGoogleRefresh ? "google" : (tokenSet ? "token" : "none")
        return BlobSettingsReply(
            activeBlobBackend: config.activeBlobBackend,
            cachePolicy: config.cachePolicy,
            maxCacheGB: config.maxCacheGB,
            localBlobPath: localBlobPath,
            pendingLegacyLocalBlobPath: pendingLegacyLocalBlob,
            postgresSyncURL: endpoint,
            pendingLegacyPostgresSyncURL: pendingLegacy,
            postgresTokenConfigured: tokenSet,
            postgresAuthMode: authMode
        )
    }

    private static func vault() -> URL? {
        guard let path = QuilloreVaultRoot.currentPath() else { return nil }
        let inspected = VaultInspector.inspect(path)
        guard inspected.isVault || inspected.exists else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}

struct GoogleDriveSettingsStatus: Encodable, Equatable {
    var state: String
    var rootFolderReady: Bool
    var maskedClientId: String?
    var maskedClientSecret: String?
    var clientMode: String
    var relayHost: String?
    var clientSecretSet: Bool
    var reloginRequired: Bool
    var email: String?
    var displayName: String?
}

enum GoogleDriveSettingsBridge {
    static func status() async -> SettingsReply {
        do {
            let keychain = QuilloreCredentials.production()
            var reply = try current(keychain: keychain)
            if reply.state == "signedIn" && (reply.email == nil || reply.email?.isEmpty == true) {
                if let resolved = try? GoogleDriveOAuth.resolve(keychain: keychain, service: service) {
                    let authenticator = GoogleDriveAuthenticator.production(
                        configuration: resolved.oauthConfiguration(),
                        transport: URLSessionHTTPTransport(),
                        openURL: { _ in }
                    )
                    let profile = await authenticator.fetchUserProfile()
                    reply.email = profile.email ?? reply.email
                    reply.displayName = profile.displayName ?? reply.displayName
                }
            }
            return .success(reply)
        } catch {
            return .failure(error)
        }
    }

    static func saveClient(_ request: GoogleClientRequest) -> SettingsReply {
        let clientID = request.clientId
        let secret = request.clientSecret
        guard !clientID.isEmpty else {
            return .failure(LocalizedBridgeError(message: "请填写 Client ID", category: "invalidFormat"))
        }
        do {
            let keychain = QuilloreCredentials.production()
            let update = try GoogleDriveOAuth.saveCustomClient(clientId: clientID, clientSecret: secret, keychain: keychain, service: service)
            var status = try current(keychain: keychain)
            status.reloginRequired = update.reloginRequired
            return .success(status)
        } catch GoogleDriveAuthError.missingClientID {
            return .failure(LocalizedBridgeError(message: "请填写 Client Secret", category: "invalidFormat"))
        } catch {
            return .failure(LocalizedBridgeError(message: "无法访问本机凭据", category: "unexpected"))
        }
    }

    static func clearClient() -> SettingsReply {
        do {
            let keychain = QuilloreCredentials.production()
            let update = try GoogleDriveOAuth.clearCustomClient(keychain: keychain, service: service)
            var status = try current(keychain: keychain)
            status.reloginRequired = update.reloginRequired
            return .success(status)
        } catch {
            return .failure(LocalizedBridgeError(message: "无法访问本机凭据", category: "unexpected"))
        }
    }

    static func login() async -> SettingsReply {
        do {
            _ = try await GoogleDriveLoginSession.shared.login()
            let keychain = QuilloreCredentials.production()
            // Best-effort profile cache
            if let resolved = try? GoogleDriveOAuth.resolve(keychain: keychain, service: service) {
                let authenticator = GoogleDriveAuthenticator.production(
                    configuration: resolved.oauthConfiguration(),
                    transport: URLSessionHTTPTransport(),
                    openURL: { _ in }
                )
                _ = await authenticator.fetchUserProfile()
            }
            // Auto-enable default cloud metadata sync (user-level config) + Google Drive attachments when not yet configured
            let userConfig = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
            if ((try? userConfig.postgresSyncURL()) ?? nil) == nil {
                try? userConfig.setPostgresSyncURL(PostgresSyncDefaults.defaultEndpoint)
            }
            if let path = QuilloreVaultRoot.currentPath() {
                let root = URL(fileURLWithPath: path, isDirectory: true)
                let inspected = VaultInspector.inspect(path)
                if inspected.isVault, var cfg = try? VaultBlobConfig.load(vaultRoot: root) {
                    if cfg.activeBlobBackend == nil || cfg.activeBlobBackend?.isEmpty == true {
                        cfg.activeBlobBackend = "gdrive"
                        cfg.cachePolicy = "on_demand"
                        try? cfg.save(vaultRoot: root)
                    }
                }
            }
            return .success(try current(keychain: keychain))
        } catch {
            return .failure(error)
        }
    }

    static func cancel() -> SettingsReply {
        MainActor.assumeIsolated {
            GoogleDriveLoginSession.shared.cancel()
        }
        return .success(CancelledLogin(cancelled: true))
    }

    static func logout() async -> SettingsReply {
        do {
            let keychain = QuilloreCredentials.production()
            let clientID = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientId) ?? ""
            let secret = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret)
            let resolved = try GoogleDriveOAuth.resolve(keychain: keychain, service: service)
            let authenticator = GoogleDriveAuthenticator.production(
                configuration: resolved.oauthConfiguration(),
                transport: URLSessionHTTPTransport(),
                openURL: { _ in }
            )
            try await authenticator.logout()
            if !clientID.isEmpty {
                try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.clientId, value: clientID)
            }
            if let secret, !secret.isEmpty {
                try keychain.setPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret, value: secret)
            }
            return .success(try current(keychain: keychain))
        } catch {
            return .failure(error)
        }
    }

    private static let service = GoogleDriveBlobStore.keychainService

    private static func current(keychain: any KeychainStore = QuilloreCredentials.production()) throws -> GoogleDriveSettingsStatus {
        let clientID = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientId) ?? ""
        let secret = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.clientSecret) ?? ""
        let refresh = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.refreshToken) ?? ""
        let root = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.rootFolderId) ?? ""
        let email = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.accountEmail)
        let displayName = try keychain.copyPassword(service: service, account: GoogleDriveKeychainAccount.accountName)
        let resolved = GoogleDriveOAuth.resolve(storedClientId: clientID, storedClientSecret: secret, explicit: .builtIn)
        let state = refresh.isEmpty ? "signedOut" : "signedIn"
        let relayHost = resolved.mode == .builtIn ? (resolved.tokenEndpoint.host ?? GoogleDriveOAuth.relayHost) : nil
        return GoogleDriveSettingsStatus(
            state: state,
            rootFolderReady: !root.isEmpty,
            maskedClientId: resolved.mode == .custom ? mask(clientID) : nil,
            maskedClientSecret: nil,
            clientMode: resolved.mode.rawValue,
            relayHost: relayHost,
            clientSecretSet: resolved.mode == .custom && !secret.isEmpty,
            reloginRequired: false,
            email: email.flatMap { $0.isEmpty ? nil : $0 },
            displayName: displayName.flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    /// Last four characters only. Short values stay fully hidden.
    private static func mask(_ value: String) -> String? {
        guard !value.isEmpty else { return nil }
        if value.count <= 4 { return "••••" }
        return "••••••••" + value.suffix(4)
    }
}

private struct CancelledLogin: Encodable {
    var cancelled: Bool
}

@MainActor
final class GoogleDriveLoginSession {
    static let shared = GoogleDriveLoginSession()

    private var continuation: CheckedContinuation<GoogleDriveLoginResult, Error>?
    private var task: Task<Void, Never>?

    func login() async throws -> GoogleDriveLoginResult {
        try await withCheckedThrowingContinuation { continuation in
            self.finish(.failure(CancellationError()))
            self.continuation = continuation
            self.task = Task {
                do {
                    let result = try await Task.detached { try await Self.perform() }.value
                    self.finish(.success(result))
                } catch {
                    self.finish(.failure(error))
                }
            }
        }
    }

    func cancel() {
        task?.cancel()
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<GoogleDriveLoginResult, Error>) {
        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(with: result)
    }

    nonisolated private static func perform() async throws -> GoogleDriveLoginResult {
        let keychain = QuilloreCredentials.production()
        let resolved = try GoogleDriveOAuth.resolve(keychain: keychain)
        let authenticator = GoogleDriveAuthenticator.production(
            configuration: resolved.oauthConfiguration(),
            transport: URLSessionHTTPTransport(),
            openURL: { url in
                guard url.scheme?.lowercased() == "https",
                      url.host?.lowercased() == "accounts.google.com",
                      url.user == nil
                else {
                    throw GoogleDriveAuthError.authorizationFailed(code: "host", description: "只打开 accounts.google.com")
                }
                let opened = await MainActor.run { NSWorkspace.shared.open(url) }
                guard opened else {
                    throw GoogleDriveAuthError.loopbackFailed("无法打开浏览器")
                }
            }
        )
        return try await authenticator.login()
    }
}

private final class ModelProgressRelay: @unchecked Sendable {
    nonisolated(unsafe) weak var bridge: QuilloreBridge?

    func send(_ event: ModelDownloadProgress) {
        let target = bridge
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                target?.emit(
                    name: "model.progress",
                    payload: [
                        "phase": event.phase,
                        "bytesCompleted": event.bytesCompleted,
                        "totalBytes": event.totalBytes,
                    ]
                )
            }
        }
    }
}

@MainActor
final class ModelDownloadCenter {
    static let shared = ModelDownloadCenter()

    private var activeTask: Task<SettingsReply, Never>?

    func install(urlString: String?, skipVerify: Bool, bridge: QuilloreBridge?) async -> SettingsReply {
        activeTask?.cancel()
        let relay = ModelProgressRelay()
        relay.bridge = bridge
        let task = Task { @MainActor in
            await self.runInstall(urlString: urlString, skipVerify: skipVerify, relay: relay)
        }
        activeTask = task
        let reply = await task.value
        activeTask = nil
        return reply
    }

    func cancel() -> SettingsReply {
        activeTask?.cancel()
        return .success(CancelledModelDownload(cancelled: true))
    }

    private func runInstall(urlString: String?, skipVerify: Bool, relay: ModelProgressRelay) async -> SettingsReply {
        let parsedURL: URL?
        if let raw = urlString?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            if raw.contains("://"), let url = URL(string: raw) {
                parsedURL = url
            } else {
                parsedURL = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
            }
        } else {
            parsedURL = nil
        }
        let expectedSHA = skipVerify ? nil : EmbeddingContract.defaultArchiveSHA256
        let reply = await Task.detached { () -> SettingsReply in
            do {
                let status = try await ModelInstaller.install(
                    from: parsedURL,
                    expectedSHA256: expectedSHA
                ) { event in
                    relay.send(event)
                }
                return .success(status)
            } catch let error as ModelInstallerError {
                let category = error == .cancelled ? "cancelled" : "unexpected"
                return .failure(LocalizedBridgeError(message: error.description, category: category))
            } catch is CancellationError {
                return .failure(LocalizedBridgeError(message: "已取消下载", category: "cancelled"))
            } catch {
                return .failure(error)
            }
        }.value
        if reply.ok {
            await QuilloreSearchService.shared.invalidateEmbedder()
        }
        return reply
    }
}

private struct CancelledModelDownload: Encodable {
    var cancelled: Bool
}

enum ModelBridge {
    static func status() -> SettingsReply {
        .success(ModelInstaller.status())
    }

    static func uninstall() async -> SettingsReply {
        let reply = await Task.detached { () -> SettingsReply in
            do {
                return .success(try ModelInstaller.uninstall())
            } catch {
                return .failure(error)
            }
        }.value
        if reply.ok {
            await QuilloreSearchService.shared.invalidateEmbedder()
        }
        return reply
    }
}

struct RemoteSearchClientSaveRequest: Sendable {
    var policy: String
    var url: String
    var timeoutSeconds: Double
    var token: String?
    var clearToken: Bool

    init(_ params: [String: Any]) {
        policy = (params["policy"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "off"
        url = (params["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let num = params["timeoutSeconds"] as? Double {
            timeoutSeconds = num
        } else if let num = params["timeoutSeconds"] as? Int {
            timeoutSeconds = Double(num)
        } else if let num = params["timeoutSeconds"] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            timeoutSeconds = num.doubleValue
        } else if let text = params["timeoutSeconds"] as? String, let parsed = Double(text) {
            timeoutSeconds = parsed
        } else {
            timeoutSeconds = RemoteSearchConfiguration.defaultTimeout
        }
        if let rawToken = params["token"] as? String {
            let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            token = trimmed.isEmpty ? nil : trimmed
        } else {
            token = nil
        }
        clearToken = (params["clearToken"] as? Bool) ?? false
    }
}

struct RemoteSearchHostEnableRequest: Sendable {
    var host: String
    var port: Int
    var idleTimeoutSeconds: Int

    init(_ params: [String: Any]) {
        let rawHost = (params["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0.0.0.0"
        host = rawHost.isEmpty ? "0.0.0.0" : rawHost
        if let value = params["port"] as? Int {
            port = value
        } else if let value = params["port"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() {
            port = value.intValue
        } else if let text = params["port"] as? String, let parsed = Int(text) {
            port = parsed
        } else {
            port = 7420
        }
        if let value = params["idleTimeoutSeconds"] as? Int {
            idleTimeoutSeconds = value
        } else if let value = params["idleTimeoutSeconds"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() {
            idleTimeoutSeconds = value.intValue
        } else if let text = params["idleTimeoutSeconds"] as? String, let parsed = Int(text) {
            idleTimeoutSeconds = parsed
        } else {
            idleTimeoutSeconds = 600
        }
    }
}

struct RemoteSearchClientSettingsSnapshot: Encodable, Sendable {
    var policy: String
    var url: String
    var timeoutSeconds: Double
    var tokenConfigured: Bool
    var maskedToken: String?
}

struct RemoteSearchSettingsSnapshot: Encodable, Sendable {
    var client: RemoteSearchClientSettingsSnapshot
    var host: ServeLaunchAgentStatus
}

struct RemoteSearchTestResult: Encodable, Sendable {
    var ok: Bool
    var authVerified: Bool
    var latencyMs: Int
    var message: String
    var health: RemoteSearchHealthz?
}

struct RemoteSearchTokenReply: Encodable, Sendable {
    var token: String
    var status: RemoteSearchSettingsSnapshot?
}

enum RemoteSearchSettingsBridge {
    static func status() async -> SettingsReply {
        do {
            return .success(try await buildSnapshot())
        } catch {
            return .failure(error)
        }
    }

    static func saveClient(_ request: RemoteSearchClientSaveRequest) async -> SettingsReply {
        guard let policy = RemoteSearchPolicy(rawValue: request.policy) else {
            return .failure(LocalizedBridgeError(message: "未知的远程检索策略", category: "invalidFormat"))
        }
        if policy == .remote || !request.url.isEmpty {
            guard let components = URLComponents(string: request.url),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = components.host,
                  !host.isEmpty
            else {
                return .failure(LocalizedBridgeError(message: "请填写有效的远程检索地址（例如 http://10.1.1.5:7420）", category: "invalidFormat"))
            }
        }
        guard request.timeoutSeconds.isFinite, request.timeoutSeconds >= 0.2, request.timeoutSeconds <= 60 else {
            return .failure(LocalizedBridgeError(message: "超时时间需在 0.2 到 60 秒之间", category: "invalidFormat"))
        }

        do {
            let store = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
            try store.setRemoteSearchSettings(RemoteSearchStoredSettings(
                url: request.url,
                policy: policy,
                timeoutSeconds: request.timeoutSeconds
            ))
            let credentials = QuilloreCredentials.production()
            if request.clearToken {
                try credentials.deletePassword(
                    service: RemoteSearchConfiguration.credentialService,
                    account: RemoteSearchConfiguration.credentialAccount
                )
            } else if let token = request.token {
                try credentials.setPassword(
                    service: RemoteSearchConfiguration.credentialService,
                    account: RemoteSearchConfiguration.credentialAccount,
                    value: token
                )
            }
            return .success(try await buildSnapshot())
        } catch {
            return .failure(error)
        }
    }

    static func testClient(_ request: RemoteSearchClientSaveRequest) async -> SettingsReply {
        let credentials = QuilloreCredentials.production()
        let resolvedURLString = !request.url.isEmpty
            ? request.url
            : ((try? QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory()).remoteSearchSettings()?.url) ?? "")
        guard let components = URLComponents(string: resolvedURLString),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              let endpointURL = components.url
        else {
            return .failure(LocalizedBridgeError(message: "请先填写有效的远程主机地址", category: "invalidFormat"))
        }

        let storedToken = try? credentials.copyPassword(
            service: RemoteSearchConfiguration.credentialService,
            account: RemoteSearchConfiguration.credentialAccount
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = request.token ?? storedToken ?? ""
        let timeout = max(0.2, min(60, request.timeoutSeconds))
        let config = RemoteSearchConfiguration(
            endpointURL: endpointURL,
            token: token,
            policy: .remote,
            timeout: timeout
        )
        let client = RemoteSearchClient(configuration: config)
        let started = Date()
        do {
            let health = try await client.healthz()
            let latency = max(0, Int(Date().timeIntervalSince(started) * 1000))
            if token.isEmpty {
                return .success(RemoteSearchTestResult(
                    ok: false,
                    authVerified: false,
                    latencyMs: latency,
                    message: "主机已连通（/healthz 正常），但尚未配置 Bearer Token。",
                    health: health
                ))
            }
            let rpcStart = Date()
            let rpcHealth = try await pingRPC(config: config)
            let rpcLatency = max(0, Int(Date().timeIntervalSince(rpcStart) * 1000))
            return .success(RemoteSearchTestResult(
                ok: true,
                authVerified: true,
                latencyMs: rpcLatency,
                message: "连接正常，Bearer Token 鉴权通过。",
                health: rpcHealth
            ))
        } catch let error as RemoteSearchError {
            let latency = max(0, Int(Date().timeIntervalSince(started) * 1000))
            let message: String
            switch error {
            case .unauthorized:
                message = "主机已连通，但 Bearer Token 鉴权失败（401）。"
            case .timeout:
                message = "连接远程主机超时（\(String(format: "%.1f", timeout))s）。"
            case .unreachable(let detail):
                message = "无法连接到远程主机：\(detail)"
            default:
                message = error.description
            }
            return .success(RemoteSearchTestResult(
                ok: false,
                authVerified: false,
                latencyMs: latency,
                message: message,
                health: nil
            ))
        } catch {
            let latency = max(0, Int(Date().timeIntervalSince(started) * 1000))
            return .success(RemoteSearchTestResult(
                ok: false,
                authVerified: false,
                latencyMs: latency,
                message: String(describing: error),
                health: nil
            ))
        }
    }

    static func enableHost(_ request: RemoteSearchHostEnableRequest) async -> SettingsReply {
        guard request.port >= 1 && request.port <= 65535 else {
            return .failure(LocalizedBridgeError(message: "端口号必须在 1 到 65535 之间", category: "invalidFormat"))
        }
        guard request.idleTimeoutSeconds >= 10 && request.idleTimeoutSeconds <= 86400 else {
            return .failure(LocalizedBridgeError(message: "闲置释放时间需在 10 到 86400 秒之间", category: "invalidFormat"))
        }
        guard let executablePath = resolveCLIExecutable() else {
            return .failure(LocalizedBridgeError(message: "找不到内置 quillore 可执行文件", category: "notFound"))
        }
        do {
            let config = ServeLaunchAgentConfig(
                host: request.host,
                port: UInt16(request.port),
                idleTimeoutSeconds: request.idleTimeoutSeconds,
                vaultPath: QuilloreVaultRoot.currentPath()
            )
            try ServeLaunchAgentManager.installAndStart(
                executablePath: executablePath,
                config: config,
                credentials: QuilloreCredentials.production()
            )
            try? await Task.sleep(for: .milliseconds(350))
            return .success(try await buildSnapshot())
        } catch {
            return .failure(error)
        }
    }

    static func disableHost() async -> SettingsReply {
        do {
            try ServeLaunchAgentManager.stopAndUninstall()
            return .success(try await buildSnapshot())
        } catch {
            return .failure(error)
        }
    }

    static func rotateToken() async -> SettingsReply {
        do {
            let token = try ServeLaunchAgentManager.ensureBearerToken(
                credentials: QuilloreCredentials.production(),
                rotate: true
            )
            ServeLaunchAgentManager.restartIfLoaded()
            try? await Task.sleep(for: .milliseconds(250))
            return .success(RemoteSearchTokenReply(token: token, status: try await buildSnapshot()))
        } catch {
            return .failure(error)
        }
    }

    static func copyToken() -> SettingsReply {
        do {
            let token = try ServeLaunchAgentManager.ensureBearerToken(
                credentials: QuilloreCredentials.production(),
                rotate: false
            )
            return .success(RemoteSearchTokenReply(token: token, status: nil))
        } catch {
            return .failure(error)
        }
    }

    private static func buildSnapshot() async throws -> RemoteSearchSettingsSnapshot {
        let store = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
        let stored = try store.remoteSearchSettings()
        let credentials = QuilloreCredentials.production()
        let token = try? credentials.copyPassword(
            service: RemoteSearchConfiguration.credentialService,
            account: RemoteSearchConfiguration.credentialAccount
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
        let client = RemoteSearchClientSettingsSnapshot(
            policy: stored?.policy.rawValue ?? RemoteSearchPolicy.off.rawValue,
            url: stored?.url ?? "",
            timeoutSeconds: stored?.timeoutSeconds ?? RemoteSearchConfiguration.defaultTimeout,
            tokenConfigured: token?.isEmpty == false,
            maskedToken: ServeLaunchAgentManager.maskToken(token)
        )
        let host = await ServeLaunchAgentManager.status(credentials: credentials)
        return RemoteSearchSettingsSnapshot(client: client, host: host)
    }

    private static func resolveCLIExecutable() -> String? {
        let installedAppCLI = "/Applications/Quillore.app/Contents/Helpers/quillore"
        let bundlePath = Bundle.main.bundleURL.path
        if (bundlePath.contains("/.derived-release/") || bundlePath.contains("/DerivedData/")),
           FileManager.default.isExecutableFile(atPath: installedAppCLI) {
            return installedAppCLI
        }
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/quillore").path
        if FileManager.default.isExecutableFile(atPath: bundled) {
            return bundled
        }
        if FileManager.default.isExecutableFile(atPath: installedAppCLI) {
            return installedAppCLI
        }
        let linked = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin/quillore")
            .resolvingSymlinksInPath()
            .path
        if FileManager.default.isExecutableFile(atPath: linked) {
            return linked
        }
        return nil
    }

    private static func pingRPC(config: RemoteSearchConfiguration) async throws -> RemoteSearchHealthz {
        let transport = URLSessionHTTPTransport(timeout: config.timeout, resourceTimeout: config.timeout)
        let body = try JSONEncoder().encode(JSONRPCRequest<RemoteSearchParams>(
            id: .string("settings-test"),
            method: "health.ping",
            params: nil
        ))
        let request = HTTPRequest(
            method: "POST",
            url: config.rpcURL,
            headers: [
                "Content-Type": "application/json",
                "Accept": "application/json",
                "Authorization": "Bearer \(config.token)",
            ],
            body: body
        )
        let response: HTTPResponse
        do {
            response = try await transport.send(request)
        } catch let error as URLError {
            if error.code == .timedOut { throw RemoteSearchError.timeout }
            throw RemoteSearchError.unreachable(error.localizedDescription)
        }
        if response.statusCode == 401 || response.statusCode == 403 {
            throw RemoteSearchError.unauthorized
        }
        guard response.statusCode == 200 else {
            let text = String(decoding: response.body, as: UTF8.self)
            throw RemoteSearchError.httpError(statusCode: response.statusCode, message: text)
        }
        let rpc = try JSONDecoder().decode(JSONRPCResponse<RemoteSearchHealthz>.self, from: response.body)
        if let err = rpc.error {
            throw RemoteSearchError.rpcError(code: err.code, message: err.message)
        }
        guard let result = rpc.result else {
            throw RemoteSearchError.invalidResponse("missing health.ping result")
        }
        return result
    }
}
