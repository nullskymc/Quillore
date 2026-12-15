import Foundation

public struct VaultSyncOptions: Sendable, Equatable {
    public var metaOnly: Bool
    public var filesOnly: Bool
    public var reindex: Bool
    public var dryRun: Bool

    public init(metaOnly: Bool = false, filesOnly: Bool = false, reindex: Bool = false, dryRun: Bool = false) {
        self.metaOnly = metaOnly
        self.filesOnly = filesOnly
        self.reindex = reindex
        self.dryRun = dryRun
    }
}

public struct VaultSyncDependencies: Sendable {
    public var zoteroAuth: any ZoteroAuthProvider
    public var transport: any HTTPTransport
    public var keychain: any KeychainStore
    public var sleeper: any RetrySleeper
    public var clock: any SyncClock
    public var blobStore: (any BlobStore)?
    public var embedderFactory: (@Sendable () async throws -> any TextEmbedder)?
    /// Shared with the app so an in-flight open of the same PDF is reused instead of a second download.
    public var materializer: AttachmentMaterializer?

    public init(
        zoteroAuth: any ZoteroAuthProvider,
        transport: any HTTPTransport,
        keychain: any KeychainStore,
        sleeper: any RetrySleeper = ImmediateRetrySleeper(),
        clock: any SyncClock = SystemSyncClock(),
        blobStore: (any BlobStore)? = nil,
        embedderFactory: (@Sendable () async throws -> any TextEmbedder)? = nil,
        materializer: AttachmentMaterializer? = nil
    ) {
        self.zoteroAuth = zoteroAuth
        self.transport = transport
        self.keychain = keychain
        self.sleeper = sleeper
        self.clock = clock
        self.blobStore = blobStore
        self.embedderFactory = embedderFactory
        self.materializer = materializer
    }
}

public struct VaultSyncProgress: Sendable, Equatable {
    public enum Phase: String, Sendable, Equatable {
        case pullingMetadata
        case transferringFiles
        case pushingMetadata
        case indexing
        case done
    }

    public var phase: Phase
    public var completed: Int
    public var total: Int
    public var message: String

    public init(phase: Phase, completed: Int, total: Int, message: String) {
        self.phase = phase
        self.completed = completed
        self.total = total
        self.message = message
    }
}

public struct VaultSyncReport: Codable, Equatable, Sendable {
    public var zotero: ZoteroSyncReport?
    public var files: AttachmentFileSyncReport
    public var notes: NoteBlobSyncReport?
    public var index: IndexReport?
    public var conflicts: Int
    public var warnings: [String]
    public var didWrite: Bool

    public init(
        zotero: ZoteroSyncReport?,
        files: AttachmentFileSyncReport,
        notes: NoteBlobSyncReport? = nil,
        index: IndexReport?,
        conflicts: Int,
        warnings: [String],
        didWrite: Bool
    ) {
        self.zotero = zotero
        self.files = files
        self.notes = notes
        self.index = index
        self.conflicts = conflicts
        self.warnings = warnings
        self.didWrite = didWrite
    }

    enum CodingKeys: String, CodingKey {
        case zotero
        case files
        case notes
        case index
        case conflicts
        case warnings
        case didWrite = "did_write"
    }

    public func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        data.append(0x0A)
        return data
    }

    public func textSummary() -> String {
        var lines: [String] = []
        if let zotero {
            lines.append(zotero.textSummary())
        } else {
            lines.append("zotero skipped")
        }
        lines.append(
            "files uploaded=\(files.uploaded) downloaded=\(files.downloaded) moved=\(files.moved) evicted=\(files.evicted) discovered=\(files.discovered) failed=\(files.failed.count)"
        )
        if let notes {
            lines.append(
                "notes uploaded=\(notes.uploaded) downloaded=\(notes.downloaded) moved=\(notes.moved) deleted=\(notes.deleted) merged=\(notes.merged) conflicts=\(notes.conflicts.count) failed=\(notes.failed.count)"
            )
        }
        if let index {
            lines.append(
                "index indexed=\(index.indexedAttachments) skipped_unchanged=\(index.skippedUnchanged) skipped_missing=\(index.skippedMissing) chunks=\(index.chunksWritten) failed=\(index.failed.count)"
            )
            let remoteReason = index.remoteSkipReason.map { " remote_skip_reason=\($0)" } ?? ""
            lines.append(
                "index local indexed=\(index.localIndexed) skipped=\(index.localSkipped) failed=\(index.localFailed) remote indexed=\(index.remoteIndexed) skipped=\(index.remoteSkipped) failed=\(index.remoteFailed)\(remoteReason)"
            )
        } else {
            lines.append("index skipped")
        }
        lines.append("conflicts \(conflicts)")
        for warning in warnings {
            lines.append("warning \(warning)")
        }
        return lines.joined(separator: "\n")
    }
}

