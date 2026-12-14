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

/// Uploads, renames, discovers, relays, downloads, and evicts attachment files for one vault.
public enum AttachmentFileSync {
    public static func run(
        vaultRoot: URL,
        store blobStore: any BlobStore,
        cachePolicy: String,
        maxCacheGB: Double,
        dryRun: Bool,
        zoteroAuth: (any ZoteroAuthProvider)?,
        transport: any HTTPTransport,
        clock: any SyncClock = SystemSyncClock(),
        baseURL: URL = URL(string: "https://api.zotero.org")!
    ) async throws -> AttachmentFileSyncReport {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        let library = try LibraryStore(vaultRoot: vaultRoot)
        var report = AttachmentFileSyncReport()
        var changed = Set<String>()
        var mutated = false
        let onDemand = cachePolicy == "on_demand"
        let now = Int64(clock.now().timeIntervalSince1970.rounded())

        for row in try AttachmentCatalog.fetch(library) {
            do {
                if try await uploadIfNeeded(row, library: library, blobStore: blobStore, dryRun: dryRun, now: now, report: &report, changed: &changed) {
                    mutated = true
                }
            } catch {
                report.failed.append(failure(row.key, "upload", error))
            }
        }

        for row in try AttachmentCatalog.fetch(library) {
            do {
                if try await moveIfNeeded(row, library: library, blobStore: blobStore, dryRun: dryRun, now: now, report: &report, changed: &changed) {
                    mutated = true
                }
            } catch {
                report.failed.append(failure(row.key, "move", error))
            }
        }

        for row in try AttachmentCatalog.fetch(library) {
            do {
                if try await discoverIfNeeded(row, library: library, blobStore: blobStore, dryRun: dryRun, now: now, report: &report) {
                    mutated = true
                }
            } catch {
                report.failed.append(failure(row.key, "discover", error))
            }
        }

        for row in try AttachmentCatalog.fetch(library) {
            do {
                if try await relayIfNeeded(
                    row,
                    vaultRoot: vaultRoot,
                    library: library,
                    blobStore: blobStore,
                    dryRun: dryRun,
                    zoteroAuth: zoteroAuth,
                    transport: transport,
                    baseURL: baseURL,
                    now: now,
                    report: &report,
                    changed: &changed
                ) {
                    mutated = true
                }
            } catch {
                report.failed.append(failure(row.key, "transit", error))
            }
        }

        if !onDemand {
            for row in try AttachmentCatalog.fetch(library) {
                do {
                    if try await downloadIfNeeded(row, vaultRoot: vaultRoot, library: library, blobStore: blobStore, dryRun: dryRun, now: now, report: &report, changed: &changed) {
                        mutated = true
                    }
                } catch {
                    report.failed.append(failure(row.key, "download", error))
                }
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
                    report: &report
                ) {
                    mutated = true
                }
            } catch {
                report.failed.append(AttachmentFileFailure(attachmentKey: "*", operation: "evict", message: publicMessage(error)))
            }
        }

