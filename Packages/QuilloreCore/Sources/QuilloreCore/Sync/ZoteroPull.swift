import Foundation

public struct ZoteroSyncConflictRecord: Codable, Equatable, Sendable {
    public var entityType: String
    public var entityKey: String
    public var field: String
    public var message: String

    public init(entityType: String, entityKey: String, field: String, message: String) {
        self.entityType = entityType
        self.entityKey = entityKey
        self.field = field
        self.message = message
    }

    enum CodingKeys: String, CodingKey {
        case entityType = "entity_type"
        case entityKey = "entity_key"
        case field
        case message
    }
}

public struct ZoteroSyncReport: Codable, Equatable, Sendable {
    public struct Pulled: Codable, Equatable, Sendable {
        public var collections: Int
        public var items: Int
        public var attachments: Int
        public var notes: Int
        public var deleted: Int

        public init(collections: Int = 0, items: Int = 0, attachments: Int = 0, notes: Int = 0, deleted: Int = 0) {
            self.collections = collections
            self.items = items
            self.attachments = attachments
            self.notes = notes
            self.deleted = deleted
        }
    }

    public var pulled: Pulled
    public var pushed: Int
    public var conflicts: [ZoteroSyncConflictRecord]
    public var libraryVersion: Int

    public init(pulled: Pulled, pushed: Int, conflicts: [ZoteroSyncConflictRecord], libraryVersion: Int) {
        self.pulled = pulled
        self.pushed = pushed
        self.conflicts = conflicts
        self.libraryVersion = libraryVersion
    }

    enum CodingKeys: String, CodingKey {
        case pulled
        case pushed
        case conflicts
        case libraryVersion = "library_version"
    }

    public func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        data.append(0x0A)
        return data
    }

    public func textSummary() -> String {
        [
            "pulled collections=\(pulled.collections) items=\(pulled.items) attachments=\(pulled.attachments) notes=\(pulled.notes) deleted=\(pulled.deleted)",
            "pushed \(pushed)",
            "conflicts \(conflicts.count)",
            "library_version \(libraryVersion)",
        ].joined(separator: "\n")
    }
}

public struct ZoteroSyncUsageError: Error, Equatable, Sendable, CustomStringConvertible {
    public var message: String

    public init(message: String) {
        self.message = message
    }

    public var description: String { message }
}

public enum ZoteroSyncExit {
    public static func code(for error: Error) -> Int32 {
        switch error {
        case is ZoteroSyncUsageError:
            return 2
        case LibraryError.vaultUnspecified, LibraryError.invalidArgument, LibraryError.ambiguousCollection:
            return 2
        case LibraryError.vaultNotFound, LibraryError.databaseNotFound, LibraryError.itemNotFound, LibraryError.collectionNotFound:
            return 4
        case SyncCommandError.pathDoesNotExist:
            return 4
        case ZoteroAuthError.missingKeychainItem:
            return 3
        case BlobStoreFactoryError.googleDriveNotSignedIn:
            return 3
        case is BlobStoreFactoryError:
            return 2
        case ZoteroSyncError.unexpectedStatus(let status, _):
            if status == 401 || status == 403 { return 3 }
            if [408, 429, 500, 502, 503, 504].contains(status) { return 5 }
            return 1
        case is URLError:
            return 5
        default:
            return 1
        }
    }
}

/// Pulls Zotero into `library.sqlite`, reprojects the vault, then pushes `sync_outbox`.
public enum ZoteroSyncCommandSupport {
    public static func run(
        vaultRoot: URL,
        pull: Bool,
        push: Bool,
        dryRun: Bool,
        auth: any ZoteroAuthProvider,
        transport: any HTTPTransport,
        sleeper: any RetrySleeper = ImmediateRetrySleeper(),
        clock: any SyncClock = SystemSyncClock(),
        baseURL: URL = URL(string: "https://api.zotero.org")!,
        pageSize: Int = ZoteroSyncEngine.defaultPageSize,
        pushBatchSize: Int = ZoteroSyncEngine.defaultPushBatchSize
    ) async throws -> ZoteroSyncReport {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: vaultRoot.storagePath, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw LibraryError.vaultNotFound(vaultRoot.storagePath)
        }
        _ = try await auth.credentials()
        let store = try LibraryStore(vaultRoot: vaultRoot)
        let engine = ZoteroSyncEngine(
            auth: auth,
            transport: transport,
            sleeper: sleeper,
            clock: clock,
            baseURL: baseURL,
            pageSize: pageSize,
            pushBatchSize: pushBatchSize
        )
        var report = ZoteroSyncReport(
            pulled: ZoteroSyncReport.Pulled(),
            pushed: 0,
            conflicts: [],
            libraryVersion: try store.zoteroLibraryVersion()
        )
        if pull {
            let since = try store.zoteroLibraryVersion()
            let result = try await engine.pull(since: since)
            if result.notModified {
                report.libraryVersion = since
            } else if dryRun {
                report.pulled = classify(result)
                report.libraryVersion = result.libraryVersion
            } else {
                let outcome = try store.applyZoteroPull(result, now: clock.now())
                _ = try VaultProjector(vaultRoot: vaultRoot).project(
                    store: store,
                    itemKeys: outcome.affectedItemKeys,
                    trash: outcome.trashed,
                    noteConflicts: outcome.noteConflicts
                )
                report.pulled = ZoteroSyncReport.Pulled(
                    collections: outcome.collections,
                    items: outcome.items,
                    attachments: outcome.attachments,
                    notes: outcome.notes,
                    deleted: outcome.deleted
                )
                report.conflicts = outcome.conflicts
                report.libraryVersion = outcome.libraryVersion
            }
        }
        if push {
            let outbox = try SyncOutbox(database: store.database)
            if dryRun {
                report.pushed = try outbox.pending().count
            } else {
                try reconcileOutboxBeforePush(store: store)
                try enrichOutboxSnapshots(store: store)
                let pushed = try await engine.push(outbox: outbox)
                try store.applyPushSuccess(pushed, now: clock.now())
                report.pushed = pushed.sent.count
                report.conflicts.append(contentsOf: conflictRecords(from: pushed))
                if let version = pushed.remoteLibraryVersion, version > report.libraryVersion {
                    report.libraryVersion = version
                } else {
                    report.libraryVersion = try store.zoteroLibraryVersion()
                }
            }
        }
        return report
    }
}

func classify(_ result: ZoteroPullResult) -> ZoteroSyncReport.Pulled {
    var items = 0
    var attachments = 0
    let notes = 0
    for object in result.items {
        switch itemType(in: object.rawJSON) {
        case "attachment": attachments += 1
        case "note": break
        case "annotation": break
        default: items += 1
        }
    }
    return ZoteroSyncReport.Pulled(
        collections: result.collections.count,
        items: items,
        attachments: attachments,
        notes: notes,
        deleted: result.deletedCollections.count + result.deletedItems.count + result.deletedTags.count
    )
}

private func itemType(in raw: String) -> String {
    guard let data = raw.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return ""
    }
    let fields = object["data"] as? [String: Any] ?? object
    return fields["itemType"] as? String ?? ""
}

private func conflictRecords(from report: ZoteroPushReport) -> [ZoteroSyncConflictRecord] {
    report.conflicts.map { conflict in
        ZoteroSyncConflictRecord(
            entityType: "item",
            entityKey: conflict.entityKey,
            field: "sync",
            message: String(conflict.detail.prefix(240))
        )
    }
}
