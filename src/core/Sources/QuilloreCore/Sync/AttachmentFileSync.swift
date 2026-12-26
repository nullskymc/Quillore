import CryptoKit
import Foundation
import GRDB

public struct AttachmentFileFailure: Codable, Equatable, Sendable {
    public var attachmentKey: String
    public var operation: String
    public var message: String

    public init(attachmentKey: String, operation: String, message: String) {
        self.attachmentKey = attachmentKey
        self.operation = operation
        self.message = message
    }

    enum CodingKeys: String, CodingKey {
        case attachmentKey = "attachment_key"
        case operation
        case message
    }
}

public struct AttachmentFileSyncReport: Codable, Equatable, Sendable {
    public var uploaded: Int
    public var downloaded: Int
    public var moved: Int
    public var evicted: Int
    public var discovered: Int
    public var failed: [AttachmentFileFailure]
    public var changedAttachmentKeys: [String]

    public init(
        uploaded: Int = 0,
        downloaded: Int = 0,
        moved: Int = 0,
        evicted: Int = 0,
        discovered: Int = 0,
        failed: [AttachmentFileFailure] = [],
        changedAttachmentKeys: [String] = []
    ) {
        self.uploaded = uploaded
        self.downloaded = downloaded
        self.moved = moved
        self.evicted = evicted
        self.discovered = discovered
        self.failed = failed
        self.changedAttachmentKeys = changedAttachmentKeys
    }

    enum CodingKeys: String, CodingKey {
        case uploaded
        case downloaded
        case moved
        case evicted
        case discovered
        case failed
        case changedAttachmentKeys = "changed_attachment_keys"
    }
}

/// Uploads, renames, discovers, downloads, and evicts attachment files for one vault.
public enum AttachmentFileSync {
    static let maxConcurrentTransfers = 4

    public static func run(
        vaultRoot: URL,
        store blobStore: any BlobStore,
        cachePolicy: String,
        maxCacheGB: Double,
        dryRun: Bool,
        clock: any SyncClock = SystemSyncClock()
    ) async throws -> AttachmentFileSyncReport {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        let library = try LibraryStore.shared(vaultRoot: vaultRoot)
        var report = AttachmentFileSyncReport()
        var changed = Set<String>()
        var affectedItemKeys = Set<String>()
        var mutated = false
        let onDemand = cachePolicy == "on_demand"
        let now = Int64(clock.now().timeIntervalSince1970.rounded())

        var rows = try AttachmentCatalog.fetch(library)

        let uploadRows = rows.filter { isSyncableFile($0) && ($0.localState == "present" || $0.localState == "dirty") }
        let uploadResults = await runBounded(uploadRows) { index, row in
            do {
                return try await uploadIfNeeded(row, order: index, library: library, blobStore: blobStore, dryRun: dryRun, now: now)
            } catch {
                return TransferItemResult(order: index, failures: [failure(row.key, "upload", error)])
            }
        }
        if merge(uploadResults, into: &report, changed: &changed, affectedItemKeys: &affectedItemKeys) {
            mutated = true
            rows = try AttachmentCatalog.fetch(library)
        }

        let moveRows = rows.filter {
            isSyncableFile($0)
                && $0.remoteObjectKey != nil
                && $0.remoteObjectKey != $0.relPath
                && !AttachmentCatalog.blank($0.remoteBackend)
        }
        let moveResults = await runBounded(moveRows) { index, row in
            do {
                return try await moveIfNeeded(row, order: index, library: library, blobStore: blobStore, dryRun: dryRun, now: now)
            } catch {
                return TransferItemResult(order: index, failures: [failure(row.key, "move", error)])
            }
        }
        if merge(moveResults, into: &report, changed: &changed, affectedItemKeys: &affectedItemKeys) {
            mutated = true
            rows = try AttachmentCatalog.fetch(library)
        }

        let discoverRows = rows.filter {
            isSyncableFile($0)
                && $0.localState == "missing"
                && AttachmentCatalog.blank($0.remoteBackend)
                && AttachmentCatalog.blank($0.remoteObjectKey)
        }
        let discoverResults = await runBounded(discoverRows) { index, row in
            do {
                return try await discoverIfNeeded(row, order: index, library: library, blobStore: blobStore, dryRun: dryRun, now: now)
            } catch {
                return TransferItemResult(order: index, failures: [failure(row.key, "discover", error)])
            }
        }
        if merge(discoverResults, into: &report, changed: &changed, affectedItemKeys: &affectedItemKeys) {
            mutated = true
            rows = try AttachmentCatalog.fetch(library)
        }

        if !onDemand {
            let downloadRows = rows.filter {
                isSyncableFile($0)
                    && $0.localState == "missing"
                    && (!AttachmentCatalog.blank($0.remoteBackend) || !AttachmentCatalog.blank($0.remoteObjectKey))
            }
            let downloadResults = await runBounded(downloadRows) { index, row in
                do {
                    return try await downloadIfNeeded(
                        row,
                        order: index,
                        vaultRoot: vaultRoot,
                        library: library,
                        blobStore: blobStore,
                        dryRun: dryRun,
                        now: now
                    )
                } catch {
                    return TransferItemResult(order: index, failures: [failure(row.key, "download", error)])
                }
            }
            if merge(downloadResults, into: &report, changed: &changed, affectedItemKeys: &affectedItemKeys) {
                mutated = true
            }
        }

        if onDemand {
            do {
                if try await evictIfNeeded(
                    vaultRoot: vaultRoot,
                    library: library,
                    maxCacheGB: maxCacheGB,
                    dryRun: dryRun,
                    now: now,
                    report: &report,
                    affectedItemKeys: &affectedItemKeys
                ) {
                    mutated = true
                }
            } catch {
                report.failed.append(AttachmentFileFailure(attachmentKey: "*", operation: "evict", message: publicMessage(error)))
            }
        }

        if mutated && !dryRun {
            _ = try VaultProjector(vaultRoot: vaultRoot).project(store: library, itemKeys: affectedItemKeys)
            var renamedItemKeys = Set<String>()
            if try await renameAfterProject(
                library: library,
                blobStore: blobStore,
                now: now,
                report: &report,
                affectedItemKeys: &renamedItemKeys
            ) {
                _ = try VaultProjector(vaultRoot: vaultRoot).project(store: library, itemKeys: renamedItemKeys)
            }
        }
        report.changedAttachmentKeys = changed.sorted()
        return report
    }