public enum VaultSync {
    public static func run(
        vaultRoot: URL,
        options: VaultSyncOptions,
        dependencies: VaultSyncDependencies,
        progress: (@Sendable (VaultSyncProgress) -> Void)?
    ) async throws -> VaultSyncReport {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        if options.metaOnly && options.filesOnly {
            throw ZoteroSyncUsageError(message: "Pass only one of --meta-only and --files")
        }
        var warnings: [String] = []
        var zotero: ZoteroSyncReport?
        var files = AttachmentFileSyncReport()
        var notes: NoteBlobSyncReport?
        var index: IndexReport?
        var didWrite = false
        var resolvedBlob: (any BlobStore)?

        if !options.filesOnly {
            progress?(VaultSyncProgress(phase: .pullingMetadata, completed: 0, total: 1, message: "pull"))
            zotero = try await ZoteroSyncCommandSupport.run(
                vaultRoot: vaultRoot,
                pull: true,
                push: false,
                dryRun: options.dryRun,
                auth: dependencies.zoteroAuth,
                transport: dependencies.transport,
                sleeper: dependencies.sleeper,
                clock: dependencies.clock
            )
            progress?(VaultSyncProgress(phase: .pullingMetadata, completed: 1, total: 1, message: "pull"))
            if !options.dryRun, let zotero, pulledSomething(zotero) {
                didWrite = true
            }
        }

        if !options.metaOnly {
            progress?(VaultSyncProgress(phase: .transferringFiles, completed: 0, total: 1, message: "files"))
            let config = try VaultBlobConfig.load(vaultRoot: vaultRoot)
            let blob = try await resolveBlob(vaultRoot: vaultRoot, config: config, dependencies: dependencies)
            resolvedBlob = blob
            if let blob {
                files = try await AttachmentFileSync.run(
                    vaultRoot: vaultRoot,
                    store: blob,
                    cachePolicy: config.cachePolicy,
                    maxCacheGB: config.maxCacheGB,
                    dryRun: options.dryRun,
                    zoteroAuth: dependencies.zoteroAuth,
                    transport: dependencies.transport,
                    clock: dependencies.clock
                )
                if !options.dryRun && fileMutated(files) {
                    didWrite = true
                }
                let noteReport = try await NoteBlobSync.run(
                    vaultRoot: vaultRoot,
                    store: blob,
                    dryRun: options.dryRun,
                    clock: dependencies.clock
                )
                notes = noteReport
                if !options.dryRun && noteReport.didMutate {
                    didWrite = true
                }
            } else {
                warnings.append("未配置 BlobStore，已跳过文件同步")
            }
            progress?(VaultSyncProgress(phase: .transferringFiles, completed: 1, total: 1, message: "files"))
        }

        if !options.filesOnly {
            progress?(VaultSyncProgress(phase: .pushingMetadata, completed: 0, total: 1, message: "push"))
            let pushed = try await ZoteroSyncCommandSupport.run(
                vaultRoot: vaultRoot,
                pull: false,
                push: true,
                dryRun: options.dryRun,
                auth: dependencies.zoteroAuth,
                transport: dependencies.transport,
                sleeper: dependencies.sleeper,
                clock: dependencies.clock
            )
            if var existing = zotero {
                existing.pushed = pushed.pushed
                existing.conflicts.append(contentsOf: pushed.conflicts)
                if pushed.libraryVersion > existing.libraryVersion {
                    existing.libraryVersion = pushed.libraryVersion
                }
                zotero = existing
            } else {
                zotero = pushed
            }
            progress?(VaultSyncProgress(phase: .pushingMetadata, completed: 1, total: 1, message: "push"))
            if !options.dryRun, pushed.pushed > 0 {
                didWrite = true
            }
        }

        let shouldIndex = options.reindex || (!options.filesOnly && !options.metaOnly) || (options.filesOnly && options.reindex)
        let indexAll = options.reindex
        let changed = files.changedAttachmentKeys
        if !options.dryRun && shouldIndex {
            progress?(VaultSyncProgress(phase: .indexing, completed: 0, total: 1, message: "index"))
            do {
                let embedder: any TextEmbedder
                if let factory = dependencies.embedderFactory {
                    embedder = try await factory()
                } else {
                    embedder = try await CoreMLEmbedder.load()
                }
                defer { (embedder as? CoreMLEmbedder)?.release() }
                index = try await LibraryIndex(store: LibraryStore(vaultRoot: vaultRoot)).run(
                    localAttachmentKeys: indexAll ? nil : changed,
                    embedder: embedder,
                    blobStore: resolvedBlob,
                    remoteSkipReason: resolvedBlob == nil ? "未配置 BlobStore" : nil,
                    materializer: dependencies.materializer,
                    notifier: nil
                )
                if (index?.chunksWritten ?? 0) > 0 || (index?.indexedAttachments ?? 0) > 0 {
                    didWrite = true
                }
            } catch let error as EmbedderError {
                warnings.append("跳过索引：\(error.description)")
                index = nil
            }
            progress?(VaultSyncProgress(phase: .indexing, completed: 1, total: 1, message: "index"))
        } else if options.dryRun && (indexAll || !changed.isEmpty) {
            warnings.append("dry-run：已跳过索引")
        }

        let conflicts = (zotero?.conflicts.count ?? 0) + (notes?.conflicts.count ?? 0)
        progress?(VaultSyncProgress(phase: .done, completed: 1, total: 1, message: "done"))
        return VaultSyncReport(
            zotero: zotero,
            files: files,
            notes: notes,
            index: index,
            conflicts: conflicts,
            warnings: warnings,
            didWrite: didWrite
        )
    }

    private static func resolveBlob(
        vaultRoot: URL,
        config: VaultBlobConfig,
        dependencies: VaultSyncDependencies
    ) async throws -> (any BlobStore)? {
        if let override = dependencies.blobStore {
            return override
        }
        return try await BlobStoreFactory.make(
            vaultRoot: vaultRoot,
            config: config,
            transport: dependencies.transport,
            keychain: dependencies.keychain
        )
    }

    private static func pulledSomething(_ report: ZoteroSyncReport) -> Bool {
        report.pulled.collections + report.pulled.items + report.pulled.attachments + report.pulled.notes + report.pulled.deleted > 0
    }

    private static func fileMutated(_ report: AttachmentFileSyncReport) -> Bool {
        report.uploaded + report.downloaded + report.moved + report.evicted + report.discovered > 0
    }
}
