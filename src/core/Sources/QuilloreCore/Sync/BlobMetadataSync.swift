import Foundation
import GRDB

// MARK: - Hybrid Logical Clock

/// Lexicographically sortable Hybrid Logical Clock:
/// `00001765850000000:0000:<deviceID>`
public enum HybridLogicalClock {
    public struct Timestamp: Equatable, Comparable, Sendable {
        public var wallMillis: Int64
        public var counter: Int
        public var deviceID: String

        public init(wallMillis: Int64, counter: Int, deviceID: String) {
            self.wallMillis = wallMillis
            self.counter = counter
            self.deviceID = deviceID
        }

        public var rawValue: String {
            let ms = max(0, wallMillis)
            let c = max(0, min(9999, counter))
            return String(format: "%016lld:%04d:%@", ms, c, deviceID)
        }

        public static func < (lhs: Timestamp, rhs: Timestamp) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public static func parse(_ raw: String) -> Timestamp? {
        let parts = raw.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3,
              let ms = Int64(parts[0]),
              let counter = Int(parts[1]),
              !parts[2].isEmpty else {
            return nil
        }
        return Timestamp(wallMillis: ms, counter: counter, deviceID: String(parts[2]))
    }

    public static func tick(last: String?, now: Date, deviceID: String) -> String {
        let pt = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        if let prev = last.flatMap(parse) {
            if pt > prev.wallMillis {
                return Timestamp(wallMillis: pt, counter: 0, deviceID: deviceID).rawValue
            }
            return Timestamp(wallMillis: prev.wallMillis, counter: prev.counter + 1, deviceID: deviceID).rawValue
        }
        return Timestamp(wallMillis: pt, counter: 0, deviceID: deviceID).rawValue
    }

    public static func observe(last: String?, remote: String, now: Date, deviceID: String) -> String {
        let pt = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        let prev = last.flatMap(parse)
        guard let rem = parse(remote) else {
            return tick(last: last, now: now, deviceID: deviceID)
        }
        let prevWall = prev?.wallMillis ?? 0
        let maxWall = max(pt, max(prevWall, rem.wallMillis))
        let counter: Int
        if maxWall == prevWall && maxWall == rem.wallMillis {
            counter = max(prev?.counter ?? 0, rem.counter) + 1
        } else if maxWall == prevWall {
            counter = (prev?.counter ?? 0) + 1
        } else if maxWall == rem.wallMillis {
            counter = rem.counter + 1
        } else {
            counter = 0
        }
        return Timestamp(wallMillis: maxWall, counter: counter, deviceID: deviceID).rawValue
    }
}

// MARK: - Wire Records

public struct SyncCreatorRecord: Codable, Equatable, Sendable {
    public var firstName: String
    public var lastName: String
    public var name: String
    public var creatorType: String

    public init(firstName: String, lastName: String, name: String, creatorType: String) {
        self.firstName = firstName
        self.lastName = lastName
        self.name = name
        self.creatorType = creatorType
    }

    init(_ creator: LibraryCreator) {
        self.firstName = creator.firstName
        self.lastName = creator.lastName
        self.name = creator.name
        self.creatorType = creator.creatorType
    }

    var libraryCreator: LibraryCreator {
        LibraryCreator(firstName: firstName, lastName: lastName, name: name, creatorType: creatorType)
    }
}

public struct SyncTagRecord: Codable, Equatable, Sendable {
    public var name: String
    public var type: Int

    public init(name: String, type: Int = 0) {
        self.name = name
        self.type = type
    }
}

public struct SyncCollectionRecord: Codable, Equatable, Sendable {
    public var key: String
    public var parentKey: String?
    public var name: String
    public var updatedAt: Int64
    public var hlc: String

    public init(key: String, parentKey: String?, name: String, updatedAt: Int64, hlc: String) {
        self.key = key
        self.parentKey = parentKey
        self.name = name
        self.updatedAt = updatedAt
        self.hlc = hlc
    }
}

public struct SyncItemRecord: Codable, Equatable, Sendable {
    public var key: String
    public var itemType: String
    public var title: String
    public var creators: [SyncCreatorRecord]
    public var year: Int?
    public var dateRaw: String?
    public var venue: String?
    public var doi: String?
    public var arxivID: String?
    public var url: String?
    public var abstract: String?
    public var citeKey: String?
    public var folderRelPath: String
    public var extra: String?
    public var rawZoteroJSON: String
    public var collectionKeys: [String]
    public var tags: [SyncTagRecord]
    public var createdAt: Int64
    public var updatedAt: Int64
    public var hlc: String
    public var starred: Bool?
    public var readStatus: String?
    public var trashedAt: Int64?
    public var coverAnnotationKey: String?
    public var primaryAttachmentKey: String?

    public init(
        key: String,
        itemType: String,
        title: String,
        creators: [SyncCreatorRecord],
        year: Int?,
        dateRaw: String?,
        venue: String?,
        doi: String?,
        arxivID: String?,
        url: String?,
        abstract: String?,
        citeKey: String?,
        folderRelPath: String,
        extra: String?,
        rawZoteroJSON: String,
        collectionKeys: [String],
        tags: [SyncTagRecord],
        createdAt: Int64,
        updatedAt: Int64,
        hlc: String,
        starred: Bool? = nil,
        readStatus: String? = nil,
        trashedAt: Int64? = nil,
        coverAnnotationKey: String? = nil,
        primaryAttachmentKey: String? = nil
    ) {
        self.key = key
        self.itemType = itemType
        self.title = title
        self.creators = creators
        self.year = year
        self.dateRaw = dateRaw
        self.venue = venue
        self.doi = doi
        self.arxivID = arxivID
        self.url = url
        self.abstract = abstract
        self.citeKey = citeKey
        self.folderRelPath = folderRelPath
        self.extra = extra
        self.rawZoteroJSON = rawZoteroJSON
        self.collectionKeys = collectionKeys
        self.tags = tags
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.hlc = hlc
        self.starred = starred
        self.readStatus = readStatus
        self.trashedAt = trashedAt
        self.coverAnnotationKey = coverAnnotationKey
        self.primaryAttachmentKey = primaryAttachmentKey
    }
}

public struct SyncAttachmentRecord: Codable, Equatable, Sendable {
    public var key: String
    public var parentItemKey: String
    public var filename: String
    public var contentType: String
    public var relPath: String
    public var sha256: String?
    public var sizeBytes: Int64?
    public var pageCount: Int?
    public var remoteBackend: String?
    public var remoteObjectKey: String?
    public var remoteProviderID: String?
    public var remoteETag: String?
    public var linkMode: String
    public var title: String?
    public var url: String?
    public var updatedAt: Int64
    public var hlc: String
    public var lastReadPage: Int?
    public var lastReadZoomMode: String?
    public var lastReadDestY: Double?

    public init(
        key: String,
        parentItemKey: String,
        filename: String,
        contentType: String,
        relPath: String,
        sha256: String?,
        sizeBytes: Int64?,
        pageCount: Int?,
        remoteBackend: String?,
        remoteObjectKey: String?,
        remoteProviderID: String?,
        remoteETag: String?,
        linkMode: String,
        title: String?,
        url: String?,
        updatedAt: Int64,
        hlc: String,
        lastReadPage: Int? = nil,
        lastReadZoomMode: String? = nil,
        lastReadDestY: Double? = nil
    ) {
        self.key = key
        self.parentItemKey = parentItemKey
        self.filename = filename
        self.contentType = contentType
        self.relPath = relPath
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.pageCount = pageCount
        self.remoteBackend = remoteBackend
        self.remoteObjectKey = remoteObjectKey
        self.remoteProviderID = remoteProviderID
        self.remoteETag = remoteETag
        self.linkMode = linkMode
        self.title = title
        self.url = url
        self.updatedAt = updatedAt
        self.hlc = hlc
        self.lastReadPage = lastReadPage
        self.lastReadZoomMode = lastReadZoomMode
        self.lastReadDestY = lastReadDestY
    }
}

public struct SyncAnnotationRecord: Codable, Equatable, Sendable {
    public var key: String
    public var attachmentKey: String
    public var parentItemKey: String
    public var annotationType: String
    public var color: String
    public var pageIndex: Int
    public var text: String?
    public var comment: String?
    public var positionJSON: String
    public var sortIndex: String?
    public var updatedAt: Int64
    public var hlc: String

    public init(
        key: String,
        attachmentKey: String,
        parentItemKey: String,
        annotationType: String,
        color: String,
        pageIndex: Int,
        text: String?,
        comment: String?,
        positionJSON: String,
        sortIndex: String?,
        updatedAt: Int64,
        hlc: String
    ) {
        self.key = key
        self.attachmentKey = attachmentKey
        self.parentItemKey = parentItemKey
        self.annotationType = annotationType
        self.color = color
        self.pageIndex = pageIndex
        self.text = text
        self.comment = comment
        self.positionJSON = positionJSON
        self.sortIndex = sortIndex
        self.updatedAt = updatedAt
        self.hlc = hlc
    }
}

public struct SyncTombstone: Codable, Equatable, Sendable {
    public var entityType: String
    public var entityKey: String
    public var hlc: String
    public var deletedAt: Int64

    public init(entityType: String, entityKey: String, hlc: String, deletedAt: Int64) {
        self.entityType = entityType
        self.entityKey = entityKey
        self.hlc = hlc
        self.deletedAt = deletedAt
    }

    public var mapKey: String { "\(entityType):\(entityKey)" }
}

public struct MetadataSyncOp: Codable, Equatable, Sendable {
    public var id: String
    public var entityType: String
    public var entityKey: String
    public var operation: String // "upsert" | "delete"
    public var hlc: String
    public var updatedAt: Int64
    public var collection: SyncCollectionRecord?
    public var item: SyncItemRecord?
    public var attachment: SyncAttachmentRecord?
    public var annotation: SyncAnnotationRecord?