    private struct TransferItemResult: Sendable {
        var order: Int
        var uploaded: Int = 0
        var downloaded: Int = 0
        var moved: Int = 0
        var discovered: Int = 0
        var mutated: Bool = false
        var changedKey: String?
        var affectedItemKey: String?
        var failures: [AttachmentFileFailure] = []
    }

    private static func runBounded<Item: Sendable>(
        _ items: [Item],
        maxConcurrency: Int = maxConcurrentTransfers,
        operation: @escaping @Sendable (Int, Item) async -> TransferItemResult
    ) async -> [TransferItemResult] {
        guard !items.isEmpty else { return [] }
        let limit = max(1, min(maxConcurrency, items.count))
        return await withTaskGroup(of: TransferItemResult.self) { group in
            var results: [TransferItemResult] = []
            results.reserveCapacity(items.count)
            var nextIndex = 0

            while nextIndex < limit {
                let index = nextIndex
                let item = items[index]
                group.addTask {
                    await operation(index, item)
                }
                nextIndex += 1
            }

            while let result = await group.next() {
                results.append(result)
                if nextIndex < items.count {
                    let index = nextIndex
                    let item = items[index]
                    group.addTask {
                        await operation(index, item)
                    }
                    nextIndex += 1
                }
            }

            return results.sorted { $0.order < $1.order }
        }
    }

    private static func merge(
        _ results: [TransferItemResult],
        into report: inout AttachmentFileSyncReport,
        changed: inout Set<String>,
        affectedItemKeys: inout Set<String>
    ) -> Bool {
        var phaseMutated = false
        for result in results {
            report.uploaded += result.uploaded
            report.downloaded += result.downloaded
            report.moved += result.moved
            report.discovered += result.discovered
            if result.mutated {
                phaseMutated = true
                if let itemKey = result.affectedItemKey, !itemKey.isEmpty {
                    affectedItemKeys.insert(itemKey)
                }
            }
            if let key = result.changedKey {
                changed.insert(key)
            }
            report.failed.append(contentsOf: result.failures)
        }
        return phaseMutated
    }

