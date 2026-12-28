import Foundation
import GRDB

/// SQLite <-> PostgreSQL (PostgREST) metadata sync coordinator.
///
/// Replaces the client-side HLC/snapshot merge engine when `postgresSyncURL` is configured:
/// PostgreSQL assigns a global monotonic `seq` per mutation in a single transaction, and
/// each client pulls `seq > pg_last_seq` incrementally and pushes dirty rows + outbox deletes.
public enum PostgresMetadataSync {
    public static let defaultPullLimit = 500
    public static let defaultPushBatchSize = 200

    private enum StateKey {
        static let lastSeq = "pg_last_seq"
        static let deviceID = "pg_device_id"
    }

    // MARK: - Pull

    public static func pull(
        vaultRoot: URL,
        client: PostgresSyncClient,
        dryRun: Bool = false,
        pageLimit: Int = defaultPullLimit,
        clock: any SyncClock = SystemSyncClock()
    ) async throws -> BlobMetadataSyncReport {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        let store = try LibraryStore.shared(vaultRoot: vaultRoot)
        let deviceID = try loadOrCreateDeviceID(store: store)
        var cursor = try loadLastSeq(store: store)
        var pulled = BlobMetadataPullCounts()
        var affectedItemKeys: Set<String> = []
        var didMutate = false
        var batches = 0

        while true {
            let page = try await client.pull(sinceSeq: cursor, limit: pageLimit)
            batches += 1

            let c = page.changes
            let pageCount = c.collections.count + c.items.count + c.attachments.count + c.notes.count + c.annotations.count
            if dryRun {
                pulled.collections += c.collections.filter { $0.deleted_at == nil }.count
                pulled.items += c.items.filter { $0.deleted_at == nil }.count
                pulled.attachments += c.attachments.filter { $0.deleted_at == nil }.count
                pulled.annotations += c.annotations.filter { $0.deleted_at == nil }.count
                pulled.deleted += (
                    c.collections.filter { $0.deleted_at != nil }.count
                    + c.items.filter { $0.deleted_at != nil }.count
                    + c.attachments.filter { $0.deleted_at != nil }.count
                    + c.notes.filter { $0.deleted_at != nil }.count
                    + c.annotations.filter { $0.deleted_at != nil }.count
                )
            } else if pageCount > 0 || page.nextSeq > cursor {
                let pageOutcome = try applyPullPage(
                    store: store,
                    vaultRoot: vaultRoot,
                    changes: c,
                    nextSeq: page.nextSeq,
                    clock: clock
                )
                pulled.collections += pageOutcome.counts.collections
                pulled.items += pageOutcome.counts.items
                pulled.attachments += pageOutcome.counts.attachments
                pulled.annotations += pageOutcome.counts.annotations
                pulled.deleted += pageOutcome.counts.deleted
                affectedItemKeys.formUnion(pageOutcome.affectedItemKeys)
                if pageOutcome.didMutate {
                    didMutate = true
                }
            }

            if page.nextSeq <= cursor {
                break
            }
            cursor = page.nextSeq
            if !page.hasMore {
                break
            }
        }

        if !dryRun && didMutate {
            let needsFullSymlinkReproject = pulled.collections > 0 || pulled.deleted > 0
            _ = try VaultProjector(vaultRoot: vaultRoot).project(
                store: store,
                itemKeys: affectedItemKeys,
                reconcileSymlinks: !needsFullSymlinkReproject
            )
            if needsFullSymlinkReproject {
                try store.reproject()
            }
        }

        return BlobMetadataSyncReport(
            pulled: pulled,
            pushed: 0,
            snapshotDownloaded: false,
            snapshotUploaded: false,
            opsBatchesDownloaded: batches,
            opsBatchesCompacted: 0,
            deviceID: deviceID,
            localSeq: Int(cursor)
        )
    }

    // MARK: - Push

