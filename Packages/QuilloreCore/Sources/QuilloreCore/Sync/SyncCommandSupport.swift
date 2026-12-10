import Foundation

public enum SyncCommandError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    case refusedProductionVault(String)
    case pathDoesNotExist(String)
    case notADirectory(String)
    case metadataSourceNotConfigured

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .refusedProductionVault(let path):
            return "Refusing to create \(path)"
        case .pathDoesNotExist(let path):
            return "Path does not exist: \(path)"
        case .notADirectory(let path):
            return "Path is not a directory: \(path)"
        case .metadataSourceNotConfigured:
            return "metadata source not configured"
        }
    }
}

public struct SyncLocalReport: Equatable, Sendable {
    public let backend: String
    public let objectCount: Int
    public let path: String

    public init(backend: String, objectCount: Int, path: String) {
        self.backend = backend
        self.objectCount = objectCount
        self.path = path
    }
}

/// Offline `sync` / `doctor` behavior for a local blob directory. Cloud metadata and arXiv are not contacted.
public enum SyncLocalOperations {
    public static func sync(path: String) throws -> SyncLocalReport {
        try inspect(path: path)
    }

    public static func doctor(path: String) throws -> SyncLocalReport {
        try inspect(path: path)
    }

    public static func existingDirectory(path: String) throws -> URL {
        if VaultGuard.isProductionVault(path: path) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw SyncCommandError.pathDoesNotExist(url.path)
        }
        guard isDirectory.boolValue else {
            throw SyncCommandError.notADirectory(url.path)
        }
        return url
    }

    private static func inspect(path: String) throws -> SyncLocalReport {
        let url = try existingDirectory(path: path)
        let store = try LocalBlobStore(directory: url)
        try store.healthCheckSynchronously()
        let count = try store.listSynchronously(prefix: "").count
        return SyncLocalReport(backend: store.backendKind, objectCount: count, path: url.path)
    }
}