    static func isSyncableFile(_ row: AttachmentRecord) -> Bool {
        !row.relPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func defaultContentType(for row: AttachmentRecord) -> String {
        if !row.contentType.isEmpty { return row.contentType }
        return LibraryStore.isPDF(contentType: "", filename: row.filename) ? "application/pdf" : "application/octet-stream"
    }

    private static func uploadIfNeeded(
        _ row: AttachmentRecord,
        order: Int,
        library: LibraryStore,
        blobStore: any BlobStore,
        dryRun: Bool,
        now: Int64
    ) async throws -> TransferItemResult {
        guard isSyncableFile(row) else { return TransferItemResult(order: order) }
        guard row.localState == "present" || row.localState == "dirty" else { return TransferItemResult(order: order) }
        let file = try VaultLayout(root: library.vaultRoot).url(relativePath: row.relPath)
        guard FileManager.default.fileExists(atPath: file.storagePath) else { return TransferItemResult(order: order) }

        let metadata = try AttachmentBytes.fileMetadata(file)
        let backendMissing = AttachmentCatalog.blank(row.remoteBackend)
        if row.localState == "present",
           !backendMissing,
           !AttachmentCatalog.blank(row.sha256),
           let storedSize = row.sizeBytes,
           storedSize == metadata.sizeBytes,
           let storedMtime = row.localMtime,
           let currentMtime = metadata.mtimeMillis,
           storedMtime == currentMtime {
            return TransferItemResult(order: order)
        }

        let digest = try ContentHash.sha256Hex(file: file)
        let shaDiffers = !AttachmentCatalog.sameHash(row.sha256, digest)
        guard backendMissing || shaDiffers else {
            if !dryRun && (row.localMtime != metadata.mtimeMillis || row.sizeBytes != metadata.sizeBytes) {
                try AttachmentCatalog.updateLocalMetadata(
                    library,
                    key: row.key,
                    sizeBytes: metadata.sizeBytes,
                    localMtime: metadata.mtimeMillis
                )
            }
            return TransferItemResult(order: order)
        }
        if dryRun {
            return TransferItemResult(order: order, uploaded: 1)
        }
        let descriptor = try await blobStore.put(
            localURL: file,
            objectKey: row.relPath,
            contentType: defaultContentType(for: row),
            sha256: digest,
            expectedSizeBytes: metadata.sizeBytes,
            onProgress: nil
        )
        let previousKey = row.remoteObjectKey
        let persistedSize = descriptor.sizeBytes > 0 ? descriptor.sizeBytes : metadata.sizeBytes
        try AttachmentCatalog.markUploaded(
            library,
            key: row.key,
            descriptor: descriptor,
            backend: blobStore.backendKind,
            sha256: digest,
            sizeBytes: persistedSize,
            localMtime: metadata.mtimeMillis,
            now: now
        )
        var failures: [AttachmentFileFailure] = []
        if let previousKey, previousKey != row.relPath {
            do {
                if try await blobStore.stat(objectKey: previousKey, providerId: row.remoteProviderId) != nil {
                    try await blobStore.delete(objectKey: previousKey, providerId: row.remoteProviderId)
                }
            } catch {
                failures.append(failure(row.key, "upload", error))
            }
        }
        return TransferItemResult(
            order: order,
            uploaded: 1,
            mutated: true,
            changedKey: shaDiffers ? row.key : nil,
            affectedItemKey: row.parentItemKey,
            failures: failures
        )
    }

    private static func moveIfNeeded(
        _ row: AttachmentRecord,
        order: Int,
        library: LibraryStore,
        blobStore: any BlobStore,
        dryRun: Bool,
        now: Int64
    ) async throws -> TransferItemResult {
        guard isSyncableFile(row) else { return TransferItemResult(order: order) }
        guard let remoteKey = row.remoteObjectKey, remoteKey != row.relPath else { return TransferItemResult(order: order) }
        guard !AttachmentCatalog.blank(row.remoteBackend) else { return TransferItemResult(order: order) }
        let existing = try await blobStore.stat(objectKey: remoteKey, providerId: row.remoteProviderId)
        if dryRun {
            if existing == nil {
                return TransferItemResult(order: order, uploaded: 1)
            } else {
                return TransferItemResult(order: order, moved: 1)
            }
        }
        if existing != nil {
            let descriptor = try await blobStore.move(from: remoteKey, providerId: row.remoteProviderId, to: row.relPath)
            try AttachmentCatalog.markMoved(library, key: row.key, descriptor: descriptor, now: now)
            return TransferItemResult(order: order, moved: 1, mutated: true, affectedItemKey: row.parentItemKey)
        }
        let file = try VaultLayout(root: library.vaultRoot).url(relativePath: row.relPath)
        guard FileManager.default.fileExists(atPath: file.storagePath) else { return TransferItemResult(order: order) }
        let metadata = try AttachmentBytes.fileMetadata(file)
        let digest = try ContentHash.sha256Hex(file: file)
        let descriptor = try await blobStore.put(
            localURL: file,
            objectKey: row.relPath,
            contentType: defaultContentType(for: row),
            sha256: digest,
            expectedSizeBytes: metadata.sizeBytes,
            onProgress: nil
        )
        let previous = row.sha256
        let persistedSize = descriptor.sizeBytes > 0 ? descriptor.sizeBytes : metadata.sizeBytes
        try AttachmentCatalog.markUploaded(
            library,
            key: row.key,
            descriptor: descriptor,
            backend: blobStore.backendKind,
            sha256: digest,
            sizeBytes: persistedSize,
            localMtime: metadata.mtimeMillis,
            now: now
        )
        return TransferItemResult(
            order: order,
            uploaded: 1,
            mutated: true,
            changedKey: !AttachmentCatalog.sameHash(previous, digest) ? row.key : nil,
            affectedItemKey: row.parentItemKey
        )
    }

    static func discoverRemoteDescriptor(
        for row: AttachmentRecord,
        blobStore: any BlobStore
    ) async throws -> BlobDescriptor? {
        var candidates: [String] = []
        var seen = Set<String>()
        func appendCandidate(_ candidate: String) {
            guard !candidate.isEmpty, seen.insert(candidate).inserted else { return }
            candidates.append(candidate)
        }

        appendCandidate(row.relPath)

        let folder = (row.relPath as NSString).deletingLastPathComponent
        if !folder.isEmpty,
           let rawTitle = row.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTitle.isEmpty {
            let sanitized = VaultPath.sanitizeFileName(rawTitle)
            if !sanitized.isEmpty && !VaultPath.reservedSidecarFileNames.contains(sanitized.lowercased()) {
                appendCandidate("\(folder)/\(sanitized)")
                if LibraryStore.isPDF(contentType: row.contentType, filename: row.filename),
                   !sanitized.lowercased().hasSuffix(".pdf") {
                    appendCandidate("\(folder)/\(sanitized).pdf")
                }
            }
        }

        for candidate in candidates {
            if let descriptor = try await blobStore.stat(objectKey: candidate, providerId: nil) {
                return descriptor
            }
        }
        return nil
    }

    private static func discoverIfNeeded(
        _ row: AttachmentRecord,
        order: Int,
        library: LibraryStore,
        blobStore: any BlobStore,
        dryRun: Bool,
        now: Int64
    ) async throws -> TransferItemResult {
        guard isSyncableFile(row) else { return TransferItemResult(order: order) }
        guard row.localState == "missing" else { return TransferItemResult(order: order) }
        guard AttachmentCatalog.blank(row.remoteBackend) && AttachmentCatalog.blank(row.remoteObjectKey) else { return TransferItemResult(order: order) }
        guard let descriptor = try await discoverRemoteDescriptor(for: row, blobStore: blobStore) else { return TransferItemResult(order: order) }
        if dryRun {
            return TransferItemResult(order: order, discovered: 1)
        }
        try AttachmentCatalog.markDiscovered(library, key: row.key, descriptor: descriptor, backend: blobStore.backendKind, now: now)
        return TransferItemResult(order: order, discovered: 1, mutated: true, affectedItemKey: row.parentItemKey)
    }

    private static func downloadIfNeeded(
        _ row: AttachmentRecord,
        order: Int,
        vaultRoot: URL,
        library: LibraryStore,
        blobStore: any BlobStore,
        dryRun: Bool,
        now: Int64
    ) async throws -> TransferItemResult {
        guard isSyncableFile(row) else { return TransferItemResult(order: order) }
        guard row.localState == "missing" else { return TransferItemResult(order: order) }
        guard !AttachmentCatalog.blank(row.remoteBackend) || !AttachmentCatalog.blank(row.remoteObjectKey) else { return TransferItemResult(order: order) }
        let objectKey = AttachmentCatalog.blank(row.remoteObjectKey) ? row.relPath : row.remoteObjectKey!
        if dryRun {
            return TransferItemResult(order: order, downloaded: 1)
        }
        let file = try VaultLayout(root: vaultRoot).url(relativePath: row.relPath)
        let downloaded = try await AttachmentBytes.download(
            blobStore: blobStore,
            objectKey: objectKey,
            providerId: row.remoteProviderId,
            destination: file,
            expectedSHA256: row.sha256,
            onProgress: nil
        )
        try AttachmentCatalog.markDownloaded(
            library,
            key: row.key,
            descriptor: downloaded.descriptor,
            backend: blobStore.backendKind,
            sha256: downloaded.sha256,
            size: downloaded.sizeBytes,
            localMtime: downloaded.localMtime,
            now: now
        )
        return TransferItemResult(order: order, downloaded: 1, mutated: true, changedKey: row.key, affectedItemKey: row.parentItemKey)
    }

    private static func evictIfNeeded(
        vaultRoot: URL,
        library: LibraryStore,
        maxCacheGB: Double,
        dryRun: Bool,
        now: Int64,
        report: inout AttachmentFileSyncReport,
        affectedItemKeys: inout Set<String>
    ) async throws -> Bool {
        let limit = Int64((maxCacheGB * 1_000_000_000).rounded())
        let rows = try AttachmentCatalog.fetch(library)
        var total = try localPDFBytes(rows, vaultRoot: vaultRoot)
        guard total > max(limit, 0) else { return false }
        let ordered = rows.sorted(by: AttachmentCatalog.olderFirst)
        var mutated = false
        for victim in ordered {
            if total <= max(limit, 0) { break }
            guard evictionCandidate(victim, vaultRoot: vaultRoot) else { continue }
            let file = try VaultLayout(root: vaultRoot).url(relativePath: victim.relPath)
            let size = (try? AttachmentBytes.fileSize(file)) ?? victim.sizeBytes ?? 0
            if dryRun {
                report.evicted += 1
                total -= size
                continue
            }
            if FileManager.default.fileExists(atPath: file.storagePath) {
                try FileManager.default.removeItem(at: file)
            }
            try AttachmentCatalog.markMissing(library, key: victim.key, now: now)
            report.evicted += 1
            total -= size
            mutated = true
            if !victim.parentItemKey.isEmpty {
                affectedItemKeys.insert(victim.parentItemKey)
            }
        }
        return mutated
    }

    private static func renameAfterProject(
        library: LibraryStore,
        blobStore: any BlobStore,
        now: Int64,
        report: inout AttachmentFileSyncReport,
        affectedItemKeys: inout Set<String>
    ) async throws -> Bool {
        let rows = try AttachmentCatalog.fetch(library).filter {
            $0.remoteObjectKey != nil
                && $0.remoteObjectKey != $0.relPath
                && !AttachmentCatalog.blank($0.remoteBackend)
        }
        let results = await runBounded(rows) { index, row in
            do {
                guard let remoteKey = row.remoteObjectKey, remoteKey != row.relPath else {
                    return TransferItemResult(order: index)
                }
                guard !AttachmentCatalog.blank(row.remoteBackend) else {
                    return TransferItemResult(order: index)
                }
                guard try await blobStore.stat(objectKey: remoteKey, providerId: row.remoteProviderId) != nil else {
                    return TransferItemResult(order: index)
                }
                let descriptor = try await blobStore.move(from: remoteKey, providerId: row.remoteProviderId, to: row.relPath)
                try AttachmentCatalog.markMoved(library, key: row.key, descriptor: descriptor, now: now)
                return TransferItemResult(order: index, moved: 1, mutated: true, affectedItemKey: row.parentItemKey)
            } catch {
                return TransferItemResult(order: index, failures: [failure(row.key, "move", error)])
            }
        }
        var ignored = Set<String>()
        return merge(results, into: &report, changed: &ignored, affectedItemKeys: &affectedItemKeys)
    }

    private static func localPDFBytes(_ rows: [AttachmentRecord], vaultRoot: URL) throws -> Int64 {
        var total: Int64 = 0
        for row in rows where isSyncableFile(row) {
            guard row.localState == "present" || row.localState == "dirty" else { continue }
            let file = try VaultLayout(root: vaultRoot).url(relativePath: row.relPath)
            guard FileManager.default.fileExists(atPath: file.storagePath) else { continue }
            total += try AttachmentBytes.fileSize(file)
        }
        return total
    }

    private static func evictionCandidate(_ row: AttachmentRecord, vaultRoot: URL) -> Bool {
        guard isSyncableFile(row) else { return false }
        guard row.localState == "present" else { return false }
        guard !AttachmentCatalog.blank(row.remoteBackend), !AttachmentCatalog.blank(row.remoteObjectKey) else { return false }
        guard let stored = row.sha256, !AttachmentCatalog.blank(stored) else { return false }
        guard let file = try? VaultLayout(root: vaultRoot).url(relativePath: row.relPath),
              FileManager.default.fileExists(atPath: file.storagePath),
              let digest = try? ContentHash.sha256Hex(file: file) else {
            return false
        }
        return AttachmentCatalog.sameHash(stored, digest)
    }

    private static func failure(_ key: String, _ operation: String, _ error: Error) -> AttachmentFileFailure {
        AttachmentFileFailure(attachmentKey: key, operation: operation, message: publicMessage(error))
    }

    static func publicMessage(_ error: Error) -> String {
        if let sync = error as? AttachmentSyncError {
            return sync.description
        }
        if let blob = error as? BlobStoreError {
            return blob.description
        }
        let text = String(describing: error)
        if text.localizedCaseInsensitiveContains("api-key") || text.localizedCaseInsensitiveContains("refresh_token") {
            return "附件同步失败"
        }
        return text
    }
}

enum AttachmentSyncError: Error, Equatable, Sendable, CustomStringConvertible {
    case checksumMismatch(String)