    public static func push(
        vaultRoot: URL,
        client: PostgresSyncClient,
        dryRun: Bool = false,
        forceAll: Bool = false,
        batchSize: Int = defaultPushBatchSize,
        clock: any SyncClock = SystemSyncClock()
    ) async throws -> BlobMetadataSyncReport {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        let store = try LibraryStore.shared(vaultRoot: vaultRoot)
        let deviceID = try loadOrCreateDeviceID(store: store)
        var lastSeq = try loadLastSeq(store: store)

        let collected = try collectMutations(store: store, forceAll: forceAll, now: nowMillis(clock))
        let mutations = collected.mutations
        if mutations.isEmpty {
            return BlobMetadataSyncReport(
                deviceID: deviceID,
                localSeq: Int(lastSeq)
            )
        }
        if dryRun {
            return BlobMetadataSyncReport(
                pushed: mutations.count,
                deviceID: deviceID,
                localSeq: Int(lastSeq)
            )
        }

        var pushed = 0
        var conflicts = BlobMetadataPullCounts()
        let chunk = max(1, batchSize)
        var idx = 0
        while idx < mutations.count {
            let end = min(idx + chunk, mutations.count)
            let batch = Array(mutations[idx..<end])
            let response = try await client.push(deviceID: deviceID, mutations: batch)
            pushed += response.applied.count
            if response.serverSeq > lastSeq {
                lastSeq = response.serverSeq
            }

            try applyPushOutcome(
                store: store,
                vaultRoot: vaultRoot,
                applied: response.applied,
                conflicts: response.conflicts,
                processedOutboxIDs: idx == 0 ? collected.outboxIDs : [],
                serverSeq: lastSeq,
                counts: &conflicts,
                clock: clock
            )
            idx = end
        }

        return BlobMetadataSyncReport(
            pulled: conflicts,
            pushed: pushed,
            snapshotDownloaded: false,
            snapshotUploaded: false,
            opsBatchesDownloaded: 0,
            opsBatchesCompacted: 0,
            deviceID: deviceID,
            localSeq: Int(lastSeq)
        )
    }

    // MARK: - State Helpers

    public static func loadLastSeq(store: LibraryStore) throws -> Int64 {
        try store.database.read { db in
            let raw = try String.fetchOne(
                db,
                sql: "SELECT value FROM sync_state WHERE key = ?",
                arguments: [StateKey.lastSeq]
            )
            return raw.flatMap(Int64.init) ?? 0
        }
    }

    private static func loadOrCreateDeviceID(store: LibraryStore) throws -> String {
        try store.database.write { db in
            if let existing = try String.fetchOne(
                db,
                sql: "SELECT value FROM sync_state WHERE key = ?",
                arguments: [StateKey.deviceID]
            ), !existing.isEmpty {
                return existing
            }
            let generated = "mac-\(UUID().uuidString.prefix(12).lowercased())"
            let now = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
            try db.execute(
                sql: """
                INSERT INTO sync_state (key, value, updated_at)
                VALUES (?, ?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
                """,
                arguments: [StateKey.deviceID, generated, now]
            )
            return generated
        }
    }

    private static func nowMillis(_ clock: any SyncClock) -> Int64 {
        Int64((clock.now().timeIntervalSince1970 * 1000.0).rounded())
    }

    // MARK: - Apply Pull Page

    private struct PullPageOutcome {
        var counts: BlobMetadataPullCounts
        var affectedItemKeys: Set<String>
        var didMutate: Bool
    }

