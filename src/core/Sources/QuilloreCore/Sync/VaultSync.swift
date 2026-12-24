import Foundation

public struct VaultSyncOptions: Sendable, Equatable {
    public var metaOnly: Bool
    public var filesOnly: Bool
    public var reindex: Bool
    public var dryRun: Bool
    public var postgresSyncURL: String?

    public init(
        metaOnly: Bool = false,
        filesOnly: Bool = false,
        reindex: Bool = false,
        dryRun: Bool = false,
        postgresSyncURL: String? = nil
    ) {
        self.metaOnly = metaOnly
        self.filesOnly = filesOnly
        self.reindex = reindex
        self.dryRun = dryRun
        self.postgresSyncURL = postgresSyncURL
    }
}

public struct VaultSyncDependencies: Sendable {
    public var transport: any HTTPTransport
    public var keychain: any KeychainStore
    public var sleeper: any RetrySleeper
    public var clock: any SyncClock
    public var blobStore: (any BlobStore)?
    public var embedderFactory: (@Sendable () async throws -> any TextEmbedder)?
    /// Shared with the app so an in-flight open of the same PDF is reused instead of a second download.
    public var materializer: AttachmentMaterializer?
    /// When enabled, semantic search runs on the remote host so sync skips local ANE indexing unless `--reindex` is requested.
    public var remoteSearchConfigurationProvider: @Sendable () -> RemoteSearchConfiguration?
    /// Directory containing user-level `config.json` (injectable for tests).
    public var userConfigDirectory: URL