    var description: String {
        switch self {
        case .checksumMismatch(let key):
            return "Checksum mismatch for \(key)"
        }
    }
}

struct AttachmentRecord: Sendable, Equatable {
    var key: String
    var parentItemKey: String
    var filename: String
    var title: String?
    var contentType: String
    var relPath: String
    var sha256: String?
    var sizeBytes: Int64?
    var localMtime: Int64?
    var localState: String
    var remoteBackend: String?
    var remoteObjectKey: String?
    var remoteProviderId: String?
    var remoteEtag: String?
    var linkMode: String
    var lastAccessedAt: Int64?
}

enum AttachmentCatalog {
    static func fetch(_ library: LibraryStore) throws -> [AttachmentRecord] {
        try library.database.read { db in
            try Row.fetchAll(
                db,
                sql: """
                SELECT zotero_key, parent_item_key, filename, title, content_type, rel_path, sha256, size_bytes,
                       local_mtime, local_state, remote_backend, remote_object_key, remote_provider_id, remote_etag,
                       zotero_link_mode, last_accessed_at
                FROM attachments
                ORDER BY zotero_key
                """
            ).map(record)
        }
    }

    static func fetch(_ library: LibraryStore, key: String) throws -> AttachmentRecord? {
        try library.database.read { db in
            try Row.fetchOne(
                db,
                sql: """
                SELECT zotero_key, parent_item_key, filename, title, content_type, rel_path, sha256, size_bytes,
                       local_mtime, local_state, remote_backend, remote_object_key, remote_provider_id, remote_etag,
                       zotero_link_mode, last_accessed_at
                FROM attachments
                WHERE zotero_key = ?
                """,
                arguments: [key]
            ).map(record)
        }
    }