    private static func applyPullPage(
        store: LibraryStore,
        vaultRoot: URL,
        changes: PostgresSyncChanges,
        nextSeq: Int64,
        clock: any SyncClock
    ) throws -> PullPageOutcome {
        var counts = BlobMetadataPullCounts()
        var affectedItemKeys: Set<String> = []
        var didMutate = false
        let now = nowMillis(clock)
        let layout = VaultLayout(root: vaultRoot)

        var localStateByRelPath: [String: String] = [:]
        for att in changes.attachments where att.deleted_at == nil {
            if localStateByRelPath[att.rel_path] == nil {
                localStateByRelPath[att.rel_path] = localAttachmentState(layout: layout, relPath: att.rel_path)
            }
        }

        try store.database.write { db in
            var dirtyFTSItems: Set<String> = []

            var referencedCollectionKeys: Set<String> = []
            for item in changes.items where item.deleted_at == nil {
                referencedCollectionKeys.formUnion(item.collection_keys)
            }
            var referencedItemKeys: Set<String> = []
            var deletedAttachmentKeys: Set<String> = []
            for att in changes.attachments {
                if att.deleted_at != nil {
                    deletedAttachmentKeys.insert(att.zotero_key)
                } else {
                    referencedItemKeys.insert(att.parent_item_key)
                }
            }
            var deletedNoteKeys: Set<String> = []
            for note in changes.notes {
                if note.deleted_at != nil {
                    deletedNoteKeys.insert(note.zotero_key)
                } else {
                    referencedItemKeys.insert(note.parent_item_key)
                }
            }
            var referencedAttachmentKeys: Set<String> = []
            var deletedAnnotationKeys: Set<String> = []
            for ann in changes.annotations {
                if ann.deleted_at != nil {
                    deletedAnnotationKeys.insert(ann.zotero_key)
                } else {
                    referencedAttachmentKeys.insert(ann.attachment_key)
                    referencedItemKeys.insert(ann.parent_item_key)
                }
            }

            var existingCollections = try fetchExistingKeys(db, table: "collections", keys: referencedCollectionKeys)
            var existingItems = try fetchExistingKeys(db, table: "items", keys: referencedItemKeys)
            var existingAttachments = try fetchExistingKeys(db, table: "attachments", keys: referencedAttachmentKeys)
            var attachmentParents = try fetchParentItemKeys(db, table: "attachments", keys: deletedAttachmentKeys)
            var noteParents = try fetchParentItemKeys(db, table: "notes", keys: deletedNoteKeys)
            var annotationParents = try fetchParentItemKeys(db, table: "annotations", keys: deletedAnnotationKeys)

            // 1. Collections
            for col in changes.collections {
                if col.deleted_at != nil {
                    try db.execute(sql: "DELETE FROM collections WHERE zotero_key = ?", arguments: [col.zotero_key])
                    existingCollections.remove(col.zotero_key)
                    counts.deleted += 1
                    didMutate = true
                } else {
                    try db.execute(
                        sql: """
                        INSERT INTO collections (zotero_key, parent_key, name, version, sync_state, updated_at)
                        VALUES (?, ?, ?, ?, 'synced', ?)
                        ON CONFLICT(zotero_key) DO UPDATE SET
                            parent_key = excluded.parent_key,
                            name = excluded.name,
                            version = excluded.version,
                            sync_state = 'synced',
                            updated_at = excluded.updated_at
                        """,
                        arguments: [col.zotero_key, col.parent_key, col.name, Int(col.seq), col.updated_at]
                    )
                    existingCollections.insert(col.zotero_key)
                    counts.collections += 1
                    didMutate = true
                }
            }

            // 2. Items
            for item in changes.items {
                if item.deleted_at != nil {
                    try db.execute(sql: "DELETE FROM items WHERE zotero_key = ?", arguments: [item.zotero_key])
                    existingItems.remove(item.zotero_key)
                    dirtyFTSItems.insert(item.zotero_key)
                    counts.deleted += 1
                    didMutate = true
                } else {
                    let creatorsText = encodeJSONString(item.creators_json, fallback: "[]")
                    let rawZoteroText = encodeJSONString(item.raw_zotero_json, fallback: "{}")
                    try db.execute(
                        sql: """
                        INSERT INTO items (
                            zotero_key, item_type, title, creators_json, year, date_raw, venue, doi, arxiv_id,
                            url, abstract, cite_key, folder_rel_path, extra, raw_zotero_json,
                            starred, read_status, trashed_at, cover_annotation_key, primary_attachment_key,
                            version, sync_state, created_at, updated_at
                        )
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'synced', ?, ?)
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
                            version = excluded.version,
                            sync_state = 'synced',
                            created_at = excluded.created_at,
                            updated_at = excluded.updated_at
                        """,
                        arguments: [
                            item.zotero_key, item.item_type, item.title, creatorsText,
                            item.year, item.date_raw, item.venue, item.doi, item.arxiv_id,
                            item.url, item.abstract, item.cite_key, item.folder_rel_path,
                            item.extra, rawZoteroText, item.starred ? 1 : 0, item.read_status,
                            item.trashed_at, item.cover_annotation_key, item.primary_attachment_key,
                            Int(item.seq), item.created_at, item.updated_at,
                        ]
                    )
                    existingItems.insert(item.zotero_key)

                    try db.execute(sql: "DELETE FROM collection_items WHERE item_key = ?", arguments: [item.zotero_key])
                    for colKey in item.collection_keys where existingCollections.contains(colKey) {
                        try db.execute(
                            sql: "INSERT OR IGNORE INTO collection_items (collection_key, item_key) VALUES (?, ?)",
                            arguments: [colKey, item.zotero_key]
                        )
                    }

                    try db.execute(sql: "DELETE FROM item_tags WHERE item_key = ?", arguments: [item.zotero_key])
                    for tagVal in item.tags {
                        let (tagName, tagType) = decodeTag(tagVal)
                        guard !tagName.isEmpty else { continue }
                        try db.execute(sql: "INSERT OR IGNORE INTO tags (name) VALUES (?)", arguments: [tagName])
                        try db.execute(
                            sql: "INSERT OR IGNORE INTO item_tags (item_key, tag_name, tag_type) VALUES (?, ?, ?)",
                            arguments: [item.zotero_key, tagName, tagType]
                        )
                    }

                    dirtyFTSItems.insert(item.zotero_key)
                    affectedItemKeys.insert(item.zotero_key)
                    counts.items += 1
                    didMutate = true
                }
            }

            // 3. Attachments
            for att in changes.attachments {
                if att.deleted_at != nil {
                    if let parent = attachmentParents.removeValue(forKey: att.zotero_key) {
                        affectedItemKeys.insert(parent)
                    }
                    try db.execute(sql: "DELETE FROM attachments WHERE zotero_key = ?", arguments: [att.zotero_key])
                    existingAttachments.remove(att.zotero_key)
                    counts.deleted += 1
                    didMutate = true
                } else {
                    guard existingItems.contains(att.parent_item_key) else { continue }

                    let localState = localStateByRelPath[att.rel_path] ?? "missing"
                    try db.execute(
                        sql: """
                        INSERT INTO attachments (
                            zotero_key, parent_item_key, filename, content_type, rel_path,
                            sha256, size_bytes, page_count, local_state,
                            remote_backend, remote_object_key, remote_provider_id, remote_etag,
                            zotero_link_mode, title, url, linked_path,
                            last_read_page, last_read_scale, last_read_zoom_mode, last_read_dest_y, auto_crop,
                            version, sync_state, updated_at
                        )
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'synced', ?)
                        ON CONFLICT(zotero_key) DO UPDATE SET
                            parent_item_key = excluded.parent_item_key,
                            filename = excluded.filename,
                            content_type = excluded.content_type,
                            rel_path = excluded.rel_path,
                            sha256 = excluded.sha256,
                            size_bytes = excluded.size_bytes,
                            page_count = excluded.page_count,
                            local_state = CASE
                                WHEN attachments.local_state = 'dirty' THEN 'dirty'
                                WHEN attachments.local_state IN ('present', 'local') THEN 'present'
                                ELSE excluded.local_state
                            END,
                            remote_backend = excluded.remote_backend,
                            remote_object_key = excluded.remote_object_key,
                            remote_provider_id = excluded.remote_provider_id,
                            remote_etag = excluded.remote_etag,
                            zotero_link_mode = excluded.zotero_link_mode,
                            title = excluded.title,
                            url = excluded.url,
                            linked_path = excluded.linked_path,
                            last_read_page = excluded.last_read_page,
                            last_read_scale = excluded.last_read_scale,
                            last_read_zoom_mode = excluded.last_read_zoom_mode,
                            last_read_dest_y = excluded.last_read_dest_y,
                            auto_crop = excluded.auto_crop,
                            version = excluded.version,
                            sync_state = 'synced',
                            updated_at = excluded.updated_at
                        """,
                        arguments: [
                            att.zotero_key, att.parent_item_key, att.filename, att.content_type, att.rel_path,
                            att.sha256, att.size_bytes, att.page_count, localState,
                            att.remote_backend, att.remote_object_key, att.remote_provider_id, att.remote_etag,
                            att.zotero_link_mode, att.title, att.url, att.linked_path,
                            att.last_read_page, att.last_read_scale, att.last_read_zoom_mode, att.last_read_dest_y,
                            att.auto_crop.map { $0 ? 1 : 0 },
                            Int(att.seq), att.updated_at,
                        ]
                    )
                    existingAttachments.insert(att.zotero_key)
                    attachmentParents[att.zotero_key] = att.parent_item_key
                    counts.attachments += 1
                    affectedItemKeys.insert(att.parent_item_key)
                    didMutate = true
                }
            }

            // 4. Notes
            for note in changes.notes {
                if note.deleted_at != nil {
                    if let parent = noteParents.removeValue(forKey: note.zotero_key) {
                        dirtyFTSItems.insert(parent)
                        affectedItemKeys.insert(parent)
                    }
                    try db.execute(sql: "DELETE FROM notes WHERE zotero_key = ?", arguments: [note.zotero_key])
                    counts.deleted += 1
                    didMutate = true
                } else {
                    guard existingItems.contains(note.parent_item_key) else { continue }

                    try db.execute(
                        sql: """
                        INSERT INTO notes (
                            zotero_key, parent_item_key, title, markdown, html_raw,
                            version, sync_state, updated_at
                        )
                        VALUES (?, ?, ?, ?, ?, ?, 'synced', ?)
                        ON CONFLICT(zotero_key) DO UPDATE SET
                            parent_item_key = excluded.parent_item_key,
                            title = excluded.title,
                            markdown = excluded.markdown,
                            html_raw = excluded.html_raw,
                            version = excluded.version,
                            sync_state = 'synced',
                            updated_at = excluded.updated_at
                        """,
                        arguments: [
                            note.zotero_key, note.parent_item_key, note.title, note.markdown, note.html_raw,
                            Int(note.seq), note.updated_at,
                        ]
                    )
                    noteParents[note.zotero_key] = note.parent_item_key
                    dirtyFTSItems.insert(note.parent_item_key)
                    affectedItemKeys.insert(note.parent_item_key)
                    didMutate = true
                }
            }

            // 5. Annotations
            for ann in changes.annotations {
                if ann.deleted_at != nil {
                    if let parent = annotationParents.removeValue(forKey: ann.zotero_key) {
                        dirtyFTSItems.insert(parent)
                        affectedItemKeys.insert(parent)
                    }
                    try db.execute(sql: "DELETE FROM annotations WHERE zotero_key = ?", arguments: [ann.zotero_key])
                    counts.deleted += 1
                    didMutate = true
                } else {
                    guard existingAttachments.contains(ann.attachment_key),
                          existingItems.contains(ann.parent_item_key) else { continue }

                    let positionText = encodeJSONString(ann.position_json, fallback: "{}")
                    try db.execute(
                        sql: """
                        INSERT INTO annotations (
                            zotero_key, attachment_key, parent_item_key, annotation_type, color,
                            page_index, text, comment, position_json, sort_index,
                            version, sync_state, updated_at
                        )
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'synced', ?)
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
                            version = excluded.version,
                            sync_state = 'synced',
                            updated_at = excluded.updated_at
                        """,
                        arguments: [
                            ann.zotero_key, ann.attachment_key, ann.parent_item_key,
                            ann.annotation_type, ann.color, ann.page_index,
                            ann.text, ann.comment, positionText, ann.sort_index,
                            Int(ann.seq), ann.updated_at,
                        ]
                    )
                    annotationParents[ann.zotero_key] = ann.parent_item_key
                    dirtyFTSItems.insert(ann.parent_item_key)
                    affectedItemKeys.insert(ann.parent_item_key)
                    counts.annotations += 1
                    didMutate = true
                }
            }

            try LibraryStore.refreshSearchIndices(db, itemKeys: dirtyFTSItems)

            try db.execute(
                sql: """
                INSERT INTO sync_state (key, value, updated_at)
                VALUES (?, ?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
                """,
                arguments: [StateKey.lastSeq, String(nextSeq), now]
            )
        }

        return PullPageOutcome(
            counts: counts,
            affectedItemKeys: affectedItemKeys,
            didMutate: didMutate
        )
    }

