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
        noteConflicts: [VaultNoteConflictFile] = []
    ) throws -> VaultProjectionReport {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        var report = VaultProjectionReport()
        try ensureDirectory(layout.libraryDirectoryURL)
        try ensureDirectory(layout.collectionsDirectoryURL)
        for request in trash {
            if let moved = try moveToTrash(request) {
                report.trashed.append(moved)
            }
        }
        let keys = try itemKeys ?? allItemKeys(store)
        var itemDirectories = keys.isEmpty ? [:] : try indexItemDirectories()
        for key in keys.sorted() {
            try projectItem(
                key,
                store: store,
                itemDirectories: &itemDirectories,
                noteConflicts: noteConflicts.filter { $0.itemKey == key },
                report: &report
            )
        }
        let links = try reconcileSymlinks(store)
        report.symlinksAdded = links.added
        report.symlinksRemoved = links.removed
        return report
    }

    private var layout: VaultLayout { VaultLayout(root: vaultRoot) }

    private func allItemKeys(_ store: LibraryStore) throws -> Set<String> {
        try store.database.read { db in
            Set(try String.fetchAll(db, sql: "SELECT zotero_key FROM items"))
        }
    }

    private func projectItem(
        _ key: String,
        store: LibraryStore,
        itemDirectories: inout [String: URL],
        noteConflicts: [VaultNoteConflictFile],
        report: inout VaultProjectionReport
    ) throws {
        guard let item = try loadItem(key, store: store) else { return }
        let desiredRelative = VaultPath.libraryFolderRelativePath(
            year: item.year,
            firstAuthorLastName: item.author,
            title: item.title,
            zoteroKey: key
        )
        let desiredName = (desiredRelative as NSString).lastPathComponent
        let disk = itemDirectories[key]
        let desiredURL = try layout.url(relativePath: desiredRelative)
        if let disk, disk.standardizedFileURL.storagePath != desiredURL.standardizedFileURL.storagePath {
            try ensureDirectory(desiredURL.deletingLastPathComponent())
            if !fileManager.fileExists(atPath: desiredURL.storagePath) {
                try fileManager.moveItem(at: disk, to: desiredURL)
                itemDirectories[key] = desiredURL
                let from = "library/" + disk.lastPathComponent
                try updateFolderPaths(store: store, itemKey: key, from: from, to: desiredRelative)
                report.renamed.append("\(from) -> \(desiredRelative)")
            }
        } else if disk == nil {
            try ensureDirectory(desiredURL)
            itemDirectories[key] = desiredURL
        }
        if item.folderRelativePath != desiredRelative {
            try updateFolderPaths(store: store, itemKey: key, from: item.folderRelativePath, to: desiredRelative)
        }

        let meta = try store.database.read { db in
            try StableJSON.data(from: LibraryStore.metaObject(db, itemKey: key), pretty: true)
        }
        if try writeIfChanged(meta, to: desiredURL.appendingPathComponent("meta.json")) {
            report.filesWritten.append(desiredRelative + "/meta.json")
        }
        let notes = try store.database.read { db -> Data in
            let stored = try LibraryStore.storedNotes(db, itemKey: key)
            let text = NoteText.notesFile(notes: stored.map { ($0.key, $0.markdown) })
            return Data(text.utf8)
        }
        if try writeIfChanged(notes, to: desiredURL.appendingPathComponent("notes.md")) {
            report.filesWritten.append(desiredRelative + "/notes.md")
        }
        let annotations = try annotationData(store: store, itemKey: key)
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

    private struct ItemHead {
        var title: String
        var year: Int?
        var author: String?
        var folderRelativePath: String
    }

    private func loadItem(_ key: String, store: LibraryStore) throws -> ItemHead? {
        try store.database.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT title, year, creators_json, folder_rel_path FROM items WHERE zotero_key = ?",
                arguments: [key]
            ) else {
                return nil
            }
            let creators = LibraryCreator.parse(row["creators_json"])
            let author = (creators.first { $0.creatorType == "author" } ?? creators.first)?.familyName
            let year: Int? = row["year"]
            return ItemHead(
                title: row["title"],
                year: year,
                author: author,
                folderRelativePath: row["folder_rel_path"]
            )
        }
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

    private func updateFolderPaths(store: LibraryStore, itemKey: String, from oldPath: String, to newPath: String) throws {
        guard oldPath != newPath else { return }
        try store.database.write { db in
            try db.execute(
                sql: "UPDATE items SET folder_rel_path = ? WHERE zotero_key = ?",
                arguments: [newPath, itemKey]
            )
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT zotero_key, rel_path FROM attachments WHERE parent_item_key = ?",
                arguments: [itemKey]
            )
            for row in rows {
                let key: String = row["zotero_key"]
                let rel: String = row["rel_path"]
                guard rel.hasPrefix(oldPath + "/") else { continue }
                let updated = newPath + rel.dropFirst(oldPath.count)
                try db.execute(
                    sql: "UPDATE attachments SET rel_path = ? WHERE zotero_key = ?",
                    arguments: [String(updated), key]
                )
            }
        }
    }

    private func annotationData(store: LibraryStore, itemKey: String) throws -> Data {
        let objects: [[String: Any]] = try store.database.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT zotero_key, annotation_type, color, page_index, text, comment, position_json, sort_index
                FROM annotations WHERE parent_item_key = ? ORDER BY zotero_key
                """,
                arguments: [itemKey]
            )
            return rows.map { row in
                let positionText: String = row["position_json"]
                var position: Any = (try? StableJSON.object(from: positionText)) ?? positionText
                var pageLabel: String?
                if var object = position as? [String: Any], let label = object.removeValue(forKey: "pageLabel") as? String {
                    pageLabel = label
                    position = object
                }
                let text: String? = row["text"]
                let comment: String? = row["comment"]
                let sort: String? = row["sort_index"]
                let page: Int = row["page_index"]
                var record: [String: Any] = [
                    "color": row["color"] as String,
                    "comment": StableJSON.value(comment),
                    "key": row["zotero_key"] as String,
                    "pageIndex": page,
                    "position": position,
                    "sortIndex": StableJSON.value(sort),
                    "text": StableJSON.value(text),
                    "type": row["annotation_type"] as String,
                ]
                if let pageLabel, !pageLabel.isEmpty {
                    record["pageLabel"] = pageLabel
                }
                return record
            }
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

    private struct LinkDelta {
        var added: Int
        var removed: Int
    }

    private func reconcileSymlinks(_ store: LibraryStore) throws -> LinkDelta {
        let desired = try desiredSymlinks(store)
        var existing: [String: String] = [:]
        try collectSymlinks(at: layout.collectionsDirectoryURL, relative: "collections", into: &existing)
        var added = 0
        var removed = 0
        for (path, target) in existing where desired[path] != target {
            let url = try layout.url(relativePath: path)
            try fileManager.removeItem(at: url)
            removed += 1
        }
        for (path, target) in desired where existing[path] != target {
            let url = try layout.url(relativePath: path)
            try ensureDirectory(url.deletingLastPathComponent())
            if (try? fileManager.destinationOfSymbolicLink(atPath: url.storagePath)) != nil {
                try fileManager.removeItem(at: url)
            }
            try fileManager.createSymbolicLink(atPath: url.storagePath, withDestinationPath: target)
            added += 1
        }
        try removeEmptyCollectionDirectories()
        return LinkDelta(added: added, removed: removed)
    }

    /// Vault-relative link path → relative symlink target.
    private func desiredSymlinks(_ store: LibraryStore) throws -> [String: String] {
        try store.database.read { db in
            try collectionLinks(db)
        }
    }

    func collectionLinks(_ db: Database) throws -> [String: String] {
            let collections = try LibraryStore.fetchCollections(db)
            let byKey = Dictionary(uniqueKeysWithValues: collections.map { ($0.key, $0) })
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

    private func collectSymlinks(at url: URL, relative: String, into result: inout [String: String]) throws {
        guard fileManager.fileExists(atPath: url.storagePath) else { return }
        let children = try fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        for child in children {
            let rel = relative.isEmpty ? child.lastPathComponent : relative + "/" + child.lastPathComponent
            if let target = try? fileManager.destinationOfSymbolicLink(atPath: child.storagePath) {
                result[rel] = target
                continue
            }
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: child.storagePath, isDirectory: &isDirectory), isDirectory.boolValue {
                try collectSymlinks(at: child, relative: rel, into: &result)
            }
        }
    }

    private func removeEmptyCollectionDirectories() throws {
        let root = layout.collectionsDirectoryURL
        guard fileManager.fileExists(atPath: root.storagePath) else { return }
        try removeEmpty(root, preserving: root)
    }

    private func removeEmpty(_ url: URL, preserving root: URL) throws {
        let children = try fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        for child in children {
            if (try? fileManager.destinationOfSymbolicLink(atPath: child.storagePath)) != nil {
                continue
            }
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: child.storagePath, isDirectory: &isDirectory), isDirectory.boolValue {
                try removeEmpty(child, preserving: root)
            }
        }
        if url.standardizedFileURL.storagePath == root.standardizedFileURL.storagePath {
            return
        }
        let remaining = try fileManager.contentsOfDirectory(atPath: url.storagePath)
        if remaining.isEmpty {
            try fileManager.removeItem(at: url)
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