    static func markUploaded(
        _ library: LibraryStore,
        key: String,
        descriptor: BlobDescriptor,
        backend: String,
        sha256: String,
        sizeBytes: Int64? = nil,
        localMtime: Int64? = nil,
        now: Int64
    ) throws {
        try library.database.write { db in
            try db.execute(
                sql: """
                UPDATE attachments SET
                    local_state = 'present',
                    remote_backend = ?,
                    remote_object_key = ?,
                    remote_provider_id = ?,
                    remote_etag = ?,
                    sha256 = ?,
                    size_bytes = ?,
                    local_mtime = ?,
                    sync_state = 'dirty',
                    updated_at = ?
                WHERE zotero_key = ?
                """,
                arguments: [
                    backend,
                    descriptor.objectKey,
                    descriptor.providerId,
                    descriptor.etag,
                    sha256.lowercased(),
                    sizeBytes ?? descriptor.sizeBytes,
                    localMtime,
                    now,
                    key,
                ]
            )
        }
    }

    static func updateLocalMetadata(
        _ library: LibraryStore,
        key: String,
        sizeBytes: Int64,
        localMtime: Int64?
    ) throws {
        try library.database.write { db in
            try db.execute(
                sql: "UPDATE attachments SET size_bytes = ?, local_mtime = ? WHERE zotero_key = ?",
                arguments: [sizeBytes, localMtime, key]
            )
        }
    }

