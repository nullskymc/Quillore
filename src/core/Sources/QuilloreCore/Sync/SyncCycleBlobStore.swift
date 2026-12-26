import Foundation

/// Sync-cycle wrapper around a `BlobStore` that caches `list(prefix:)` and `listNotes()`
/// results for the duration of one sync cycle and keeps cached entries coherent across
/// `put`, `move`, and `delete` mutations.
public final class SyncCycleBlobStore: BlobStore, @unchecked Sendable {
    public let base: any BlobStore
    private let lock = NSLock()
    private var listCache: [String: [BlobDescriptor]] = [:]
    private var notesCache: [BlobDescriptor]?

    public init(base: any BlobStore) {
        self.base = base
    }

    public var backendKind: String { base.backendKind }

    public func healthCheck() async throws {
        try await base.healthCheck()
    }

    public func stat(objectKey: String, providerId: String?) async throws -> BlobDescriptor? {
        try await base.stat(objectKey: objectKey, providerId: providerId)
    }

    public func put(
        localURL: URL,
        objectKey: String,
        contentType: String,
        sha256: String,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> BlobDescriptor {
        try await put(
            localURL: localURL,
            objectKey: objectKey,
            contentType: contentType,
            sha256: sha256,
            expectedSizeBytes: nil,
            onProgress: onProgress
        )
    }

    public func put(
        localURL: URL,
        objectKey: String,
        contentType: String,
        sha256: String,
        expectedSizeBytes: Int64?,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> BlobDescriptor {
        let descriptor = try await base.put(
            localURL: localURL,
            objectKey: objectKey,
            contentType: contentType,
            sha256: sha256,
            expectedSizeBytes: expectedSizeBytes,
            onProgress: onProgress
        )
        recordPut(descriptor)
        return descriptor
    }

    public func get(
        objectKey: String,
        providerId: String?,
        to localURL: URL,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> BlobDescriptor {
        try await base.get(objectKey: objectKey, providerId: providerId, to: localURL, onProgress: onProgress)
    }

    public func move(from oldKey: String, providerId: String?, to newKey: String) async throws -> BlobDescriptor {
        let descriptor = try await base.move(from: oldKey, providerId: providerId, to: newKey)
        recordMove(from: oldKey, providerId: providerId, to: descriptor)
        return descriptor
    }

    public func delete(objectKey: String, providerId: String?) async throws {
        try await base.delete(objectKey: objectKey, providerId: providerId)
        recordDelete(objectKey: objectKey, providerId: providerId)
    }

    public func list(prefix: String) async throws -> [BlobDescriptor] {
        if let cached = cachedList(prefix: prefix) {
            return cached
        }
        let fetched = try await base.list(prefix: prefix)
        storeList(fetched, forPrefix: prefix)
        return fetched
    }

    public func listNotes() async throws -> [BlobDescriptor] {
        if let cached = cachedNotes() {
            return cached
        }
        let fetched = try await base.listNotes()
        storeNotes(fetched)
        return fetched
    }

    // MARK: - Synchronous Cache Helpers (NSLock never held across await)

    private func cachedList(prefix: String) -> [BlobDescriptor]? {
        lock.lock()
        defer { lock.unlock() }
        if let exact = listCache[prefix] {
            return exact
        }
        // If a broader parent prefix (e.g. "_sync/") is already cached, derive narrower sub-prefixes (e.g. "_sync/ops/").
        for (cachedPrefix, entries) in listCache {
            if cachedPrefix.isEmpty || prefix.hasPrefix(cachedPrefix) {
                return entries.filter { $0.objectKey.hasPrefix(prefix) }
            }
        }
        return nil
    }

    private func storeList(_ entries: [BlobDescriptor], forPrefix prefix: String) {
        lock.lock()
        listCache[prefix] = entries.sorted { $0.objectKey < $1.objectKey }
        lock.unlock()
    }

    private func cachedNotes() -> [BlobDescriptor]? {
        lock.lock()
        defer { lock.unlock() }
        if let notesCache {
            return notesCache
        }
        if let libraryEntries = listCache["library/"] {
            let notes = libraryEntries.filter { $0.objectKey.hasSuffix("/notes.md") }
            notesCache = notes
            return notes
        }
        return nil
    }

    private func storeNotes(_ entries: [BlobDescriptor]) {
        lock.lock()
        notesCache = entries.sorted { $0.objectKey < $1.objectKey }
        lock.unlock()
    }

    private func recordPut(_ descriptor: BlobDescriptor) {
        lock.lock()
        defer { lock.unlock() }
        for prefix in listCache.keys where prefix.isEmpty || descriptor.objectKey.hasPrefix(prefix) {
            var entries = listCache[prefix] ?? []
            upsert(descriptor, in: &entries)
            listCache[prefix] = entries
        }
        if var notes = notesCache, Self.isNoteObjectKey(descriptor.objectKey) {
            upsert(descriptor, in: &notes)
            notesCache = notes
        }
    }

    private func recordMove(from oldKey: String, providerId: String?, to descriptor: BlobDescriptor) {
        lock.lock()
        defer { lock.unlock() }
        for prefix in listCache.keys {
            var entries = listCache[prefix] ?? []
            remove(objectKey: oldKey, providerId: providerId, from: &entries)
            if prefix.isEmpty || descriptor.objectKey.hasPrefix(prefix) {
                upsert(descriptor, in: &entries)
            }
            listCache[prefix] = entries
        }
        if var notes = notesCache {
            remove(objectKey: oldKey, providerId: providerId, from: &notes)
            if Self.isNoteObjectKey(descriptor.objectKey) {
                upsert(descriptor, in: &notes)
            }
            notesCache = notes
        }
    }

    private func recordDelete(objectKey: String, providerId: String?) {
        lock.lock()
        defer { lock.unlock() }
        for prefix in listCache.keys {
            var entries = listCache[prefix] ?? []
            remove(objectKey: objectKey, providerId: providerId, from: &entries)
            listCache[prefix] = entries
        }
        if var notes = notesCache {
            remove(objectKey: objectKey, providerId: providerId, from: &notes)
            notesCache = notes
        }
    }

    private func upsert(_ descriptor: BlobDescriptor, in entries: inout [BlobDescriptor]) {
        entries.removeAll { $0.objectKey == descriptor.objectKey }
        entries.append(descriptor)
        entries.sort { $0.objectKey < $1.objectKey }
    }

    private func remove(objectKey: String, providerId: String?, from entries: inout [BlobDescriptor]) {
        entries.removeAll { entry in
            if entry.objectKey == objectKey {
                return true
            }
            if let providerId, !providerId.isEmpty, entry.providerId == providerId {
                return true
            }
            return false
        }
    }

    private static func isNoteObjectKey(_ objectKey: String) -> Bool {
        objectKey.hasPrefix("library/") && objectKey.hasSuffix("/notes.md")
    }
}