    // MARK: - Collect Local Mutations

    private struct CollectedMutations {
        var mutations: [PostgresSyncMutation]
        var outboxIDs: [Int64]
    }

    private static func collectMutations(
        store: LibraryStore,
        forceAll: Bool,
        now: Int64
    ) throws -> CollectedMutations {
        let dirtyFilter = forceAll ? "" : "WHERE sync_state IN ('dirty', 'local')"

        return try store.database.read { db in
            var mutations: [PostgresSyncMutation] = []

            // 1. Collections
            for row in try Row.fetchAll(db, sql: "SELECT * FROM collections \(dirtyFilter) ORDER BY zotero_key") {
                let key: String = row["zotero_key"]
                var payload: [String: VaultJSONValue] = [
                    "name": .string(row["name"]),
                ]
                payload["parent_key"] = (row["parent_key"] as String?).map(VaultJSONValue.string) ?? .null
                mutations.append(PostgresSyncMutation(
                    entity: "collections",
                    key: key,
                    baseSeq: Int64(row["version"] as Int),
                    updatedAt: row["updated_at"],
                    payload: payload
                ))
            }

            // 2. Items
            let itemRows = try Row.fetchAll(db, sql: "SELECT * FROM items \(dirtyFilter) ORDER BY zotero_key")
            let dirtyItemKeys: [String] = itemRows.map { $0["zotero_key"] }
            let (collectionsByItem, tagsByItem) = try fetchCollectionsAndTagsByItem(db, itemKeys: dirtyItemKeys)
            for row in itemRows {
                let key: String = row["zotero_key"]
                let colKeys = collectionsByItem[key] ?? []
                let tags = tagsByItem[key] ?? []
                let starredVal: Int = row["starred"] ?? 0
                let payload: [String: VaultJSONValue] = [
                    "item_type": .string(row["item_type"]),
                    "title": .string(row["title"]),
                    "creators_json": decodeJSONValue(row["creators_json"] as String?, fallback: .array([])),
                    "year": (row["year"] as Int?).map { .number(Double($0)) } ?? .null,
                    "date_raw": (row["date_raw"] as String?).map(VaultJSONValue.string) ?? .null,
                    "venue": (row["venue"] as String?).map(VaultJSONValue.string) ?? .null,
                    "doi": (row["doi"] as String?).map(VaultJSONValue.string) ?? .null,
                    "arxiv_id": (row["arxiv_id"] as String?).map(VaultJSONValue.string) ?? .null,
                    "url": (row["url"] as String?).map(VaultJSONValue.string) ?? .null,
                    "abstract": (row["abstract"] as String?).map(VaultJSONValue.string) ?? .null,
                    "cite_key": (row["cite_key"] as String?).map(VaultJSONValue.string) ?? .null,
                    "folder_rel_path": .string(row["folder_rel_path"]),
                    "extra": (row["extra"] as String?).map(VaultJSONValue.string) ?? .null,
                    "raw_zotero_json": decodeJSONValue(row["raw_zotero_json"] as String?, fallback: .object([:])),
                    "starred": .bool(starredVal != 0),
                    "read_status": (row["read_status"] as String?).map(VaultJSONValue.string) ?? .null,
                    "trashed_at": (row["trashed_at"] as Int64?).map { .number(Double($0)) } ?? .null,
                    "cover_annotation_key": (row["cover_annotation_key"] as String?).map(VaultJSONValue.string) ?? .null,
                    "primary_attachment_key": (row["primary_attachment_key"] as String?).map(VaultJSONValue.string) ?? .null,
                    "collection_keys": .array(colKeys.map(VaultJSONValue.string)),
                    "tags": .array(tags),
                    "created_at": .number(Double(row["created_at"] as Int64)),
                ]
                mutations.append(PostgresSyncMutation(
                    entity: "items",
                    key: key,
                    baseSeq: Int64(row["version"] as Int),
                    updatedAt: row["updated_at"],
                    payload: payload
                ))
            }

            // 3. Attachments
            for row in try Row.fetchAll(db, sql: "SELECT * FROM attachments \(dirtyFilter) ORDER BY zotero_key") {
                let key: String = row["zotero_key"]
                let autoCropVal: Int? = row["auto_crop"]
                let payload: [String: VaultJSONValue] = [
                    "parent_item_key": .string(row["parent_item_key"]),
                    "filename": .string(row["filename"]),
                    "content_type": .string(row["content_type"]),
                    "rel_path": .string(row["rel_path"]),
                    "sha256": (row["sha256"] as String?).map(VaultJSONValue.string) ?? .null,
                    "size_bytes": (row["size_bytes"] as Int64?).map { .number(Double($0)) } ?? .null,
                    "page_count": (row["page_count"] as Int?).map { .number(Double($0)) } ?? .null,
                    "remote_backend": (row["remote_backend"] as String?).map(VaultJSONValue.string) ?? .null,
                    "remote_object_key": (row["remote_object_key"] as String?).map(VaultJSONValue.string) ?? .null,
                    "remote_provider_id": (row["remote_provider_id"] as String?).map(VaultJSONValue.string) ?? .null,
                    "remote_etag": (row["remote_etag"] as String?).map(VaultJSONValue.string) ?? .null,
                    "zotero_link_mode": .string(row["zotero_link_mode"]),
                    "title": (row["title"] as String?).map(VaultJSONValue.string) ?? .null,
                    "url": (row["url"] as String?).map(VaultJSONValue.string) ?? .null,
                    "linked_path": (row["linked_path"] as String?).map(VaultJSONValue.string) ?? .null,
                    "last_read_page": (row["last_read_page"] as Int?).map { .number(Double($0)) } ?? .null,
                    "last_read_scale": (row["last_read_scale"] as Double?).map(VaultJSONValue.number) ?? .null,
                    "last_read_zoom_mode": (row["last_read_zoom_mode"] as String?).map(VaultJSONValue.string) ?? .null,
                    "last_read_dest_y": (row["last_read_dest_y"] as Double?).map(VaultJSONValue.number) ?? .null,
                    "auto_crop": autoCropVal.map { .bool($0 != 0) } ?? .null,
                ]
                mutations.append(PostgresSyncMutation(
                    entity: "attachments",
                    key: key,
                    baseSeq: Int64(row["version"] as Int),
                    updatedAt: row["updated_at"],
                    payload: payload
                ))
            }

            // 4. Notes
            for row in try Row.fetchAll(db, sql: "SELECT * FROM notes \(dirtyFilter) ORDER BY zotero_key") {
                let key: String = row["zotero_key"]
                let payload: [String: VaultJSONValue] = [
                    "parent_item_key": .string(row["parent_item_key"]),
                    "title": (row["title"] as String?).map(VaultJSONValue.string) ?? .null,
                    "markdown": .string(row["markdown"]),
                    "html_raw": (row["html_raw"] as String?).map(VaultJSONValue.string) ?? .null,
                ]
                mutations.append(PostgresSyncMutation(
                    entity: "notes",
                    key: key,
                    baseSeq: Int64(row["version"] as Int),
                    updatedAt: row["updated_at"],
                    payload: payload
                ))
            }

            // 5. Annotations
            for row in try Row.fetchAll(db, sql: "SELECT * FROM annotations \(dirtyFilter) ORDER BY zotero_key") {
                let key: String = row["zotero_key"]
                let payload: [String: VaultJSONValue] = [
                    "attachment_key": .string(row["attachment_key"]),
                    "parent_item_key": .string(row["parent_item_key"]),
                    "annotation_type": .string(row["annotation_type"]),
                    "color": .string(row["color"]),
                    "page_index": .number(Double(row["page_index"] as Int)),
                    "text": (row["text"] as String?).map(VaultJSONValue.string) ?? .null,
                    "comment": (row["comment"] as String?).map(VaultJSONValue.string) ?? .null,
                    "position_json": decodeJSONValue(row["position_json"] as String?, fallback: .object([:])),
                    "sort_index": (row["sort_index"] as String?).map(VaultJSONValue.string) ?? .null,
                ]
                mutations.append(PostgresSyncMutation(
                    entity: "annotations",
                    key: key,
                    baseSeq: Int64(row["version"] as Int),
                    updatedAt: row["updated_at"],
                    payload: payload
                ))
            }

            // 6. Pending deletes from sync_outbox
            var outboxIDs: [Int64] = []
            let outboxRows = try Row.fetchAll(
                db,
                sql: "SELECT id, entity_type, entity_key, operation, created_at FROM sync_outbox ORDER BY id"
            )
            for row in outboxRows {
                let id: Int64 = row["id"]
                outboxIDs.append(id)
                let op: String = row["operation"]
                guard op == OutboxOperation.delete.rawValue else { continue }
                let entityType: String = row["entity_type"]
                let entityKey: String = row["entity_key"]
                let createdAt: Int64 = row["created_at"]
                guard let pgEntity = pgEntityName(fromOutboxType: entityType) else { continue }
                mutations.append(PostgresSyncMutation(
                    entity: pgEntity,
                    key: entityKey,
                    baseSeq: 0,
                    updatedAt: max(createdAt, now),
                    deletedAt: max(createdAt, now),
                    payload: [:]
                ))
            }

            return CollectedMutations(mutations: mutations, outboxIDs: outboxIDs)
        }
    }