    public init(
        id: String,
        entityType: String,
        entityKey: String,
        operation: String,
        hlc: String,
        updatedAt: Int64,
        collection: SyncCollectionRecord? = nil,
        item: SyncItemRecord? = nil,
        attachment: SyncAttachmentRecord? = nil,
        annotation: SyncAnnotationRecord? = nil
    ) {
        self.id = id
        self.entityType = entityType
        self.entityKey = entityKey
        self.operation = operation
        self.hlc = hlc
        self.updatedAt = updatedAt
        self.collection = collection
        self.item = item
        self.attachment = attachment
        self.annotation = annotation
    }
}

public struct MetadataSyncOpBatch: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var deviceID: String
    public var seq: Int
    public var createdAt: Int64
    public var ops: [MetadataSyncOp]

    public init(schemaVersion: Int = 1, deviceID: String, seq: Int, createdAt: Int64, ops: [MetadataSyncOp]) {
        self.schemaVersion = schemaVersion
        self.deviceID = deviceID
        self.seq = seq
        self.createdAt = createdAt
        self.ops = ops
    }
}

public struct MetadataSyncSnapshot: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var createdAt: Int64
    public var createdByDevice: String
    public var cursors: [String: Int]
    public var collections: [String: SyncCollectionRecord]
    public var items: [String: SyncItemRecord]
    public var attachments: [String: SyncAttachmentRecord]
    public var annotations: [String: SyncAnnotationRecord]
    public var tombstones: [String: SyncTombstone]

    public init(
        schemaVersion: Int = 1,
        createdAt: Int64,
        createdByDevice: String,
        cursors: [String: Int],
        collections: [String: SyncCollectionRecord],
        items: [String: SyncItemRecord],
        attachments: [String: SyncAttachmentRecord],
        annotations: [String: SyncAnnotationRecord],
        tombstones: [String: SyncTombstone]
    ) {
        self.schemaVersion = schemaVersion
        self.createdAt = createdAt
        self.createdByDevice = createdByDevice
        self.cursors = cursors
        self.collections = collections
        self.items = items
        self.attachments = attachments
        self.annotations = annotations
        self.tombstones = tombstones
    }
}

// MARK: - Reports

public struct BlobMetadataPullCounts: Codable, Equatable, Sendable {
    public var collections: Int
    public var items: Int
    public var attachments: Int
    public var annotations: Int
    public var deleted: Int

    public init(collections: Int = 0, items: Int = 0, attachments: Int = 0, annotations: Int = 0, deleted: Int = 0) {
        self.collections = collections
        self.items = items
        self.attachments = attachments
        self.annotations = annotations
        self.deleted = deleted
    }

    public var total: Int {
        collections + items + attachments + annotations + deleted
    }
}

public struct BlobMetadataSyncReport: Codable, Equatable, Sendable {
    public var pulled: BlobMetadataPullCounts
    public var pushed: Int
    public var snapshotDownloaded: Bool
    public var snapshotUploaded: Bool
    public var opsBatchesDownloaded: Int
    public var opsBatchesCompacted: Int
    public var deviceID: String
    public var localSeq: Int

    public init(
        pulled: BlobMetadataPullCounts = BlobMetadataPullCounts(),
        pushed: Int = 0,
        snapshotDownloaded: Bool = false,
        snapshotUploaded: Bool = false,
        opsBatchesDownloaded: Int = 0,
        opsBatchesCompacted: Int = 0,
        deviceID: String = "",
        localSeq: Int = 0
    ) {
        self.pulled = pulled
        self.pushed = pushed
        self.snapshotDownloaded = snapshotDownloaded
        self.snapshotUploaded = snapshotUploaded
        self.opsBatchesDownloaded = opsBatchesDownloaded
        self.opsBatchesCompacted = opsBatchesCompacted
        self.deviceID = deviceID
        self.localSeq = localSeq
    }

    public var didMutate: Bool {
        pulled.total > 0
    }

    enum CodingKeys: String, CodingKey {
        case pulled
        case pushed
        case snapshotDownloaded = "snapshot_downloaded"
        case snapshotUploaded = "snapshot_uploaded"
        case opsBatchesDownloaded = "ops_batches_downloaded"
        case opsBatchesCompacted = "ops_batches_compacted"
        case deviceID = "device_id"
        case localSeq = "local_seq"
    }

    public func textSummary() -> String {
        "metadata pulled collections=\(pulled.collections) items=\(pulled.items) attachments=\(pulled.attachments) annotations=\(pulled.annotations) deleted=\(pulled.deleted) pushed=\(pushed) seq=\(localSeq)"
    }
}

// MARK: - BlobMetadataSync Engine

/// Synchronizes structured library metadata (`collections`, `items`, `collection_items`,
/// `tags`, `attachments` metadata, `annotations`) over any `BlobStore` using
/// append-only immutable op batches under `_sync/ops/<device>/<seq>.json` plus
/// compacted baselines at `_sync/snapshot.json`.
public enum BlobMetadataSync {
    public static let syncPrefix = "_sync/"
    public static let snapshotObjectKey = "_sync/snapshot.json"
    public static let opsPrefix = "_sync/ops/"
    public static let defaultCompactionThreshold = 50
    static let maxConcurrentTransfers = 4

    private enum StateKey {
        static let deviceID = "blob_sync_device_id"
        static let hlc = "blob_sync_hlc"
        static let localSeq = "blob_sync_local_seq"
        static let cursors = "blob_sync_cursors_json"
        static let snapshotSHA = "blob_sync_snapshot_sha256"
        static let initialized = "blob_sync_initialized"
    }

    public static func pull(
        vaultRoot: URL,
        store blobStore: any BlobStore,
        dryRun: Bool = false,
        clock: any SyncClock = SystemSyncClock()
    ) async throws -> BlobMetadataSyncReport {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        let library = try LibraryStore.shared(vaultRoot: vaultRoot)
        var state = try loadSyncState(library: library, now: clock.now(), persistIfCreated: !dryRun)
        var report = BlobMetadataSyncReport(deviceID: state.deviceID, localSeq: state.localSeq)

        let listed = try await blobStore.list(prefix: syncPrefix)
        let snapshotDesc = listed.first { $0.objectKey == snapshotObjectKey }
        let opDescriptors = listed.compactMap { parseOpDescriptor($0) }

        var downloadedSnapshot: MetadataSyncSnapshot?
        var newSnapshotSHA: String?
        if let snapshotDesc {
            let remoteIdentity = snapshotDesc.sha256 ?? snapshotDesc.etag ?? ""
            let shouldFetch = !state.initialized || remoteIdentity.isEmpty || remoteIdentity != state.snapshotSHA
            if shouldFetch {
                let (data, sha) = try await downloadBytes(descriptor: snapshotDesc, blobStore: blobStore)
                if !state.initialized || sha != state.snapshotSHA {
                    downloadedSnapshot = try decodeJSON(MetadataSyncSnapshot.self, from: data)
                    newSnapshotSHA = sha
                    report.snapshotDownloaded = true
                }
            }
        }

        // Determine effective cursors after considering snapshot.
        var effectiveCursors = state.cursors
        if let snap = downloadedSnapshot {
            for (dev, seq) in snap.cursors {
                let current = effectiveCursors[dev] ?? 0
                if seq > current {
                    effectiveCursors[dev] = seq
                }
            }
        }

        // Fetch any remote ops newer than our cursors (from other devices, or from our own device if recovering).
        let pendingRemoteOps = opDescriptors
            .filter { entry in
                if entry.deviceID == state.deviceID {
                    return entry.seq > max(state.localSeq, effectiveCursors[entry.deviceID] ?? 0)
                }
                return entry.seq > (effectiveCursors[entry.deviceID] ?? 0)
            }
            .sorted { lhs, rhs in
                if lhs.deviceID != rhs.deviceID { return lhs.deviceID < rhs.deviceID }
                return lhs.seq < rhs.seq
            }

        let downloadedBatches = try await downloadPendingOpBatches(
            pendingRemoteOps,
            blobStore: blobStore,
            maxConcurrency: maxConcurrentTransfers
        )
        report.opsBatchesDownloaded = downloadedBatches.count

        if downloadedSnapshot == nil && downloadedBatches.isEmpty {
            return report
        }

        if dryRun {
            // Estimate pull counts without mutating DB.
            if let snap = downloadedSnapshot {
                report.pulled.collections += snap.collections.count
                report.pulled.items += snap.items.count
                report.pulled.attachments += snap.attachments.count
                report.pulled.annotations += snap.annotations.count
                report.pulled.deleted += snap.tombstones.count
            }
            for batch in downloadedBatches {
                for op in batch.ops {
                    if op.operation == "delete" {
                        report.pulled.deleted += 1
                    } else {
                        switch op.entityType {
                        case "collection": report.pulled.collections += 1
                        case "item": report.pulled.items += 1
                        case "attachment": report.pulled.attachments += 1
                        case "annotation": report.pulled.annotations += 1
                        default: break
                        }
                    }
                }
            }
            return report
        }

        let now = clock.now()
        let outcome = try applyRemote(
            library: library,
            vaultRoot: vaultRoot,
            snapshot: downloadedSnapshot,
            snapshotSHA: newSnapshotSHA,
            batches: downloadedBatches,
            state: &state,
            now: now
        )
        report.pulled = outcome.counts
        report.localSeq = state.localSeq

        // Trash folders of remotely deleted items.
        for folderRelPath in outcome.trashedFolders {
            trashFolderIfInsideLibrary(vaultRoot: vaultRoot, folderRelPath: folderRelPath)
        }

        // Write sidecar meta.json & annotations.json for affected items and reproject collections.
        if outcome.counts.total > 0 {
            let needsFullSymlinkReproject = outcome.counts.collections > 0 || outcome.counts.deleted > 0
            _ = try VaultProjector(vaultRoot: vaultRoot).project(
                store: library,
                itemKeys: outcome.affectedItemKeys,
                reconcileSymlinks: !needsFullSymlinkReproject
            )
            if needsFullSymlinkReproject {
                try library.reproject()
            }
        }

        return report
    }

