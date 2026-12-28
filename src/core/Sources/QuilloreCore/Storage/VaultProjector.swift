import Foundation
import GRDB

public struct VaultTrashRequest: Sendable, Equatable {
    public var itemKey: String
    public var folderRelativePath: String

    public init(itemKey: String, folderRelativePath: String) {
        self.itemKey = itemKey
        self.folderRelativePath = folderRelativePath
    }
}

public struct VaultNoteConflictFile: Sendable, Equatable {
    public var itemKey: String
    public var fileName: String
    public var body: String

    public init(itemKey: String, fileName: String, body: String) {
        self.itemKey = itemKey
        self.fileName = fileName
        self.body = body
    }
}

public struct VaultProjectionReport: Equatable, Sendable {
    public var renamed: [String]
    public var trashed: [String]
    public var filesWritten: [String]
    public var symlinksAdded: Int
    public var symlinksRemoved: Int

    public init(
        renamed: [String] = [],
        trashed: [String] = [],
        filesWritten: [String] = [],
        symlinksAdded: Int = 0,
        symlinksRemoved: Int = 0
    ) {
        self.renamed = renamed
        self.trashed = trashed
        self.filesWritten = filesWritten
        self.symlinksAdded = symlinksAdded
        self.symlinksRemoved = symlinksRemoved
    }

    public var isEmpty: Bool {
        renamed.isEmpty && trashed.isEmpty && filesWritten.isEmpty && symlinksAdded == 0 && symlinksRemoved == 0
    }
}

/// Incremental vault projection. A second call with the same library writes nothing.
///
/// Folder names follow `VaultPath` (the same rule `ZoteroApply` uses). Collection
/// links are relative symlinks. Deleted item directories move to `.quillore/trash/`.
public struct VaultProjector: Sendable {
    public let vaultRoot: URL
    private var fileManager: FileManager { FileManager.default }

    public init(vaultRoot: URL) {
        self.vaultRoot = vaultRoot
    }

    public func project(
        store: LibraryStore,
        itemKeys: Set<String>? = nil,
        trash: [VaultTrashRequest] = [],
        noteConflicts: [VaultNoteConflictFile] = [],
        reconcileSymlinks: Bool = true
    ) throws -> VaultProjectionReport {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        var report = VaultProjectionReport()
        try ensureDirectory(layout.libraryDirectoryURL)
        if reconcileSymlinks && itemKeys == nil {
            try ensureDirectory(layout.collectionsDirectoryURL)
        }
        let beforeLinks: [CollectionProjectionLink]
        if reconcileSymlinks, let scopedKeys = itemKeys {
            let keysForBefore = scopedKeys.union(trash.map(\.itemKey))
            beforeLinks = keysForBefore.isEmpty ? [] : try store.projectionLinks(forItemKeys: keysForBefore)
        } else {
            beforeLinks = []
        }
        for request in trash {
            if let moved = try moveToTrash(request) {
                report.trashed.append(moved)
            }
        }
        let batch = try loadProjectionBatch(itemKeys: itemKeys, store: store)
        let noteConflictsByItem = Dictionary(grouping: noteConflicts, by: \.itemKey)
        var itemDirectories: [String: URL]? = nil
        var pendingPathUpdates: [PendingFolderPathUpdate] = []
        do {
            for snapshot in batch.snapshots {
                try projectItem(
                    snapshot,
                    itemDirectories: &itemDirectories,
                    noteConflicts: noteConflictsByItem[snapshot.key] ?? [],
                    pendingPathUpdates: &pendingPathUpdates,
                    report: &report
                )
            }
        } catch {
            try? flushPendingFolderPathUpdates(pendingPathUpdates, store: store)
            throw error
        }
        try flushPendingFolderPathUpdates(pendingPathUpdates, store: store)
        if reconcileSymlinks {
            let links: VaultLayout.SymlinkDiffResult
            if let scopedKeys = itemKeys {
                let afterLinks = scopedKeys.isEmpty ? [] : try store.projectionLinks(forItemKeys: scopedKeys)
                let beforeMap = try layout.plannedSymlinkMap(beforeLinks)
                let afterMap = try layout.plannedSymlinkMap(afterLinks)
                links = try layout.reconcileIncrementalSymlinks(removing: beforeMap, ensuring: afterMap)
            } else {
                links = try reconcileCollectionSymlinks(store, collectionsByKey: batch.collectionsByKey)
            }
            report.symlinksAdded = links.added
            report.symlinksRemoved = links.removed
        }
        return report
    }

