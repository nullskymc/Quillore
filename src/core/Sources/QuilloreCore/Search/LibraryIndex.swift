#if os(macOS)
import Foundation
import GRDB

public struct IndexFailure: Codable, Equatable, Sendable {
    public var attachmentKey: String
    public var error: String
    /// `local` or `remote`.
    public var phase: String

    public init(attachmentKey: String, error: String, phase: String = "local") {
        self.attachmentKey = attachmentKey
        self.error = error
        self.phase = phase
    }

    enum CodingKeys: String, CodingKey {
        case attachmentKey = "attachment_key"
        case error
        case phase
    }
}

public struct IndexReport: Codable, Equatable, Sendable {
    public var indexedAttachments: Int
    public var skippedUnchanged: Int
    public var skippedMissing: Int
    public var chunksWritten: Int
    public var failed: [IndexFailure]
    public var localIndexed: Int
    public var localSkipped: Int
    public var localFailed: Int
    public var remoteIndexed: Int
    public var remoteSkipped: Int
    public var remoteFailed: Int
    /// Set when the remote phase did not run. `nil` when remote attachments were considered.
    public var remoteSkipReason: String?

    public init(
        indexedAttachments: Int,
        skippedUnchanged: Int,
        skippedMissing: Int,
        chunksWritten: Int,
        failed: [IndexFailure],
        localIndexed: Int = 0,
        localSkipped: Int = 0,
        localFailed: Int = 0,
        remoteIndexed: Int = 0,
        remoteSkipped: Int = 0,
        remoteFailed: Int = 0,
        remoteSkipReason: String? = nil
    ) {
        self.indexedAttachments = indexedAttachments
        self.skippedUnchanged = skippedUnchanged
        self.skippedMissing = skippedMissing
        self.chunksWritten = chunksWritten
        self.failed = failed
        self.localIndexed = localIndexed
        self.localSkipped = localSkipped
        self.localFailed = localFailed
        self.remoteIndexed = remoteIndexed
        self.remoteSkipped = remoteSkipped
        self.remoteFailed = remoteFailed
        self.remoteSkipReason = remoteSkipReason
    }

    enum CodingKeys: String, CodingKey {
        case indexedAttachments = "indexed_attachments"
        case skippedUnchanged = "skipped_unchanged"
        case skippedMissing = "skipped_missing"
        case chunksWritten = "chunks_written"
        case failed
        case localIndexed = "local_indexed"
        case localSkipped = "local_skipped"
        case localFailed = "local_failed"
        case remoteIndexed = "remote_indexed"
        case remoteSkipped = "remote_skipped"
        case remoteFailed = "remote_failed"
        case remoteSkipReason = "remote_skip_reason"
    }

    public func jsonObject() -> [String: Any] {
        [
            "chunks_written": chunksWritten,
            "failed": failed.map { failure in
                [
                    "attachment_key": failure.attachmentKey,
                    "error": failure.error,
                    "phase": failure.phase,
                ]
            },
            "indexed_attachments": indexedAttachments,
            "local_failed": localFailed,
            "local_indexed": localIndexed,
            "local_skipped": localSkipped,
            "remote_failed": remoteFailed,
            "remote_indexed": remoteIndexed,
            "remote_skip_reason": StableJSON.value(remoteSkipReason),
            "remote_skipped": remoteSkipped,
            "skipped_missing": skippedMissing,
            "skipped_unchanged": skippedUnchanged,
        ]
    }
}

/// Incremental PDF chunk index stored in `library.sqlite` `chunks`.
///
/// Skip checks use `attachment_index` (content sha256, embedder id, indexed time).
/// Rows written before that table existed still match `chunks.attachment_sha256`.
/// Local files are read from the vault. Remote PDFs are downloaded into
/// `.quillore/tmp/index-fetch/`, indexed, and deleted. That download does not
/// change `local_state`, write `library/`, or create a symlink.
/// `rebuild` replaces one attachment at a time and keeps chunks it cannot reread.
public struct LibraryIndex: Sendable {
    public let store: LibraryStore
    private let embedGate = EmbedGate()

    public init(store: LibraryStore) {
        self.store = store
    }

