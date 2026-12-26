import Foundation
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
    private let transport: any HTTPTransport = URLSessionHTTPTransport()
    private let backgroundStore: LibraryBackgroundStore

    var collections: [AppCollection] = []
    var items: [AppLibraryItem] = []
    var searchHitKeys: Set<String>?
    var annotationsByAttachment: [String: [StoredAnnotation]] = [:]
    var isSyncing = false
    var syncStatusText = "Ready"
    var lastError: String?
    var lastSeq: Int64 = 0
    var localCacheBytes: Int64 = 0
    var config: VaultBlobConfig = VaultBlobConfig()
    var postgresSyncURL: String? = nil
    var pendingLegacyPostgresSyncURL: String? = nil
    var postgresTokenConfigured = false

    private var activeSearchQuery = ""
    private var searchGeneration: UInt64 = 0
    private var readingProgressSequence: UInt64 = 0
    private static let deferredSyncDebounceNanoseconds: UInt64 = 500_000_000
    @ObservationIgnored private var _syncScheduler: DeferredSyncScheduler?

    private var syncScheduler: DeferredSyncScheduler {
        if let existing = _syncScheduler {
            return existing
        }
        let scheduler = DeferredSyncScheduler(
            debounceNanoseconds: Self.deferredSyncDebounceNanoseconds,
            onSyncingChanged: { [weak self] syncing in
                self?.isSyncing = syncing
            },
            performSync: { [weak self] in
                guard let self else { return false }
                return await self.executeSyncPass()
            }
        )
        _syncScheduler = scheduler
        return scheduler
    }

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let root = docs.appendingPathComponent("QuilloreVault", isDirectory: true)
        vaultRoot = root
        backgroundStore = LibraryBackgroundStore(vaultRoot: root, keychain: keychain)
    }

    func bootstrap() async {
        do {
            let result = try await backgroundStore.bootstrap()
            applyConfig(result.config)
            applySnapshot(result.snapshot)
            if postgresSyncURL != nil && postgresTokenConfigured {
                await syncNow()
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func reloadConfig() async {
        let cfg = await backgroundStore.loadConfig()
        applyConfig(cfg)
    }

    func reloadSnapshot() async {
        do {
            let snapshot = try await backgroundStore.loadSnapshot()
            applySnapshot(snapshot)
            await refreshActiveSearchIfNeeded()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func clearSearch() {
        searchGeneration &+= 1
        activeSearchQuery = ""
        searchHitKeys = nil
    }

    func updateSearch(query: String) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchGeneration &+= 1
        let generation = searchGeneration
        activeSearchQuery = trimmed
        guard !trimmed.isEmpty else {
            searchHitKeys = nil
            return
        }
        let hits = await backgroundStore.searchItemKeys(query: trimmed)
        guard !Task.isCancelled, generation == searchGeneration else { return }
        searchHitKeys = hits
    }

    func cachedAnnotations(attachmentKey: String) -> [StoredAnnotation] {
        annotationsByAttachment[attachmentKey] ?? []
    }

    @discardableResult
    func loadAnnotations(attachmentKey: String) async -> [StoredAnnotation] {
        let loaded = await backgroundStore.listAnnotations(attachmentKey: attachmentKey)
        guard !Task.isCancelled else { return annotationsByAttachment[attachmentKey] ?? loaded }
        annotationsByAttachment[attachmentKey] = loaded
        return loaded
    }

    func syncNow() async {
        await syncScheduler.runNow()
    }

    private func scheduleDeferredSync() {
        guard let endpoint = postgresSyncURL, !endpoint.isEmpty else { return }
        syncScheduler.schedule()
    }

    private func executeSyncPass() async -> Bool {
        guard let endpoint = postgresSyncURL, !endpoint.isEmpty else {
            syncStatusText = "PG sync not configured"
            return false
        }
        guard let token = await backgroundStore.loadPostgresToken(forEndpoint: endpoint), !token.isEmpty else {
            syncStatusText = "Missing JWT token"
            return false
        }
        lastError = nil
        syncStatusText = "Syncing…"
        do {
            let result = try await backgroundStore.sync(
                endpoint: endpoint,
                token: token,
                transport: transport
            )
            if let snapshot = result.snapshot {
                applySnapshot(snapshot)
                await refreshActiveSearchIfNeeded()
            } else {
                lastSeq = result.lastSeq
            }
            syncStatusText = "seq \(result.pushed.localSeq) · ↓\(result.pulled.pulled.total) ↑\(result.pushed.pushed)"
            return true
        } catch {
            lastError = error.localizedDescription
            syncStatusText = "Sync failed"
            return false
        }
    }

    func materializePDF(attachmentKey: String) async throws -> URL {
        let result = try await backgroundStore.materializePDF(
            attachmentKey: attachmentKey,
            transport: transport
        )
        applyItemPatch(result.item)
        return result.url
    }

    func saveNote(itemKey: String, noteKey: String?, markdown: String) async throws {
        let updatedItem = try await backgroundStore.saveNote(
            itemKey: itemKey,
            noteKey: noteKey,
            markdown: markdown
        )
        applyItemPatch(updatedItem)
        await refreshActiveSearchIfNeeded()
        scheduleDeferredSync()
    }

    func deleteNote(noteKey: String) async throws {
        let updatedItem = try await backgroundStore.deleteNote(noteKey: noteKey)
        applyItemPatch(updatedItem)
        await refreshActiveSearchIfNeeded()
        scheduleDeferredSync()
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
        let result = try await backgroundStore.createHighlight(
            attachmentKey: attachmentKey,
            parentItemKey: parentItemKey,
            pageIndex: pageIndex,
            rects: rects,
            pageHeight: pageHeight,
            text: text,
            color: color
        )
        annotationsByAttachment[attachmentKey] = result.annotations
        applyItemPatch(result.item)
        await refreshActiveSearchIfNeeded()
        scheduleDeferredSync()
        return result.annotation
    }

    func deleteAnnotation(key: String, attachmentKey: String? = nil) async throws {
        let result = try await backgroundStore.deleteAnnotation(
            key: key,
            attachmentKey: attachmentKey
        )
        if let attachmentKey, let updated = result.annotations {
            annotationsByAttachment[attachmentKey] = updated
        } else {
            for existingKey in Array(annotationsByAttachment.keys) {
                annotationsByAttachment[existingKey]?.removeAll { $0.key == key }
            }
        }
        applyItemPatch(result.item)
        await refreshActiveSearchIfNeeded()
        scheduleDeferredSync()
    }

    func scheduleReadingPage(attachmentKey: String, page: Int) {
        readingProgressSequence &+= 1
        let sequence = readingProgressSequence
        Task {
            await backgroundStore.scheduleReadingPage(
                attachmentKey: attachmentKey,
                page: page,
                sequence: sequence
            )
        }
    }

    func flushReadingPage(attachmentKey: String, page: Int, markDirty: Bool) async {
        readingProgressSequence &+= 1
        let sequence = readingProgressSequence
        await backgroundStore.flushReadingPage(
            attachmentKey: attachmentKey,
            page: page,
            markDirty: markDirty,
            sequence: sequence
        )
    }

    func loadS3Settings() async -> S3SettingsValues {
        await backgroundStore.loadS3Settings()
    }

    func savePostgresConfig(endpoint: String, token: String, clearToken: Bool) async throws {
        let cfg = try await backgroundStore.savePostgresConfig(
            endpoint: endpoint,
            token: token,
            clearToken: clearToken
        )
        applyConfig(cfg)
    }

    func dismissLegacyPostgresSyncURL() async {
        let cfg = await backgroundStore.dismissLegacyPostgresSyncURL()
        applyConfig(cfg)
    }

    func testPostgresConnection(endpoint: String, token: String) async throws -> PostgresSyncStatus {
        try await backgroundStore.testPostgresConnection(
            endpoint: endpoint,
            token: token,
            transport: transport
        )
    }

    func saveS3Config(
        endpoint: String,
        region: String,
        bucket: String,
        prefix: String,
        accessKey: String,
        secretKey: String
    ) async throws {
        let cfg = try await backgroundStore.saveS3Config(
            endpoint: endpoint,
            region: region,
            bucket: bucket,
            prefix: prefix,
            accessKey: accessKey,
            secretKey: secretKey
        )
        applyConfig(cfg)
    }

    func refreshCacheBytes() async {
        localCacheBytes = await backgroundStore.refreshCacheBytes()
    }

    func clearPDFCache() async throws {
        let snapshot = try await backgroundStore.clearPDFCache()
        applySnapshot(snapshot)
        await refreshCacheBytes()
    }

    private func applyConfig(_ cfg: LibraryConfigSnapshot) {
        config = cfg.config
        postgresSyncURL = cfg.postgresSyncURL
        pendingLegacyPostgresSyncURL = cfg.pendingLegacyPostgresSyncURL
        postgresTokenConfigured = cfg.postgresTokenConfigured
    }

    private func applySnapshot(_ snapshot: LibraryDataSnapshot) {
        collections = snapshot.collections
        items = snapshot.items
        lastSeq = snapshot.lastSeq
    }

    private func applyItemPatch(_ item: AppLibraryItem?) {
        AppLibraryItemPatcher.apply(item, to: &items)
    }

    private func refreshActiveSearchIfNeeded() async {
        let query = activeSearchQuery
        guard !query.isEmpty else { return }
        let generation = searchGeneration
        let hits = await backgroundStore.searchItemKeys(query: query)
        guard !Task.isCancelled, generation == searchGeneration else { return }
        searchHitKeys = hits
    }
}