    // MARK: - Apply Push Outcome

    private static func applyPushOutcome(
        store: LibraryStore,
        vaultRoot: URL,
        applied: [PostgresSyncApplied],
        conflicts: [PostgresSyncConflict],
        processedOutboxIDs: [Int64],
        serverSeq: Int64,
        counts: inout BlobMetadataPullCounts,
        clock: any SyncClock
    ) throws {
        let now = nowMillis(clock)
        try store.database.write { db in
            for item in applied {
                guard let table = sqliteTableName(for: item.entity) else { continue }
                try db.execute(
                    sql: "UPDATE \(table) SET sync_state = 'synced', version = ? WHERE zotero_key = ?",
                    arguments: [Int(item.seq), item.key]
                )
            }
            for id in processedOutboxIDs {
                try db.execute(sql: "DELETE FROM sync_outbox WHERE id = ?", arguments: [id])
            }
            try db.execute(
                sql: """
                INSERT INTO sync_state (key, value, updated_at)
                VALUES (?, ?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
                """,
                arguments: [StateKey.lastSeq, String(serverSeq), now]
            )
        }

        if !conflicts.isEmpty {
            var changes = PostgresSyncChanges()
            let decoder = JSONDecoder()
            for conflict in conflicts {
                guard let data = try? JSONEncoder().encode(conflict.serverRow) else { continue }
                switch conflict.entity {
                case "collections":
                    if let row = try? decoder.decode(PostgresCollectionRow.self, from: data) {
                        changes.collections.append(row)
                    }
                case "items":
                    if let row = try? decoder.decode(PostgresItemRow.self, from: data) {
                        changes.items.append(row)
                    }
                case "attachments":
                    if let row = try? decoder.decode(PostgresAttachmentRow.self, from: data) {
                        changes.attachments.append(row)
                    }
                case "notes":
                    if let row = try? decoder.decode(PostgresNoteRow.self, from: data) {
                        changes.notes.append(row)
                    }
                case "annotations":
                    if let row = try? decoder.decode(PostgresAnnotationRow.self, from: data) {
                        changes.annotations.append(row)
                    }
                default:
                    break
                }
            }
            let resolved = try applyPullPage(
                store: store,
                vaultRoot: vaultRoot,
                changes: changes,
                nextSeq: serverSeq,
                clock: clock
            )
            counts.collections += resolved.counts.collections
            counts.items += resolved.counts.items
            counts.attachments += resolved.counts.attachments
            counts.annotations += resolved.counts.annotations
            counts.deleted += resolved.counts.deleted
            if resolved.didMutate {
                let needsFullSymlinkReproject = resolved.counts.collections > 0 || resolved.counts.deleted > 0
                _ = try VaultProjector(vaultRoot: vaultRoot).project(
                    store: store,
                    itemKeys: resolved.affectedItemKeys,
                    reconcileSymlinks: !needsFullSymlinkReproject
                )
                if needsFullSymlinkReproject {
                    try store.reproject()
                }
            }
        }
    }