    public static func push(
        vaultRoot: URL,
        store blobStore: any BlobStore,
        dryRun: Bool = false,
        compactionThreshold: Int = defaultCompactionThreshold,
        clock: any SyncClock = SystemSyncClock()
    ) async throws -> BlobMetadataSyncReport {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        let library = try LibraryStore.shared(vaultRoot: vaultRoot)
        let now = clock.now()
        let nowSec = Int64(now.timeIntervalSince1970)
        var state = try loadSyncState(library: library, now: now, persistIfCreated: !dryRun)
        var report = BlobMetadataSyncReport(deviceID: state.deviceID, localSeq: state.localSeq)

        // Clean any legacy note rows out of sync_outbox (notes are synced by NoteBlobSync).
        if !dryRun {
            try library.database.write { db in
                try db.execute(sql: "DELETE FROM sync_outbox WHERE entity_type = 'note'")
            }
        }

        let listed = try await blobStore.list(prefix: syncPrefix)
        let hasRemoteSnapshot = listed.contains { $0.objectKey == snapshotObjectKey }
        let remoteOpEntries = listed.compactMap { parseOpDescriptor($0) }

        // Bootstrap: first time this vault syncs to an empty _sync/ space, upload full snapshot.
        let needsBootstrap = !state.initialized && !hasRemoteSnapshot
        if needsBootstrap {
            let hasAnyLocalData = try library.database.read { db -> Bool in
                let c = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM collections") ?? 0
                let i = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items") ?? 0
                return c > 0 || i > 0
            }
            if hasAnyLocalData {
                let (snapshot, entityCount) = try buildSnapshotFromLocal(
                    library: library,
                    state: &state,
                    now: now,
                    nowSec: nowSec,
                    assignMissingHLCs: !dryRun
                )
                report.pushed = entityCount
                report.snapshotUploaded = true
                if !dryRun {
                    let data = try encodeJSON(snapshot)
                    let sha = try await uploadBytes(data: data, objectKey: snapshotObjectKey, blobStore: blobStore)
                    try library.database.write { db in
                        try db.execute(sql: "DELETE FROM sync_outbox WHERE entity_type != 'note'")
                        try db.execute(sql: "UPDATE collections SET sync_state = 'synced', version = CASE WHEN version < 1 THEN 1 ELSE version END")
                        try db.execute(sql: "UPDATE items SET sync_state = 'synced', version = CASE WHEN version < 1 THEN 1 ELSE version END")
                        try db.execute(sql: "UPDATE attachments SET sync_state = 'synced', version = CASE WHEN version < 1 THEN 1 ELSE version END")
                        try db.execute(sql: "UPDATE annotations SET sync_state = 'synced', version = CASE WHEN version < 1 THEN 1 ELSE version END")
                        state.initialized = true
                        state.snapshotSHA = sha
                        try saveSyncState(db, state: state, nowSec: nowSec)
                    }
                }
                report.localSeq = state.localSeq
                return report
            } else if !dryRun {
                try library.database.write { db in
                    state.initialized = true
                    try saveSyncState(db, state: state, nowSec: nowSec)
                }
            }
        }

        // Gather pending outbox changes + any dirty rows (e.g., attachments updated by AttachmentFileSync).
        let pendingOps = try collectPendingOps(library: library, state: &state, now: now, nowSec: nowSec)
        if !pendingOps.ops.isEmpty {
            report.pushed = pendingOps.ops.count
            let nextSeq = state.localSeq + 1
            if !dryRun {
                let batch = MetadataSyncOpBatch(
                    schemaVersion: 1,
                    deviceID: state.deviceID,
                    seq: nextSeq,
                    createdAt: nowSec,
                    ops: pendingOps.ops
                )
                let objectKey = opObjectKey(deviceID: state.deviceID, seq: nextSeq)
                let data = try encodeJSON(batch)
                _ = try await uploadBytes(data: data, objectKey: objectKey, blobStore: blobStore)

                try library.database.write { db in
                    for id in pendingOps.outboxIDs {
                        try db.execute(sql: "DELETE FROM sync_outbox WHERE id = ?", arguments: [id])
                    }
                    for op in pendingOps.ops {
                        try upsertEntityMeta(
                            db,
                            entityType: op.entityType,
                            entityKey: op.entityKey,
                            hlc: op.hlc,
                            deleted: op.operation == "delete",
                            updatedAt: op.updatedAt
                        )
                        if op.operation == "upsert" {
                            if let table = tableName(for: op.entityType) {
                                try db.execute(
                                    sql: "UPDATE \(table) SET sync_state = 'synced', version = CASE WHEN version < 1 THEN 1 ELSE version END WHERE zotero_key = ?",
                                    arguments: [op.entityKey]
                                )
                            }
                        }
                    }
                    state.localSeq = nextSeq
                    state.cursors[state.deviceID] = nextSeq
                    state.initialized = true
                    try saveSyncState(db, state: state, nowSec: nowSec)
                }
            }
            report.localSeq = dryRun ? nextSeq : state.localSeq
        }

        // Compaction: if total op files >= threshold, write compacted snapshot and prune covered ops.
        let totalOpFiles = remoteOpEntries.count + (pendingOps.ops.isEmpty ? 0 : 1)
        if !dryRun && compactionThreshold > 0 && totalOpFiles >= compactionThreshold {
            let (snapshot, _) = try buildSnapshotFromLocal(
                library: library,
                state: &state,
                now: now,
                nowSec: nowSec,
                assignMissingHLCs: true
            )
            let data = try encodeJSON(snapshot)
            let sha = try await uploadBytes(data: data, objectKey: snapshotObjectKey, blobStore: blobStore)
            try library.database.write { db in
                state.snapshotSHA = sha
                state.initialized = true
                try saveSyncState(db, state: state, nowSec: nowSec)
            }
            report.snapshotUploaded = true

            // Prune ops covered by snapshot.cursors.
            let latestListed = try await blobStore.list(prefix: opsPrefix)
            for desc in latestListed {
                guard let parsed = parseOpDescriptor(desc) else { continue }
                if let coveredSeq = snapshot.cursors[parsed.deviceID], parsed.seq <= coveredSeq {
                    do {
                        try await blobStore.delete(objectKey: desc.objectKey, providerId: desc.providerId)
                        report.opsBatchesCompacted += 1
                    } catch {
                        // Best-effort cleanup; safe to retry on next compaction.
                    }
                }
            }
        }

        return report
    }

    public static func sync(
        vaultRoot: URL,
        store blobStore: any BlobStore,
        dryRun: Bool = false,
        compactionThreshold: Int = defaultCompactionThreshold,
        clock: any SyncClock = SystemSyncClock()
    ) async throws -> BlobMetadataSyncReport {
        let cycleStore = (blobStore as? SyncCycleBlobStore) ?? SyncCycleBlobStore(base: blobStore)
        let pulled = try await pull(vaultRoot: vaultRoot, store: cycleStore, dryRun: dryRun, clock: clock)
        let pushed = try await push(
            vaultRoot: vaultRoot,
            store: cycleStore,
            dryRun: dryRun,
            compactionThreshold: compactionThreshold,
            clock: clock
        )
        return BlobMetadataSyncReport(
            pulled: pulled.pulled,
            pushed: pushed.pushed,
            snapshotDownloaded: pulled.snapshotDownloaded,
            snapshotUploaded: pushed.snapshotUploaded,
            opsBatchesDownloaded: pulled.opsBatchesDownloaded,
            opsBatchesCompacted: pushed.opsBatchesCompacted,
            deviceID: pushed.deviceID.isEmpty ? pulled.deviceID : pushed.deviceID,
            localSeq: pushed.localSeq
        )
    }

    // MARK: - Internal State

    private struct LocalSyncState {
        var deviceID: String
        var lastHLC: String?
        var localSeq: Int
        var cursors: [String: Int]
        var snapshotSHA: String
        var initialized: Bool
    }

    private struct ParsedOpDescriptor: Sendable {
        var deviceID: String
        var seq: Int
        var descriptor: BlobDescriptor
    }

