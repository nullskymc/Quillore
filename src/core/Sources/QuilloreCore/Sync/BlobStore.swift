import CryptoKit
import Foundation

/// Development guard for `/Volumes/Data/QuilloreVault`.
///
/// Off unless `QUILLORE_GUARD_PRODUCTION_VAULT=1` or a test sets `isEnabled`.
/// `withEnabled` holds the flag for the duration of `body` and restores it, so
/// tests can turn the guard on without racing each other.
public enum VaultGuard {
    public static let productionVaultPath = "/Volumes/Data/QuilloreVault"

    private static let lock = NSRecursiveLock()
    nonisolated(unsafe) private static var enabledOverride: Bool?

    public static var isEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            if let enabledOverride { return enabledOverride }
            return ProcessInfo.processInfo.environment["QUILLORE_GUARD_PRODUCTION_VAULT"] == "1"
        }
        set {
            lock.lock()
            enabledOverride = newValue
            lock.unlock()
        }
    }

    public static func withEnabled<T>(_ enabled: Bool, _ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        let previous = enabledOverride
        enabledOverride = enabled
        defer { enabledOverride = previous }
        return try body()
    }

    public static func standardized(path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
    }

    public static func standardized(url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    public static func isProductionVault(path: String) -> Bool {
        guard isEnabled else { return false }
        return containsProductionVault(standardized(path: path))
    }

    public static func isProductionVault(url: URL) -> Bool {
        guard isEnabled else { return false }
        return containsProductionVault(standardized(url: url))
    }

    private static func containsProductionVault(_ path: String) -> Bool {
        let forbidden = standardized(path: productionVaultPath)
        return path == forbidden || path.hasPrefix(forbidden + "/")
    }
}

public enum BlobStoreError: Error, Equatable, Sendable, CustomStringConvertible {
    case objectNotFound(objectKey: String)
    case checksumMismatch(objectKey: String, expected: String, actual: String)
    case invalidObjectKey(String)
    case refusedProductionVault(String)
    case notADirectory(String)
    case unauthorized(String)
    case unexpectedStatus(backend: String, status: Int, detail: String)
    case missingUploadLocation
    case io(String)

    public var description: String {
        switch self {
        case .objectNotFound(let objectKey):
            return "Blob not found: \(objectKey)"
        case .checksumMismatch(let objectKey, let expected, let actual):
            return "Checksum mismatch for \(objectKey): expected \(expected), got \(actual)"
        case .invalidObjectKey(let key):
            return "Invalid blob key: \(key)"
        case .refusedProductionVault(let path):
            return "Refusing to create \(path)"
        case .notADirectory(let path):
            return "Blob store path is not a directory: \(path)"
        case .unauthorized(let backend):
            return "\(backend) rejected the credentials"
        case .unexpectedStatus(let backend, let status, let detail):
            return "\(backend) returned HTTP \(status): \(detail)"
        case .missingUploadLocation:
            return "Resumable upload response did not include a Location"
        case .io(let message):
            return message
        }
    }
}

public enum BlobBackendConfigurationError: Error, Equatable, Sendable, CustomStringConvertible {
    case missingCredentials(backend: String, field: String)

    public var description: String {
        switch self {
        case .missingCredentials(let backend, let field):
            return "Missing \(backend) credential: \(field)"
        }
    }
}

/// Logical blob identity. `objectKey` is the vault-relative key from the storage doc,
/// such as `library/<folder>/paper.pdf`, or a content hash. It is not an absolute path.
public struct BlobDescriptor: Sendable, Codable, Equatable {
    public let objectKey: String
    public let sizeBytes: Int64
    public let etag: String?
    public let sha256: String?
    public let providerId: String?
    public let modifiedAt: Date?