    static func markMoved(_ library: LibraryStore, key: String, descriptor: BlobDescriptor, now: Int64) throws {
        try library.database.write { db in
            try db.execute(
                sql: """
                UPDATE attachments SET
                    remote_object_key = ?,
                    remote_provider_id = COALESCE(?, remote_provider_id),
                    remote_etag = COALESCE(?, remote_etag),
                    sync_state = 'dirty',
                    updated_at = ?
                WHERE zotero_key = ?
                """,
                arguments: [descriptor.objectKey, descriptor.providerId, descriptor.etag, now, key]
            )
        }
    }

    static func markDiscovered(_ library: LibraryStore, key: String, descriptor: BlobDescriptor, backend: String, now: Int64) throws {
        let adoptedFilename = (descriptor.objectKey as NSString).lastPathComponent
        try library.database.write { db in
            try db.execute(
                sql: """
                UPDATE attachments SET
                    filename = CASE WHEN local_state = 'missing' THEN ? ELSE filename END,
                    rel_path = CASE WHEN local_state = 'missing' THEN ? ELSE rel_path END,
                    remote_backend = ?,
                    remote_object_key = ?,
                    remote_provider_id = ?,
                    remote_etag = COALESCE(?, remote_etag),
                    sha256 = COALESCE(?, sha256),
                    size_bytes = ?,
                    updated_at = ?
                WHERE zotero_key = ?
                """,
                arguments: [
                    adoptedFilename,
                    descriptor.objectKey,
                    backend,
                    descriptor.objectKey,
                    descriptor.providerId,
                    descriptor.etag,
                    descriptor.sha256,
                    descriptor.sizeBytes,
                    now,
                    key,
                ]
            )
        }
    }