    private static func downloadPendingOpBatches(
        _ pending: [ParsedOpDescriptor],
        blobStore: any BlobStore,
        maxConcurrency: Int
    ) async throws -> [MetadataSyncOpBatch] {
        guard !pending.isEmpty else { return [] }
        let limit = max(1, min(maxConcurrency, pending.count))
        return try await withThrowingTaskGroup(of: (Int, MetadataSyncOpBatch).self) { group in
            var results: [(Int, MetadataSyncOpBatch)] = []
            results.reserveCapacity(pending.count)
            var nextIndex = 0

            while nextIndex < limit {
                let index = nextIndex
                let entry = pending[index]
                group.addTask {
                    let (data, _) = try await downloadBytes(descriptor: entry.descriptor, blobStore: blobStore)
                    let batch = try decodeJSON(MetadataSyncOpBatch.self, from: data)
                    return (index, batch)
                }
                nextIndex += 1
            }

            while let result = try await group.next() {
                results.append(result)
                if nextIndex < pending.count {
                    let index = nextIndex
                    let entry = pending[index]
                    group.addTask {
                        let (data, _) = try await downloadBytes(descriptor: entry.descriptor, blobStore: blobStore)
                        let batch = try decodeJSON(MetadataSyncOpBatch.self, from: data)
                        return (index, batch)
                    }
                    nextIndex += 1
                }
            }

            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private struct PendingOpsResult {
        var ops: [MetadataSyncOp]
        var outboxIDs: [Int64]
    }

    private struct ApplyOutcome {
        var counts = BlobMetadataPullCounts()
        var affectedItemKeys = Set<String>()
        var trashedFolders: [String] = []
    }

    private static func opObjectKey(deviceID: String, seq: Int) -> String {
        String(format: "%@%@/%06d.json", opsPrefix, deviceID, seq)
    }

    private static func parseOpDescriptor(_ descriptor: BlobDescriptor) -> ParsedOpDescriptor? {
        guard descriptor.objectKey.hasPrefix(opsPrefix), descriptor.objectKey.hasSuffix(".json") else {
            return nil
        }
        let rest = descriptor.objectKey.dropFirst(opsPrefix.count)
        let parts = rest.split(separator: "/")
        guard parts.count == 2 else { return nil }
        let deviceID = String(parts[0])
        let file = String(parts[1]).dropLast(5) // strip ".json"
        guard !deviceID.isEmpty, let seq = Int(file), seq > 0 else { return nil }
        return ParsedOpDescriptor(deviceID: deviceID, seq: seq, descriptor: descriptor)
    }

    private static func loadSyncState(library: LibraryStore, now: Date, persistIfCreated: Bool) throws -> LocalSyncState {
        let nowSec = Int64(now.timeIntervalSince1970)
        return try library.database.write { db in
            func fetch(_ key: String) throws -> String? {
                try String.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [key])
            }
            var deviceID = try fetch(StateKey.deviceID) ?? ""
            var createdDevice = false
            if deviceID.isEmpty {
                var rng = SystemRandomNumberGenerator()
                deviceID = ZoteroKey.generate(using: &rng).lowercased()
                createdDevice = true
            }
            let lastHLC = try fetch(StateKey.hlc)
            let localSeq = Int(try fetch(StateKey.localSeq) ?? "") ?? 0
            let cursorsRaw = try fetch(StateKey.cursors) ?? "{}"
            let cursors = (try? JSONDecoder().decode([String: Int].self, from: Data(cursorsRaw.utf8))) ?? [:]
            let snapshotSHA = try fetch(StateKey.snapshotSHA) ?? ""
            let initialized = (try fetch(StateKey.initialized)) == "1"
            let state = LocalSyncState(
                deviceID: deviceID,
                lastHLC: lastHLC,
                localSeq: localSeq,
                cursors: cursors,
                snapshotSHA: snapshotSHA,
                initialized: initialized
            )
            if createdDevice && persistIfCreated {
                try saveSyncState(db, state: state, nowSec: nowSec)
            }
            return state
        }
    }

    private static func saveSyncState(_ db: Database, state: LocalSyncState, nowSec: Int64) throws {
        func put(_ key: String, _ value: String) throws {
            try db.execute(
                sql: """
                INSERT INTO sync_state (key, value, updated_at) VALUES (?, ?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
                """,
                arguments: [key, value, nowSec]
            )
        }
        try put(StateKey.deviceID, state.deviceID)
        if let hlc = state.lastHLC {
            try put(StateKey.hlc, hlc)
        }
        try put(StateKey.localSeq, String(state.localSeq))
        let cursorsData = try encodeJSON(state.cursors)
        try put(StateKey.cursors, String(decoding: cursorsData, as: UTF8.self))
        try put(StateKey.snapshotSHA, state.snapshotSHA)
        try put(StateKey.initialized, state.initialized ? "1" : "0")
    }

    // MARK: - Snapshot Builder

    private static func buildSnapshotFromLocal(
        library: LibraryStore,
        state: inout LocalSyncState,
        now: Date,
        nowSec: Int64,
        assignMissingHLCs: Bool
    ) throws -> (MetadataSyncSnapshot, Int) {
        var currentState = state
        let result = try library.database.write { db -> (MetadataSyncSnapshot, Int) in
            let metaMap = try fetchEntityMetaMap(db)

            func ensureHLC(type: String, key: String, updatedAt: Int64) throws -> String {
                if let existing = metaMap["\(type):\(key)"]?.hlc, !existing.isEmpty {
                    return existing
                }
                let next = HybridLogicalClock.tick(last: currentState.lastHLC, now: now, deviceID: currentState.deviceID)
                currentState.lastHLC = next
                if assignMissingHLCs {
                    try upsertEntityMeta(db, entityType: type, entityKey: key, hlc: next, deleted: false, updatedAt: updatedAt)
                }
                return next
            }

            var collections: [String: SyncCollectionRecord] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT zotero_key, parent_key, name, updated_at FROM collections ORDER BY zotero_key") {
                let key: String = row["zotero_key"]
                let updatedAt: Int64 = row["updated_at"]
                let hlc = try ensureHLC(type: "collection", key: key, updatedAt: updatedAt)
                collections[key] = SyncCollectionRecord(
                    key: key,
                    parentKey: row["parent_key"],
                    name: row["name"],
                    updatedAt: updatedAt,
                    hlc: hlc
                )
            }

            var items: [String: SyncItemRecord] = [:]
            let itemRows = try Row.fetchAll(db, sql: "SELECT * FROM items ORDER BY zotero_key")
            let allItemKeys: [String] = itemRows.map { $0["zotero_key"] }
            let (collectionsByItem, tagsByItem) = try fetchCollectionsAndTagsByItem(db, itemKeys: allItemKeys)
            for row in itemRows {
                let key: String = row["zotero_key"]
                let updatedAt: Int64 = row["updated_at"]
                let hlc = try ensureHLC(type: "item", key: key, updatedAt: updatedAt)
                items[key] = readItemRecord(
                    row: row,
                    hlc: hlc,
                    collectionKeys: collectionsByItem[key] ?? [],
                    tags: tagsByItem[key] ?? []
                )
            }

            var attachments: [String: SyncAttachmentRecord] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT * FROM attachments ORDER BY zotero_key") {
                let key: String = row["zotero_key"]
                let updatedAt: Int64 = row["updated_at"]
                let hlc = try ensureHLC(type: "attachment", key: key, updatedAt: updatedAt)
                attachments[key] = readAttachmentRecord(row: row, hlc: hlc)
            }

            var annotations: [String: SyncAnnotationRecord] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT * FROM annotations ORDER BY zotero_key") {
                let key: String = row["zotero_key"]
                let updatedAt: Int64 = row["updated_at"]
                let hlc = try ensureHLC(type: "annotation", key: key, updatedAt: updatedAt)
                annotations[key] = readAnnotationRecord(row: row, hlc: hlc)
            }

            var tombstones: [String: SyncTombstone] = [:]
            for meta in metaMap.values where meta.deleted {
                let t = SyncTombstone(entityType: meta.entityType, entityKey: meta.entityKey, hlc: meta.hlc, deletedAt: meta.updatedAt)
                tombstones[t.mapKey] = t
            }

            var cursors = currentState.cursors
            if currentState.localSeq > 0 {
                cursors[currentState.deviceID] = max(cursors[currentState.deviceID] ?? 0, currentState.localSeq)
            }

