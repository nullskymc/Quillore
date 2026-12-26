import Foundation
import GRDB
import QuilloreCore

struct LibraryConfigSnapshot: Sendable {
    let config: VaultBlobConfig
    let postgresSyncURL: String?
    let pendingLegacyPostgresSyncURL: String?
    let postgresTokenConfigured: Bool
}

struct LibraryDataSnapshot: Sendable {
    let collections: [AppCollection]
    let items: [AppLibraryItem]
    let lastSeq: Int64
}

struct LibraryBootstrapResult: Sendable {
    let config: LibraryConfigSnapshot
    let snapshot: LibraryDataSnapshot
}

struct LibrarySyncResult: Sendable {
    let pulled: BlobMetadataSyncReport
    let pushed: BlobMetadataSyncReport
    let lastSeq: Int64
    let snapshot: LibraryDataSnapshot?
}

struct MaterializePDFResult: Sendable {
    let url: URL
    let item: AppLibraryItem?
}

struct HighlightCreationResult: Sendable {
    let annotation: StoredAnnotation
    let annotations: [StoredAnnotation]
    let item: AppLibraryItem?
}

struct AnnotationDeletionResult: Sendable {
    let annotations: [StoredAnnotation]?
    let item: AppLibraryItem?
}

struct S3SettingsValues: Sendable {
    let endpoint: String
    let region: String
    let bucket: String
    let prefix: String
}