    /// `attachmentKeys == nil` indexes every selected PDF. An empty list indexes nothing.
    /// `localAttachmentKeys`, when set, limits only the local phase. An empty list indexes no local file.
    /// Remote indexing is included unless `localOnly` is set or `blobStore` is nil.
    public func run(
        itemKeys: [String]? = nil,
        attachmentKeys: [String]? = nil,
        localAttachmentKeys: [String]? = nil,
        rebuild: Bool = false,
        localOnly: Bool = false,
        embedder: any TextEmbedder,
        chunker: Chunker = Chunker(),
        blobStore: (any BlobStore)? = nil,
        remoteSkipReason: String? = nil,
        materializer: AttachmentMaterializer? = nil,
        notifier: (any VaultChangeNotifying)? = nil,
        log: (@Sendable (String) -> Void)? = nil
    ) async throws -> IndexReport {
        try await runInternal(
            itemKeys: itemKeys,
            attachmentKeys: attachmentKeys,
            localAttachmentKeys: localAttachmentKeys,
            rebuild: rebuild,
            localOnly: localOnly,
            embedderID: embedder.embedderID,
            lazyEmbedder: LazyEmbedder(embedder: embedder),
            releaseEmbedderOnExit: false,
            chunker: chunker,
            blobStore: blobStore,
            remoteSkipReason: remoteSkipReason,
            materializer: materializer,
            notifier: notifier,
            log: log
        )
    }

    /// Runs incremental indexing while deferring `embedderFactory` until an attachment actually needs embedding.
    /// Any `CoreMLEmbedder` produced by `embedderFactory` is released before returning.
    public func run(
        itemKeys: [String]? = nil,
        attachmentKeys: [String]? = nil,
        localAttachmentKeys: [String]? = nil,
        rebuild: Bool = false,
        localOnly: Bool = false,
        embedderID: String = EmbeddingContract.embedderID,
        embedderFactory: @escaping @Sendable () async throws -> any TextEmbedder,
        chunker: Chunker = Chunker(),
        blobStore: (any BlobStore)? = nil,
        remoteSkipReason: String? = nil,
        materializer: AttachmentMaterializer? = nil,
        notifier: (any VaultChangeNotifying)? = nil,
        log: (@Sendable (String) -> Void)? = nil
    ) async throws -> IndexReport {
        try await runInternal(
            itemKeys: itemKeys,
            attachmentKeys: attachmentKeys,
            localAttachmentKeys: localAttachmentKeys,
            rebuild: rebuild,
            localOnly: localOnly,
            embedderID: embedderID,
            lazyEmbedder: LazyEmbedder(loader: embedderFactory),
            releaseEmbedderOnExit: true,
            chunker: chunker,
            blobStore: blobStore,
            remoteSkipReason: remoteSkipReason,
            materializer: materializer,
            notifier: notifier,
            log: log
        )
    }

