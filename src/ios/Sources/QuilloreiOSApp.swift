import Foundation
import GRDB
import Observation
import QuilloreCore
import SwiftUI

@main
struct QuilloreiOSApp: App {
    @State private var model = LibraryModel()

    var body: some Scene {
        WindowGroup {
            LibraryView(model: model)
                .task {
                    await model.bootstrap()
                }
        }
    }
}

enum LibraryFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case starred = "Starred"
    case reading = "Reading"
    case unread = "Unread"

    var id: String { rawValue }
}

@MainActor
@Observable
final class LibraryModel {
    let vaultRoot: URL
    let keychain: any KeychainStore = SecurityKeychain()
    private let userConfigStore = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
    private let transport: any HTTPTransport = URLSessionHTTPTransport()

    var collections: [AppCollection] = []
    var items: [AppLibraryItem] = []
    var isSyncing = false
    var syncStatusText = "Ready"
    var lastError: String?
    var lastSeq: Int64 = 0
    var localCacheBytes: Int64 = 0
    var config: VaultBlobConfig = VaultBlobConfig()
    var postgresSyncURL: String? = nil
    var pendingLegacyPostgresSyncURL: String? = nil
    var postgresTokenConfigured = false

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        vaultRoot = docs.appendingPathComponent("QuilloreVault", isDirectory: true)
    }

    func bootstrap() async {
        do {
            try FileManager.default.createDirectory(at: vaultRoot, withIntermediateDirectories: true)
            _ = try LibraryStore.shared(vaultRoot: vaultRoot)
            reloadConfig()
            reloadSnapshot()
            if postgresSyncURL != nil && postgresTokenConfigured {
                await syncNow()
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func reloadConfig() {
        config = (try? VaultBlobConfig.load(vaultRoot: vaultRoot)) ?? VaultBlobConfig()
        postgresSyncURL = try? userConfigStore.resolvePostgresSyncURL(vaultRoot: vaultRoot)
        pendingLegacyPostgresSyncURL = try? userConfigStore.pendingLegacyPostgresSyncURL(vaultRoot: vaultRoot)
        postgresTokenConfigured = (try? PostgresSyncCredentials.loadToken(from: keychain, forEndpoint: postgresSyncURL)) != nil
        localCacheBytes = Self.computeCacheBytes(vaultRoot: vaultRoot)
    }

    func reloadSnapshot() {
        do {
            let store = try LibraryStore.shared(vaultRoot: vaultRoot)
            let snap = try store.appSnapshot()
            collections = snap.collections
            items = snap.items.filter { $0.trashedAt == nil }
            lastSeq = (try? PostgresMetadataSync.loadLastSeq(store: store)) ?? 0
            localCacheBytes = Self.computeCacheBytes(vaultRoot: vaultRoot)
        } catch {
            lastError = error.localizedDescription
        }
    }

    func searchItemKeys(query: String) -> Set<String>? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let ftsQuery = SearchTextTokenizer.ftsMatchQuery(from: trimmed) else { return nil }
        guard let store = try? LibraryStore.shared(vaultRoot: vaultRoot) else { return nil }
        let hits = (try? store.database.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT item_key FROM fts_items WHERE fts_items MATCH ? LIMIT 200",
                arguments: [ftsQuery]
            )
        }) ?? []
        return Set(hits)
    }

    func syncNow() async {
        guard !isSyncing else { return }
        guard let endpoint = postgresSyncURL, !endpoint.isEmpty else {
            syncStatusText = "PG sync not configured"
            return
        }
        guard let token = try? PostgresSyncCredentials.loadToken(from: keychain, forEndpoint: endpoint), !token.isEmpty else {
            syncStatusText = "Missing JWT token"
            return
        }
        isSyncing = true
        lastError = nil
        syncStatusText = "Syncing…"
        defer { isSyncing = false }
        do {
            let client = try PostgresSyncClient(endpoint: endpoint, token: token, transport: transport)
            let pulled = try await PostgresMetadataSync.pull(vaultRoot: vaultRoot, client: client)
            let pushed = try await PostgresMetadataSync.push(vaultRoot: vaultRoot, client: client)
            reloadSnapshot()
            syncStatusText = "seq \(pushed.localSeq) · ↓\(pulled.pulled.total) ↑\(pushed.pushed)"
        } catch {
            lastError = error.localizedDescription
            syncStatusText = "Sync failed"
        }
    }

    func materializePDF(attachmentKey: String) async throws -> URL {
        let cfg = try VaultBlobConfig.load(vaultRoot: vaultRoot)
        let blob = try await BlobStoreFactory.make(
            vaultRoot: vaultRoot,
            config: cfg,
            transport: transport,
            keychain: keychain
        )
        let materializer = AttachmentMaterializer(vaultRoot: vaultRoot, store: blob)
        let url = try await materializer.materialize(attachmentKey: attachmentKey, onProgress: nil)
        reloadSnapshot()
        return url
    }

    func saveNote(itemKey: String, noteKey: String?, markdown: String) async throws {
        let store = try LibraryStore.shared(vaultRoot: vaultRoot)
        _ = try store.saveNote(itemKey: itemKey, noteKey: noteKey, markdown: markdown)
        reloadSnapshot()
        await syncNow()
    }

    func deleteNote(noteKey: String) async throws {
        let store = try LibraryStore.shared(vaultRoot: vaultRoot)
        try store.deleteNote(noteKey: noteKey)
        reloadSnapshot()
        await syncNow()
    }

    func listAnnotations(attachmentKey: String) -> [StoredAnnotation] {
        guard let store = try? LibraryStore.shared(vaultRoot: vaultRoot) else { return [] }
        return (try? AnnotationStore(library: store).list(attachmentKey: attachmentKey)) ?? []
    }

    func createHighlight(
        attachmentKey: String,
        parentItemKey: String,
        pageIndex: Int,
        rects: [[Double]],
        pageHeight: Double,
        text: String?,
        color: String
    ) async throws -> StoredAnnotation {
        let store = try LibraryStore.shared(vaultRoot: vaultRoot)
        let ann = try AnnotationStore(library: store).create(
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
        reloadSnapshot()
        await syncNow()
        return ann
    }

    func deleteAnnotation(key: String) async throws {
        let store = try LibraryStore.shared(vaultRoot: vaultRoot)
        try AnnotationStore(library: store).delete(key: key)
        reloadSnapshot()
        await syncNow()
    }

    func recordReadingPage(attachmentKey: String, page: Int, markDirty: Bool) {
        try? ReadingProgressRecorder.record(
            vaultRoot: vaultRoot,
            attachmentKey: attachmentKey,
            page: page,
            markDirty: markDirty
        )
    }

    func savePostgresConfig(endpoint: String, token: String, clearToken: Bool) throws {
        let cleaned = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedEndpoint = try userConfigStore.setPostgresSyncURL(cleaned.isEmpty ? nil : cleaned)
        if clearToken {
            try PostgresSyncCredentials.deleteToken(forEndpoint: savedEndpoint ?? postgresSyncURL, from: keychain)
        } else if !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let targetEndpoint = savedEndpoint, !targetEndpoint.isEmpty else {
                throw PostgresSyncError.invalidEndpoint(endpoint)
            }
            try PostgresSyncCredentials.saveToken(token, forEndpoint: targetEndpoint, to: keychain)
        }
        reloadConfig()
    }

    func dismissLegacyPostgresSyncURL() {
        try? userConfigStore.dismissLegacyPostgresSyncURL(vaultRoot: vaultRoot)
        reloadConfig()
    }

    func testPostgresConnection(endpoint: String, token: String) async throws -> PostgresSyncStatus {
        let resolvedURL = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try PostgresSyncClient.parseEndpoint(resolvedURL)
        let savedToken = try PostgresSyncCredentials.loadToken(from: keychain, forEndpoint: resolvedURL)
        let inputToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedToken = inputToken.isEmpty ? (savedToken ?? "") : inputToken
        let client = try PostgresSyncClient(endpoint: resolvedURL, token: resolvedToken, transport: transport)
        return try await client.status()
    }

    func saveS3Config(endpoint: String, region: String, bucket: String, prefix: String, accessKey: String, secretKey: String) throws {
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
        reloadConfig()
    }

    func clearPDFCache() throws {
        let libDir = vaultRoot.appendingPathComponent("library", isDirectory: true)
        if FileManager.default.fileExists(atPath: libDir.path) {
            try FileManager.default.removeItem(at: libDir)
        }
        let store = try LibraryStore.shared(vaultRoot: vaultRoot)
        try store.database.write { db in
            try db.execute(sql: "UPDATE attachments SET local_state = 'missing'")
        }
        reloadSnapshot()
    }

    private static func computeCacheBytes(vaultRoot: URL) -> Int64 {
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
