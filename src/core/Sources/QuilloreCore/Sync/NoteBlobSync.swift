import Foundation
import GRDB

public struct NoteBlobFailure: Codable, Equatable, Sendable {
    public var itemKey: String
    public var operation: String
    public var message: String

    public init(itemKey: String, operation: String, message: String) {
        self.itemKey = itemKey
        self.operation = operation
        self.message = message
    }

    enum CodingKeys: String, CodingKey {
        case itemKey = "item_key"
        case operation
        case message
    }
}

public struct NoteBlobConflict: Codable, Equatable, Sendable {
    public var itemKey: String
    public var conflictFileName: String
    public var message: String

    public init(itemKey: String, conflictFileName: String, message: String) {
        self.itemKey = itemKey
        self.conflictFileName = conflictFileName
        self.message = message
    }

    enum CodingKeys: String, CodingKey {
        case itemKey = "item_key"
        case conflictFileName = "conflict_file_name"
        case message
    }
}

public struct NoteBlobSyncReport: Codable, Equatable, Sendable {
    public var uploaded: Int
    public var downloaded: Int
    public var moved: Int
    public var deleted: Int
    public var merged: Int
    public var conflicts: [NoteBlobConflict]
    public var failed: [NoteBlobFailure]
    public var changedItemKeys: [String]

    public init(
        uploaded: Int = 0,
        downloaded: Int = 0,
        moved: Int = 0,
        deleted: Int = 0,
        merged: Int = 0,
        conflicts: [NoteBlobConflict] = [],
        failed: [NoteBlobFailure] = [],
        changedItemKeys: [String] = []
    ) {
        self.uploaded = uploaded
        self.downloaded = downloaded
        self.moved = moved
        self.deleted = deleted
        self.merged = merged
        self.conflicts = conflicts
        self.failed = failed
        self.changedItemKeys = changedItemKeys
    }

    public var didMutate: Bool {
        uploaded + downloaded + moved + deleted + merged > 0 || !conflicts.isEmpty
    }

    enum CodingKeys: String, CodingKey {
        case uploaded
        case downloaded
        case moved
        case deleted
        case merged
        case conflicts
        case failed
        case changedItemKeys = "changed_item_keys"
    }
}

/// Synchronizes per-item lossless Markdown `notes.md` files with the configured BlobStore.
public enum NoteBlobSync {
    public static func run(
        vaultRoot: URL,
        store blobStore: any BlobStore,
        dryRun: Bool,
        clock: any SyncClock = SystemSyncClock()
    ) async throws -> NoteBlobSyncReport {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        let library = try LibraryStore.shared(vaultRoot: vaultRoot)
        let now = Int64(clock.now().timeIntervalSince1970.rounded())
        var report = NoteBlobSyncReport()
        var changed = Set<String>()

        let listed = try await blobStore.list(prefix: "library/")
        var remoteByItem: [String: [BlobDescriptor]] = [:]
        for descriptor in listed where descriptor.objectKey.hasSuffix("/notes.md") {
            if let key = itemKey(fromNotesObjectKey: descriptor.objectKey) {
                remoteByItem[key, default: []].append(descriptor)
            }
        }

        let items = try loadItems(library)
        let syncRows = try loadSyncRows(library)

        for item in items {
            let desiredKey = "\(item.folderRelPath)/notes.md"
            let candidates = remoteByItem[item.key] ?? []
            let remoteDesc = selectRemoteDescriptor(candidates, desiredKey: desiredKey)
            let syncRow = syncRows[item.key]

            do {
                try await syncItem(
                    item: item,
                    desiredKey: desiredKey,
                    remoteDesc: remoteDesc,
                    syncRow: syncRow,
                    library: library,
                    blobStore: blobStore,
                    dryRun: dryRun,
                    now: now,
                    clock: clock,
                    report: &report,
                    changed: &changed
                )
            } catch {
                report.failed.append(NoteBlobFailure(
                    itemKey: item.key,
                    operation: "sync",
                    message: AttachmentFileSync.publicMessage(error)
                ))
            }
        }

        report.changedItemKeys = changed.sorted()
        return report
    }

    private struct ItemEntry {
        var key: String
        var folderRelPath: String
    }