    private func runInternal(
        itemKeys: [String]?,
        attachmentKeys: [String]?,
        localAttachmentKeys: [String]?,
        rebuild: Bool,
        localOnly: Bool,
        embedderID: String,
        lazyEmbedder: LazyEmbedder,
        releaseEmbedderOnExit: Bool,
        chunker: Chunker,
        blobStore: (any BlobStore)?,
        remoteSkipReason: String?,
        materializer: AttachmentMaterializer?,
        notifier: (any VaultChangeNotifying)?,
        log: (@Sendable (String) -> Void)?
    ) async throws -> IndexReport {
        try VaultWriteGuard.refuse(store.vaultRoot)
        let selected = try resolveItemKeys(itemKeys)
        cleanIndexFetchDirectory()
        defer { cleanIndexFetchDirectory() }
        try deleteOrphans()
        let skipSnapshot = rebuild ? SkipStateSnapshot.empty : try loadSkipStateSnapshot()
        let pendingBackfills = PendingBackfillBuffer()

        var localIndexed = 0
        var localSkipped = 0
        var localFailed = 0
        var skippedMissing = 0
        var chunksWritten = 0
        var failed: [IndexFailure] = []
        var ownedLocal: Set<String> = []

        do {
            let localKeys = localAttachmentKeys ?? attachmentKeys
            for attachment in try attachments(itemKeys: selected, attachmentKeys: localKeys, remote: false) {
                try Task.checkCancellation()
                guard let fileURL = existingFile(attachment.relativePath) else {
                    skippedMissing += 1
                    log?("missing \(attachment.key)")
                    continue
                }
                ownedLocal.insert(attachment.key)
                do {
                    let outcome = try await indexFile(
                        attachment,
                        fileURL: fileURL,
                        rebuild: rebuild,
                        embedder: lazyEmbedder,
                        embedderID: embedderID,
                        chunker: chunker,
                        skipSnapshot: skipSnapshot,
                        pendingBackfills: pendingBackfills
                    )
                    switch outcome {
                    case .indexed(let written):
                        localIndexed += 1
                        chunksWritten += written
                        log?("indexed \(attachment.key) (\(written) chunks)")
                    case .skipped:
                        localSkipped += 1
                        log?("unchanged \(attachment.key)")
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as EmbedderError {
                    throw error
                } catch {
                    localFailed += 1
                    failed.append(IndexFailure(attachmentKey: attachment.key, error: describe(error), phase: "local"))
                    log?("failed \(attachment.key): \(describe(error))")
                }
            }

            var remoteIndexed = 0
            var remoteSkipped = 0
            var remoteFailed = 0
            let skipReason: String?
            if localOnly {
                skipReason = remoteSkipReason ?? "local-only"
                log?("remote skipped: \(skipReason ?? "local-only")")
            } else if let blobStore {
                skipReason = nil
                let remoteRows = try attachments(itemKeys: selected, attachmentKeys: attachmentKeys, remote: true)
                    .filter { !ownedLocal.contains($0.key) && existingFile($0.relativePath) == nil }
                let outcomes = try await indexRemote(
                    remoteRows,
                    rebuild: rebuild,
                    embedder: lazyEmbedder,
                    embedderID: embedderID,
                    chunker: chunker,
                    blobStore: blobStore,
                    materializer: materializer,
                    skipSnapshot: skipSnapshot,
                    pendingBackfills: pendingBackfills
                )
                for outcome in outcomes {
                    switch outcome.kind {
                    case .indexed(let written):
                        remoteIndexed += 1
                        chunksWritten += written
                        log?("indexed remote \(outcome.key) (\(written) chunks)")
                    case .skipped:
                        remoteSkipped += 1
                        log?("unchanged remote \(outcome.key)")
                    case .adopted(let written):
                        localIndexed += 1
                        chunksWritten += written
                        log?("indexed \(outcome.key) (\(written) chunks)")
                    case .adoptedSkip:
                        localSkipped += 1
                        log?("unchanged \(outcome.key)")
                    case .failed(let message):
                        remoteFailed += 1
                        failed.append(IndexFailure(attachmentKey: outcome.key, error: message, phase: "remote"))
                        log?("failed \(outcome.key): \(message)")
                    case .ignored:
                        break
                    }
                }
            } else {
                skipReason = remoteSkipReason ?? "未配置 BlobStore"
                log?("remote skipped: \(skipReason ?? "未配置 BlobStore")")
            }

            try flushPendingBackfills(pendingBackfills)

            if rebuild && selected == nil && attachmentKeys == nil {
                try rebuildFTSIndices()
            }

            if releaseEmbedderOnExit {
                await lazyEmbedder.releaseIfLoaded()
            }

            let report = IndexReport(
                indexedAttachments: localIndexed + remoteIndexed,
                skippedUnchanged: localSkipped + remoteSkipped,
                skippedMissing: skippedMissing,
                chunksWritten: chunksWritten,
                failed: failed,
                localIndexed: localIndexed,
                localSkipped: localSkipped,
                localFailed: localFailed,
                remoteIndexed: remoteIndexed,
                remoteSkipped: remoteSkipped,
                remoteFailed: remoteFailed,
                remoteSkipReason: skipReason
            )
            notifier?.vaultDidChange()
            return report
        } catch {
            if releaseEmbedderOnExit {
                await lazyEmbedder.releaseIfLoaded()
            }
            throw error
        }
    }

    private actor LazyEmbedder {
        private var cached: (any TextEmbedder)?
        private var loading: Task<any TextEmbedder, Error>?
        private let loader: @Sendable () async throws -> any TextEmbedder

        init(embedder: any TextEmbedder) {
            self.cached = embedder
            self.loader = { embedder }
        }

        init(loader: @escaping @Sendable () async throws -> any TextEmbedder) {
            self.cached = nil
            self.loader = loader
        }

        func get() async throws -> any TextEmbedder {
            if let cached { return cached }
            if let loading { return try await loading.value }
            let task = Task { [loader] in
                try await loader()
            }
            loading = task
            do {
                let loaded = try await task.value
                cached = loaded
                loading = nil
                return loaded
            } catch {
                loading = nil
                throw error
            }
        }

        func releaseIfLoaded() {
            loading?.cancel()
            loading = nil
            (cached as? CoreMLEmbedder)?.release()
            cached = nil
        }
    }

    private struct IndexedAttachmentState: Sendable {
        var contentSHA256: String
        var embedderID: String
    }

    private struct SkipStateSnapshot: Sendable {
        var indexed: [String: IndexedAttachmentState]
        var legacyHashes: [String: String]

        static let empty = SkipStateSnapshot(indexed: [:], legacyHashes: [:])
    }

    private struct AttachmentRow: Sendable {
        var key: String
        var itemKey: String
        var title: String
        var relativePath: String
        var sha256: String?
        var sizeBytes: Int64?
        var localState: String
        var remoteBackend: String?
        var remoteObjectKey: String?
        var remoteProviderId: String?
        var extra: String?
    }

    private enum FileOutcome {
        case indexed(Int)
        case skipped
    }

    private struct RemoteOutcome: Sendable {
        enum Kind: Sendable {
            case indexed(Int)
            case skipped
            case adopted(Int)
            case adoptedSkip
            case failed(String)
            case ignored
        }

        var key: String
        var kind: Kind
    }

    private func resolveItemKeys(_ itemKeys: [String]?) throws -> [String]? {
        guard let itemKeys else { return nil }
        let trimmed = itemKeys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if trimmed.isEmpty { return nil }
        if trimmed.contains(where: \.isEmpty) {
            throw LibraryError.invalidArgument("--item must not be empty")
        }
        var resolved: [String] = []
        for raw in trimmed {
            guard let key = try store.resolveItemKey(raw) else {
                throw LibraryError.itemNotFound(raw)
            }
            if !resolved.contains(key) {
                resolved.append(key)
            }
        }
        return resolved
    }

    private func attachments(itemKeys: [String]?, attachmentKeys: [String]?, remote: Bool) throws -> [AttachmentRow] {
        if let attachmentKeys, attachmentKeys.isEmpty { return [] }
        let selected = itemKeys.map(Set.init)
        let selectedAttachments = attachmentKeys.map { Set($0) }
        let stateSQL = remote ? "" : "AND a.local_state IN ('present', 'dirty')"
        return try store.database.read { database in
            let rows = try Row.fetchAll(
                database,
                sql: """
                SELECT a.zotero_key, a.parent_item_key, a.rel_path, a.sha256, a.size_bytes, a.local_state,
                       a.remote_backend, a.remote_object_key, a.remote_provider_id, i.title, i.extra
                FROM attachments a
                JOIN items i ON i.zotero_key = a.parent_item_key
                WHERE lower(a.content_type) = 'application/pdf'
                  \(stateSQL)
                ORDER BY a.zotero_key
                """
            )
            return rows.compactMap { row in
                let itemKey: String = row["parent_item_key"]
                let key: String = row["zotero_key"]
                if let selected, !selected.contains(itemKey) {
                    return nil
                }
                if let selectedAttachments, !selectedAttachments.contains(key) {
                    return nil
                }
                let sha: String? = row["sha256"]
                let size: Int64? = row["size_bytes"]
                let backend: String? = row["remote_backend"]
                let objectKey: String? = row["remote_object_key"]
                let provider: String? = row["remote_provider_id"]
                let extra: String? = row["extra"]
                return AttachmentRow(
                    key: key,
                    itemKey: itemKey,
                    title: row["title"],
                    relativePath: row["rel_path"],
                    sha256: sha,
                    sizeBytes: size,
                    localState: row["local_state"],
                    remoteBackend: backend,
                    remoteObjectKey: objectKey,
                    remoteProviderId: provider,
                    extra: extra
                )
            }
        }
    }

    private func indexFile(
        _ attachment: AttachmentRow,
        fileURL: URL,
        rebuild: Bool,
        embedder: LazyEmbedder,
        embedderID: String,
        chunker: Chunker,
        skipSnapshot: SkipStateSnapshot,
        pendingBackfills: PendingBackfillBuffer
    ) async throws -> FileOutcome {
        let digest = try comparisonDigest(column: attachment.sha256, file: fileURL)
        if !rebuild, isUnchanged(
            attachmentKey: attachment.key,
            digest: digest,
            embedderID: embedderID,
            snapshot: skipSnapshot,
            pendingBackfills: pendingBackfills
        ) {
            return .skipped
        }
        let activeEmbedder = try await embedder.get()
        let written = try indexAttachment(
            attachment,
            fileURL: fileURL,
            digest: digest,
            embedder: activeEmbedder,
            embedderID: activeEmbedder.embedderID,
            chunker: chunker
        )
        return .indexed(written)
    }

    private func indexRemote(
        _ rows: [AttachmentRow],
        rebuild: Bool,
        embedder: LazyEmbedder,
        embedderID: String,
        chunker: Chunker,
        blobStore: any BlobStore,
        materializer: AttachmentMaterializer?,
        skipSnapshot: SkipStateSnapshot,
        pendingBackfills: PendingBackfillBuffer
    ) async throws -> [RemoteOutcome] {
        if rows.isEmpty { return [] }
        var outcomes: [RemoteOutcome] = []
        outcomes.reserveCapacity(rows.count)
        try await withThrowingTaskGroup(of: RemoteOutcome.self) { group in
            var nextIndex = 0
            func enqueue() {
                guard nextIndex < rows.count else { return }
                let row = rows[nextIndex]
                nextIndex += 1
                group.addTask {
                    try await self.processRemote(
                        row,
                        rebuild: rebuild,
                        embedder: embedder,
                        embedderID: embedderID,
                        chunker: chunker,
                        blobStore: blobStore,
                        materializer: materializer,
                        skipSnapshot: skipSnapshot,
                        pendingBackfills: pendingBackfills
                    )
                }
            }
            let width = min(2, rows.count)
            for _ in 0..<width {
                enqueue()
            }
            var running = width
            while running > 0 {
                guard let outcome = try await group.next() else { break }
                outcomes.append(outcome)
                running -= 1
                if nextIndex < rows.count {
                    enqueue()
                    running += 1
                }
            }
        }
        return outcomes
    }

    private func processRemote(
        _ row: AttachmentRow,
        rebuild: Bool,
        embedder: LazyEmbedder,
        embedderID: String,
        chunker: Chunker,
        blobStore: any BlobStore,
        materializer: AttachmentMaterializer?,
        skipSnapshot: SkipStateSnapshot,
        pendingBackfills: PendingBackfillBuffer
    ) async throws -> RemoteOutcome {
        try Task.checkCancellation()
        if let local = await adoptedLocalFile(row, materializer: materializer) {
            do {
                let outcome = try await indexFile(
                    row,
                    fileURL: local,
                    rebuild: rebuild,
                    embedder: embedder,
                    embedderID: embedderID,
                    chunker: chunker,
                    skipSnapshot: skipSnapshot,
                    pendingBackfills: pendingBackfills
                )
                switch outcome {
                case .indexed(let written):
                    return RemoteOutcome(key: row.key, kind: .adopted(written))
                case .skipped:
                    return RemoteOutcome(key: row.key, kind: .adoptedSkip)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as EmbedderError {
                throw error
            } catch {
                return RemoteOutcome(key: row.key, kind: .failed(describe(error)))
            }
        }

        let known = knownContentSHA(column: row.sha256, extra: row.extra)
        if !rebuild, let known, isUnchanged(
            attachmentKey: row.key,
            digest: known,
            embedderID: embedderID,
            snapshot: skipSnapshot,
            pendingBackfills: pendingBackfills
        ) {
            return RemoteOutcome(key: row.key, kind: .skipped)
        }

        let hintedKey = preferredObjectKey(row)
        let descriptor: BlobDescriptor?
        do {
            descriptor = try await statRemote(blobStore, row: row, objectKey: hintedKey)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return RemoteOutcome(key: row.key, kind: .failed(describe(error)))
        }
        guard let descriptor else {
            return RemoteOutcome(key: row.key, kind: .ignored)
        }
        let metaSHA = normalized(descriptor.sha256)
        if !rebuild, let metaSHA, known == nil, isUnchanged(
            attachmentKey: row.key,
            digest: metaSHA,
            embedderID: embedderID,
            snapshot: skipSnapshot,
            pendingBackfills: pendingBackfills
        ) {
            return RemoteOutcome(key: row.key, kind: .skipped)
        }

        let temp = temporaryPDF(for: row.key)
        defer { try? FileManager.default.removeItem(at: temp) }
        do {
            try Task.checkCancellation()
            if let local = await adoptedLocalFile(row, materializer: materializer) {
                let outcome = try await indexFile(
                    row,
                    fileURL: local,
                    rebuild: rebuild,
                    embedder: embedder,
                    embedderID: embedderID,
                    chunker: chunker,
                    skipSnapshot: skipSnapshot,
                    pendingBackfills: pendingBackfills
                )
                switch outcome {
                case .indexed(let written):
                    return RemoteOutcome(key: row.key, kind: .adopted(written))
                case .skipped:
                    return RemoteOutcome(key: row.key, kind: .adoptedSkip)
                }
            }
            let activeEmbedder = try await embedder.get()
            let expected = known ?? metaSHA
            let downloaded = try await AttachmentBytes.download(
                blobStore: blobStore,
                objectKey: descriptor.objectKey,
                providerId: row.remoteProviderId ?? descriptor.providerId,
                destination: temp,
                expectedSHA256: expected,
                onProgress: nil
            )
            try Task.checkCancellation()
            if downloaded.descriptor.sizeBytes > 0, downloaded.sizeBytes != downloaded.descriptor.sizeBytes {
                throw BlobStoreError.io("size mismatch for \(descriptor.objectKey)")
            }
            let digest = downloaded.sha256
            if let expected, digest.caseInsensitiveCompare(expected) != .orderedSame {
                throw BlobStoreError.checksumMismatch(objectKey: descriptor.objectKey, expected: expected, actual: digest)
            }
            let written = try indexAttachment(
                row,
                fileURL: temp,
                digest: digest,
                embedder: activeEmbedder,
                embedderID: activeEmbedder.embedderID,
                chunker: chunker
            )
            return RemoteOutcome(key: row.key, kind: .indexed(written))
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as EmbedderError {
            throw error
        } catch {
            return RemoteOutcome(key: row.key, kind: .failed(describe(error)))
        }
    }

    private func statRemote(_ blobStore: any BlobStore, row: AttachmentRow, objectKey: String) async throws -> BlobDescriptor? {
        if let found = try await blobStore.stat(objectKey: objectKey, providerId: blank(row.remoteProviderId) ? nil : row.remoteProviderId) {
            return found
        }
        if objectKey != row.relativePath {
            return try await blobStore.stat(objectKey: row.relativePath, providerId: nil)
        }
        return nil
    }

    private func adoptedLocalFile(_ row: AttachmentRow, materializer: AttachmentMaterializer?) async -> URL? {
        if let materializer, let url = await materializer.localFileIfPresentOrInflight(attachmentKey: row.key) {
            return url
        }
        return existingFile(row.relativePath)
    }

    private func preferredObjectKey(_ row: AttachmentRow) -> String {
        if let key = row.remoteObjectKey, !blank(key) {
            return key
        }
        return row.relativePath
    }

    private func knownContentSHA(column: String?, extra: String?) -> String? {
        if let column = normalized(column) {
            return column
        }
        guard let extra else { return nil }
        let prefix = "quillore_sha256:"
        for line in extra.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix(prefix) else { continue }
            return normalized(String(trimmed.dropFirst(prefix.count)))
        }
        return nil
    }

    private func comparisonDigest(column: String?, file: URL) throws -> String {
        if let column = normalized(column) {
            return column
        }
        return try ContentHash.sha256Hex(file: file)
    }

    private func loadSkipStateSnapshot() throws -> SkipStateSnapshot {
        try store.database.read { database in
            var indexed: [String: IndexedAttachmentState] = [:]
            let indexRows = try Row.fetchAll(
                database,
                sql: "SELECT attachment_key, content_sha256, embedder_id FROM attachment_index"
            )
            indexed.reserveCapacity(indexRows.count)
            for row in indexRows {
                let key: String = row["attachment_key"]
                let sha: String = row["content_sha256"]
                let embedderID: String = row["embedder_id"]
                indexed[key] = IndexedAttachmentState(contentSHA256: sha, embedderID: embedderID)
            }

            let legacyRows = try Row.fetchAll(
                database,
                sql: """
                SELECT DISTINCT attachment_key, attachment_sha256
                FROM chunks
                WHERE attachment_key NOT IN (SELECT attachment_key FROM attachment_index)
                """
            )
            var legacyHashes: [String: String] = [:]
            var ambiguousKeys: Set<String> = []
            for row in legacyRows {
                let key: String = row["attachment_key"]
                let sha: String = row["attachment_sha256"]
                if ambiguousKeys.contains(key) {
                    continue
                }
                if legacyHashes[key] != nil {
                    legacyHashes.removeValue(forKey: key)
                    ambiguousKeys.insert(key)
                } else {
                    legacyHashes[key] = sha
                }
            }

            return SkipStateSnapshot(indexed: indexed, legacyHashes: legacyHashes)
        }
    }

    private func isUnchanged(
        attachmentKey: String,
        digest: String,
        embedderID: String,
        snapshot: SkipStateSnapshot,
        pendingBackfills: PendingBackfillBuffer
    ) -> Bool {
        if let row = snapshot.indexed[attachmentKey] {
            return row.contentSHA256.caseInsensitiveCompare(digest) == .orderedSame
                && row.embedderID == embedderID
        }
        if let stored = snapshot.legacyHashes[attachmentKey],
           stored.caseInsensitiveCompare(digest) == .orderedSame {
            pendingBackfills.append(attachmentKey: attachmentKey, digest: digest, embedderID: embedderID)
            return true
        }
        return false
    }

    private func flushPendingBackfills(_ buffer: PendingBackfillBuffer) throws {
        let entries = buffer.drain()
        guard !entries.isEmpty else { return }
        try store.database.write { database in
            for entry in entries {
                try recordIndexed(
                    attachmentKey: entry.attachmentKey,
                    digest: entry.digest,
                    embedderID: entry.embedderID,
                    database: database
                )
            }
        }
    }

    private func indexAttachment(
        _ attachment: AttachmentRow,
        fileURL: URL,
        digest: String,
        embedder: any TextEmbedder,
        embedderID: String,
        chunker: Chunker
    ) throws -> Int {
        try embedGate.sync {
            let pages = try DocumentReader.pageTexts(at: fileURL)
            var active = chunker
            let title = EmbeddingContract.sanitizePassage(attachment.title)
            active.title = title.isEmpty ? nil : title
            if active.tokenCounter == nil, embedder.tokenCount(for: "probe") != nil {
                active.tokenCounter = { text in
                    embedder.tokenCount(for: text) ?? Chunker.estimateTokenCount(text)
                }
            }
            let pieces = active.chunk(pages: pages, attachmentKey: attachment.key)
            var vectors: [[Float]] = []
            vectors.reserveCapacity(pieces.count)
            let preNormalized = embedder is CoreMLEmbedder
            for piece in pieces {
                let raw = try embedder.embed(text: piece.embedText, purpose: .passage)
                vectors.append(preNormalized ? raw : VectorMath.l2Normalize(raw))
            }
            let segmentedTexts = pieces.map { SearchTextTokenizer.tokenizeForIndex($0.text) }
            try store.database.write { database in
                try database.execute(
                    sql: "DELETE FROM chunks WHERE attachment_key = ?",
                    arguments: [attachment.key]
                )
                for ((piece, segmented), vector) in zip(zip(pieces, segmentedTexts), vectors) {
                    try database.execute(
                        sql: """
                        INSERT INTO chunks (
                            chunk_id, item_key, attachment_key, attachment_sha256,
                            page_num, chunk_index, text_content, embedding
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        arguments: [
                            piece.chunkID,
                            attachment.itemKey,
                            attachment.key,
                            digest.lowercased(),
                            piece.pageNumber,
                            piece.chunkIndex,
                            piece.text,
                            VectorMath.float32Data(vector),
                        ]
                    )
                    let rowID = database.lastInsertedRowID
                    try database.execute(
                        sql: """
                        INSERT INTO fts_chunks (rowid, chunk_id, item_key, text_segmented)
                        VALUES (?, ?, ?, ?)
                        """,
                        arguments: [rowID, piece.chunkID, attachment.itemKey, segmented]
                    )
                }
                try recordIndexed(
                    attachmentKey: attachment.key,
                    digest: digest,
                    embedderID: embedderID,
                    database: database
                )
            }
            return pieces.count
        }
    }

    private func recordIndexed(attachmentKey: String, digest: String, embedderID: String, database: Database) throws {
        let now = Int64(Date().timeIntervalSince1970.rounded())
        try database.execute(
            sql: """
            INSERT INTO attachment_index (attachment_key, content_sha256, embedder_id, indexed_at)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(attachment_key) DO UPDATE SET
                content_sha256 = excluded.content_sha256,
                embedder_id = excluded.embedder_id,
                indexed_at = excluded.indexed_at
            """,
            arguments: [attachmentKey, digest.lowercased(), embedderID, now]
        )
    }

    private func deleteOrphans() throws {
        try store.database.write { database in
            try database.execute(
                sql: """
                DELETE FROM chunks
                WHERE attachment_key NOT IN (SELECT zotero_key FROM attachments)
                   OR item_key NOT IN (SELECT zotero_key FROM items)
                """
            )
            try database.execute(
                sql: """
                DELETE FROM fts_chunks
                WHERE rowid NOT IN (SELECT rowid FROM chunks)
                """
            )
            try database.execute(
                sql: """
                DELETE FROM attachment_index
                WHERE attachment_key NOT IN (
                    SELECT a.zotero_key
                    FROM attachments a
                    JOIN items i ON i.zotero_key = a.parent_item_key
                )
                """
            )
        }
    }

    private func rebuildFTSIndices() throws {
        try store.database.write { database in
            try LibraryStore.refreshAllSearchIndices(database)
            try database.execute(
                sql: """
                DELETE FROM fts_chunks
                WHERE rowid NOT IN (SELECT rowid FROM chunks)
                """
            )
            let missing = try Row.fetchAll(
                database,
                sql: """
                SELECT rowid, chunk_id, item_key, text_content
                FROM chunks
                WHERE rowid NOT IN (SELECT rowid FROM fts_chunks)
                """
            )
            for row in missing {
                let rowID: Int64 = row["rowid"]
                let chunkID: String = row["chunk_id"]
                let itemKey: String = row["item_key"]
                let textContent: String = row["text_content"]
                let segmented = SearchTextTokenizer.tokenizeForIndex(textContent)
                try database.execute(
                    sql: """
                    INSERT INTO fts_chunks (rowid, chunk_id, item_key, text_segmented)
                    VALUES (?, ?, ?, ?)
                    """,
                    arguments: [rowID, chunkID, itemKey, segmented]
                )
            }
        }
    }

    private func existingFile(_ relativePath: String) -> URL? {
        guard let fileURL = try? VaultLayout(root: store.vaultRoot).url(relativePath: relativePath) else {
            return nil
        }
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: fileURL.storagePath, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return nil
        }
        return fileURL
    }

    private func indexFetchDirectory() -> URL {
        store.vaultRoot
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("tmp", isDirectory: true)
            .appendingPathComponent("index-fetch", isDirectory: true)
    }

    private func cleanIndexFetchDirectory() {
        let directory = indexFetchDirectory()
        if directory.resourceValuesOrNil?.isSymbolicLink == true {
            try? FileManager.default.removeItem(at: directory)
            return
        }
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isSymbolicLinkKey]
        ) else {
            return
        }
        for child in children {
            if child.resourceValuesOrNil?.isSymbolicLink == true {
                try? FileManager.default.removeItem(at: child)
                continue
            }
            try? FileManager.default.removeItem(at: child)
        }
    }

    private func temporaryPDF(for key: String) -> URL {
        let directory = indexFetchDirectory()
        if directory.resourceValuesOrNil?.isSymbolicLink == true {
            try? FileManager.default.removeItem(at: directory)
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let safe = key.filter { $0.isLetter || $0.isNumber }
        let name = (safe.isEmpty ? "attachment" : safe) + "-" + UUID().uuidString + ".pdf"
        return directory.appendingPathComponent(name)
    }

    private func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    private func blank(_ value: String?) -> Bool {
        normalized(value) == nil
    }

    private func describe(_ error: Error) -> String {
        String(describing: error)
    }
}

private struct PendingBackfill: Sendable {
    var attachmentKey: String
    var digest: String
    var embedderID: String
}

private final class PendingBackfillBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: PendingBackfill] = [:]
    private var order: [String] = []

    func append(attachmentKey: String, digest: String, embedderID: String) {
        lock.lock()
        defer { lock.unlock() }
        if entries[attachmentKey] == nil {
            order.append(attachmentKey)
        }
        entries[attachmentKey] = PendingBackfill(
            attachmentKey: attachmentKey,
            digest: digest,
            embedderID: embedderID
        )
    }

    func drain() -> [PendingBackfill] {
        lock.lock()
        defer { lock.unlock() }
        let result = order.compactMap { entries[$0] }
        entries.removeAll(keepingCapacity: false)
        order.removeAll(keepingCapacity: false)
        return result
    }
}

private final class EmbedGate: @unchecked Sendable {
    private let lock = NSLock()

    func sync<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

private extension URL {
    var resourceValuesOrNil: URLResourceValues? {
        try? resourceValues(forKeys: [.isSymbolicLinkKey])
    }
}
#endif