    // MARK: - Helpers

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

    private static func fetchParentItemKeys(_ db: Database, table: String, keys: Set<String>) throws -> [String: String] {
        guard !keys.isEmpty else { return [:] }
        let sorted = keys.sorted()
        var parents: [String: String] = [:]
        var offset = 0
        while offset < sorted.count {
            let end = min(offset + LibraryStore.sqliteInChunkSize, sorted.count)
            let chunk = Array(sorted[offset..<end])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT zotero_key, parent_item_key FROM \(table) WHERE zotero_key IN (\(placeholders))",
                arguments: StatementArguments(chunk)
            )
            for row in rows {
                let key: String = row["zotero_key"]
                let parent: String = row["parent_item_key"]
                parents[key] = parent
            }
            offset = end
        }
        return parents
    }

    private static func fetchCollectionsAndTagsByItem(
        _ db: Database,
        itemKeys: [String]
    ) throws -> (collections: [String: [String]], tags: [String: [VaultJSONValue]]) {
        guard !itemKeys.isEmpty else { return ([:], [:]) }
        var collectionsByItem: [String: [String]] = [:]
        var tagsByItem: [String: [VaultJSONValue]] = [:]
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
                tagsByItem[itemKey, default: []].append(.object([
                    "name": .string(row["tag_name"]),
                    "type": .number(Double(row["tag_type"] as Int)),
                ]))
            }
            offset = end
        }
        return (collectionsByItem, tagsByItem)
    }

    private static func pgEntityName(fromOutboxType entityType: String) -> String? {
        switch entityType {
        case "collection": return "collections"
        case "item": return "items"
        case "attachment": return "attachments"
        case "note": return "notes"
        case "annotation": return "annotations"
        default: return nil
        }
    }

    private static func sqliteTableName(for pgEntity: String) -> String? {
        switch pgEntity {
        case "collections", "items", "attachments", "notes", "annotations":
            return pgEntity
        default:
            return nil
        }
    }

    private static func localAttachmentState(layout: VaultLayout, relPath: String) -> String {
        guard !relPath.isEmpty, let url = try? layout.url(relativePath: relPath) else {
            return "missing"
        }
        return FileManager.default.fileExists(atPath: url.storagePath) ? "present" : "missing"
    }

    private static func encodeJSONString(_ value: VaultJSONValue, fallback: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let text = String(data: data, encoding: .utf8) else {
            return fallback
        }
        return text
    }

    private static func decodeJSONValue(_ raw: String?, fallback: VaultJSONValue) -> VaultJSONValue {
        guard let raw, let data = raw.data(using: .utf8),
              let value = try? JSONDecoder().decode(VaultJSONValue.self, from: data) else {
            return fallback
        }
        return value
    }

    private static func decodeTag(_ value: VaultJSONValue) -> (String, Int) {
        switch value {
        case .string(let name):
            return (name, 0)
        case .object(let obj):
            if case .string(let name)? = obj["name"] {
                let type: Int
                if case .number(let n)? = obj["type"] {
                    type = Int(n)
                } else {
                    type = 0
                }
                return (name, type)
            }
            return ("", 0)
        default:
            return ("", 0)
        }
    }
}