    private var layout: VaultLayout { VaultLayout(root: vaultRoot) }

    private func projectItem(
        _ snapshot: ProjectedItemSnapshot,
        itemDirectories: inout [String: URL]?,
        noteConflicts: [VaultNoteConflictFile],
        pendingPathUpdates: inout [PendingFolderPathUpdate],
        report: inout VaultProjectionReport
    ) throws {
        let key = snapshot.key
        let item = snapshot.head
        let desiredRelative = VaultPath.libraryFolderRelativePath(
            year: item.year,
            firstAuthorLastName: item.author,
            title: item.title,
            zoteroKey: key
        )
        let desiredURL = try layout.url(relativePath: desiredRelative)
        let disk = try resolveItemDirectory(
            key: key,
            recordedRelativePath: item.folderRelativePath,
            desiredURL: desiredURL,
            itemDirectories: &itemDirectories
        )
        var attachments = snapshot.attachments
        var needsFolderPathUpdate = false
        if let disk, disk.standardizedFileURL.storagePath != desiredURL.standardizedFileURL.storagePath {
            try ensureDirectory(desiredURL.deletingLastPathComponent())
            if !fileManager.fileExists(atPath: desiredURL.storagePath) {
                try fileManager.moveItem(at: disk, to: desiredURL)
                itemDirectories?[key] = desiredURL
                let from = "library/" + disk.lastPathComponent
                if from != desiredRelative {
                    Self.rewriteAttachmentPaths(&attachments, from: from, to: desiredRelative)
                    needsFolderPathUpdate = true
                }
                report.renamed.append("\(from) -> \(desiredRelative)")
            }
        } else if disk == nil {
            try ensureDirectory(desiredURL)
            itemDirectories?[key] = desiredURL
        }
        if item.folderRelativePath != desiredRelative {
            Self.rewriteAttachmentPaths(&attachments, from: item.folderRelativePath, to: desiredRelative)
            needsFolderPathUpdate = true
        }
        if needsFolderPathUpdate {
            let changedAttachments = zip(snapshot.attachments, attachments).compactMap { original, updated -> (key: String, relPath: String)? in
                guard original.relPath != updated.relPath else { return nil }
                return (key: updated.key, relPath: updated.relPath)
            }
            pendingPathUpdates.append(PendingFolderPathUpdate(
                itemKey: key,
                newFolderRelativePath: desiredRelative,
                attachmentUpdates: changedAttachments
            ))
        }

        let metaObject = LibraryStore.buildMetaObject(
            citeKey: snapshot.citeKey,
            rawZoteroJSON: snapshot.rawZoteroJSON,
            collections: snapshot.collections,
            tags: snapshot.tags,
            attachments: attachments
        )
        let meta = try StableJSON.data(from: metaObject, pretty: true)
        let notesText = NoteText.notesFile(notes: snapshot.notes.map { ($0.key, $0.markdown) })
        let notes = Data(notesText.utf8)
        let annotations = try Self.annotationData(from: snapshot.annotations)

        if try writeIfChanged(meta, to: desiredURL.appendingPathComponent("meta.json")) {
            report.filesWritten.append(desiredRelative + "/meta.json")
        }
        if try writeIfChanged(notes, to: desiredURL.appendingPathComponent("notes.md")) {
            report.filesWritten.append(desiredRelative + "/notes.md")
        }
        if try writeIfChanged(annotations, to: desiredURL.appendingPathComponent("annotations.json")) {
            report.filesWritten.append(desiredRelative + "/annotations.json")
        }
        for conflict in noteConflicts {
            let body = conflict.body.hasSuffix("\n") ? conflict.body : conflict.body + "\n"
            if try writeIfChanged(Data(body.utf8), to: desiredURL.appendingPathComponent(conflict.fileName)) {
                report.filesWritten.append(desiredRelative + "/" + conflict.fileName)
            }
        }
    }

