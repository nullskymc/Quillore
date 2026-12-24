import Foundation

public enum BlobStoreFactoryError: Error, Equatable, Sendable, CustomStringConvertible {
    case googleDriveNotSignedIn
    case unknownBackend(String)
    case invalidLocalBlobPath(String)

    public var description: String {
        switch self {
        case .googleDriveNotSignedIn:
            return "未登录 Google Drive"
        case .unknownBackend(let name):
            return "Unknown blob backend: \(name)"
        case .invalidLocalBlobPath(let reason):
            return "Invalid local blob path: \(reason)"
        }
    }
}

public enum BlobStoreFactory {
    /// `nil` when `activeBlobBackend` is unset. Google Drive never opens a browser here.
    public static func make(
        vaultRoot: URL,
        config: VaultBlobConfig,
        transport: any HTTPTransport,
        keychain: any KeychainStore,
        userConfigDirectory: URL = QuilloreUserConfigStore.defaultDirectory()
    ) async throws -> (any BlobStore)? {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        guard let backend = config.activeBlobBackend?.trimmingCharacters(in: .whitespacesAndNewlines), !backend.isEmpty else {
            return nil
        }
        switch backend {
        case "local":
            // Never auto-adopt localBlobPath from untrusted vault config.json; require a
            // user-approved path stored in user-local configuration for this vault.
            let userConfig = QuilloreUserConfigStore(directory: userConfigDirectory)
            guard let path = try userConfig.localBlobPath(forVaultRoot: vaultRoot) else {
                return nil
            }
            let directory = try resolve(path, vaultRoot: vaultRoot)
            return try LocalBlobStore(directory: directory)
        case "gdrive":
            return try await makeGoogleDrive(transport: transport, keychain: keychain)
        case "s3":
            return try S3BlobStore.production(keychain: keychain, transport: transport)
        default:
            throw BlobStoreFactoryError.unknownBackend(backend)
        }
    }

    private static func makeGoogleDrive(transport: any HTTPTransport, keychain: any KeychainStore) async throws -> GoogleDriveBlobStore {
        let resolved = try GoogleDriveOAuth.resolve(keychain: keychain)
        let authenticator = GoogleDriveAuthenticator(
            configuration: resolved.oauthConfiguration(),
            keychain: keychain,
            transport: transport,
            openURL: { _ in
                throw BlobStoreFactoryError.googleDriveNotSignedIn
            }
        )
        let status = try await authenticator.status()
        guard status.hasRefreshToken else {
            throw BlobStoreFactoryError.googleDriveNotSignedIn
        }
        return try await authenticator.makeBlobStore(transport: transport)
    }

    public static func validateLocalBlobPath(_ path: String) throws -> URL {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw BlobStoreFactoryError.invalidLocalBlobPath("Local blob path is required.")
        }
        if trimmed.hasPrefix("//") || trimmed.hasPrefix("\\\\") {
            throw BlobStoreFactoryError.invalidLocalBlobPath("UNC or network share paths are not allowed.")
        }
        guard trimmed.hasPrefix("/") else {
            throw BlobStoreFactoryError.invalidLocalBlobPath("Local blob path must be an absolute path.")
        }
        if trimmed.split(separator: "/").contains("..") {
            throw BlobStoreFactoryError.invalidLocalBlobPath("Local blob path cannot contain parent traversal ('..').")
        }
        let url = URL(fileURLWithPath: trimmed, isDirectory: true).standardizedFileURL
        if VaultGuard.isProductionVault(url: url) {
            throw BlobStoreError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            throw BlobStoreError.notADirectory(url.path)
        }
        try rejectSymlinkPath(url)
        return url
    }

    static func resolve(_ path: String, vaultRoot: URL) throws -> URL {
        _ = vaultRoot
        return try validateLocalBlobPath(path)
    }

    static func rejectSymlinkPath(_ url: URL) throws {
        let standardized = url.standardizedFileURL
        let targetPath = standardized.path
        var current = standardized
        while true {
            let currentPath = current.path
            let isTarget = currentPath == targetPath
            let isSystemAliasAncestor = !isTarget && (currentPath == "/var" || currentPath == "/tmp")
            if !isSystemAliasAncestor {
                if (try? FileManager.default.destinationOfSymbolicLink(atPath: currentPath)) != nil {
                    throw BlobStoreFactoryError.invalidLocalBlobPath("Local blob path cannot be or traverse a symbolic link.")
                }
            }
            if currentPath == "/" {
                break
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == currentPath {
                break
            }
            current = parent
        }
    }
}