        if mutated && !dryRun {
            _ = try VaultProjector(vaultRoot: vaultRoot).project(store: library)
            if try await renameAfterProject(library: library, blobStore: blobStore, now: now, report: &report) {
                _ = try VaultProjector(vaultRoot: vaultRoot).project(store: library)
            }
        }
        report.changedAttachmentKeys = changed.sorted()
        return report
    }

    private static func uploadIfNeeded(
        _ row: AttachmentRecord,
        library: LibraryStore,
        blobStore: any BlobStore,
        dryRun: Bool,
        now: Int64,
        report: inout AttachmentFileSyncReport,
        changed: inout Set<String>
    ) async throws -> Bool {
        guard row.localState == "present" || row.localState == "dirty" else { return false }
        let file = try VaultLayout(root: library.vaultRoot).url(relativePath: row.relPath)
        guard FileManager.default.fileExists(atPath: file.storagePath) else { return false }
        let digest = try ContentHash.sha256Hex(file: file)
        let backendMissing = AttachmentCatalog.blank(row.remoteBackend)
        let shaDiffers = !AttachmentCatalog.sameHash(row.sha256, digest)
        guard backendMissing || shaDiffers else { return false }
        if dryRun {
            report.uploaded += 1
            return false
        }
        let descriptor = try await blobStore.put(
            localURL: file,
            objectKey: row.relPath,
            contentType: row.contentType.isEmpty ? "application/pdf" : row.contentType,
            sha256: digest,
            onProgress: nil
        )
        let previousKey = row.remoteObjectKey
        try AttachmentCatalog.markUploaded(
            library,
            key: row.key,
            descriptor: descriptor,
            backend: blobStore.backendKind,
            sha256: digest,
            now: now
        )
        if let previousKey, previousKey != row.relPath {
            do {
                if try await blobStore.stat(objectKey: previousKey, providerId: row.remoteProviderId) != nil {
                    try await blobStore.delete(objectKey: previousKey, providerId: row.remoteProviderId)
                }
            } catch {
                report.failed.append(failure(row.key, "upload", error))
            }
        }
        report.uploaded += 1
        if shaDiffers {
            changed.insert(row.key)
        }
        return true
    }

    private static func moveIfNeeded(
        _ row: AttachmentRecord,
        library: LibraryStore,
        blobStore: any BlobStore,
        dryRun: Bool,
        now: Int64,
        report: inout AttachmentFileSyncReport,
        changed: inout Set<String>
    ) async throws -> Bool {
        guard let remoteKey = row.remoteObjectKey, remoteKey != row.relPath else { return false }
        guard !AttachmentCatalog.blank(row.remoteBackend) else { return false }
        let existing = try await blobStore.stat(objectKey: remoteKey, providerId: row.remoteProviderId)
        if dryRun {
            if existing == nil {
                report.uploaded += 1
            } else {
                report.moved += 1
            }
            return false
        }
        if existing != nil {
            let descriptor = try await blobStore.move(from: remoteKey, providerId: row.remoteProviderId, to: row.relPath)
            try AttachmentCatalog.markMoved(library, key: row.key, descriptor: descriptor, now: now)
            report.moved += 1
            return true
        }
        let file = try VaultLayout(root: library.vaultRoot).url(relativePath: row.relPath)
        guard FileManager.default.fileExists(atPath: file.storagePath) else { return false }
        let digest = try ContentHash.sha256Hex(file: file)
        let descriptor = try await blobStore.put(
            localURL: file,
            objectKey: row.relPath,
            contentType: row.contentType.isEmpty ? "application/pdf" : row.contentType,
            sha256: digest,
            onProgress: nil
        )
        let previous = row.sha256
        try AttachmentCatalog.markUploaded(
            library,
            key: row.key,
            descriptor: descriptor,
            backend: blobStore.backendKind,
            sha256: digest,
            now: now
        )
        report.uploaded += 1
        if !AttachmentCatalog.sameHash(previous, digest) {
            changed.insert(row.key)
        }
        return true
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
        library: LibraryStore,
        blobStore: any BlobStore,
        dryRun: Bool,
        now: Int64,
        report: inout AttachmentFileSyncReport
    ) async throws -> Bool {
        guard row.localState == "missing" else { return false }
        guard AttachmentCatalog.blank(row.remoteBackend) && AttachmentCatalog.blank(row.remoteObjectKey) else { return false }
        guard LibraryStore.isPDF(contentType: row.contentType, filename: row.filename) else { return false }
        guard let descriptor = try await discoverRemoteDescriptor(for: row, blobStore: blobStore) else { return false }
        if dryRun {
            report.discovered += 1
            return false
        }
        try AttachmentCatalog.markDiscovered(library, key: row.key, descriptor: descriptor, backend: blobStore.backendKind, now: now)
        report.discovered += 1
        return true
    }

    private static func relayIfNeeded(
        _ row: AttachmentRecord,
        vaultRoot: URL,
        library: LibraryStore,
        blobStore: any BlobStore,
        dryRun: Bool,
        zoteroAuth: (any ZoteroAuthProvider)?,
        transport: any HTTPTransport,
        baseURL: URL,
        now: Int64,
        report: inout AttachmentFileSyncReport,
        changed: inout Set<String>
    ) async throws -> Bool {
        guard row.localState == "missing" else { return false }
        guard AttachmentCatalog.blank(row.remoteBackend) && AttachmentCatalog.blank(row.remoteObjectKey) else { return false }
        guard row.linkMode == "imported_file" || row.linkMode == "imported_url" else { return false }
        guard let zoteroAuth else {
            throw AttachmentSyncError.zoteroUnavailable
        }
        if dryRun {
            report.downloaded += 1
            report.uploaded += 1
            return false
        }
        let data = try await ZoteroAttachmentFile.download(
            itemKey: row.key,
            auth: zoteroAuth,
            transport: transport,
            baseURL: baseURL,
            expectedMD5: md5Token(row.remoteEtag)
        )
        let digest = ContentHash.sha256Hex(data: data)
        let file = try VaultLayout(root: vaultRoot).url(relativePath: row.relPath)
        try AttachmentBytes.writeAtomically(data, to: file, expectedSHA256: row.sha256)
        let size = try AttachmentBytes.fileSize(file)
        try AttachmentCatalog.markPresent(library, key: row.key, sha256: digest, size: size, now: now)
        let descriptor = try await blobStore.put(
            localURL: file,
            objectKey: row.relPath,
            contentType: row.contentType.isEmpty ? "application/pdf" : row.contentType,
            sha256: digest,
            onProgress: nil
        )
        try AttachmentCatalog.markUploaded(
            library,
            key: row.key,
            descriptor: descriptor,
            backend: blobStore.backendKind,
            sha256: digest,
            now: now
        )
        report.downloaded += 1
        report.uploaded += 1
        changed.insert(row.key)
        return true
    }

    private static func downloadIfNeeded(
        _ row: AttachmentRecord,
        vaultRoot: URL,
        library: LibraryStore,
        blobStore: any BlobStore,
        dryRun: Bool,
        now: Int64,
        report: inout AttachmentFileSyncReport,
        changed: inout Set<String>
    ) async throws -> Bool {
        guard row.localState == "missing" else { return false }
        guard !AttachmentCatalog.blank(row.remoteBackend) || !AttachmentCatalog.blank(row.remoteObjectKey) else { return false }
        let objectKey = AttachmentCatalog.blank(row.remoteObjectKey) ? row.relPath : row.remoteObjectKey!
        if dryRun {
            report.downloaded += 1
            return false
        }
        let file = try VaultLayout(root: vaultRoot).url(relativePath: row.relPath)
        let descriptor = try await AttachmentBytes.download(
            blobStore: blobStore,
            objectKey: objectKey,
            providerId: row.remoteProviderId,
            destination: file,
            expectedSHA256: row.sha256,
            onProgress: nil
        )
        let digest = try ContentHash.sha256Hex(file: file)
        let size = try AttachmentBytes.fileSize(file)
        try AttachmentCatalog.markDownloaded(
            library,
            key: row.key,
            descriptor: descriptor,
            backend: blobStore.backendKind,
            sha256: digest,
            size: size,
            now: now
        )
        report.downloaded += 1
        changed.insert(row.key)
        return true
    }

    private static func evictIfNeeded(
        vaultRoot: URL,
        library: LibraryStore,
        maxCacheGB: Double,
        dryRun: Bool,
        now: Int64,
        report: inout AttachmentFileSyncReport
    ) async throws -> Bool {
        let limit = Int64((maxCacheGB * 1_000_000_000).rounded())
        var rows = try AttachmentCatalog.fetch(library)
        var total = try localPDFBytes(rows, vaultRoot: vaultRoot)
        guard total > max(limit, 0) else { return false }
        let victims = rows.sorted(by: AttachmentCatalog.olderFirst).filter { row in
            evictionCandidate(row, vaultRoot: vaultRoot)
        }
        var mutated = false
        for victim in victims {
            if total <= max(limit, 0) { break }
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
            rows.removeAll { $0.key == victim.key }
        }
        return mutated
    }

    private static func renameAfterProject(
        library: LibraryStore,
        blobStore: any BlobStore,
        now: Int64,
        report: inout AttachmentFileSyncReport
    ) async throws -> Bool {
        var moved = false
        for row in try AttachmentCatalog.fetch(library) {
            do {
                guard let remoteKey = row.remoteObjectKey, remoteKey != row.relPath else { continue }
                guard !AttachmentCatalog.blank(row.remoteBackend) else { continue }
                guard try await blobStore.stat(objectKey: remoteKey, providerId: row.remoteProviderId) != nil else { continue }
                let descriptor = try await blobStore.move(from: remoteKey, providerId: row.remoteProviderId, to: row.relPath)
                try AttachmentCatalog.markMoved(library, key: row.key, descriptor: descriptor, now: now)
                report.moved += 1
                moved = true
            } catch {
                report.failed.append(failure(row.key, "move", error))
            }
        }
        return moved
    }

    private static func localPDFBytes(_ rows: [AttachmentRecord], vaultRoot: URL) throws -> Int64 {
        var total: Int64 = 0
        for row in rows where LibraryStore.isPDF(contentType: row.contentType, filename: row.filename) {
            guard row.localState == "present" || row.localState == "dirty" else { continue }
            let file = try VaultLayout(root: vaultRoot).url(relativePath: row.relPath)
            guard FileManager.default.fileExists(atPath: file.storagePath) else { continue }
            total += try AttachmentBytes.fileSize(file)
        }
        return total
    }

    private static func evictionCandidate(_ row: AttachmentRecord, vaultRoot: URL) -> Bool {
        guard row.localState == "present" else { return false }
        guard LibraryStore.isPDF(contentType: row.contentType, filename: row.filename) else { return false }
        guard !AttachmentCatalog.blank(row.remoteBackend), !AttachmentCatalog.blank(row.remoteObjectKey) else { return false }
        guard let stored = row.sha256, !AttachmentCatalog.blank(stored) else { return false }
        guard let file = try? VaultLayout(root: vaultRoot).url(relativePath: row.relPath),
              FileManager.default.fileExists(atPath: file.storagePath),
              let digest = try? ContentHash.sha256Hex(file: file) else {
            return false
        }
        return AttachmentCatalog.sameHash(stored, digest)
    }

    private static func md5Token(_ etag: String?) -> String? {
        guard let etag else { return nil }
        let trimmed = etag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count == 32, trimmed.allSatisfy(\.isHexDigit) else { return nil }
        return trimmed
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
    case zoteroUnavailable
    case checksumMismatch(String)

    var description: String {
        switch self {
        case .zoteroUnavailable:
            return "Zotero credentials are not available"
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
                       local_state, remote_backend, remote_object_key, remote_provider_id, remote_etag,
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
                       local_state, remote_backend, remote_object_key, remote_provider_id, remote_etag,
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
                    updated_at = ?
                WHERE zotero_key = ?
                """,
                arguments: [
                    backend,
                    descriptor.objectKey,
                    descriptor.providerId,
                    descriptor.etag,
                    sha256.lowercased(),
                    descriptor.sizeBytes,
                    now,
                    key,
                ]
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

    static func markPresent(_ library: LibraryStore, key: String, sha256: String, size: Int64, now: Int64) throws {
        try library.database.write { db in
            try db.execute(
                sql: """
                UPDATE attachments SET
                    local_state = 'present',
                    sha256 = ?,
                    size_bytes = ?,
                    last_accessed_at = ?,
                    updated_at = ?
                WHERE zotero_key = ?
                """,
                arguments: [sha256.lowercased(), size, now, now, key]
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
                sql: "UPDATE attachments SET local_state = 'missing', updated_at = ? WHERE zotero_key = ?",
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

enum AttachmentBytes {
    static func download(
        blobStore: any BlobStore,
        objectKey: String,
        providerId: String?,
        destination: URL,
        expectedSHA256: String?,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> BlobDescriptor {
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
            let actual = try ContentHash.sha256Hex(file: partial)
            if let expected = expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines), !expected.isEmpty,
               actual.caseInsensitiveCompare(expected) != .orderedSame {
                try? FileManager.default.removeItem(at: partial)
                throw BlobStoreError.checksumMismatch(objectKey: objectKey, expected: expected.lowercased(), actual: actual)
            }
            if let remote = descriptor.sha256?.trimmingCharacters(in: .whitespacesAndNewlines), !remote.isEmpty,
               actual.caseInsensitiveCompare(remote) != .orderedSame {
                try? FileManager.default.removeItem(at: partial)
                throw BlobStoreError.checksumMismatch(objectKey: objectKey, expected: remote.lowercased(), actual: actual)
            }
            try commit(partial, to: destination)
            return descriptor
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

    private static func commit(_ partial: URL, to destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.storagePath) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: destination)
        }
    }
}

enum ZoteroAttachmentFile {
    static func download(
        itemKey: String,
        auth: any ZoteroAuthProvider,
        transport: any HTTPTransport,
        baseURL: URL,
        expectedMD5: String?
    ) async throws -> Data {
        let credentials = try await auth.credentials()
        var url = try endpoint(baseURL: baseURL, userID: credentials.userID, itemKey: itemKey)
        var headers = [
            ZoteroHTTP.apiVersionHeader: ZoteroHTTP.apiVersion,
            ZoteroHTTP.apiKeyHeader: credentials.apiKey,
        ]
        var redirects = 0
        while true {
            let response = try await transport.send(HTTPRequest(method: "GET", url: url, headers: headers))
            if [301, 302, 303, 307, 308].contains(response.statusCode) {
                redirects += 1
                guard redirects <= 5, let location = response.header("Location"), !location.isEmpty else {
                    throw ZoteroSyncError.unexpectedStatus(response.statusCode, "redirect")
                }
                guard let next = URL(string: location, relativeTo: url)?.absoluteURL else {
                    throw ZoteroSyncError.unexpectedStatus(response.statusCode, "redirect")
                }
                url = next
                headers = [:]
                continue
            }
            if response.statusCode == 404 {
                throw BlobStoreError.objectNotFound(objectKey: itemKey)
            }
            guard response.statusCode == 200 else {
                throw ZoteroSyncError.unexpectedStatus(response.statusCode, truncateDetail(response.body))
            }
            if let expectedMD5 {
                let actual = Insecure.MD5.hash(data: response.body).map { String(format: "%02x", $0) }.joined()
                guard actual == expectedMD5 else {
                    throw BlobStoreError.checksumMismatch(objectKey: itemKey, expected: expectedMD5, actual: actual)
                }
            }
            return response.body
        }
    }

    private static func endpoint(baseURL: URL, userID: String, itemKey: String) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw ZoteroSyncError.unexpectedStatus(0, "bad base url")
        }
        let prefix = components.path == "/" ? "" : components.path
        let user = userID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? userID
        let key = itemKey.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? itemKey
        components.path = prefix + "/users/\(user)/items/\(key)/file"
        guard let url = components.url else {
            throw ZoteroSyncError.unexpectedStatus(0, "bad file url")
        }
        return url
    }
}