    static func markDownloaded(
        _ library: LibraryStore,
        key: String,
        descriptor: BlobDescriptor,
        backend: String,
        sha256: String,
        size: Int64,
        localMtime: Int64? = nil,
        now: Int64
    ) throws {
        try library.database.write { db in
            try db.execute(
                sql: """
                UPDATE attachments SET
                    local_state = 'present',
                    remote_backend = COALESCE(remote_backend, ?),
                    remote_object_key = COALESCE(remote_object_key, ?),
                    remote_provider_id = COALESCE(remote_provider_id, ?),
                    remote_etag = COALESCE(?, remote_etag),
                    sha256 = ?,
                    size_bytes = ?,
                    local_mtime = ?,
                    last_accessed_at = ?,
                    updated_at = ?
                WHERE zotero_key = ?
                """,
                arguments: [
                    backend,
                    descriptor.objectKey,
                    descriptor.providerId,
                    descriptor.etag,
                    sha256.lowercased(),
                    size,
                    localMtime,
                    now,
                    now,
                    key,
                ]
            )
        }
    }

    static func markMissing(_ library: LibraryStore, key: String, now: Int64) throws {
        try library.database.write { db in
            try db.execute(
                sql: "UPDATE attachments SET local_state = 'missing', local_mtime = NULL, updated_at = ? WHERE zotero_key = ?",
                arguments: [now, key]
            )
        }
    }

    static func touch(_ library: LibraryStore, key: String, state: String?, now: Int64) throws {
        if let state {
            try library.database.write { db in
                try db.execute(
                    sql: "UPDATE attachments SET local_state = ?, last_accessed_at = ?, updated_at = ? WHERE zotero_key = ?",
                    arguments: [state, now, now, key]
                )
            }
        } else {
            try library.database.write { db in
                try db.execute(
                    sql: "UPDATE attachments SET last_accessed_at = ? WHERE zotero_key = ?",
                    arguments: [now, key]
                )
            }
        }
    }