    public init(
        transport: any HTTPTransport,
        keychain: any KeychainStore,
        sleeper: any RetrySleeper = ImmediateRetrySleeper(),
        clock: any SyncClock = SystemSyncClock(),
        blobStore: (any BlobStore)? = nil,
        embedderFactory: (@Sendable () async throws -> any TextEmbedder)? = nil,
        materializer: AttachmentMaterializer? = nil,
        remoteSearchConfigurationProvider: (@Sendable () -> RemoteSearchConfiguration?)? = nil,
        userConfigDirectory: URL = QuilloreUserConfigStore.defaultDirectory()
    ) {
        self.transport = transport
        self.keychain = keychain
        self.sleeper = sleeper
        self.clock = clock
        self.blobStore = blobStore
        self.embedderFactory = embedderFactory
        self.materializer = materializer
        self.remoteSearchConfigurationProvider = remoteSearchConfigurationProvider ?? {
            RemoteSearchConfiguration.load(credentials: keychain)
        }
        self.userConfigDirectory = userConfigDirectory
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

#if !os(macOS)
public struct IndexReport: Codable, Equatable, Sendable {
    public var indexedAttachments: Int = 0
    public var skippedUnchanged: Int = 0
    public var skippedMissing: Int = 0
    public var chunksWritten: Int = 0
    public var failed: [String] = []
    public var localIndexed: Int = 0
    public var localSkipped: Int = 0
    public var localFailed: Int = 0
    public var remoteIndexed: Int = 0
    public var remoteSkipped: Int = 0
    public var remoteFailed: Int = 0
    public var remoteSkipReason: String? = "macOS only"
}
#endif

public struct VaultSyncReport: Codable, Equatable, Sendable {
    public var metadata: BlobMetadataSyncReport?
    public var files: AttachmentFileSyncReport
    public var notes: NoteBlobSyncReport?
    public var index: IndexReport?
    public var conflicts: Int
    public var warnings: [String]
    public var didWrite: Bool

    public init(
        metadata: BlobMetadataSyncReport?,
        files: AttachmentFileSyncReport,
        notes: NoteBlobSyncReport? = nil,
        index: IndexReport?,
        conflicts: Int,
        warnings: [String],
        didWrite: Bool
    ) {
        self.metadata = metadata
        self.files = files
        self.notes = notes
        self.index = index
        self.conflicts = conflicts
        self.warnings = warnings
        self.didWrite = didWrite
    }

    enum CodingKeys: String, CodingKey {
        case metadata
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
        if let metadata {
            lines.append(metadata.textSummary())
        } else {
            lines.append("metadata skipped")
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
            throw SyncUsageError(message: "Pass only one of --meta-only and --files")
        }

        var warnings: [String] = []
        var metadata: BlobMetadataSyncReport?
        var files = AttachmentFileSyncReport()
        var notes: NoteBlobSyncReport?
        var index: IndexReport?
        var didWrite = false

        let config = try VaultBlobConfig.load(vaultRoot: vaultRoot)
        let resolvedBlob = try await resolveBlob(vaultRoot: vaultRoot, config: config, dependencies: dependencies)
        let pgClient = try await resolvePostgresClient(
            vaultRoot: vaultRoot,
            options: options,
            dependencies: dependencies
        )

        if let pgClient {
            if !options.filesOnly {
                progress?(VaultSyncProgress(phase: .pullingMetadata, completed: 0, total: 1, message: "pull"))
                let pulled = try await PostgresMetadataSync.pull(
                    vaultRoot: vaultRoot,
                    client: pgClient,
                    dryRun: options.dryRun,
                    clock: dependencies.clock
                )
                metadata = pulled
                progress?(VaultSyncProgress(phase: .pullingMetadata, completed: 1, total: 1, message: "pull"))
                if !options.dryRun && pulled.didMutate {
                    didWrite = true
                }
            }

            if !options.metaOnly, let blob = resolvedBlob {
                progress?(VaultSyncProgress(phase: .transferringFiles, completed: 0, total: 1, message: "files"))
                files = try await AttachmentFileSync.run(
                    vaultRoot: vaultRoot,
                    store: blob,
                    cachePolicy: config.cachePolicy,
                    maxCacheGB: config.maxCacheGB,
                    dryRun: options.dryRun,
                    clock: dependencies.clock
                )
                if !options.dryRun && fileMutated(files) {
                    didWrite = true
                }
                progress?(VaultSyncProgress(phase: .transferringFiles, completed: 1, total: 1, message: "files"))
            }

            if !options.filesOnly {
                progress?(VaultSyncProgress(phase: .pushingMetadata, completed: 0, total: 1, message: "push"))
                let pushed = try await PostgresMetadataSync.push(
                    vaultRoot: vaultRoot,
                    client: pgClient,
                    dryRun: options.dryRun,
                    clock: dependencies.clock
                )
                if var existing = metadata {
                    existing.pushed = pushed.pushed
                    existing.localSeq = pushed.localSeq
                    if existing.deviceID.isEmpty {
                        existing.deviceID = pushed.deviceID
                    }
                    metadata = existing
                } else {
                    metadata = pushed
                }
                progress?(VaultSyncProgress(phase: .pushingMetadata, completed: 1, total: 1, message: "push"))
                if !options.dryRun && pushed.pushed > 0 {
                    didWrite = true
                }
            }
        } else if let rawBlob = resolvedBlob {
            let blob = (rawBlob as? SyncCycleBlobStore) ?? SyncCycleBlobStore(base: rawBlob)
            if !options.filesOnly {
                progress?(VaultSyncProgress(phase: .pullingMetadata, completed: 0, total: 1, message: "pull"))
                let pulled = try await BlobMetadataSync.pull(
                    vaultRoot: vaultRoot,
                    store: blob,
                    dryRun: options.dryRun,
                    clock: dependencies.clock
                )
                metadata = pulled
                progress?(VaultSyncProgress(phase: .pullingMetadata, completed: 1, total: 1, message: "pull"))
                if !options.dryRun && pulled.didMutate {
                    didWrite = true
                }
            }

            if !options.metaOnly {
                progress?(VaultSyncProgress(phase: .transferringFiles, completed: 0, total: 1, message: "files"))
                files = try await AttachmentFileSync.run(
                    vaultRoot: vaultRoot,
                    store: blob,
                    cachePolicy: config.cachePolicy,
                    maxCacheGB: config.maxCacheGB,
                    dryRun: options.dryRun,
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
                progress?(VaultSyncProgress(phase: .transferringFiles, completed: 1, total: 1, message: "files"))
            }

            if !options.filesOnly {
                progress?(VaultSyncProgress(phase: .pushingMetadata, completed: 0, total: 1, message: "push"))
                let pushed = try await BlobMetadataSync.push(
                    vaultRoot: vaultRoot,
                    store: blob,
                    dryRun: options.dryRun,
                    clock: dependencies.clock
                )
                if var existing = metadata {
                    existing.pushed = pushed.pushed
                    existing.snapshotUploaded = pushed.snapshotUploaded
                    existing.opsBatchesCompacted = pushed.opsBatchesCompacted
                    existing.localSeq = pushed.localSeq
                    if existing.deviceID.isEmpty {
                        existing.deviceID = pushed.deviceID
                    }
                    metadata = existing
                } else {
                    metadata = pushed
                }
                progress?(VaultSyncProgress(phase: .pushingMetadata, completed: 1, total: 1, message: "push"))
                if !options.dryRun && (pushed.pushed > 0 || pushed.snapshotUploaded) {
                    didWrite = true
                }
            }
        } else {
            warnings.append("未配置云存储（Google Drive / S3 / Local），已跳过云端同步")
        }

        let usesRemoteSearch = dependencies.remoteSearchConfigurationProvider()?.isEnabled == true
        #if os(macOS)
        let shouldIndex = options.reindex || (!usesRemoteSearch && !options.filesOnly && !options.metaOnly)
        let indexAll = options.reindex
        let changed = files.changedAttachmentKeys
        if !options.dryRun && shouldIndex {
            progress?(VaultSyncProgress(phase: .indexing, completed: 0, total: 1, message: "index"))
            let factory: @Sendable () async throws -> any TextEmbedder =
                dependencies.embedderFactory ?? { try await CoreMLEmbedder.load() }
            do {
                index = try await LibraryIndex(store: LibraryStore.shared(vaultRoot: vaultRoot)).run(
                    localAttachmentKeys: indexAll ? nil : changed,
                    embedderFactory: factory,
                    blobStore: resolvedBlob,
                    remoteSkipReason: resolvedBlob == nil ? "未配置云存储" : nil,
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
        #else
        _ = usesRemoteSearch
        #endif

        let conflicts = notes?.conflicts.count ?? 0
        progress?(VaultSyncProgress(phase: .done, completed: 1, total: 1, message: "done"))
        return VaultSyncReport(
            metadata: metadata,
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
            keychain: dependencies.keychain,
            userConfigDirectory: dependencies.userConfigDirectory
        )
    }

    private static func resolvePostgresClient(
        vaultRoot: URL,
        options: VaultSyncOptions,
        dependencies: VaultSyncDependencies
    ) async throws -> PostgresSyncClient? {
        let explicit = options.postgresSyncURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint: String?
        if let explicit, !explicit.isEmpty {
            endpoint = explicit
        } else {
            let userConfig = QuilloreUserConfigStore(directory: dependencies.userConfigDirectory)
            endpoint = try userConfig.resolvePostgresSyncURL(vaultRoot: vaultRoot)
        }
        guard let endpoint, !endpoint.isEmpty else {
            return nil
        }
        return try await PostgresSyncClient.resolve(
            endpoint: endpoint,
            keychain: dependencies.keychain,
            transport: dependencies.transport,
            sleeper: dependencies.sleeper
        )
    }

    private static func fileMutated(_ report: AttachmentFileSyncReport) -> Bool {
        report.uploaded + report.downloaded + report.moved + report.evicted + report.discovered > 0
    }
}