/// Dedicated background actor owning a single reused `LibraryStore` and all SQLite,
/// filesystem, and Keychain I/O for the iOS app.
actor LibraryBackgroundStore {
    let vaultRoot: URL
    private let keychain: any KeychainStore
    private let userConfigStore: QuilloreUserConfigStore
    private var cachedStore: LibraryStore?

    private struct PendingReadingProgress: Sendable {
        var page: Int
        var markDirty: Bool
    }

    private var pendingReadingProgress: [String: PendingReadingProgress] = [:]
    private var latestReadingProgressSequence: [String: UInt64] = [:]
    private var readingProgressFlushTasks: [String: Task<Void, Never>] = [:]
    private static let readingProgressDebounceNanoseconds: UInt64 = 350_000_000

    init(
        vaultRoot: URL,
        keychain: any KeychainStore,
        userConfigStore: QuilloreUserConfigStore = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
    ) {
        self.vaultRoot = vaultRoot
        self.keychain = keychain
        self.userConfigStore = userConfigStore
    }

    private func openStore() throws -> LibraryStore {
        if let cachedStore {
            return cachedStore
        }
        try FileManager.default.createDirectory(at: vaultRoot, withIntermediateDirectories: true)
        let store = try LibraryStore.shared(vaultRoot: vaultRoot)
        cachedStore = store
        return store
    }

    func bootstrap() throws -> LibraryBootstrapResult {
        let store = try openStore()
        let configSnapshot = loadConfig()
        let snap = try store.appSnapshot()
        let activeItems = snap.items.filter { $0.trashedAt == nil }
        let lastSeq = (try? PostgresMetadataSync.loadLastSeq(store: store)) ?? 0

        return LibraryBootstrapResult(
            config: configSnapshot,
            snapshot: LibraryDataSnapshot(
                collections: snap.collections,
                items: activeItems,
                lastSeq: lastSeq
            )
        )
    }

    func loadConfig() -> LibraryConfigSnapshot {
        let config = (try? VaultBlobConfig.load(vaultRoot: vaultRoot)) ?? VaultBlobConfig()
        let pgURL = try? userConfigStore.resolvePostgresSyncURL(vaultRoot: vaultRoot)
        let pendingLegacy = try? userConfigStore.pendingLegacyPostgresSyncURL(vaultRoot: vaultRoot)
        let tokenConfigured = (try? PostgresSyncCredentials.loadToken(from: keychain, forEndpoint: pgURL)) != nil
        return LibraryConfigSnapshot(
            config: config,
            postgresSyncURL: pgURL,
            pendingLegacyPostgresSyncURL: pendingLegacy,
            postgresTokenConfigured: tokenConfigured
        )
    }

    func loadSnapshot() throws -> LibraryDataSnapshot {
        let store = try openStore()
        let snap = try store.appSnapshot()
        let activeItems = snap.items.filter { $0.trashedAt == nil }
        let lastSeq = (try? PostgresMetadataSync.loadLastSeq(store: store)) ?? 0
        return LibraryDataSnapshot(
            collections: snap.collections,
            items: activeItems,
            lastSeq: lastSeq
        )
    }

    func refreshCacheBytes() -> Int64 {
        computeCacheBytes()
    }

    func loadPostgresToken(forEndpoint endpoint: String?) -> String? {
        try? PostgresSyncCredentials.loadToken(from: keychain, forEndpoint: endpoint)
    }

    func loadS3Settings() -> S3SettingsValues {
        let svc = S3BlobStore.keychainService
        let endpoint = (try? keychain.copyPassword(service: svc, account: "endpoint")) ?? ""
        let region = (try? keychain.copyPassword(service: svc, account: "region")) ?? "auto"
        let bucket = (try? keychain.copyPassword(service: svc, account: "bucket")) ?? ""
        let prefix = (try? keychain.copyPassword(service: svc, account: "keyPrefix")) ?? ""
        return S3SettingsValues(endpoint: endpoint, region: region, bucket: bucket, prefix: prefix)
    }

    func searchItemKeys(query: String) -> Set<String>? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let ftsQuery = SearchTextTokenizer.ftsMatchQuery(from: trimmed) else { return nil }
        guard !Task.isCancelled else { return nil }
        guard let store = try? openStore() else { return nil }
        let hits = (try? store.database.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT item_key FROM fts_items WHERE fts_items MATCH ? LIMIT 200",
                arguments: [ftsQuery]
            )
        }) ?? []
        return Set(hits)
    }

    func listAnnotations(attachmentKey: String) -> [StoredAnnotation] {
        guard !Task.isCancelled else { return [] }
        guard let store = try? openStore() else { return [] }
        return (try? AnnotationStore(library: store).list(attachmentKey: attachmentKey)) ?? []
    }

    func sync(
        endpoint: String,
        token: String,
        transport: any HTTPTransport
    ) async throws -> LibrarySyncResult {
        let client = try PostgresSyncClient(endpoint: endpoint, token: token, transport: transport)
        let pulled = try await PostgresMetadataSync.pull(vaultRoot: vaultRoot, client: client)
        let pushed = try await PostgresMetadataSync.push(vaultRoot: vaultRoot, client: client)
        if pulled.pulled.total > 0 {
            let snapshot = try loadSnapshot()
            return LibrarySyncResult(
                pulled: pulled,
                pushed: pushed,
                lastSeq: snapshot.lastSeq,
                snapshot: snapshot
            )
        }
        let store = try openStore()
        let lastSeq = (try? PostgresMetadataSync.loadLastSeq(store: store)) ?? Int64(pushed.localSeq)
        return LibrarySyncResult(
            pulled: pulled,
            pushed: pushed,
            lastSeq: lastSeq,
            snapshot: nil
        )
    }

    func materializePDF(
        attachmentKey: String,
        transport: any HTTPTransport
    ) async throws -> MaterializePDFResult {
        let cfg = try VaultBlobConfig.load(vaultRoot: vaultRoot)
        let blob = try await BlobStoreFactory.make(
            vaultRoot: vaultRoot,
            config: cfg,
            transport: transport,
            keychain: keychain
        )
        let materializer = AttachmentMaterializer(vaultRoot: vaultRoot, store: blob)
        let url = try await materializer.materialize(attachmentKey: attachmentKey, onProgress: nil)
        let store = try openStore()
        let parentItemKey = try store.database.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT parent_item_key FROM attachments WHERE zotero_key = ?",
                arguments: [attachmentKey]
            )
        }
        let item = try parentItemKey.flatMap { try store.appItem(key: $0) }
        return MaterializePDFResult(url: url, item: item)
    }

    func saveNote(itemKey: String, noteKey: String?, markdown: String) throws -> AppLibraryItem? {
        let store = try openStore()
        let saved = try store.saveNote(itemKey: itemKey, noteKey: noteKey, markdown: markdown)
        return try store.appItem(key: saved.itemKey)
    }

    func deleteNote(noteKey: String) throws -> AppLibraryItem? {
        let store = try openStore()
        let trimmed = noteKey.trimmingCharacters(in: .whitespacesAndNewlines)
        var parentItemKey: String? = nil
        if !trimmed.isEmpty {
            parentItemKey = try store.database.read { db in
                try String.fetchOne(
                    db,
                    sql: "SELECT parent_item_key FROM notes WHERE zotero_key = ?",
                    arguments: [trimmed]
                )
            }
        }
        try store.deleteNote(noteKey: noteKey)
        return try parentItemKey.flatMap { try store.appItem(key: $0) }
    }

    func createHighlight(
        attachmentKey: String,
        parentItemKey: String,
        pageIndex: Int,
        rects: [[Double]],
        pageHeight: Double,
        text: String?,
        color: String
    ) throws -> HighlightCreationResult {
        let store = try openStore()
        let annotationStore = AnnotationStore(library: store)
        let ann = try annotationStore.create(
            attachmentKey: attachmentKey,
            type: "highlight",
            color: color,
            pageIndex: pageIndex,
            rects: rects,
            text: text,
            comment: nil,
            pageLabel: String(pageIndex + 1),
            pageHeight: pageHeight
        )
        let updatedAnnotations = (try? annotationStore.list(attachmentKey: attachmentKey)) ?? []
        let item = try store.appItem(key: ann.parentItemKey)
        return HighlightCreationResult(
            annotation: ann,
            annotations: updatedAnnotations,
            item: item
        )
    }

    func deleteAnnotation(key: String, attachmentKey: String?) throws -> AnnotationDeletionResult {
        let store = try openStore()
        let annotationStore = AnnotationStore(library: store)
        let parentItemKey = try annotationStore.annotation(key: key)?.parentItemKey
        try annotationStore.delete(key: key)
        let updatedAnnotations = attachmentKey.map {
            (try? annotationStore.list(attachmentKey: $0)) ?? []
        }
        let item = try parentItemKey.flatMap { try store.appItem(key: $0) }
        return AnnotationDeletionResult(annotations: updatedAnnotations, item: item)
    }

    func scheduleReadingPage(attachmentKey: String, page: Int, sequence: UInt64) {
        if let existingSeq = latestReadingProgressSequence[attachmentKey], sequence < existingSeq {
            return
        }
        latestReadingProgressSequence[attachmentKey] = sequence
        let previousMarkDirty = pendingReadingProgress[attachmentKey]?.markDirty ?? false
        pendingReadingProgress[attachmentKey] = PendingReadingProgress(
            page: page,
            markDirty: previousMarkDirty
        )
        readingProgressFlushTasks[attachmentKey]?.cancel()
        readingProgressFlushTasks[attachmentKey] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.readingProgressDebounceNanoseconds)
            guard !Task.isCancelled else { return }
            await self?.flushPendingReadingProgress(
                attachmentKey: attachmentKey,
                expectedSequence: sequence
            )
        }
    }

    func flushReadingPage(attachmentKey: String, page: Int, markDirty: Bool, sequence: UInt64) {
        let effectivePage: Int
        if let existingSeq = latestReadingProgressSequence[attachmentKey], sequence < existingSeq {
            effectivePage = pendingReadingProgress[attachmentKey]?.page ?? page
        } else {
            latestReadingProgressSequence[attachmentKey] = sequence
            effectivePage = page
        }
        let previousMarkDirty = pendingReadingProgress[attachmentKey]?.markDirty ?? false
        readingProgressFlushTasks[attachmentKey]?.cancel()
        readingProgressFlushTasks.removeValue(forKey: attachmentKey)
        pendingReadingProgress.removeValue(forKey: attachmentKey)
        writeReadingProgress(
            attachmentKey: attachmentKey,
            page: effectivePage,
            markDirty: markDirty || previousMarkDirty
        )
    }

    func savePostgresConfig(endpoint: String, token: String, clearToken: Bool) throws -> LibraryConfigSnapshot {
        let cleaned = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let previousEndpoint = try? userConfigStore.postgresSyncURL()
        let savedEndpoint = try userConfigStore.setPostgresSyncURL(cleaned.isEmpty ? nil : cleaned)
        if clearToken {
            try PostgresSyncCredentials.deleteToken(forEndpoint: savedEndpoint ?? previousEndpoint, from: keychain)
        } else if !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let targetEndpoint = savedEndpoint, !targetEndpoint.isEmpty else {
                throw PostgresSyncError.invalidEndpoint(endpoint)
            }
            try PostgresSyncCredentials.saveToken(token, forEndpoint: targetEndpoint, to: keychain)
        }
        return loadConfig()
    }

    func dismissLegacyPostgresSyncURL() -> LibraryConfigSnapshot {
        try? userConfigStore.dismissLegacyPostgresSyncURL(vaultRoot: vaultRoot)
        return loadConfig()
    }

    func testPostgresConnection(
        endpoint: String,
        token: String,
        transport: any HTTPTransport
    ) async throws -> PostgresSyncStatus {
        let resolvedURL = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try PostgresSyncClient.parseEndpoint(resolvedURL)
        let savedToken = try PostgresSyncCredentials.loadToken(from: keychain, forEndpoint: resolvedURL)
        let inputToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedToken = inputToken.isEmpty ? (savedToken ?? "") : inputToken
        let client = try PostgresSyncClient(endpoint: resolvedURL, token: resolvedToken, transport: transport)
        return try await client.status()
    }

    func saveS3Config(
        endpoint: String,
        region: String,
        bucket: String,
        prefix: String,
        accessKey: String,
        secretKey: String
    ) throws -> LibraryConfigSnapshot {
        let svc = S3BlobStore.keychainService
        try keychain.setPassword(service: svc, account: "endpoint", value: endpoint.trimmingCharacters(in: .whitespacesAndNewlines))
        try keychain.setPassword(service: svc, account: "region", value: region.trimmingCharacters(in: .whitespacesAndNewlines))
        try keychain.setPassword(service: svc, account: "bucket", value: bucket.trimmingCharacters(in: .whitespacesAndNewlines))
        try keychain.setPassword(service: svc, account: "keyPrefix", value: prefix.trimmingCharacters(in: .whitespacesAndNewlines))
        if !accessKey.isEmpty {
            try keychain.setPassword(service: svc, account: "accessKeyId", value: accessKey)
        }
        if !secretKey.isEmpty {
            try keychain.setPassword(service: svc, account: "secretAccessKey", value: secretKey)
        }
        var updated = try VaultBlobConfig.load(vaultRoot: vaultRoot)
        updated.activeBlobBackend = "s3"
        updated.cachePolicy = "on_demand"
        try updated.save(vaultRoot: vaultRoot)
        return loadConfig()
    }

    func clearPDFCache() throws -> LibraryDataSnapshot {
        let libDir = vaultRoot.appendingPathComponent("library", isDirectory: true)
        if FileManager.default.fileExists(atPath: libDir.path) {
            try FileManager.default.removeItem(at: libDir)
        }
        let store = try openStore()
        try store.database.write { db in
            try db.execute(sql: "UPDATE attachments SET local_state = 'missing'")
        }
        return try loadSnapshot()
    }

    private func flushPendingReadingProgress(attachmentKey: String, expectedSequence: UInt64) {
        guard latestReadingProgressSequence[attachmentKey] == expectedSequence else { return }
        guard let pending = pendingReadingProgress.removeValue(forKey: attachmentKey) else { return }
        readingProgressFlushTasks.removeValue(forKey: attachmentKey)
        writeReadingProgress(
            attachmentKey: attachmentKey,
            page: pending.page,
            markDirty: pending.markDirty
        )
    }

    private func writeReadingProgress(attachmentKey: String, page: Int, markDirty: Bool) {
        try? ReadingProgressRecorder.record(
            vaultRoot: vaultRoot,
            attachmentKey: attachmentKey,
            page: page,
            markDirty: markDirty
        )
    }

    private func computeCacheBytes() -> Int64 {
        let libDir = vaultRoot.appendingPathComponent("library", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: libDir,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }
}
