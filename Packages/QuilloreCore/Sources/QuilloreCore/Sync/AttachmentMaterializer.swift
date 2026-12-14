import Foundation

/// Downloads one attachment into the vault. Concurrent callers for the same key share one transfer.
public actor AttachmentMaterializer: PDFMissingFileResolver {
    private let vaultRoot: URL
    /// `nil` when the vault has no blob backend; Zotero-stored files still download, and stay local.
    private let store: (any BlobStore)?
    private let zoteroAuth: (any ZoteroAuthProvider)?
    private let transport: any HTTPTransport
    private var inflight: [String: InflightDownload] = [:]

    public init(
        vaultRoot: URL,
        store: (any BlobStore)?,
        zoteroAuth: (any ZoteroAuthProvider)?,
        transport: any HTTPTransport
    ) {
        self.vaultRoot = vaultRoot
        self.store = store
        self.zoteroAuth = zoteroAuth
        self.transport = transport
    }

    /// Returns the local file. A file that is already on disk only updates `last_accessed_at`.
    public func materialize(
        attachmentKey: String,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> URL {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        if let existing = inflight[attachmentKey] {
            if let onProgress {
                existing.progress.add(onProgress)
            }
            return try await existing.task.value
        }
        let library = try LibraryStore(vaultRoot: vaultRoot)
        if let local = try await cachedFile(library: library, key: attachmentKey) {
            return local
        }
        let progress = ProgressFan()
        if let onProgress {
            progress.add(onProgress)
        }
        let task = Task { try await self.transfer(attachmentKey, progress: progress) }
        inflight[attachmentKey] = InflightDownload(task: task, progress: progress)
        do {
            let url = try await task.value
            inflight[attachmentKey] = nil
            return url
        } catch {
            inflight[attachmentKey] = nil
            throw error
        }
    }

    public func materialize(attachmentKey: String, relativePath: String, localState: String) async throws -> URL {
        _ = relativePath
        _ = localState
        return try await materialize(attachmentKey: attachmentKey, onProgress: nil)
    }

    /// File already in the vault, or the file an in-flight `materialize` for this key will produce.
    /// Does not start a download, and does not change `local_state` or `last_accessed_at`.
    public func localFileIfPresentOrInflight(attachmentKey: String) async -> URL? {
        if let existing = inflight[attachmentKey] {
            return try? await existing.task.value
        }
        return onDiskFile(attachmentKey)
    }

    private func onDiskFile(_ key: String) -> URL? {
        guard let library = try? LibraryStore(vaultRoot: vaultRoot),
              let row = try? AttachmentCatalog.fetch(library, key: key),
              let file = try? VaultLayout(root: vaultRoot).url(relativePath: row.relPath),
              FileManager.default.fileExists(atPath: file.storagePath),
              !directory(file) else {
            return nil
        }
        return file
    }

    public static func make(
        vaultRoot: URL,
        transport: any HTTPTransport,
        keychain: any KeychainStore
    ) async throws -> AttachmentMaterializer? {
        let config = try VaultBlobConfig.load(vaultRoot: vaultRoot)
        let store = try await BlobStoreFactory.make(
            vaultRoot: vaultRoot,
            config: config,
            transport: transport,
            keychain: keychain
        )
        let auth = KeychainPersonalKeyAuthProvider(keychain: keychain)
        return AttachmentMaterializer(vaultRoot: vaultRoot, store: store, zoteroAuth: auth, transport: transport)
    }

    private func cachedFile(library: LibraryStore, key: String) async throws -> URL? {
        guard let row = try AttachmentCatalog.fetch(library, key: key) else {
            throw BlobStoreError.objectNotFound(objectKey: key)
        }
        guard let file = try? VaultLayout(root: vaultRoot).url(relativePath: row.relPath),
              FileManager.default.fileExists(atPath: file.storagePath),
              !directory(file) else {
            return nil
        }
        let now = Int64(Date().timeIntervalSince1970.rounded())
        let state = (row.localState == "missing" || row.localState == "downloading") ? "present" : nil
        try AttachmentCatalog.touch(library, key: key, state: state, now: now)
        return file
    }

    private func transfer(_ key: String, progress: ProgressFan) async throws -> URL {
        let library = try LibraryStore(vaultRoot: vaultRoot)
        if let local = try await cachedFile(library: library, key: key) {
            return local
        }
        guard let row = try AttachmentCatalog.fetch(library, key: key) else {
            throw BlobStoreError.objectNotFound(objectKey: key)
        }
        var objectKey = row.relPath
        var destination = try VaultLayout(root: vaultRoot).url(relativePath: row.relPath)
        var providerId = row.remoteProviderId
        let now = Int64(Date().timeIntervalSince1970.rounded())
        let used: any BlobStore
        if let store, !AttachmentCatalog.blank(row.remoteBackend) || !AttachmentCatalog.blank(row.remoteObjectKey) {
            used = store
            objectKey = AttachmentCatalog.blank(row.remoteObjectKey) ? row.relPath : row.remoteObjectKey!
            _ = try await AttachmentBytes.download(
                blobStore: store,
                objectKey: objectKey,
                providerId: providerId,
                destination: destination,
                expectedSHA256: row.sha256,
                onProgress: { progress.emit($0) }
            )
        } else if let store, LibraryStore.isPDF(contentType: row.contentType, filename: row.filename),
                  let descriptor = try await AttachmentFileSync.discoverRemoteDescriptor(for: row, blobStore: store) {
            used = store
            objectKey = descriptor.objectKey
            providerId = descriptor.providerId ?? row.remoteProviderId
            if descriptor.objectKey != row.relPath {
                destination = try VaultLayout(root: vaultRoot).url(relativePath: descriptor.objectKey)
            }
            try AttachmentCatalog.markDiscovered(library, key: key, descriptor: descriptor, backend: store.backendKind, now: now)
            _ = try await AttachmentBytes.download(
                blobStore: store,
                objectKey: objectKey,
                providerId: descriptor.providerId,
                destination: destination,
                expectedSHA256: row.sha256 ?? descriptor.sha256,
                onProgress: { progress.emit($0) }
            )
        } else if row.linkMode == "imported_file" || row.linkMode == "imported_url", let zoteroAuth {
            let data = try await ZoteroAttachmentFile.download(
                itemKey: key,
                auth: zoteroAuth,
                transport: transport,
                baseURL: URL(string: "https://api.zotero.org")!,
                expectedMD5: zoteroMD5(row.remoteEtag)
            )
            progress.emit(BlobTransferProgress(bytesCompleted: Int64(data.count), totalBytes: Int64(data.count)))
            try AttachmentBytes.writeAtomically(data, to: destination, expectedSHA256: row.sha256)
            let digest = ContentHash.sha256Hex(data: data)
            let size = try AttachmentBytes.fileSize(destination)
            try AttachmentCatalog.markPresent(library, key: key, sha256: digest, size: size, now: now)
            if let store {
                let descriptor = try await store.put(
                    localURL: destination,
                    objectKey: row.relPath,
                    contentType: row.contentType.isEmpty ? "application/pdf" : row.contentType,
                    sha256: digest,
                    onProgress: nil
                )
                try AttachmentCatalog.markUploaded(
                    library,
                    key: key,
                    descriptor: descriptor,
                    backend: store.backendKind,
                    sha256: digest,
                    now: now
                )
            }
            _ = try VaultProjector(vaultRoot: vaultRoot).project(store: library)
            VaultChangeNotifier.shared.vaultDidChange()
            return destination
        } else {
            throw BlobStoreError.objectNotFound(objectKey: row.relPath)
        }
        let digest = try ContentHash.sha256Hex(file: destination)
        let size = try AttachmentBytes.fileSize(destination)
        try AttachmentCatalog.markDownloaded(
            library,
            key: key,
            descriptor: BlobDescriptor(
                objectKey: objectKey,
                sizeBytes: size,
                etag: nil,
                sha256: digest,
                providerId: providerId,
                modifiedAt: nil
            ),
            backend: used.backendKind,
            sha256: digest,
            size: size,
            now: now
        )
        _ = try VaultProjector(vaultRoot: vaultRoot).project(store: library)
        VaultChangeNotifier.shared.vaultDidChange()
        return destination
    }

    private func directory(_ url: URL) -> Bool {
        var isDirectory = ObjCBool(false)
        return FileManager.default.fileExists(atPath: url.storagePath, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private func zoteroMD5(_ etag: String?) -> String? {
        guard let etag else { return nil }
        let trimmed = etag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count == 32, trimmed.allSatisfy(\.isHexDigit) else { return nil }
        return trimmed
    }
}

private struct InflightDownload {
    var task: Task<URL, Error>
    var progress: ProgressFan
}

private final class ProgressFan: @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [@Sendable (BlobTransferProgress) -> Void] = []

    func add(_ handler: @escaping @Sendable (BlobTransferProgress) -> Void) {
        lock.lock()
        handlers.append(handler)
        lock.unlock()
    }

    func emit(_ progress: BlobTransferProgress) {
        lock.lock()
        let copy = handlers
        lock.unlock()
        for handler in copy {
            handler(progress)
        }
    }
}