    private struct SyncStateRow {
        var itemKey: String
        var localSHA256: String?
        var syncedSHA256: String?
        var syncedNotesJSON: String?
        var remoteBackend: String?
        var remoteObjectKey: String?
        var remoteProviderID: String?
        var remoteETag: String?
    }

    private static func syncItem(
        item: ItemEntry,
        desiredKey: String,
        remoteDesc: BlobDescriptor?,
        syncRow: SyncStateRow?,
        library: LibraryStore,
        blobStore: any BlobStore,
        dryRun: Bool,
        now: Int64,
        clock: any SyncClock,
        report: inout NoteBlobSyncReport,
        changed: inout Set<String>
    ) async throws {
        let localNotes = try library.storedNotes(itemKey: item.key)
        let localBlocks = localNotes.map { (key: $0.key, markdown: $0.markdown) }
        let localText = NoteText.notesFile(notes: localBlocks)
        let localSHA = localText.isEmpty ? nil : ContentHash.sha256Hex(data: Data(localText.utf8)).lowercased()
        let syncedSHA = syncRow?.syncedSHA256?.lowercased()

        var downloadedCache: (sha256: String, text: String)?
        let remoteSHA: String?
        if let remoteDesc {
            let resolved = try await resolveRemoteSHA(
                descriptor: remoteDesc,
                syncRow: syncRow,
                syncedSHA: syncedSHA,
                blobStore: blobStore
            )
            remoteSHA = resolved.sha256
            if let text = resolved.downloadedText {
                downloadedCache = (resolved.sha256, text)
            }
        } else {
            remoteSHA = nil
        }

        // Case A: neither side has notes.
        if localSHA == nil && remoteSHA == nil {
            if syncRow != nil && !dryRun {
                try deleteSyncRow(library, itemKey: item.key)
            }
            return
        }

        // Case B: both sides have identical content.
        if let localSHA, let remoteSHA, localSHA == remoteSHA, let remoteDesc {
            var activeDescriptor = remoteDesc
            if remoteDesc.objectKey != desiredKey {
                if dryRun {
                    report.moved += 1
                    return
                }
                activeDescriptor = try await blobStore.move(
                    from: remoteDesc.objectKey,
                    providerId: remoteDesc.providerId,
                    to: desiredKey
                )
                report.moved += 1
            }
            if !dryRun && (
                syncedSHA != localSHA
                || syncRow?.localSHA256?.lowercased() != localSHA
                || syncRow?.remoteObjectKey != activeDescriptor.objectKey
                || syncRow?.remoteBackend != blobStore.backendKind
            ) {
                try markSynced(
                    library,
                    itemKey: item.key,
                    localSHA: localSHA,
                    syncedSHA: localSHA,
                    blocks: localBlocks,
                    descriptor: activeDescriptor,
                    backend: blobStore.backendKind,
                    now: now
                )
            }
            return
        }

        // Case E: local deleted all notes, remote is unchanged since last sync.
        if localSHA == nil, let remoteSHA, let syncedSHA, remoteSHA == syncedSHA, let remoteDesc {
            if dryRun {
                report.deleted += 1
                return
            }
            try await blobStore.delete(objectKey: remoteDesc.objectKey, providerId: remoteDesc.providerId)
            try deleteSyncRow(library, itemKey: item.key)
            try clearNotesFileIfNeeded(library, folderRelPath: item.folderRelPath)
            report.deleted += 1
            return
        }

        // Case F: remote deleted all notes, local is unchanged since last sync.
        if remoteSHA == nil, let localSHA, let syncedSHA, localSHA == syncedSHA {
            if dryRun {
                report.deleted += 1
                return
            }
            try library.database.write { db in
                try db.execute(sql: "DELETE FROM notes WHERE parent_item_key = ?", arguments: [item.key])
                try db.execute(sql: "DELETE FROM note_blob_sync WHERE item_key = ?", arguments: [item.key])
                try LibraryStore.refreshSearchIndex(db, itemKey: item.key)
            }
            try library.writeNotesFile(itemKey: item.key)
            report.deleted += 1
            changed.insert(item.key)
            return
        }

        // Case C: upload local notes (local created/edited while remote is absent or unchanged).
        if let localSHA, (remoteSHA == nil || (syncedSHA != nil && remoteSHA == syncedSHA)) {
            if dryRun {
                report.uploaded += 1
                return
            }
            let notesURL = try writeCanonicalNotesFile(library, folderRelPath: item.folderRelPath, text: localText)
            let uploaded = try await blobStore.put(
                localURL: notesURL,
                objectKey: desiredKey,
                contentType: "text/markdown; charset=utf-8",
                sha256: localSHA,
                onProgress: nil
            )
            if let old = remoteDesc, old.objectKey != desiredKey {
                try? await blobStore.delete(objectKey: old.objectKey, providerId: old.providerId)
            }
            try markSynced(
                library,
                itemKey: item.key,
                localSHA: localSHA,
                syncedSHA: localSHA,
                blocks: localBlocks,
                descriptor: uploaded,
                backend: blobStore.backendKind,
                now: now
            )
            report.uploaded += 1
            return
        }

        // Case D: download remote notes (remote created/edited while local is absent or unchanged).
        if let remoteSHA, let remoteDesc, (localSHA == nil || (syncedSHA != nil && localSHA == syncedSHA)) {
            if dryRun {
                report.downloaded += 1
                return
            }
            let remoteText: String
            if let cached = downloadedCache, cached.sha256 == remoteSHA {
                remoteText = cached.text
            } else {
                remoteText = try await downloadText(descriptor: remoteDesc, blobStore: blobStore).text
            }
            let appliedBlocks = try applyDownloadedNotes(
                remoteText: remoteText,
                itemKey: item.key,
                library: library,
                now: now
            )
            try library.writeNotesFile(itemKey: item.key)
            let appliedText = NoteText.notesFile(notes: appliedBlocks)
            let appliedSHA = appliedText.isEmpty ? nil : ContentHash.sha256Hex(data: Data(appliedText.utf8)).lowercased()
            var activeDescriptor = remoteDesc
            if remoteDesc.objectKey != desiredKey {
                activeDescriptor = try await blobStore.move(
                    from: remoteDesc.objectKey,
                    providerId: remoteDesc.providerId,
                    to: desiredKey
                )
                report.moved += 1
            }
            try markSynced(
                library,
                itemKey: item.key,
                localSHA: appliedSHA,
                syncedSHA: remoteSHA,
                blocks: appliedBlocks,
                descriptor: activeDescriptor,
                backend: blobStore.backendKind,
                now: now
            )
            report.downloaded += 1
            changed.insert(item.key)
            return
        }

        // Case G: both sides diverged — attempt per-note-key 3-way merge.
        guard let remoteDesc, let remoteSHA else { return }
        let remoteText: String
        if let cached = downloadedCache, cached.sha256 == remoteSHA {
            remoteText = cached.text
        } else {
            remoteText = try await downloadText(descriptor: remoteDesc, blobStore: blobStore).text
        }
        let remoteBlocks = NoteText.parseNotesFile(remoteText)
        let baseMap = decodeNotesMap(syncRow?.syncedNotesJSON)

        if let mergedBlocks = mergeBlocks(base: baseMap, local: localBlocks, remote: remoteBlocks) {
            if dryRun {
                report.merged += 1
                return
            }
            let appliedBlocks = try replaceNotes(
                blocks: mergedBlocks,
                itemKey: item.key,
                library: library,
                now: now
            )
            let mergedText = NoteText.notesFile(notes: appliedBlocks)
            let notesURL = try writeCanonicalNotesFile(library, folderRelPath: item.folderRelPath, text: mergedText)
            let mergedSHA = mergedText.isEmpty ? nil : ContentHash.sha256Hex(data: Data(mergedText.utf8)).lowercased()
            if let mergedSHA {
                let uploaded = try await blobStore.put(
                    localURL: notesURL,
                    objectKey: desiredKey,
                    contentType: "text/markdown; charset=utf-8",
                    sha256: mergedSHA,
                    onProgress: nil
                )
                if remoteDesc.objectKey != desiredKey {
                    try? await blobStore.delete(objectKey: remoteDesc.objectKey, providerId: remoteDesc.providerId)
                }
                try markSynced(
                    library,
                    itemKey: item.key,
                    localSHA: mergedSHA,
                    syncedSHA: mergedSHA,
                    blocks: appliedBlocks,
                    descriptor: uploaded,
                    backend: blobStore.backendKind,
                    now: now
                )
                report.uploaded += 1
            } else {
                try await blobStore.delete(objectKey: remoteDesc.objectKey, providerId: remoteDesc.providerId)
                try deleteSyncRow(library, itemKey: item.key)
                report.deleted += 1
            }
            report.merged += 1
            changed.insert(item.key)
        } else {
            let stamp = SyncTime.amzTimestamp(clock.now()).full
            let conflictFileName = "notes.conflict-\(stamp).md"
            if dryRun {
                report.conflicts.append(NoteBlobConflict(
                    itemKey: item.key,
                    conflictFileName: conflictFileName,
                    message: "both local and remote edited notes"
                ))
                return
            }
            let body = "<!-- quillore-conflict: remote notes.md was kept because both sides edited -->\n"
                + (remoteText.hasSuffix("\n") ? remoteText : remoteText + "\n")
            let directory = try VaultLayout(root: library.vaultRoot).url(relativePath: item.folderRelPath)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(body.utf8).write(to: directory.appendingPathComponent(conflictFileName), options: .atomic)
            try library.database.write { db in
                try db.execute(
                    sql: "UPDATE notes SET sync_state = 'conflict' WHERE parent_item_key = ?",
                    arguments: [item.key]
                )
            }
            report.conflicts.append(NoteBlobConflict(
                itemKey: item.key,
                conflictFileName: conflictFileName,
                message: "kept local notes.md; wrote \(conflictFileName)"
            ))
        }
    }

