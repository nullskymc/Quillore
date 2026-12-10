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

    init(_ params: [String: Any]) {
        query = params["query"] as? String ?? ""
        mode = params["mode"] as? String
        top = Self.int(params["top"])
        collectionKey = params["collectionKey"] as? String
        tag = params["tag"] as? String
        year = Self.int(params["year"])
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
                year: request.year
            )
            return .success(response)
        } catch {
            return .failure(error)
        }
    }
}

enum SyncConflictBridge {
    static func list() -> SettingsReply {
        guard let root = vault() else { return .failure(SyncConflictError.vaultMissing) }
        do {
            return .success(try SyncConflicts.list(vaultRoot: root))
        } catch {
            return .failure(error)
        }
    }

    static func resolve(id: Int64, choice: String) async -> SettingsReply {
        guard let parsed = SyncConflictChoice(rawValue: choice) else {
            return .failure(LocalizedBridgeError(message: "未知的冲突处理方式", category: "invalidFormat"))
        }
        guard let root = vault() else { return .failure(SyncConflictError.vaultMissing) }
        do {
            let list = try SyncConflicts.resolve(vaultRoot: root, id: id, choice: parsed)
            DarwinVaultChangeNotifier().vaultDidChange()
            await BackgroundSync.shared.refreshCounts()
            return .success(list)
        } catch {
            return .failure(error)
        }
    }

    private static func vault() -> URL? {
        guard let path = QuilloreVaultRoot.currentPath() else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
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

    init(_ params: [String: Any]) {
        activeBlobBackend = (params["activeBlobBackend"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "none"
        cachePolicy = (params["cachePolicy"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "full"
        maxCacheGB = Self.double(params["maxCacheGB"])
        let path = (params["localBlobPath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        localBlobPath = path.flatMap { $0.isEmpty ? nil : $0 }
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
            return .success(try VaultBlobConfig.load(vaultRoot: root))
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
            let current = try VaultBlobConfig.load(vaultRoot: root)
            let settings = VaultBlobConfig(
                activeBlobBackend: backend == "none" ? nil : backend,
                cachePolicy: policy,
                maxCacheGB: request.maxCacheGB ?? current.maxCacheGB,
                localBlobPath: backend == "local" ? request.localBlobPath : nil
            )
            try settings.save(vaultRoot: root)
            return .success(try VaultBlobConfig.load(vaultRoot: root))
        } catch {
            return .failure(error)
        }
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
}

enum GoogleDriveSettingsBridge {
    static func status() -> SettingsReply {
        do {
            return .success(try current())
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
            return .success(try current())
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
            reloginRequired: false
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

enum FinderBridge {
    static func reveal(_ path: String) -> SettingsReply {
        guard let vault = QuilloreVaultRoot.currentPath() else {
            return .failure(AppSearchError.noVault)
        }
        let file = URL(fileURLWithPath: path).standardizedFileURL
        let root = URL(fileURLWithPath: vault, isDirectory: true).standardizedFileURL
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let name = file.lastPathComponent
        guard file.path.hasPrefix(prefix), name.hasPrefix("notes.conflict-"), file.pathExtension == "md" else {
            return .failure(LocalizedBridgeError(message: "只能显示文献库里的笔记冲突文件", category: "unexpected"))
        }
        guard FileManager.default.fileExists(atPath: file.path) else {
            return .failure(LocalizedBridgeError(message: "找不到冲突笔记文件", category: "notFound"))
        }
        NSWorkspace.shared.activateFileViewerSelecting([file])
        return .success(RevealedFile(revealed: true))
    }
}

private struct RevealedFile: Encodable {
    var revealed: Bool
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
