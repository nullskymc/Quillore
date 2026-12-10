import Foundation

public enum BlobStoreFactoryError: Error, Equatable, Sendable, CustomStringConvertible {
    case googleDriveNotSignedIn
    case unknownBackend(String)

    public var description: String {
        switch self {
        case .googleDriveNotSignedIn:
            return "未登录 Google Drive"
        case .unknownBackend(let name):
            return "Unknown blob backend: \(name)"
        }
    }
}

public enum BlobStoreFactory {
    /// `nil` when `activeBlobBackend` is unset. Google Drive never opens a browser here.
    public static func make(
        vaultRoot: URL,
        config: VaultBlobConfig,
        transport: any HTTPTransport,
        keychain: any KeychainStore
    ) async throws -> (any BlobStore)? {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        guard let backend = config.activeBlobBackend?.trimmingCharacters(in: .whitespacesAndNewlines), !backend.isEmpty else {
            return nil
        }
        switch backend {
        case "local":
            // Without a mirror directory, "local" means the files live only in this vault.
            guard let path = config.localBlobPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
                return nil
            }
            let directory = resolve(path, vaultRoot: vaultRoot)
            if VaultGuard.isProductionVault(url: directory) {
                throw BlobStoreError.refusedProductionVault(VaultGuard.productionVaultPath)
            }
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

    static func resolve(_ path: String, vaultRoot: URL) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        }
        return vaultRoot.appendingPathComponent(expanded, isDirectory: true).standardizedFileURL
    }
}