    private static func resolveRemoteSHA(
        descriptor: BlobDescriptor,
        syncRow: SyncStateRow?,
        syncedSHA: String?,
        blobStore: any BlobStore
    ) async throws -> (sha256: String, downloadedText: String?) {
        if let sha = descriptor.sha256?.trimmingCharacters(in: .whitespacesAndNewlines), !sha.isEmpty {
            return (sha.lowercased(), nil)
        }
        if let etag = descriptor.etag, !etag.isEmpty,
           etag == syncRow?.remoteETag,
           let syncedSHA, !syncedSHA.isEmpty {
            return (syncedSHA, nil)
        }
        if let statted = try await blobStore.stat(objectKey: descriptor.objectKey, providerId: descriptor.providerId),
           let sha = statted.sha256?.trimmingCharacters(in: .whitespacesAndNewlines), !sha.isEmpty {
            return (sha.lowercased(), nil)
        }
        let downloaded = try await downloadText(descriptor: descriptor, blobStore: blobStore)
        return (downloaded.sha256, downloaded.text)
    }

    private static func downloadText(
        descriptor: BlobDescriptor,
        blobStore: any BlobStore
    ) async throws -> (sha256: String, text: String) {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-note-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        _ = try await blobStore.get(
            objectKey: descriptor.objectKey,
            providerId: descriptor.providerId,
            to: tempURL,
            onProgress: nil
        )
        let data = try Data(contentsOf: tempURL)
        let sha256 = ContentHash.sha256Hex(data: data).lowercased()
        let text = String(decoding: data, as: UTF8.self)
        return (sha256, text)
    }

