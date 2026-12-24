import Foundation

/// Content-addressed blob directory. Files are stored by SHA-256, and the logical
/// object key lives only in `index.json`, so a vault path is never created as a filesystem path.
public final class LocalBlobStore: BlobStore, @unchecked Sendable {
    public let backendKind = "local"
    public let directory: URL
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(directory: URL) throws {
        if VaultGuard.isProductionVault(url: directory) {
            throw BlobStoreError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        try BlobStoreFactory.rejectSymlinkPath(directory)
        let standardized = directory.standardizedFileURL
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            throw BlobStoreError.notADirectory(standardized.path)
        }
        self.directory = standardized
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        self.decoder = decoder
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: objectsDirectory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: indexURL.path) {
            try saveUnlocked(LocalBlobIndex(records: []))
        }
    }

    public func healthCheck() async throws {
        try healthCheckSynchronously()
    }

    public func stat(objectKey: String, providerId: String?) async throws -> BlobDescriptor? {
        try statSynchronously(objectKey: objectKey)
    }

    public func put(
        localURL: URL,
        objectKey: String,
        contentType: String,
        sha256: String,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> BlobDescriptor {
        let descriptor = try putSynchronously(
            localURL: localURL,
            objectKey: objectKey,
            contentType: contentType,
            sha256: sha256
        )
        onProgress?(BlobTransferProgress(bytesCompleted: descriptor.sizeBytes, totalBytes: descriptor.sizeBytes))
        return descriptor
    }

    public func get(
        objectKey: String,
        providerId: String?,
        to localURL: URL,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> BlobDescriptor {
        let descriptor = try getSynchronously(objectKey: objectKey, to: localURL)
        onProgress?(BlobTransferProgress(bytesCompleted: descriptor.sizeBytes, totalBytes: descriptor.sizeBytes))
        return descriptor
    }

    public func move(from oldKey: String, providerId: String?, to newKey: String) async throws -> BlobDescriptor {
        try moveSynchronously(from: oldKey, to: newKey)
    }

    public func delete(objectKey: String, providerId: String?) async throws {
        try deleteSynchronously(objectKey: objectKey)
    }

    public func list(prefix: String) async throws -> [BlobDescriptor] {
        try listSynchronously(prefix: prefix)
    }

    public func healthCheckSynchronously() throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw BlobStoreError.notADirectory(directory.path)
        }
        lock.lock()
        defer { lock.unlock() }
        _ = try loadIndex()
    }

    public func listSynchronously(prefix: String) throws -> [BlobDescriptor] {
        lock.lock()
        defer { lock.unlock() }
        let index = try loadIndex()
        return index.records
            .filter { prefix.isEmpty || $0.objectKey.hasPrefix(prefix) }
            .sorted { $0.objectKey < $1.objectKey }
            .map(descriptor)
    }

    func statSynchronously(objectKey: String) throws -> BlobDescriptor? {
        try BlobObjectKey.validate(objectKey)
        lock.lock()
        defer { lock.unlock() }
        let index = try loadIndex()
        return index.records.first { $0.objectKey == objectKey }.map(descriptor)
    }

    func putSynchronously(
        localURL: URL,
        objectKey: String,
        contentType: String,
        sha256: String
    ) throws -> BlobDescriptor {
        try BlobObjectKey.validate(objectKey)
        let digest = try ContentHash.sha256Hex(file: localURL)
        guard digest.caseInsensitiveCompare(sha256) == .orderedSame else {
            throw BlobStoreError.checksumMismatch(objectKey: objectKey, expected: sha256.lowercased(), actual: digest)
        }
        let normalized = digest.lowercased()
        lock.lock()
        defer { lock.unlock() }
        var index = try loadIndex()
        if let existing = index.records.first(where: { $0.objectKey == objectKey }), existing.sha256 == normalized {
            return descriptor(existing)
        }
        let objectURL = objectsDirectory.appendingPathComponent(normalized)
        if !FileManager.default.fileExists(atPath: objectURL.path) {
            do {
                try FileManager.default.copyItem(at: localURL, to: objectURL)
            } catch {
                if !FileManager.default.fileExists(atPath: objectURL.path) {
                    throw BlobStoreError.io(error.localizedDescription)
                }
            }
        }
        let size = try fileSize(objectURL)
        let record = LocalBlobRecord(
            objectKey: objectKey,
            sha256: normalized,
            sizeBytes: size,
            contentType: contentType,
            modifiedAt: Date()
        )
        let previous = index.records.first { $0.objectKey == objectKey }?.sha256
        index.records.removeAll { $0.objectKey == objectKey }
        index.records.append(record)
        try saveUnlocked(index)
        if let previous, previous != normalized {
            try deleteObjectIfUnreferenced(previous, index: index)
        }
        return descriptor(record)
    }

    func getSynchronously(objectKey: String, to localURL: URL) throws -> BlobDescriptor {
        try BlobObjectKey.validate(objectKey)
        if VaultGuard.isProductionVault(url: localURL) || VaultGuard.isProductionVault(url: localURL.deletingLastPathComponent()) {
            throw BlobStoreError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        let record: LocalBlobRecord
        let source: URL
        do {
            lock.lock()
            defer { lock.unlock() }
            let index = try loadIndex()
            guard let found = index.records.first(where: { $0.objectKey == objectKey }) else {
                throw BlobStoreError.objectNotFound(objectKey: objectKey)
            }
            record = found
            source = objectsDirectory.appendingPathComponent(found.sha256)
        }
        let parent = localURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let partial = parent.appendingPathComponent(".\(localURL.lastPathComponent).\(UUID().uuidString).partial")
        do {
            if FileManager.default.fileExists(atPath: partial.path) {
                try FileManager.default.removeItem(at: partial)
            }
            try FileManager.default.copyItem(at: source, to: partial)
            if FileManager.default.fileExists(atPath: localURL.path) {
                _ = try FileManager.default.replaceItemAt(localURL, withItemAt: partial)
            } else {
                try FileManager.default.moveItem(at: partial, to: localURL)
            }
        } catch let error as BlobStoreError {
            throw error
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw BlobStoreError.io(error.localizedDescription)
        }
        let actual = try ContentHash.sha256Hex(file: localURL)
        guard actual == record.sha256 else {
            throw BlobStoreError.checksumMismatch(objectKey: objectKey, expected: record.sha256, actual: actual)
        }
        return descriptor(record)
    }

    func deleteSynchronously(objectKey: String) throws {
        try BlobObjectKey.validate(objectKey)
        lock.lock()
        defer { lock.unlock() }
        var index = try loadIndex()
        guard let record = index.records.first(where: { $0.objectKey == objectKey }) else {
            return
        }
        index.records.removeAll { $0.objectKey == objectKey }
        try saveUnlocked(index)
        try deleteObjectIfUnreferenced(record.sha256, index: index)
    }

    func moveSynchronously(from oldKey: String, to newKey: String) throws -> BlobDescriptor {
        try BlobObjectKey.validate(oldKey)
        try BlobObjectKey.validate(newKey)
        lock.lock()
        defer { lock.unlock() }
        var index = try loadIndex()
        guard let record = index.records.first(where: { $0.objectKey == oldKey }) else {
            throw BlobStoreError.objectNotFound(objectKey: oldKey)
        }
        if oldKey == newKey {
            return descriptor(record)
        }
        index.records.removeAll { $0.objectKey == newKey || $0.objectKey == oldKey }
        var moved = record
        moved.objectKey = newKey
        moved.modifiedAt = Date()
        index.records.append(moved)
        try saveUnlocked(index)
        return descriptor(moved)
    }

    public var objectsDirectoryURL: URL { objectsDirectory }

    private var objectsDirectory: URL {
        directory.appendingPathComponent("objects", isDirectory: true)
    }

    private var indexURL: URL {
        directory.appendingPathComponent("index.json")
    }

    private func loadIndex() throws -> LocalBlobIndex {
        do {
            let data = try Data(contentsOf: indexURL)
            return try decoder.decode(LocalBlobIndex.self, from: data)
        } catch {
            throw BlobStoreError.io("Unable to read blob index: \(error.localizedDescription)")
        }
    }

    private func saveUnlocked(_ index: LocalBlobIndex) throws {
        let data: Data
        do {
            data = try encoder.encode(index)
        } catch {
            throw BlobStoreError.io(error.localizedDescription)
        }
        let temporary = directory.appendingPathComponent("index.json.\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporary, options: .atomic)
            if FileManager.default.fileExists(atPath: indexURL.path) {
                _ = try FileManager.default.replaceItemAt(indexURL, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: indexURL)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw BlobStoreError.io(error.localizedDescription)
        }
    }

    private func deleteObjectIfUnreferenced(_ sha256: String, index: LocalBlobIndex) throws {
        guard !index.records.contains(where: { $0.sha256 == sha256 }) else { return }
        let url = objectsDirectory.appendingPathComponent(sha256)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func fileSize(_ url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }

    private func descriptor(_ record: LocalBlobRecord) -> BlobDescriptor {
        BlobDescriptor(
            objectKey: record.objectKey,
            sizeBytes: record.sizeBytes,
            etag: record.sha256,
            sha256: record.sha256,
            providerId: nil,
            modifiedAt: record.modifiedAt
        )
    }
}

private struct LocalBlobIndex: Codable {
    var records: [LocalBlobRecord]
}

private struct LocalBlobRecord: Codable {
    var objectKey: String
    var sha256: String
    var sizeBytes: Int64
    var contentType: String
    var modifiedAt: Date
}