            let snapshot = MetadataSyncSnapshot(
                schemaVersion: 1,
                createdAt: nowSec,
                createdByDevice: currentState.deviceID,
                cursors: cursors,
                collections: collections,
                items: items,
                attachments: attachments,
                annotations: annotations,
                tombstones: tombstones
            )
            let count = collections.count + items.count + attachments.count + annotations.count
            return (snapshot, count)
        }
        state = currentState
        return result
    }

    // MARK: - Collect Pending Local Ops

    private static func collectPendingOps(
        library: LibraryStore,
        state: inout LocalSyncState,
        now: Date,
        nowSec: Int64
    ) throws -> PendingOpsResult {
        var currentState = state
        let result = try library.database.read { db -> PendingOpsResult in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT id, entity_type, entity_key, operation, write_token, created_at FROM sync_outbox WHERE entity_type != 'note' ORDER BY id ASC"
            )
            var outboxIDs: [Int64] = []
            // Deduplicate by (entityType, entityKey) keeping latest operation while preserving order.
            struct PendingKey: Hashable {
                var entityType: String
                var entityKey: String
            }
            struct PendingEntry {
                var entityType: String
                var entityKey: String
                var operation: String
                var writeToken: String
                var createdAt: Int64
            }
            var latestByKey: [PendingKey: PendingEntry] = [:]
            var keyOrder: [PendingKey] = []

            for row in rows {
                let id: Int64 = row["id"]
                let entityType: String = row["entity_type"]
                let entityKey: String = row["entity_key"]
                let operation: String = row["operation"]
                let writeToken: String = row["write_token"]
                let createdAt: Int64 = row["created_at"]
                outboxIDs.append(id)
                let pk = PendingKey(entityType: entityType, entityKey: entityKey)
                if latestByKey[pk] == nil {
                    keyOrder.append(pk)
                }
                latestByKey[pk] = PendingEntry(
                    entityType: entityType,
                    entityKey: entityKey,
                    operation: operation,
                    writeToken: writeToken,
                    createdAt: createdAt
                )
            }

            // Also include any dirty rows whose outbox entry might be absent (e.g. attachment remote metadata updated).
            for (entityType, table) in [("collection", "collections"), ("item", "items"), ("attachment", "attachments"), ("annotation", "annotations")] {
                let dirtyKeys = try String.fetchAll(db, sql: "SELECT zotero_key FROM \(table) WHERE sync_state = 'dirty'")
                for key in dirtyKeys {
                    let pk = PendingKey(entityType: entityType, entityKey: key)
                    if latestByKey[pk] == nil {
                        keyOrder.append(pk)
                        latestByKey[pk] = PendingEntry(
                            entityType: entityType,
                            entityKey: key,
                            operation: "upsert",
                            writeToken: WriteToken.make(),
                            createdAt: nowSec
                        )
                    }
                }
            }

            // Order upserts by dependency: collection -> item -> attachment -> annotation; deletes in reverse.
            func sortRank(_ entry: PendingEntry) -> Int {
                if entry.operation == "delete" {
                    switch entry.entityType {
                    case "annotation": return 10
                    case "attachment": return 11
                    case "item": return 12
                    case "collection": return 13
                    default: return 14
                    }
                }
                switch entry.entityType {
                case "collection": return 1
                case "item": return 2
                case "attachment": return 3
                case "annotation": return 4
                default: return 5
                }
            }

            let orderedEntries = keyOrder.compactMap { latestByKey[$0] }.sorted { lhs, rhs in
                let lr = sortRank(lhs)
                let rr = sortRank(rhs)
                if lr != rr { return lr < rr }
                return lhs.entityKey < rhs.entityKey
            }

            var pendingCollectionKeys: [String] = []
            var pendingItemKeys: [String] = []
            var pendingAttachmentKeys: [String] = []
            var pendingAnnotationKeys: [String] = []
            for entry in orderedEntries where entry.operation != "delete" {
                switch entry.entityType {
                case "collection": pendingCollectionKeys.append(entry.entityKey)
                case "item": pendingItemKeys.append(entry.entityKey)
                case "attachment": pendingAttachmentKeys.append(entry.entityKey)
                case "annotation": pendingAnnotationKeys.append(entry.entityKey)
                default: break
                }
            }

            let collectionsByKey = try fetchRowsByKey(
                db,
                selectSQL: "SELECT zotero_key, parent_key, name, updated_at FROM collections WHERE zotero_key IN",
                keys: pendingCollectionKeys
            )
            let itemsByKey = try fetchRowsByKey(
                db,
                selectSQL: "SELECT * FROM items WHERE zotero_key IN",
                keys: pendingItemKeys
            )
            let attachmentsByKey = try fetchRowsByKey(
                db,
                selectSQL: "SELECT * FROM attachments WHERE zotero_key IN",
                keys: pendingAttachmentKeys
            )
            let annotationsByKey = try fetchRowsByKey(
                db,
                selectSQL: "SELECT * FROM annotations WHERE zotero_key IN",
                keys: pendingAnnotationKeys
            )
            let (collectionsByItem, tagsByItem) = try fetchCollectionsAndTagsByItem(
                db,
                itemKeys: Array(itemsByKey.keys).sorted()
            )

            var ops: [MetadataSyncOp] = []
            for entry in orderedEntries {
                let hlc = HybridLogicalClock.tick(last: currentState.lastHLC, now: now, deviceID: currentState.deviceID)
                currentState.lastHLC = hlc

                if entry.operation == "delete" {
                    ops.append(MetadataSyncOp(
                        id: entry.writeToken,
                        entityType: entry.entityType,
                        entityKey: entry.entityKey,
                        operation: "delete",
                        hlc: hlc,
                        updatedAt: entry.createdAt
                    ))
                    continue
                }

                switch entry.entityType {
                case "collection":
                    if let row = collectionsByKey[entry.entityKey] {
                        let record = SyncCollectionRecord(
                            key: entry.entityKey,
                            parentKey: row["parent_key"],
                            name: row["name"],
                            updatedAt: row["updated_at"],
                            hlc: hlc
                        )
                        ops.append(MetadataSyncOp(id: entry.writeToken, entityType: "collection", entityKey: entry.entityKey, operation: "upsert", hlc: hlc, updatedAt: record.updatedAt, collection: record))
                    }
                case "item":
                    if let row = itemsByKey[entry.entityKey] {
                        let record = readItemRecord(
                            row: row,
                            hlc: hlc,
                            collectionKeys: collectionsByItem[entry.entityKey] ?? [],
                            tags: tagsByItem[entry.entityKey] ?? []
                        )
                        ops.append(MetadataSyncOp(id: entry.writeToken, entityType: "item", entityKey: entry.entityKey, operation: "upsert", hlc: hlc, updatedAt: record.updatedAt, item: record))
                    }
                case "attachment":
                    if let row = attachmentsByKey[entry.entityKey] {
                        let record = readAttachmentRecord(row: row, hlc: hlc)
                        ops.append(MetadataSyncOp(id: entry.writeToken, entityType: "attachment", entityKey: entry.entityKey, operation: "upsert", hlc: hlc, updatedAt: record.updatedAt, attachment: record))
                    }
                case "annotation":
                    if let row = annotationsByKey[entry.entityKey] {
                        let record = readAnnotationRecord(row: row, hlc: hlc)
                        ops.append(MetadataSyncOp(id: entry.writeToken, entityType: "annotation", entityKey: entry.entityKey, operation: "upsert", hlc: hlc, updatedAt: record.updatedAt, annotation: record))
                    }
                default:
                    break
                }
            }
            return PendingOpsResult(ops: ops, outboxIDs: outboxIDs)
        }
        state = currentState
        return result
    }

    // MARK: - Apply Remote Snapshot & Ops

    private static func applyRemote(
        library: LibraryStore,
        vaultRoot: URL,
        snapshot: MetadataSyncSnapshot?,
        snapshotSHA: String?,
        batches: [MetadataSyncOpBatch],
        state: inout LocalSyncState,
        now: Date
    ) throws -> ApplyOutcome {
        let nowSec = Int64(now.timeIntervalSince1970)
        var currentState = state
        let allOps = batches.flatMap(\.ops).sorted { $0.hlc < $1.hlc }

        var attachmentFileExistsByRelPath: [String: Bool] = [:]
        func preloadAttachmentExists(relPath: String) {
            guard attachmentFileExistsByRelPath[relPath] == nil else { return }
            let localFileURL = vaultRoot.appendingPathComponent(relPath)
            attachmentFileExistsByRelPath[relPath] = FileManager.default.fileExists(atPath: localFileURL.path)
        }
        if let snapshot {
            for att in snapshot.attachments.values {
                preloadAttachmentExists(relPath: att.relPath)
            }
        }
        for op in allOps where op.operation != "delete" {
            if let att = op.attachment {
                preloadAttachmentExists(relPath: att.relPath)
            }
        }

        let outcome = try library.database.write { db -> ApplyOutcome in
            var outcome = ApplyOutcome()
            var metaMap = try fetchEntityMetaMap(db)
            let pendingOutbox = try fetchPendingOutboxTimestamps(db)

            var referencedCollectionKeys: Set<String> = []
            var referencedItemKeys: Set<String> = []
            var referencedAttachmentKeys: Set<String> = []
            var upsertedAttachmentKeys: Set<String> = []

            if let snapshot {
                for col in snapshot.collections.values {
                    if let parentKey = col.parentKey, !parentKey.isEmpty {
                        referencedCollectionKeys.insert(parentKey)
                    }
                }
                for item in snapshot.items.values {
                    referencedCollectionKeys.formUnion(item.collectionKeys)
                }
                for att in snapshot.attachments.values {
                    referencedItemKeys.insert(att.parentItemKey)
                    upsertedAttachmentKeys.insert(att.key)
                }
                for ann in snapshot.annotations.values {
                    referencedAttachmentKeys.insert(ann.attachmentKey)
                    referencedItemKeys.insert(ann.parentItemKey)
                }
            }
            for op in allOps where op.operation != "delete" {
                if let col = op.collection, let parentKey = col.parentKey, !parentKey.isEmpty {
                    referencedCollectionKeys.insert(parentKey)
                }
                if let item = op.item {
                    referencedCollectionKeys.formUnion(item.collectionKeys)
                }
                if let att = op.attachment {
                    referencedItemKeys.insert(att.parentItemKey)
                    upsertedAttachmentKeys.insert(att.key)
                }
                if let ann = op.annotation {
                    referencedAttachmentKeys.insert(ann.attachmentKey)
                    referencedItemKeys.insert(ann.parentItemKey)
                }
            }

            let existingCollections = try fetchExistingKeys(db, table: "collections", keys: referencedCollectionKeys)
            let existingItems = try fetchExistingKeys(db, table: "items", keys: referencedItemKeys)
            let attachmentMeta = try fetchExistingAttachmentMeta(db, keys: upsertedAttachmentKeys)
            let remainingAttachmentKeys = referencedAttachmentKeys.subtracting(upsertedAttachmentKeys)
            var existingAttachments = try fetchExistingKeys(db, table: "attachments", keys: remainingAttachmentKeys)
            existingAttachments.formUnion(attachmentMeta.keys)

            var cache = ApplyCache(
                existingCollections: existingCollections,
                existingItems: existingItems,
                existingAttachments: existingAttachments,
                attachmentMeta: attachmentMeta
            )

            func shouldApply(entityType: String, entityKey: String, remoteHLC: String, remoteUpdatedAt: Int64) -> Bool {
                if let local = metaMap["\(entityType):\(entityKey)"], local.hlc >= remoteHLC {
                    return false
                }
                // If this device has an unsent local edit that is strictly newer in wall time, keep local edit.
                if let localPendingAt = pendingOutbox["\(entityType):\(entityKey)"], localPendingAt > remoteUpdatedAt {
                    return false
                }
                return true
            }

            func recordApplied(entityType: String, entityKey: String, hlc: String, deleted: Bool, updatedAt: Int64) throws {
                try upsertEntityMeta(db, entityType: entityType, entityKey: entityKey, hlc: hlc, deleted: deleted, updatedAt: updatedAt)
                metaMap["\(entityType):\(entityKey)"] = EntityMetaRow(entityType: entityType, entityKey: entityKey, hlc: hlc, deleted: deleted, updatedAt: updatedAt)
                currentState.lastHLC = HybridLogicalClock.observe(last: currentState.lastHLC, remote: hlc, now: now, deviceID: currentState.deviceID)
                // Clear superseded pending outbox rows for this entity.
                try db.execute(
                    sql: "DELETE FROM sync_outbox WHERE entity_type = ? AND entity_key = ?",
                    arguments: [entityType, entityKey]
                )
            }

            // 1. Apply Snapshot
            if let snapshot {
                // Collections in topological parent order
                let orderedCollections = topologicalOrder(Array(snapshot.collections.values))
                for col in orderedCollections {
                    guard shouldApply(entityType: "collection", entityKey: col.key, remoteHLC: col.hlc, remoteUpdatedAt: col.updatedAt) else { continue }
                    try applyCollectionUpsert(db, record: col, cache: &cache)
                    try recordApplied(entityType: "collection", entityKey: col.key, hlc: col.hlc, deleted: false, updatedAt: col.updatedAt)
                    outcome.counts.collections += 1
                }
                // Second pass to fix parent_key if any parent arrived out of order
                for col in orderedCollections where col.parentKey != nil {
                    guard let parentKey = col.parentKey else { continue }
                    if cache.existingCollections.contains(parentKey) {
                        try db.execute(sql: "UPDATE collections SET parent_key = ? WHERE zotero_key = ? AND parent_key IS NULL", arguments: [parentKey, col.key])
                    }
                }

                for item in snapshot.items.values.sorted(by: { $0.key < $1.key }) {
                    guard shouldApply(entityType: "item", entityKey: item.key, remoteHLC: item.hlc, remoteUpdatedAt: item.updatedAt) else { continue }
                    try applyItemUpsert(db, record: item, cache: &cache)
                    try recordApplied(entityType: "item", entityKey: item.key, hlc: item.hlc, deleted: false, updatedAt: item.updatedAt)
                    outcome.counts.items += 1
                    outcome.affectedItemKeys.insert(item.key)
                }

                for att in snapshot.attachments.values.sorted(by: { $0.key < $1.key }) {
                    guard shouldApply(entityType: "attachment", entityKey: att.key, remoteHLC: att.hlc, remoteUpdatedAt: att.updatedAt) else { continue }
                    if try applyAttachmentUpsert(db, record: att, fileExistsByRelPath: attachmentFileExistsByRelPath, cache: &cache) {
                        try recordApplied(entityType: "attachment", entityKey: att.key, hlc: att.hlc, deleted: false, updatedAt: att.updatedAt)
                        outcome.counts.attachments += 1
                        outcome.affectedItemKeys.insert(att.parentItemKey)
                    }
                }

                for ann in snapshot.annotations.values.sorted(by: { $0.key < $1.key }) {
                    guard shouldApply(entityType: "annotation", entityKey: ann.key, remoteHLC: ann.hlc, remoteUpdatedAt: ann.updatedAt) else { continue }
                    if try applyAnnotationUpsert(db, record: ann, cache: &cache) {
                        try recordApplied(entityType: "annotation", entityKey: ann.key, hlc: ann.hlc, deleted: false, updatedAt: ann.updatedAt)
                        outcome.counts.annotations += 1
                        outcome.affectedItemKeys.insert(ann.parentItemKey)
                    }
                }

                for tomb in snapshot.tombstones.values.sorted(by: { $0.hlc < $1.hlc }) {
                    guard shouldApply(entityType: tomb.entityType, entityKey: tomb.entityKey, remoteHLC: tomb.hlc, remoteUpdatedAt: tomb.deletedAt) else { continue }
                    let deleted = try applyEntityDelete(db, entityType: tomb.entityType, entityKey: tomb.entityKey, outcome: &outcome, cache: &cache)
                    try recordApplied(entityType: tomb.entityType, entityKey: tomb.entityKey, hlc: tomb.hlc, deleted: true, updatedAt: tomb.deletedAt)
                    if deleted {
                        outcome.counts.deleted += 1
                    }
                }

                for (dev, seq) in snapshot.cursors {
                    currentState.cursors[dev] = max(currentState.cursors[dev] ?? 0, seq)
                    if dev == currentState.deviceID && seq > currentState.localSeq {
                        currentState.localSeq = seq
                    }
                }
                if let snapshotSHA {
                    currentState.snapshotSHA = snapshotSHA
                }
                currentState.initialized = true
            }

            // 2. Apply Incremental Ops sorted by HLC
            for op in allOps {
                guard shouldApply(entityType: op.entityType, entityKey: op.entityKey, remoteHLC: op.hlc, remoteUpdatedAt: op.updatedAt) else {
                    continue
                }
                if op.operation == "delete" {
                    let deleted = try applyEntityDelete(db, entityType: op.entityType, entityKey: op.entityKey, outcome: &outcome, cache: &cache)
                    try recordApplied(entityType: op.entityType, entityKey: op.entityKey, hlc: op.hlc, deleted: true, updatedAt: op.updatedAt)
                    if deleted {
                        outcome.counts.deleted += 1
                    }
                    continue
                }
                switch op.entityType {
                case "collection":
                    if let record = op.collection {
                        try applyCollectionUpsert(db, record: record, cache: &cache)
                        try recordApplied(entityType: "collection", entityKey: record.key, hlc: op.hlc, deleted: false, updatedAt: record.updatedAt)
                        outcome.counts.collections += 1
                    }
                case "item":
                    if let record = op.item {
                        try applyItemUpsert(db, record: record, cache: &cache)
                        try recordApplied(entityType: "item", entityKey: record.key, hlc: op.hlc, deleted: false, updatedAt: record.updatedAt)
                        outcome.counts.items += 1
                        outcome.affectedItemKeys.insert(record.key)
                    }
                case "attachment":
                    if let record = op.attachment {
                        if try applyAttachmentUpsert(db, record: record, fileExistsByRelPath: attachmentFileExistsByRelPath, cache: &cache) {
                            try recordApplied(entityType: "attachment", entityKey: record.key, hlc: op.hlc, deleted: false, updatedAt: record.updatedAt)
                            outcome.counts.attachments += 1
                            outcome.affectedItemKeys.insert(record.parentItemKey)
                        }
                    }
                case "annotation":
                    if let record = op.annotation {
                        if try applyAnnotationUpsert(db, record: record, cache: &cache) {
                            try recordApplied(entityType: "annotation", entityKey: record.key, hlc: op.hlc, deleted: false, updatedAt: record.updatedAt)
                            outcome.counts.annotations += 1
                            outcome.affectedItemKeys.insert(record.parentItemKey)
                        }
                    }
                default:
                    break
                }
            }

            // Advance remote cursors for downloaded batches
            for batch in batches {
                currentState.cursors[batch.deviceID] = max(currentState.cursors[batch.deviceID] ?? 0, batch.seq)
                if batch.deviceID == currentState.deviceID && batch.seq > currentState.localSeq {
                    currentState.localSeq = batch.seq
                }
            }
            currentState.initialized = true

            // Clean up orphaned tags and refresh FTS5 for affected items
            try db.execute(sql: "DELETE FROM tags WHERE NOT EXISTS (SELECT 1 FROM item_tags WHERE tag_name = tags.name)")
            try LibraryStore.refreshSearchIndices(db, itemKeys: outcome.affectedItemKeys)

            try saveSyncState(db, state: currentState, nowSec: nowSec)
            return outcome
        }
        state = currentState
        return outcome
    }

    // MARK: - SQLite Entity Upserts & Deletes

    private struct ExistingAttachmentMeta {
        var parentItemKey: String
        var localState: String
        var sha256: String?
        var remoteBackend: String?
        var remoteObjectKey: String?
        var remoteProviderID: String?
        var remoteETag: String?
    }

    private struct ApplyCache {
        var existingCollections: Set<String>
        var existingItems: Set<String>
        var existingAttachments: Set<String>
        var attachmentMeta: [String: ExistingAttachmentMeta]
    }

    private static func applyCollectionUpsert(
        _ db: Database,
        record: SyncCollectionRecord,
        cache: inout ApplyCache
    ) throws {
        var resolvedParent: String? = nil
        if let parentKey = record.parentKey, !parentKey.isEmpty, cache.existingCollections.contains(parentKey) {
            resolvedParent = parentKey
        }
        try db.execute(
            sql: """
            INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, last_synced_json, updated_at)
            VALUES (?, ?, ?, 1, 'synced', NULL, ?)
            ON CONFLICT(zotero_key) DO UPDATE SET
                parent_key = excluded.parent_key,
                name = excluded.name,
                version = CASE WHEN collections.version < 1 THEN 1 ELSE collections.version + 1 END,
                sync_state = 'synced',
                updated_at = excluded.updated_at
            """,
            arguments: [record.key, resolvedParent, record.name, record.updatedAt]
        )
        cache.existingCollections.insert(record.key)
    }

    private static func applyItemUpsert(
        _ db: Database,
        record: SyncItemRecord,
        cache: inout ApplyCache
    ) throws {
        let creatorsJSON = try LibraryCreator.jsonText(record.creators.map(\.libraryCreator))
        let starredValue = (record.starred == true) ? 1 : 0
        try db.execute(
            sql: """
            INSERT INTO items (
                zotero_key, item_type, title, creators_json, year, date_raw, venue,
                doi, arxiv_id, url, abstract, cite_key, folder_rel_path, extra,
                raw_zotero_json, starred, read_status, trashed_at, cover_annotation_key, primary_attachment_key,
                version, sync_state, last_synced_json, created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, 'synced', NULL, ?, ?)
            ON CONFLICT(zotero_key) DO UPDATE SET
                item_type = excluded.item_type,
                title = excluded.title,
                creators_json = excluded.creators_json,
                year = excluded.year,
                date_raw = excluded.date_raw,
                venue = excluded.venue,
                doi = excluded.doi,
                arxiv_id = excluded.arxiv_id,
                url = excluded.url,
                abstract = excluded.abstract,
                cite_key = excluded.cite_key,
                folder_rel_path = excluded.folder_rel_path,
                extra = excluded.extra,
                raw_zotero_json = excluded.raw_zotero_json,
                starred = excluded.starred,
                read_status = excluded.read_status,
                trashed_at = excluded.trashed_at,
                cover_annotation_key = excluded.cover_annotation_key,
                primary_attachment_key = excluded.primary_attachment_key,
                version = CASE WHEN items.version < 1 THEN 1 ELSE items.version + 1 END,
                sync_state = 'synced',
                updated_at = excluded.updated_at
            """,
            arguments: [
                record.key, record.itemType, record.title, creatorsJSON, record.year, record.dateRaw, record.venue,
                record.doi, record.arxivID, record.url, record.abstract, record.citeKey, record.folderRelPath, record.extra,
                record.rawZoteroJSON, starredValue, record.readStatus, record.trashedAt, record.coverAnnotationKey,
                record.primaryAttachmentKey,
                record.createdAt, record.updatedAt,
            ]
        )
        cache.existingItems.insert(record.key)

        // Replace collection memberships (only for collections present in DB)
        try db.execute(sql: "DELETE FROM collection_items WHERE item_key = ?", arguments: [record.key])
        for colKey in record.collectionKeys where cache.existingCollections.contains(colKey) {
            try db.execute(
                sql: "INSERT OR IGNORE INTO collection_items (collection_key, item_key) VALUES (?, ?)",
                arguments: [colKey, record.key]
            )
        }

        // Replace tags
        try db.execute(sql: "DELETE FROM item_tags WHERE item_key = ?", arguments: [record.key])
        for tag in record.tags where !tag.name.isEmpty {
            try db.execute(sql: "INSERT OR IGNORE INTO tags (name) VALUES (?)", arguments: [tag.name])
            try db.execute(
                sql: "INSERT OR REPLACE INTO item_tags (item_key, tag_name, tag_type) VALUES (?, ?, ?)",
                arguments: [record.key, tag.name, tag.type]
            )
        }
    }

    private static func applyAttachmentUpsert(
        _ db: Database,
        record: SyncAttachmentRecord,
        fileExistsByRelPath: [String: Bool],
        cache: inout ApplyCache
    ) throws -> Bool {
        guard cache.existingItems.contains(record.parentItemKey) else { return false }

        let existing = cache.attachmentMeta[record.key]
        let fileExists = fileExistsByRelPath[record.relPath] ?? false

        if let existing {
            let existingLocalState = existing.localState
            let nextLocalState: String
            if existingLocalState == "dirty" {
                nextLocalState = "dirty"
            } else if fileExists {
                nextLocalState = "present"
            } else {
                nextLocalState = "missing"
            }
            let nextSHA: String? = record.sha256 ?? existing.sha256
            let nextBackend: String? = record.remoteBackend ?? existing.remoteBackend
            let nextObjKey: String? = record.remoteObjectKey ?? existing.remoteObjectKey
            let nextProvID: String? = record.remoteProviderID ?? existing.remoteProviderID
            let nextETag: String? = record.remoteETag ?? existing.remoteETag

            try db.execute(
                sql: """
                UPDATE attachments SET
                    parent_item_key = ?,
                    filename = ?,
                    content_type = ?,
                    rel_path = ?,
                    sha256 = ?,
                    size_bytes = COALESCE(?, size_bytes),
                    page_count = COALESCE(?, page_count),
                    local_state = ?,
                    remote_backend = ?,
                    remote_object_key = ?,
                    remote_provider_id = ?,
                    remote_etag = ?,
                    zotero_link_mode = ?,
                    title = ?,
                    url = ?,
                    last_read_page = COALESCE(?, last_read_page),
                    last_read_zoom_mode = COALESCE(?, last_read_zoom_mode),
                    last_read_dest_y = COALESCE(?, last_read_dest_y),
                    version = CASE WHEN version < 1 THEN 1 ELSE version + 1 END,
                    sync_state = 'synced',
                    updated_at = ?
                WHERE zotero_key = ?
                """,
                arguments: [
                    record.parentItemKey, record.filename, record.contentType, record.relPath,
                    nextSHA, record.sizeBytes, record.pageCount, nextLocalState,
                    nextBackend, nextObjKey, nextProvID, nextETag,
                    record.linkMode, record.title, record.url,
                    record.lastReadPage, record.lastReadZoomMode, record.lastReadDestY,
                    record.updatedAt, record.key,
                ]
            )
            cache.attachmentMeta[record.key] = ExistingAttachmentMeta(
                parentItemKey: record.parentItemKey,
                localState: nextLocalState,
                sha256: nextSHA,
                remoteBackend: nextBackend,
                remoteObjectKey: nextObjKey,
                remoteProviderID: nextProvID,
                remoteETag: nextETag
            )
        } else {
            let initialLocalState = fileExists ? "present" : "missing"
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path,
                    sha256, size_bytes, page_count, local_state,
                    remote_backend, remote_object_key, remote_provider_id, remote_etag,
                    zotero_link_mode, version, sync_state, updated_at, title, url,
                    last_read_page, last_read_zoom_mode, last_read_dest_y
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, 'synced', ?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    record.key, record.parentItemKey, record.filename, record.contentType, record.relPath,
                    record.sha256, record.sizeBytes, record.pageCount, initialLocalState,
                    record.remoteBackend, record.remoteObjectKey, record.remoteProviderID, record.remoteETag,
                    record.linkMode, record.updatedAt, record.title, record.url,
                    record.lastReadPage, record.lastReadZoomMode, record.lastReadDestY,
                ]
            )
            cache.attachmentMeta[record.key] = ExistingAttachmentMeta(
                parentItemKey: record.parentItemKey,
                localState: initialLocalState,
                sha256: record.sha256,
                remoteBackend: record.remoteBackend,
                remoteObjectKey: record.remoteObjectKey,
                remoteProviderID: record.remoteProviderID,
                remoteETag: record.remoteETag
            )
        }
        cache.existingAttachments.insert(record.key)
        return true
    }

    private static func applyAnnotationUpsert(
        _ db: Database,
        record: SyncAnnotationRecord,
        cache: inout ApplyCache
    ) throws -> Bool {
        guard cache.existingAttachments.contains(record.attachmentKey),
              cache.existingItems.contains(record.parentItemKey) else { return false }

        try db.execute(
            sql: """
            INSERT INTO annotations (
                zotero_key, attachment_key, parent_item_key, annotation_type, color,
                page_index, text, comment, position_json, sort_index,
                version, sync_state, last_synced_json, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, 'synced', NULL, ?)
            ON CONFLICT(zotero_key) DO UPDATE SET
                attachment_key = excluded.attachment_key,
                parent_item_key = excluded.parent_item_key,
                annotation_type = excluded.annotation_type,
                color = excluded.color,
                page_index = excluded.page_index,
                text = excluded.text,
                comment = excluded.comment,
                position_json = excluded.position_json,
                sort_index = excluded.sort_index,
                version = CASE WHEN annotations.version < 1 THEN 1 ELSE annotations.version + 1 END,
                sync_state = 'synced',
                updated_at = excluded.updated_at
            """,
            arguments: [
                record.key, record.attachmentKey, record.parentItemKey, record.annotationType, record.color,
                record.pageIndex, record.text, record.comment, record.positionJSON, record.sortIndex,
                record.updatedAt,
            ]
        )
        return true
    }

    private static func applyEntityDelete(
        _ db: Database,
        entityType: String,
        entityKey: String,
        outcome: inout ApplyOutcome,
        cache: inout ApplyCache
    ) throws -> Bool {
        switch entityType {
        case "collection":
            try db.execute(sql: "DELETE FROM collections WHERE zotero_key = ?", arguments: [entityKey])
            cache.existingCollections.remove(entityKey)
            return db.changesCount > 0
        case "item":
            if let folder = try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [entityKey]) {
                outcome.trashedFolders.append(folder)
            }
            try db.execute(sql: "DELETE FROM items WHERE zotero_key = ?", arguments: [entityKey])
            cache.existingItems.remove(entityKey)
            let cascadedAttachments = cache.attachmentMeta.compactMap { $0.value.parentItemKey == entityKey ? $0.key : nil }
            for attKey in cascadedAttachments {
                cache.attachmentMeta.removeValue(forKey: attKey)
                cache.existingAttachments.remove(attKey)
            }
            if db.changesCount > 0 {
                outcome.affectedItemKeys.insert(entityKey)
                return true
            }
            return false
        case "attachment":
            if let parent = try String.fetchOne(db, sql: "SELECT parent_item_key FROM attachments WHERE zotero_key = ?", arguments: [entityKey]) {
                outcome.affectedItemKeys.insert(parent)
            }
            try db.execute(sql: "DELETE FROM attachments WHERE zotero_key = ?", arguments: [entityKey])
            cache.existingAttachments.remove(entityKey)
            cache.attachmentMeta.removeValue(forKey: entityKey)
            return db.changesCount > 0
        case "annotation":
            if let parent = try String.fetchOne(db, sql: "SELECT parent_item_key FROM annotations WHERE zotero_key = ?", arguments: [entityKey]) {
                outcome.affectedItemKeys.insert(parent)
            }
            try db.execute(sql: "DELETE FROM annotations WHERE zotero_key = ?", arguments: [entityKey])
            return db.changesCount > 0
        default:
            return false
        }
    }

    // MARK: - Helpers

    private struct EntityMetaRow {
        var entityType: String
        var entityKey: String
        var hlc: String
        var deleted: Bool
        var updatedAt: Int64
    }

    private static func fetchEntityMetaMap(_ db: Database) throws -> [String: EntityMetaRow] {
        let rows = try Row.fetchAll(db, sql: "SELECT entity_type, entity_key, hlc, deleted, updated_at FROM sync_entity_meta")
        var map: [String: EntityMetaRow] = [:]
        for row in rows {
            let type: String = row["entity_type"]
            let key: String = row["entity_key"]
            let deletedInt: Int = row["deleted"]
            map["\(type):\(key)"] = EntityMetaRow(
                entityType: type,
                entityKey: key,
                hlc: row["hlc"],
                deleted: deletedInt != 0,
                updatedAt: row["updated_at"]
            )
        }
        return map
    }

    private static func fetchPendingOutboxTimestamps(_ db: Database) throws -> [String: Int64] {
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT entity_type, entity_key, MAX(created_at) AS latest FROM sync_outbox WHERE entity_type != 'note' GROUP BY entity_type, entity_key"
        )
        var map: [String: Int64] = [:]
        for row in rows {
            let type: String = row["entity_type"]
            let key: String = row["entity_key"]
            let latest: Int64 = row["latest"]
            map["\(type):\(key)"] = latest
        }
        return map
    }

    private static func upsertEntityMeta(
        _ db: Database,
        entityType: String,
        entityKey: String,
        hlc: String,
        deleted: Bool,
        updatedAt: Int64
    ) throws {
        try db.execute(
            sql: """
            INSERT INTO sync_entity_meta (entity_type, entity_key, hlc, deleted, updated_at)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(entity_type, entity_key) DO UPDATE SET
                hlc = excluded.hlc,
                deleted = excluded.deleted,
                updated_at = excluded.updated_at
            """,
            arguments: [entityType, entityKey, hlc, deleted ? 1 : 0, updatedAt]
        )
    }

    private static func fetchExistingKeys(_ db: Database, table: String, keys: Set<String>) throws -> Set<String> {
        guard !keys.isEmpty else { return [] }
        let sorted = keys.sorted()
        var existing: Set<String> = []
        var offset = 0
        while offset < sorted.count {
            let end = min(offset + LibraryStore.sqliteInChunkSize, sorted.count)
            let chunk = Array(sorted[offset..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let found = try String.fetchAll(
                db,
                sql: "SELECT zotero_key FROM \(table) WHERE zotero_key IN (\(placeholders))",
                arguments: StatementArguments(chunk)
            )
            existing.formUnion(found)
            offset = end
        }
        return existing
    }

    private static func fetchExistingAttachmentMeta(
        _ db: Database,
        keys: Set<String>
    ) throws -> [String: ExistingAttachmentMeta] {
        guard !keys.isEmpty else { return [:] }
        let sorted = keys.sorted()
        var result: [String: ExistingAttachmentMeta] = [:]
        var offset = 0
        while offset < sorted.count {
            let end = min(offset + LibraryStore.sqliteInChunkSize, sorted.count)
            let chunk = Array(sorted[offset..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT zotero_key, parent_item_key, local_state, sha256, remote_backend, remote_object_key, remote_provider_id, remote_etag FROM attachments WHERE zotero_key IN (\(placeholders))",
                arguments: StatementArguments(chunk)
            )
            for row in rows {
                let key: String = row["zotero_key"]
                result[key] = ExistingAttachmentMeta(
                    parentItemKey: row["parent_item_key"],
                    localState: row["local_state"],
                    sha256: row["sha256"],
                    remoteBackend: row["remote_backend"],
                    remoteObjectKey: row["remote_object_key"],
                    remoteProviderID: row["remote_provider_id"],
                    remoteETag: row["remote_etag"]
                )
            }
            offset = end
        }
        return result
    }

    private static func fetchRowsByKey(
        _ db: Database,
        selectSQL: String,
        keys: [String]
    ) throws -> [String: Row] {
        guard !keys.isEmpty else { return [:] }
        let uniqueKeys = Set(keys).sorted()
        var result: [String: Row] = [:]
        var offset = 0
        while offset < uniqueKeys.count {
            let end = min(offset + LibraryStore.sqliteInChunkSize, uniqueKeys.count)
            let chunk = Array(uniqueKeys[offset..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let rows = try Row.fetchAll(
                db,
                sql: "\(selectSQL) (\(placeholders))",
                arguments: StatementArguments(chunk)
            )
            for row in rows {
                let key: String = row["zotero_key"]
                result[key] = row
            }
            offset = end
        }
        return result
    }

    private static func fetchCollectionsAndTagsByItem(
        _ db: Database,
        itemKeys: [String]
    ) throws -> (collections: [String: [String]], tags: [String: [SyncTagRecord]]) {
        guard !itemKeys.isEmpty else { return ([:], [:]) }
        var collectionsByItem: [String: [String]] = [:]
        var tagsByItem: [String: [SyncTagRecord]] = [:]
        var offset = 0
        while offset < itemKeys.count {
            let end = min(offset + LibraryStore.sqliteInChunkSize, itemKeys.count)
            let chunk = Array(itemKeys[offset..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let args = StatementArguments(chunk)

            let colRows = try Row.fetchAll(
                db,
                sql: "SELECT item_key, collection_key FROM collection_items WHERE item_key IN (\(placeholders)) ORDER BY item_key, collection_key",
                arguments: args
            )
            for row in colRows {
                let itemKey: String = row["item_key"]
                let colKey: String = row["collection_key"]
                collectionsByItem[itemKey, default: []].append(colKey)
            }

            let tagRows = try Row.fetchAll(
                db,
                sql: "SELECT item_key, tag_name, tag_type FROM item_tags WHERE item_key IN (\(placeholders)) ORDER BY item_key, tag_name",
                arguments: args
            )
            for row in tagRows {
                let itemKey: String = row["item_key"]
                tagsByItem[itemKey, default: []].append(SyncTagRecord(name: row["tag_name"], type: row["tag_type"]))
            }
            offset = end
        }
        return (collectionsByItem, tagsByItem)
    }

    private static func readItemRecord(
        row: Row,
        hlc: String,
        collectionKeys: [String],
        tags: [SyncTagRecord]
    ) -> SyncItemRecord {
        let key: String = row["zotero_key"]
        let creatorsJSON: String = row["creators_json"]
        let creators = LibraryCreator.parse(creatorsJSON).map(SyncCreatorRecord.init)
        let starredValue: Int = (row["starred"] as Int?) ?? 0
        return SyncItemRecord(
            key: key,
            itemType: row["item_type"],
            title: row["title"],
            creators: creators,
            year: row["year"],
            dateRaw: row["date_raw"],
            venue: row["venue"],
            doi: row["doi"],
            arxivID: row["arxiv_id"],
            url: row["url"],
            abstract: row["abstract"],
            citeKey: row["cite_key"],
            folderRelPath: row["folder_rel_path"],
            extra: row["extra"],
            rawZoteroJSON: row["raw_zotero_json"],
            collectionKeys: collectionKeys,
            tags: tags,
            createdAt: row["created_at"],
            updatedAt: row["updated_at"],
            hlc: hlc,
            starred: starredValue != 0,
            readStatus: row["read_status"],
            trashedAt: row["trashed_at"],
            coverAnnotationKey: row["cover_annotation_key"],
            primaryAttachmentKey: row["primary_attachment_key"]
        )
    }

    private static func readAttachmentRecord(row: Row, hlc: String) -> SyncAttachmentRecord {
        SyncAttachmentRecord(
            key: row["zotero_key"],
            parentItemKey: row["parent_item_key"],
            filename: row["filename"],
            contentType: row["content_type"],
            relPath: row["rel_path"],
            sha256: row["sha256"],
            sizeBytes: row["size_bytes"],
            pageCount: row["page_count"],
            remoteBackend: row["remote_backend"],
            remoteObjectKey: row["remote_object_key"],
            remoteProviderID: row["remote_provider_id"],
            remoteETag: row["remote_etag"],
            linkMode: row["zotero_link_mode"],
            title: row["title"],
            url: row["url"],
            updatedAt: row["updated_at"],
            hlc: hlc,
            lastReadPage: row["last_read_page"],
            lastReadZoomMode: row["last_read_zoom_mode"],
            lastReadDestY: row["last_read_dest_y"]
        )
    }

    private static func readAnnotationRecord(row: Row, hlc: String) -> SyncAnnotationRecord {
        SyncAnnotationRecord(
            key: row["zotero_key"],
            attachmentKey: row["attachment_key"],
            parentItemKey: row["parent_item_key"],
            annotationType: row["annotation_type"],
            color: row["color"],
            pageIndex: row["page_index"],
            text: row["text"],
            comment: row["comment"],
            positionJSON: row["position_json"],
            sortIndex: row["sort_index"],
            updatedAt: row["updated_at"],
            hlc: hlc
        )
    }

    private static func tableName(for entityType: String) -> String? {
        switch entityType {
        case "collection": return "collections"
        case "item": return "items"
        case "attachment": return "attachments"
        case "annotation": return "annotations"
        default: return nil
        }
    }

    private static func topologicalOrder(_ collections: [SyncCollectionRecord]) -> [SyncCollectionRecord] {
        let byKey = Dictionary(uniqueKeysWithValues: collections.map { ($0.key, $0) })
        var visited = Set<String>()
        var result: [SyncCollectionRecord] = []
        func visit(_ key: String) {
            if visited.contains(key) { return }
            visited.insert(key)
            guard let col = byKey[key] else { return }
            if let parent = col.parentKey, byKey[parent] != nil {
                visit(parent)
            }
            result.append(col)
        }
        for col in collections.sorted(by: { $0.key < $1.key }) {
            visit(col.key)
        }
        return result
    }

    private static func trashFolderIfInsideLibrary(vaultRoot: URL, folderRelPath: String) {
        let trimmed = folderRelPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("library/"), !trimmed.contains("..") else { return }
        let url = vaultRoot.appendingPathComponent(trimmed, isDirectory: true)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        _ = try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    private static func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private static func decodeJSON<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }

    private static func uploadBytes(data: Data, objectKey: String, blobStore: any BlobStore) async throws -> String {
        let sha = ContentHash.sha256Hex(data: data).lowercased()
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-sync-\(UUID().uuidString).json")
        try data.write(to: tempURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        _ = try await blobStore.put(
            localURL: tempURL,
            objectKey: objectKey,
            contentType: "application/json",
            sha256: sha,
            onProgress: nil
        )
        return sha
    }

    private static func downloadBytes(descriptor: BlobDescriptor, blobStore: any BlobStore) async throws -> (Data, String) {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-sync-dl-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        _ = try await blobStore.get(
            objectKey: descriptor.objectKey,
            providerId: descriptor.providerId,
            to: tempURL,
            onProgress: nil
        )
        let data = try Data(contentsOf: tempURL)
        let sha = ContentHash.sha256Hex(data: data).lowercased()
        return (data, sha)
    }
}