    private static func applyDownloadedNotes(
        remoteText: String,
        itemKey: String,
        library: LibraryStore,
        now: Int64
    ) throws -> [(key: String, markdown: String)] {
        let parsed = NoteText.parseNotesFile(remoteText)
        return try replaceNotes(blocks: parsed, itemKey: itemKey, library: library, now: now)
    }

    private static func replaceNotes(
        blocks: [(key: String, markdown: String)],
        itemKey: String,
        library: LibraryStore,
        now: Int64
    ) throws -> [(key: String, markdown: String)] {
        try library.database.write { db in
            try db.execute(sql: "DELETE FROM notes WHERE parent_item_key = ?", arguments: [itemKey])
            var applied: [(key: String, markdown: String)] = []
            var seenKeys = Set<String>()
            var generator = SystemRandomNumberGenerator()
            for (index, block) in blocks.enumerated() {
                var noteKey = block.key.trimmingCharacters(in: .whitespacesAndNewlines)
                if try noteKey.isEmpty || seenKeys.contains(noteKey) || keyExistsInOtherTables(db, key: noteKey) {
                    noteKey = try allocateUniqueNoteKey(db, avoiding: seenKeys, using: &generator)
                }
                seenKeys.insert(noteKey)
                let html = NoteText.html(from: block.markdown)
                let title = NoteText.title(from: block.markdown)
                try db.execute(
                    sql: """
                    INSERT INTO notes (
                        zotero_key, parent_item_key, title, markdown, html_raw, version, sync_state,
                        last_synced_json, updated_at
                    ) VALUES (?, ?, ?, ?, ?, 0, 'synced', NULL, ?)
                    """,
                    arguments: [noteKey, itemKey, title, block.markdown, html, now + Int64(index)]
                )
                applied.append((key: noteKey, markdown: block.markdown))
            }
            try LibraryStore.refreshSearchIndex(db, itemKey: itemKey)
            return applied
        }
    }