    static func blank(_ value: String?) -> Bool {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
    }

    static func sameHash(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return false }
        let left = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        if left.isEmpty || right.isEmpty { return false }
        return left.caseInsensitiveCompare(right) == .orderedSame
    }

    static func olderFirst(_ lhs: AttachmentRecord, _ rhs: AttachmentRecord) -> Bool {
        switch (lhs.lastAccessedAt, rhs.lastAccessedAt) {
        case (nil, nil):
            return lhs.key < rhs.key
        case (nil, _):
            return true
        case (_, nil):
            return false
        case let (left?, right?):
            if left != right { return left < right }
            return lhs.key < rhs.key
        }
    }

    private static func record(_ row: Row) -> AttachmentRecord {
        AttachmentRecord(
            key: row["zotero_key"],
            parentItemKey: row["parent_item_key"],
            filename: row["filename"],
            title: row["title"],
            contentType: row["content_type"],
            relPath: row["rel_path"],
            sha256: row["sha256"],
            sizeBytes: row["size_bytes"],
            localMtime: row["local_mtime"],
            localState: row["local_state"],
            remoteBackend: row["remote_backend"],
            remoteObjectKey: row["remote_object_key"],
            remoteProviderId: row["remote_provider_id"],
            remoteEtag: row["remote_etag"],
            linkMode: row["zotero_link_mode"],
            lastAccessedAt: row["last_accessed_at"]
        )
    }
}

struct LocalFileMetadata: Sendable, Equatable {
    var sizeBytes: Int64
    var mtimeMillis: Int64?
}

struct DownloadedAttachment: Sendable, Equatable {
    var descriptor: BlobDescriptor
    var sha256: String
    var sizeBytes: Int64
    var localMtime: Int64?
}

enum AttachmentBytes {
    static func download(
        blobStore: any BlobStore,
        objectKey: String,
        providerId: String?,
        destination: URL,
        expectedSHA256: String?,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> DownloadedAttachment {
        if VaultGuard.isProductionVault(url: destination) || VaultGuard.isProductionVault(url: destination.deletingLastPathComponent()) {
            throw BlobStoreError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let partial = parent.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).partial")
        do {
            let descriptor = try await blobStore.get(
                objectKey: objectKey,
                providerId: providerId,
                to: partial,
                onProgress: onProgress
            )
            let remoteDigest = descriptor.sha256?.trimmingCharacters(in: .whitespacesAndNewlines)
            let actual: String
            if let remoteDigest, !remoteDigest.isEmpty {
                actual = remoteDigest.lowercased()
            } else {
                actual = try ContentHash.sha256Hex(file: partial).lowercased()
            }
            if let expected = expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines), !expected.isEmpty,
               actual.caseInsensitiveCompare(expected) != .orderedSame {
                try? FileManager.default.removeItem(at: partial)
                throw BlobStoreError.checksumMismatch(objectKey: objectKey, expected: expected.lowercased(), actual: actual)
            }
            try commit(partial, to: destination)
            let metadata = try fileMetadata(destination)
            return DownloadedAttachment(
                descriptor: descriptor,
                sha256: actual,
                sizeBytes: metadata.sizeBytes,
                localMtime: metadata.mtimeMillis
            )
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    static func writeAtomically(_ data: Data, to destination: URL, expectedSHA256: String?) throws {
        if VaultGuard.isProductionVault(url: destination) {
            throw BlobStoreError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let partial = parent.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).partial")
        do {
            try data.write(to: partial, options: .atomic)
            let actual = try ContentHash.sha256Hex(file: partial)
            if let expected = expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines), !expected.isEmpty,
               actual.caseInsensitiveCompare(expected) != .orderedSame {
                try? FileManager.default.removeItem(at: partial)
                throw BlobStoreError.checksumMismatch(objectKey: destination.lastPathComponent, expected: expected.lowercased(), actual: actual)
            }
            try commit(partial, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    static func fileSize(_ url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }

    static func fileMetadata(_ url: URL) throws -> LocalFileMetadata {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        let values = try fresh.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = Int64(values.fileSize ?? 0)
        let mtime = values.contentModificationDate.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
        return LocalFileMetadata(sizeBytes: size, mtimeMillis: mtime)
    }

    private static func commit(_ partial: URL, to destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.storagePath) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: destination)
        }
    }
}