    private struct ItemHead: Sendable {
        var title: String
        var year: Int?
        var author: String?
        var folderRelativePath: String
    }

    private struct ProjectedItemSnapshot: Sendable {
        var key: String
        var head: ItemHead
        var citeKey: String?
        var rawZoteroJSON: String
        var collections: [String]
        var tags: [String]
        var attachments: [StoredMetaAttachment]
        var notes: [StoredNote]
        var annotations: [StoredProjectionAnnotation]
    }

    private struct ProjectionBatch: Sendable {
        var snapshots: [ProjectedItemSnapshot]
        var collectionsByKey: [String: StoredCollection]?
    }

    private struct PendingFolderPathUpdate: Sendable {
        var itemKey: String
        var newFolderRelativePath: String
        var attachmentUpdates: [(key: String, relPath: String)]
    }

    private struct ItemRowData {
        var key: String
        var head: ItemHead
        var citeKey: String?
        var rawZoteroJSON: String
    }

    private func loadProjectionBatch(itemKeys: Set<String>?, store: LibraryStore) throws -> ProjectionBatch {
        if let itemKeys, itemKeys.isEmpty {
            return ProjectionBatch(snapshots: [], collectionsByKey: nil)
        }
        return try store.database.read { db in
            var itemRows: [ItemRowData] = []
            func appendItemRows(_ rows: [Row]) {
                for row in rows {
                    let creatorsJSON: String = row["creators_json"]
                    let creators = LibraryCreator.parse(creatorsJSON)
                    let author = (creators.first { $0.creatorType == "author" } ?? creators.first)?.familyName
                    let year: Int? = row["year"]
                    let head = ItemHead(
                        title: row["title"],
                        year: year,
                        author: author,
                        folderRelativePath: row["folder_rel_path"]
                    )
                    itemRows.append(ItemRowData(
                        key: row["zotero_key"],
                        head: head,
                        citeKey: row["cite_key"],
                        rawZoteroJSON: row["raw_zotero_json"]
                    ))
                }
            }

            if let itemKeys {
                let sortedRequested = itemKeys.sorted()
                try LibraryStore.forEachKeyChunk(sortedRequested) { placeholders, args in
                    let rows = try Row.fetchAll(
                        db,
                        sql: """
                        SELECT zotero_key, title, year, creators_json, folder_rel_path, cite_key, raw_zotero_json
                        FROM items
                        WHERE zotero_key IN (\(placeholders))
                        ORDER BY zotero_key
                        """,
                        arguments: args
                    )
                    appendItemRows(rows)
                }
            } else {
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT zotero_key, title, year, creators_json, folder_rel_path, cite_key, raw_zotero_json
                    FROM items
                    ORDER BY zotero_key
                    """
                )
                appendItemRows(rows)
            }

            guard !itemRows.isEmpty else {
                return ProjectionBatch(snapshots: [], collectionsByKey: nil)
            }

            itemRows.sort { $0.key < $1.key }
            let filterKeys: [String]? = itemKeys == nil ? nil : itemRows.map(\.key)

            let collectionsByKey = try LibraryStore.collectionsByKey(db)
            let collectionKeysByItem = try LibraryStore.collectionKeysByItemKey(db, itemKeys: filterKeys)
            let tagsByItem = try LibraryStore.tagNamesByItemKey(db, itemKeys: filterKeys)
            let attachmentsByItem = try LibraryStore.metaAttachmentsByItemKey(db, itemKeys: filterKeys)
            let notesByItem = try LibraryStore.storedNotesByItemKey(db, itemKeys: filterKeys)
            let annotationsByItem = try LibraryStore.projectionAnnotationsByItemKey(db, itemKeys: filterKeys)

            var snapshots: [ProjectedItemSnapshot] = []
            snapshots.reserveCapacity(itemRows.count)
            for item in itemRows {
                let colKeys = collectionKeysByItem[item.key] ?? []
                let colPaths = colKeys.map { LibraryStore.sanitizedPath(of: $0, in: collectionsByKey) }.sorted()
                snapshots.append(ProjectedItemSnapshot(
                    key: item.key,
                    head: item.head,
                    citeKey: item.citeKey,
                    rawZoteroJSON: item.rawZoteroJSON,
                    collections: colPaths,
                    tags: tagsByItem[item.key] ?? [],
                    attachments: attachmentsByItem[item.key] ?? [],
                    notes: notesByItem[item.key] ?? [],
                    annotations: annotationsByItem[item.key] ?? []
                ))
            }
            return ProjectionBatch(snapshots: snapshots, collectionsByKey: collectionsByKey)
        }
    }

    private static func rewriteAttachmentPaths(
        _ attachments: inout [StoredMetaAttachment],
        from oldPath: String,
        to newPath: String
    ) {
        guard oldPath != newPath else { return }
        let prefix = oldPath + "/"
        for index in attachments.indices {
            let rel = attachments[index].relPath
            guard rel.hasPrefix(prefix) else { continue }
            attachments[index].relPath = newPath + String(rel.dropFirst(oldPath.count))
        }
    }

    private func resolveItemDirectory(
        key: String,
        recordedRelativePath: String,
        desiredURL: URL,
        itemDirectories: inout [String: URL]?
    ) throws -> URL? {
        if recordedRelativePath.hasPrefix("library/"),
           let recordedURL = try? layout.url(relativePath: recordedRelativePath),
           recordedURL.deletingLastPathComponent().standardizedFileURL.storagePath == layout.libraryDirectoryURL.standardizedFileURL.storagePath,
           isExistingDirectory(recordedURL) {
            return recordedURL
        }
        if isExistingDirectory(desiredURL) {
            return desiredURL
        }
        if itemDirectories == nil {
            itemDirectories = try indexItemDirectories()
        }
        return itemDirectories?[key]
    }

    private func isExistingDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.storagePath, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private func indexItemDirectories() throws -> [String: URL] {
        let library = layout.libraryDirectoryURL
        guard fileManager.fileExists(atPath: library.storagePath) else { return [:] }
        let names = try fileManager.contentsOfDirectory(atPath: library.storagePath).sorted()
        var index: [String: URL] = [:]
        for name in names {
            guard let key = Self.itemKey(fromFolderName: name) else { continue }
            if index[key] == nil {
                index[key] = library.appendingPathComponent(name, isDirectory: true)
            }
        }
        return index
    }

    static func itemKey(fromFolderName name: String) -> String? {
        guard name.hasSuffix("]"),
              let open = name.range(of: " [", options: .backwards) else {
            return nil
        }
        let end = name.index(before: name.endIndex)
        guard open.upperBound < end else { return nil }
        let key = String(name[open.upperBound..<end])
        guard !key.contains("["), !key.contains("]") else { return nil }
        return key
    }

    private func flushPendingFolderPathUpdates(
        _ updates: [PendingFolderPathUpdate],
        store: LibraryStore
    ) throws {
        guard !updates.isEmpty else { return }
        try store.database.write { db in
            let itemStatement = try db.makeStatement(
                sql: "UPDATE items SET folder_rel_path = ? WHERE zotero_key = ?"
            )
            let attachmentStatement = try db.makeStatement(
                sql: "UPDATE attachments SET rel_path = ? WHERE zotero_key = ?"
            )
            for update in updates {
                try itemStatement.execute(arguments: [update.newFolderRelativePath, update.itemKey])
                for attachment in update.attachmentUpdates {
                    try attachmentStatement.execute(arguments: [attachment.relPath, attachment.key])
                }
            }
        }
    }

    private static func annotationData(from annotations: [StoredProjectionAnnotation]) throws -> Data {
        let objects: [[String: Any]] = annotations.map { annotation in
            var position: Any = (try? StableJSON.object(from: annotation.positionJSON)) ?? annotation.positionJSON
            var pageLabel: String?
            if var object = position as? [String: Any], let label = object.removeValue(forKey: "pageLabel") as? String {
                pageLabel = label
                position = object
            }
            var record: [String: Any] = [
                "color": annotation.color,
                "comment": StableJSON.value(annotation.comment),
                "key": annotation.key,
                "pageIndex": annotation.pageIndex,
                "position": position,
                "sortIndex": StableJSON.value(annotation.sortIndex),
                "text": StableJSON.value(annotation.text),
                "type": annotation.annotationType,
            ]
            if let pageLabel, !pageLabel.isEmpty {
                record["pageLabel"] = pageLabel
            }
            return record
        }
        return try StableJSON.data(from: objects, pretty: true)
    }

    private func moveToTrash(_ request: VaultTrashRequest) throws -> String? {
        guard !request.folderRelativePath.isEmpty else { return nil }
        let source = try layout.url(relativePath: request.folderRelativePath)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: source.storagePath, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        let trash = layout.quilloreDirectoryURL.appendingPathComponent("trash", isDirectory: true)
        try ensureDirectory(trash)
        var destination = trash.appendingPathComponent(source.lastPathComponent, isDirectory: true)
        if fileManager.fileExists(atPath: destination.storagePath) {
            destination = trash.appendingPathComponent(source.lastPathComponent + "-" + request.itemKey, isDirectory: true)
        }
        try fileManager.moveItem(at: source, to: destination)
        return ".quillore/trash/" + destination.lastPathComponent
    }

    private func reconcileCollectionSymlinks(
        _ store: LibraryStore,
        collectionsByKey: [String: StoredCollection]? = nil
    ) throws -> VaultLayout.SymlinkDiffResult {
        let desired = try desiredSymlinks(store, collectionsByKey: collectionsByKey)
        return try layout.reconcileCollectionSymlinks(desired: desired)
    }

    /// Vault-relative link path → relative symlink target.
    private func desiredSymlinks(
        _ store: LibraryStore,
        collectionsByKey: [String: StoredCollection]? = nil
    ) throws -> [String: String] {
        try store.database.read { db in
            try collectionLinks(db, collectionsByKey: collectionsByKey)
        }
    }

    func collectionLinks(
        _ db: Database,
        collectionsByKey: [String: StoredCollection]? = nil
    ) throws -> [String: String] {
            let byKey: [String: StoredCollection]
            if let collectionsByKey {
                byKey = collectionsByKey
            } else {
                byKey = try LibraryStore.collectionsByKey(db)
            }
            let itemColumns = Set(try db.columns(in: "items").map(\.name))
            let primaryAttSQL = itemColumns.contains("primary_attachment_key") ? "primary_attachment_key" : "NULL"
            let items = try Row.fetchAll(db, sql: "SELECT zotero_key, folder_rel_path, \(primaryAttSQL) AS primary_attachment_key FROM items WHERE trashed_at IS NULL ORDER BY zotero_key")
            let attachmentRows = try Row.fetchAll(
                db,
                sql: """
                SELECT parent_item_key, zotero_key, filename, rel_path, content_type
                FROM attachments
                WHERE rel_path != '' AND local_state IN ('present', 'dirty')
                ORDER BY parent_item_key, zotero_key
                """
            )
            var pdfsByItem: [String: [(key: String, filename: String, relPath: String)]] = [:]
            for row in attachmentRows {
                let filename: String = row["filename"]
                let contentType: String = row["content_type"]
                let relPath: String = row["rel_path"]
                guard LibraryStore.isPDF(contentType: contentType, filename: filename), !relPath.isEmpty else { continue }
                let parent: String = row["parent_item_key"]
                let key: String = row["zotero_key"]
                pdfsByItem[parent, default: []].append((key, filename, relPath))
            }
            let membershipRows = try Row.fetchAll(
                db,
                sql: "SELECT item_key, collection_key FROM collection_items ORDER BY item_key, collection_key"
            )
            var membershipsByItem: [String: [String]] = [:]
            for row in membershipRows {
                let itemKey: String = row["item_key"]
                let collectionKey: String = row["collection_key"]
                membershipsByItem[itemKey, default: []].append(collectionKey)
            }
            var planned: [String: String] = [:]
            var usedNames: [String: Set<String>] = [:]
            for item in items {
                let itemKey: String = item["zotero_key"]
                let folder: String = item["folder_rel_path"]
                let primaryKey: String? = item["primary_attachment_key"]
                let folderName = (folder as NSString).lastPathComponent
                var pdfs = pdfsByItem[itemKey] ?? []
                pdfs.sort { lhs, rhs in
                    let leftExplicit = primaryKey != nil && lhs.key == primaryKey
                    let rightExplicit = primaryKey != nil && rhs.key == primaryKey
                    if leftExplicit != rightExplicit { return leftExplicit }
                    let leftPrimary = lhs.filename == "paper.pdf"
                    let rightPrimary = rhs.filename == "paper.pdf"
                    if leftPrimary != rightPrimary { return leftPrimary }
                    return lhs.key < rhs.key
                }
                guard let pdf = pdfs.first else { continue }
                let memberships = membershipsByItem[itemKey] ?? []
                let collectionPaths: [[String]]
                if memberships.isEmpty {
                    collectionPaths = [[]]
                } else {
                    collectionPaths = memberships.map { LibraryStore.ancestorNames(of: $0, in: byKey) }
                }
                let linkName = VaultPath.collectionLinkFileName(
                    itemFolderName: folderName,
                    attachmentFileName: pdf.filename,
                    role: .primary
                )
                for names in collectionPaths {
                        let components = (names.isEmpty ? [VaultPath.unfiledCollectionName] : names).map(VaultPath.sanitizeCollectionName)
                        let directory = (["collections"] + components).joined(separator: "/")
                        var fileName = VaultPath.sanitizeFileName(linkName)
                        if fileName.isEmpty { continue }
                        var used = usedNames[directory] ?? []
                        if used.contains(fileName.lowercased()) {
                            fileName = disambiguated(fileName, used: used)
                        }
                        used.insert(fileName.lowercased())
                        usedNames[directory] = used
                        let linkPath = directory + "/" + fileName
                        let target = VaultPath.relativeSymlinkTarget(
                            fromDirectoryRelativeToVault: directory,
                            toEntityRelativePath: pdf.relPath
                        )
                    planned[linkPath] = target
                }
            }
        return planned
    }

    private func disambiguated(_ name: String, used: Set<String>) -> String {
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)"
            if !used.contains(candidate.lowercased()) {
                return candidate
            }
            n += 1
        }
    }

    private func ensureDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.storagePath, isDirectory: &isDirectory) {
            if isDirectory.boolValue { return }
            throw VaultLayoutError.pathEscapesVault(url.storagePath)
        }
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// Writes only when the bytes differ, so a second projection does not touch mtime.
    private func writeIfChanged(_ data: Data, to url: URL) throws -> Bool {
        if fileManager.fileExists(atPath: url.storagePath),
           let existing = try? Data(contentsOf: url),
           existing == data {
            return false
        }
        try ensureDirectory(url.deletingLastPathComponent())
        try data.write(to: url, options: .atomic)
        return true
    }
}