    private static func keyExistsInOtherTables(_ db: Database, key: String) throws -> Bool {
        let used = try Int.fetchOne(
            db,
            sql: """
            SELECT
                (SELECT COUNT(*) FROM items WHERE zotero_key = ?)
              + (SELECT COUNT(*) FROM collections WHERE zotero_key = ?)
              + (SELECT COUNT(*) FROM attachments WHERE zotero_key = ?)
              + (SELECT COUNT(*) FROM annotations WHERE zotero_key = ?)
            """,
            arguments: [key, key, key, key]
        ) ?? 0
        return used > 0
    }

    private static func allocateUniqueNoteKey(
        _ db: Database,
        avoiding seen: Set<String>,
        using generator: inout SystemRandomNumberGenerator
    ) throws -> String {
        for _ in 0..<64 {
            let key = ZoteroKey.generate(using: &generator)
            if seen.contains(key) { continue }
            if try !keyExistsInOtherTables(db, key: key) {
                let inNotes = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM notes WHERE zotero_key = ?", arguments: [key]) ?? 0
                if inNotes == 0 { return key }
            }
        }
        throw LibraryError.invalidArgument("could not allocate a Zotero key")
    }

    private static func mergeBlocks(
        base: [String: String],
        local: [(key: String, markdown: String)],
        remote: [(key: String, markdown: String)]
    ) -> [(key: String, markdown: String)]? {
        if local.contains(where: { $0.key.isEmpty }) || remote.contains(where: { $0.key.isEmpty }) {
            return nil
        }
        var localMap: [String: String] = [:]
        var orderedKeys: [String] = []
        for entry in local {
            if localMap[entry.key] != nil { return nil }
            localMap[entry.key] = entry.markdown
            orderedKeys.append(entry.key)
        }
        var remoteMap: [String: String] = [:]
        for entry in remote {
            if remoteMap[entry.key] != nil { return nil }
            remoteMap[entry.key] = entry.markdown
            if localMap[entry.key] == nil {
                orderedKeys.append(entry.key)
            }
        }

        var merged: [(key: String, markdown: String)] = []
        for key in orderedKeys {
            let b = base[key]
            let l = localMap[key]
            let r = remoteMap[key]
            if l == r {
                if let l { merged.append((key: key, markdown: l)) }
            } else if l == b {
                if let r { merged.append((key: key, markdown: r)) }
            } else if r == b {
                if let l { merged.append((key: key, markdown: l)) }
            } else {
                return nil
            }
        }
        return merged
    }

    private static func itemKey(fromNotesObjectKey objectKey: String) -> String? {
        let folder = (objectKey as NSString).deletingLastPathComponent
        guard let open = folder.lastIndex(of: "["),
              let close = folder.lastIndex(of: "]"),
              open < close,
              folder.index(after: close) == folder.endIndex else {
            return nil
        }
        let key = String(folder[folder.index(after: open)..<close])
        return key.isEmpty ? nil : key
    }

    private static func selectRemoteDescriptor(_ candidates: [BlobDescriptor], desiredKey: String) -> BlobDescriptor? {
        guard !candidates.isEmpty else { return nil }
        if let exact = candidates.first(where: { $0.objectKey == desiredKey }) {
            return exact
        }
        return candidates.max { lhs, rhs in
            let lDate = lhs.modifiedAt ?? .distantPast
            let rDate = rhs.modifiedAt ?? .distantPast
            if lDate != rDate { return lDate < rDate }
            return lhs.objectKey < rhs.objectKey
        }
    }