    public init(
        objectKey: String,
        sizeBytes: Int64,
        etag: String?,
        sha256: String?,
        providerId: String?,
        modifiedAt: Date?
    ) {
        self.objectKey = objectKey
        self.sizeBytes = sizeBytes
        self.etag = etag
        self.sha256 = sha256
        self.providerId = providerId
        self.modifiedAt = modifiedAt
    }
}

public struct BlobTransferProgress: Sendable, Equatable {
    public let bytesCompleted: Int64
    public let totalBytes: Int64

    public init(bytesCompleted: Int64, totalBytes: Int64) {
        self.bytesCompleted = bytesCompleted
        self.totalBytes = totalBytes
    }
}

public protocol BlobStore: Sendable {
    var backendKind: String { get }

    func healthCheck() async throws

    /// Head metadata. A missing object is `nil`, not an error.
    func stat(objectKey: String, providerId: String?) async throws -> BlobDescriptor?

    func put(
        localURL: URL,
        objectKey: String,
        contentType: String,
        sha256: String,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> BlobDescriptor

    func put(
        localURL: URL,
        objectKey: String,
        contentType: String,
        sha256: String,
        expectedSizeBytes: Int64?,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> BlobDescriptor

    func get(
        objectKey: String,
        providerId: String?,
        to localURL: URL,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> BlobDescriptor

    func move(from oldKey: String, providerId: String?, to newKey: String) async throws -> BlobDescriptor

    func delete(objectKey: String, providerId: String?) async throws

    func list(prefix: String) async throws -> [BlobDescriptor]

    /// Lists `library/**/notes.md` blobs. Backends such as Google Drive can override this
    /// with targeted server-side name filtering instead of scanning the entire `library/` tree.
    func listNotes() async throws -> [BlobDescriptor]
}

extension BlobStore {
    /// Alias for `stat`. The storage doc names this operation `stat`; callers that say head use this.
    public func head(objectKey: String, providerId: String?) async throws -> BlobDescriptor? {
        try await stat(objectKey: objectKey, providerId: providerId)
    }

    public func put(
        localURL: URL,
        objectKey: String,
        contentType: String,
        sha256: String,
        expectedSizeBytes: Int64?,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> BlobDescriptor {
        try await put(
            localURL: localURL,
            objectKey: objectKey,
            contentType: contentType,
            sha256: sha256,
            onProgress: onProgress
        )
    }

    public func listNotes() async throws -> [BlobDescriptor] {
        try await list(prefix: "library/").filter { $0.objectKey.hasSuffix("/notes.md") }
    }
}

enum BlobObjectKey {
    static func validate(_ key: String) throws {
        if key.isEmpty || key.contains("\0") || key.contains("\\") || key.contains("..") || key.hasPrefix("/") {
            throw BlobStoreError.invalidObjectKey(key)
        }
        if VaultGuard.isProductionVault(path: key) || (VaultGuard.isEnabled && key.hasPrefix("Volumes/Data/QuilloreVault")) {
            throw BlobStoreError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
    }
}

public enum ContentHash {
    private static let observerLock = NSLock()
    nonisolated(unsafe) private static var fileHashObserver: (@Sendable (URL, Int64) -> Void)?

    static func setFileHashObserver(_ observer: (@Sendable (URL, Int64) -> Void)?) {
        observerLock.lock()
        fileHashObserver = observer
        observerLock.unlock()
    }

    public static func sha256Hex(data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(file url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var totalBytes: Int64 = 0
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024)
            guard let chunk, !chunk.isEmpty else { break }
            totalBytes += Int64(chunk.count)
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        notifyFileHash(url: url, bytes: totalBytes)
        return digest
    }

    static func notifyFileHash(url: URL, bytes: Int64) {
        observerLock.lock()
        let observer = fileHashObserver
        observerLock.unlock()
        observer?(url, bytes)
    }
}

func truncateDetail(_ data: Data, limit: Int = 180) -> String {
    let text = String(decoding: data.prefix(limit), as: UTF8.self)
        .replacingOccurrences(of: "\n", with: " ")
    return text
}