    private static func writeCanonicalNotesFile(_ library: LibraryStore, folderRelPath: String, text: String) throws -> URL {
        let directory = try VaultLayout(root: library.vaultRoot).url(relativePath: folderRelPath)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let notesURL = directory.appendingPathComponent("notes.md")
        let desiredData = Data(text.utf8)
        let existing = try? Data(contentsOf: notesURL)
        if existing != desiredData {
            try desiredData.write(to: notesURL, options: .atomic)
        }
        return notesURL
    }

    private static func clearNotesFileIfNeeded(_ library: LibraryStore, folderRelPath: String) throws {
        let directory = try VaultLayout(root: library.vaultRoot).url(relativePath: folderRelPath)
        let notesURL = directory.appendingPathComponent("notes.md")
        guard FileManager.default.fileExists(atPath: notesURL.storagePath) else { return }
        if (try? Data(contentsOf: notesURL)) != Data() {
            try Data().write(to: notesURL, options: .atomic)
        }
    }

    private static func markSynced(
        _ library: LibraryStore,
        itemKey: String,
        localSHA: String?,
        syncedSHA: String?,
        blocks: [(key: String, markdown: String)],
        descriptor: BlobDescriptor,
        backend: String,
        now: Int64
    ) throws {
        let json = try encodeNotesMap(blocks)
        try library.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO note_blob_sync (
                    item_key, local_sha256, synced_sha256, synced_notes_json,
                    remote_backend, remote_object_key, remote_provider_id, remote_etag, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(item_key) DO UPDATE SET
                    local_sha256 = excluded.local_sha256,
                    synced_sha256 = excluded.synced_sha256,
                    synced_notes_json = excluded.synced_notes_json,
                    remote_backend = excluded.remote_backend,
                    remote_object_key = excluded.remote_object_key,
                    remote_provider_id = excluded.remote_provider_id,
                    remote_etag = excluded.remote_etag,
                    updated_at = excluded.updated_at
                """,
                arguments: [
                    itemKey,
                    localSHA,
                    syncedSHA,
                    json,
                    backend,
                    descriptor.objectKey,
                    descriptor.providerId,
                    descriptor.etag,
                    now,
                ]
            )
            try db.execute(
                sql: "UPDATE notes SET sync_state = 'synced' WHERE parent_item_key = ?",
                arguments: [itemKey]
            )
        }
    }

    private static func deleteSyncRow(_ library: LibraryStore, itemKey: String) throws {
        try library.database.write { db in
            try db.execute(sql: "DELETE FROM note_blob_sync WHERE item_key = ?", arguments: [itemKey])
        }
    }

    private static func encodeNotesMap(_ blocks: [(key: String, markdown: String)]) throws -> String {
        var dict: [String: String] = [:]
        for block in blocks where !block.key.isEmpty {
            dict[block.key] = block.markdown
        }
        return try StableJSON.string(from: dict, pretty: false)
    }

    private static func decodeNotesMap(_ json: String?) -> [String: String] {
        guard let json, let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return dict
    }

    private static func loadItems(_ library: LibraryStore) throws -> [ItemEntry] {
        try library.database.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT zotero_key, folder_rel_path FROM items ORDER BY zotero_key"
            ).map { row in
                ItemEntry(key: row["zotero_key"], folderRelPath: row["folder_rel_path"])
            }
        }
    }

    private static func loadSyncRows(_ library: LibraryStore) throws -> [String: SyncStateRow] {
        try library.database.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM note_blob_sync")
            var map: [String: SyncStateRow] = [:]
            for row in rows {
                let key: String = row["item_key"]
                map[key] = SyncStateRow(
                    itemKey: key,
                    localSHA256: row["local_sha256"],
                    syncedSHA256: row["synced_sha256"],
                    syncedNotesJSON: row["synced_notes_json"],
                    remoteBackend: row["remote_backend"],
                    remoteObjectKey: row["remote_object_key"],
                    remoteProviderID: row["remote_provider_id"],
                    remoteETag: row["remote_etag"]
                )
            }
            return map
        }
    }
}
