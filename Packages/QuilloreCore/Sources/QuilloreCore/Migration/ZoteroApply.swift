import Foundation
import PDFKit

public struct ZoteroApplyAttachmentCounts: Codable, Equatable, Sendable {
    public var total: Int
    public var copied: Int
    public var missing: Int
    public var linkedURL: Int

    enum CodingKeys: String, CodingKey {
        case total
        case copied
        case missing
        case linkedURL = "linked_url"
    }
}

public struct ZoteroApplySkipped: Codable, Equatable, Sendable {
    public var standaloneNotes: Int
    public var standaloneAttachments: Int
    public var trashed: Int
    public var orphanPDFs: Int

    enum CodingKeys: String, CodingKey {
        case standaloneNotes = "standalone_notes"
        case standaloneAttachments = "standalone_attachments"
        case trashed
        case orphanPDFs = "orphan_pdfs"
    }
}

public struct ZoteroApplyReport: Codable, Equatable, Sendable {
    public var vault: String
    public var items: Int
    public var collections: Int
    public var multiCollectionItems: Int
    public var tags: Int
    public var notes: Int
    public var attachments: ZoteroApplyAttachmentCounts
    public var symlinks: Int
    public var duplicateSHA256Groups: [DuplicateGroup]
    public var skipped: ZoteroApplySkipped
    public var warnings: [String]

    enum CodingKeys: String, CodingKey {
        case vault
        case items
        case collections
        case multiCollectionItems = "multi_collection_items"
        case tags
        case notes
        case attachments
        case symlinks
        case duplicateSHA256Groups = "duplicate_sha256_groups"
        case skipped
        case warnings
    }

    public func jsonText() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        if data.last != 0x0A {
            data.append(0x0A)
        }
        return String(decoding: data, as: UTF8.self)
    }

    public func textSummary() -> String {
        var lines = [
            "vault: \(vault)",
            "items: \(items)",
            "collections: \(collections)",
            "multi_collection_items: \(multiCollectionItems)",
            "tags: \(tags)",
            "notes: \(notes)",
            "attachments: total=\(attachments.total) copied=\(attachments.copied) missing=\(attachments.missing) linked_url=\(attachments.linkedURL)",
            "symlinks: \(symlinks)",
            "duplicate_sha256_groups: \(duplicateSHA256Groups.count)",
            "skipped: standalone_notes=\(skipped.standaloneNotes) standalone_attachments=\(skipped.standaloneAttachments) trashed=\(skipped.trashed) orphan_pdfs=\(skipped.orphanPDFs)",
        ]
        if !warnings.isEmpty {
            lines.append("warnings:")
            lines.append(contentsOf: warnings.map { "  \($0)" })
        }
        return lines.joined(separator: "\n")
    }
}

extension ZoteroMigrator {
    /// Copies a Zotero library into a new vault. The source database and attachment directories are not modified.
    /// The vault is built in a sibling temporary directory and renamed into place only after success.
    public static func apply(
        zoteroDirectory: URL,
        extraPDFDirectory: URL?,
        vault: URL,
        progress: (@Sendable (ZoteroMigrationProgress) -> Void)? = nil
    ) throws -> ZoteroApplyReport {
        try apply(
            zoteroDirectory: zoteroDirectory,
            extraPDFDirectory: extraPDFDirectory,
            vault: vault,
            progress: progress,
            beforePublish: nil
        )
    }

    static func apply(
        zoteroDirectory: URL,
        extraPDFDirectory: URL?,
        vault: URL,
        progress: (@Sendable (ZoteroMigrationProgress) -> Void)? = nil,
        beforePublish: (() throws -> Void)?
    ) throws -> ZoteroApplyReport {
        let zoteroPath = try directoryPath(zoteroDirectory, missing: ZoteroMigrationError.zoteroDirectoryMissing)
        let databasePath = joining(zoteroPath, "zotero.sqlite")
        guard isRegularFile(databasePath) else {
            throw ZoteroMigrationError.databaseNotFound(databasePath)
        }
        let extraPath: String?
        if let extraPDFDirectory {
            extraPath = try directoryPath(extraPDFDirectory, missing: ZoteroMigrationError.extraPDFDirectoryMissing)
        } else {
            extraPath = nil
        }
        try validateApplyTarget(vault)

        progress?(ZoteroMigrationProgress(phase: .reading))
        let source = try ZoteroLibraryReader.read(databasePath: databasePath)
        let staging = vault.deletingLastPathComponent().appendingPathComponent(
            ".\(vault.lastPathComponent).migrate-\(UUID().uuidString)",
            isDirectory: true
        )
        var published = false
        defer {
            if !published {
                try? FileManager.default.removeItem(at: staging)
            }
        }

        do {
            let layout = VaultLayout(root: staging)
            try layout.prepare()
            let planned = try planVault(
                source: source,
                layout: layout,
                zoteroPath: zoteroPath,
                extraPath: extraPath,
                progress: progress
            )
            progress?(ZoteroMigrationProgress(phase: .catalog))
            let store = try LibraryStore(vaultRoot: staging)
            try store.importLibrary(planned.batch)
            try store.writeMigrationSidecars()
            try store.reproject()
            let symlinks = countSymlinks(in: layout.collectionsDirectoryURL)
            try beforePublish?()
            try publish(staging: staging, vault: vault)
            published = true
            progress?(ZoteroMigrationProgress(phase: .done))

            let report = ZoteroApplyReport(
                vault: vault.standardizedFileURL.path,
                items: planned.itemCount,
                collections: planned.collectionCount,
                multiCollectionItems: planned.multiCollectionItems,
                tags: planned.tagCount,
                notes: planned.noteCount,
                attachments: planned.attachmentCounts,
                symlinks: symlinks,
                duplicateSHA256Groups: planned.duplicateGroups,
                skipped: planned.skipped,
                warnings: planned.warnings
            )
            return report
        } catch let error as ZoteroMigrationError {
            throw error
        } catch {
            throw ZoteroMigrationError.applyFailed(String(describing: error))
        }
    }
}

private struct ApplyPlan {
    var batch: LibraryImport
    var itemCount: Int
    var collectionCount: Int
    var multiCollectionItems: Int
    var tagCount: Int
    var noteCount: Int
    var attachmentCounts: ZoteroApplyAttachmentCounts
    var duplicateGroups: [DuplicateGroup]
    var skipped: ZoteroApplySkipped
    var warnings: [String]
}

private struct PlannedAttachment {
    var key: String
    var parentKey: String
    var filename: String
    var relPath: String
    var contentType: String
    var linkMode: String
    var sourcePath: String?
    var version: Int
    var updatedAt: Int64
    var title: String?
    var url: String?
}

private func planVault(
    source: ZoteroSourceLibrary,
    layout: VaultLayout,
    zoteroPath: String,
    extraPath: String?,
    progress: (@Sendable (ZoteroMigrationProgress) -> Void)? = nil
) throws -> ApplyPlan {
    let liveCollectionKeys = Set(source.collections.map(\.key))
    let citeKeys = CiteKey.assign(source.items.map { item in
        (
            zoteroKey: item.key,
            preferred: CiteKey.preferred(
                extra: item.fields["extra"],
                citationKeyField: item.fields["citationKey"],
                authorLastName: familyName(of: item),
                year: PublicationYear.parse(item.fields["date"]),
                title: item.fields["title"] ?? "Untitled"
            )
        )
    })

    let importedKeys = Set(source.items.map(\.key))
    var warnings: [String] = []
    var referenced = Set<String>()
    var pdfsToHash = Set<String>()
    let attachmentsToCopy = copyableAttachmentCount(source: source, zoteroPath: zoteroPath, extraPath: extraPath)
    var copiedSoFar = 0
    progress?(ZoteroMigrationProgress(phase: .copying, completed: 0, total: attachmentsToCopy))
    var copied = 0
    var missing = 0
    var linkedURL = 0
    var attachmentTotal = 0
    var importedAttachments: [ImportedAttachment] = []
    var importedItems: [ImportedItem] = []
    var memberships: [(collectionKey: String, itemKey: String)] = []

    for item in source.items {
        let year = PublicationYear.parse(item.fields["date"])
        let title = item.fields["title"] ?? "Untitled"
        let folder = try layout.createItemFolder(
            year: year,
            firstAuthorLastName: familyName(of: item),
            title: title,
            zoteroKey: item.key
        )
        let children = source.attachments.filter { attachment in
            !attachment.deleted && attachment.parentKey == item.key
        }
        let plannedFiles = try planAttachments(
            children,
            folder: folder,
            zoteroPath: zoteroPath,
            extraPath: extraPath
        )
        for file in plannedFiles {
            attachmentTotal += 1
            if file.linkMode == "linked_url" {
                linkedURL += 1
                warnings.append("linked url attachment \(file.key)")
                importedAttachments.append(ImportedAttachment(
                    key: file.key,
                    parentItemKey: file.parentKey,
                    filename: file.filename,
                    contentType: file.contentType,
                    relPath: "",
                    sha256: nil,
                    sizeBytes: nil,
                    pageCount: nil,
                    localState: "missing",
                    linkMode: file.linkMode,
                    version: file.version,
                    updatedAt: file.updatedAt,
                    title: file.title,
                    url: file.url
                ))
            } else if let sourcePath = file.sourcePath {
                let destination = try layout.url(relativePath: file.relPath)
                try FileManager.default.copyItem(at: URL(fileURLWithPath: sourcePath), to: destination)
                let digest = try ZoteroMigrator.sha256Hex(ofFileAtPath: sourcePath)
                let size = (try FileManager.default.attributesOfItem(atPath: destination.storagePath)[.size] as? NSNumber)?.int64Value
                let pages = file.contentType.lowercased().hasPrefix("application/pdf") || file.filename.lowercased().hasSuffix(".pdf")
                    ? pdfPageCount(at: destination.storagePath)
                    : nil
                importedAttachments.append(ImportedAttachment(
                    key: file.key,
                    parentItemKey: file.parentKey,
                    filename: file.filename,
                    contentType: file.contentType,
                    relPath: file.relPath,
                    sha256: digest,
                    sizeBytes: size,
                    pageCount: pages,
                    localState: "present",
                    linkMode: file.linkMode,
                    version: file.version,
                    updatedAt: file.updatedAt,
                    title: file.title,
                    url: file.url
                ))
                copied += 1
                copiedSoFar += 1
                progress?(ZoteroMigrationProgress(phase: .copying, completed: copiedSoFar, total: attachmentsToCopy))
                let canonicalPath = ZoteroMigrator.canonical(sourcePath)
                referenced.insert(canonicalPath)
                if ZoteroMigrator.isPDFAttachment(contentType: file.contentType, path: sourcePath) {
                    pdfsToHash.insert(canonicalPath)
                }
            } else {
                importedAttachments.append(ImportedAttachment(
                    key: file.key,
                    parentItemKey: file.parentKey,
                    filename: file.filename,
                    contentType: file.contentType,
                    relPath: file.relPath,
                    sha256: nil,
                    sizeBytes: nil,
                    pageCount: nil,
                    localState: "missing",
                    linkMode: file.linkMode,
                    version: file.version,
                    updatedAt: file.updatedAt,
                    title: file.title,
                    url: file.url
                ))
                missing += 1
                warnings.append("missing attachment \(file.key) parent \(file.parentKey)")
            }
        }

        let collectionKeys = item.collectionKeys.filter { liveCollectionKeys.contains($0) }.sorted()
        for key in collectionKeys {
            memberships.append((collectionKey: key, itemKey: item.key))
        }
        let creators = libraryCreators(item.creators)
        let raw = try itemJSON(item, collectionKeys: collectionKeys)
        importedItems.append(ImportedItem(
            key: item.key,
            itemType: item.itemType,
            title: title,
            creators: creators,
            year: year,
            dateRaw: item.fields["date"],
            venue: venue(item.fields),
            doi: nonEmpty(item.fields["DOI"]),
            arxivID: ArxivIdentifier.parse(
                url: item.fields["url"],
                doi: item.fields["DOI"],
                extra: item.fields["extra"],
                archiveID: item.fields["archiveID"]
            ),
            url: nonEmpty(item.fields["url"]),
            abstract: nonEmpty(item.fields["abstractNote"]),
            citeKey: citeKeys[item.key],
            folderRelPath: folder,
            extra: item.fields["extra"],
            rawZoteroJSON: raw,
            version: item.version,
            createdAt: ZoteroTime.unixSeconds(item.dateAdded),
            updatedAt: ZoteroTime.unixSeconds(item.dateModified)
        ))
    }

    var standaloneNotes: [String] = []
    var importedNotes: [ImportedNote] = []
    for note in source.notes where !note.deleted {
        guard let parent = note.parentKey, importedKeys.contains(parent) else {
            if let parent = note.parentKey, source.trashedKeys.contains(parent) {
                continue
            }
            standaloneNotes.append(note.key)
            continue
        }
        let markdown = NoteText.markdown(from: note.html)
        let payload = try noteJSON(note, parent: parent)
        importedNotes.append(ImportedNote(
            key: note.key,
            parentItemKey: parent,
            title: NoteText.title(from: markdown),
            markdown: markdown,
            htmlRaw: note.html,
            version: note.version,
            lastSyncedJSON: payload,
            updatedAt: ZoteroTime.unixSeconds(note.dateModified)
        ))
    }

    var standaloneAttachments: [String] = []
    for attachment in source.attachments where !attachment.deleted {
        if let parent = attachment.parentKey, importedKeys.contains(parent) { continue }
        if let parent = attachment.parentKey, source.trashedKeys.contains(parent) { continue }
        standaloneAttachments.append(attachment.key)
    }

    var orphanPaths: [String] = []
    if let extraPath {
        for pdf in try ZoteroMigrator.collectPDFs(in: extraPath) {
            let canonicalPath = ZoteroMigrator.canonical(pdf)
            pdfsToHash.insert(canonicalPath)
            if !referenced.contains(canonicalPath) {
                orphanPaths.append(canonicalPath)
            }
        }
    }
    let duplicateGroups = try ZoteroMigrator.duplicateGroups(of: pdfsToHash)
    for group in duplicateGroups {
        warnings.append("duplicate sha256 \(group.sha256) (\(group.paths.count) files)")
    }
    for path in orphanPaths.sorted() {
        warnings.append("orphan pdf: \(path)")
    }
    for key in standaloneNotes.sorted() {
        warnings.append("skipped standalone note \(key)")
    }
    for key in standaloneAttachments.sorted() {
        warnings.append("skipped standalone attachment \(key)")
    }
    if source.trashedCount > 0 {
        warnings.append("skipped trashed items: \(source.trashedCount)")
    }

    let now = Int64(Date().timeIntervalSince1970)
    var syncState: [(key: String, value: String, updatedAt: Int64)] = [
        ("schema_version", "1", now),
        ("migrated_from", zoteroPath, now),
        ("migrated_at", String(now), now),
    ]
    if let version = source.libraryVersion {
        syncState.append(("zotero_library_version", version, now))
    }
    if let userID = source.userID {
        syncState.append(("zotero_user_id", userID, now))
    }

    let collections = source.collections.map { collection in
        ImportedCollection(
            key: collection.key,
            parentKey: collection.parentKey.flatMap { liveCollectionKeys.contains($0) ? $0 : nil },
            name: collection.name,
            version: collection.version,
            lastSyncedJSON: collectionJSON(collection, liveParents: liveCollectionKeys),
            updatedAt: now
        )
    }
    let tags = source.items.flatMap { item in
        item.tags.map { ImportedTag(itemKey: item.key, name: $0.name, type: $0.type) }
    }
    let tagCount = Set(tags.map(\.name)).count
    let multi = Dictionary(grouping: memberships, by: \.itemKey).values.filter { $0.count >= 2 }.count

    return ApplyPlan(
        batch: LibraryImport(
            syncState: syncState,
            collections: collections,
            items: importedItems,
            memberships: memberships,
            tags: tags,
            attachments: importedAttachments,
            notes: importedNotes
        ),
        itemCount: importedItems.count,
        collectionCount: collections.count,
        multiCollectionItems: multi,
        tagCount: tagCount,
        noteCount: importedNotes.count,
        attachmentCounts: ZoteroApplyAttachmentCounts(
            total: attachmentTotal,
            copied: copied,
            missing: missing,
            linkedURL: linkedURL
        ),
        duplicateGroups: duplicateGroups,
        skipped: ZoteroApplySkipped(
            standaloneNotes: standaloneNotes.count,
            standaloneAttachments: standaloneAttachments.count,
            trashed: source.trashedCount,
            orphanPDFs: orphanPaths.count
        ),
        warnings: warnings.sorted()
    )
}

private func planAttachments(
    _ attachments: [ZoteroSourceLibrary.Attachment],
    folder: String,
    zoteroPath: String,
    extraPath: String?
) throws -> [PlannedAttachment] {
    let pdfs = attachments.filter { attachment in
        attachment.linkMode != 3 && ZoteroMigrator.isPDFAttachment(contentType: attachment.contentType, path: attachment.path)
    }.sorted { lhs, rhs in
        let left = lhs.dateAdded ?? ""
        let right = rhs.dateAdded ?? ""
        if left != right { return left < right }
        return lhs.itemID < rhs.itemID
    }
    let primaryKey = pdfs.first?.key
    var requests: [VaultPath.AttachmentFileRequest] = []
    if primaryKey != nil {
        requests.append(VaultPath.AttachmentFileRequest(key: "", filename: "paper.pdf"))
    }
    for attachment in attachments where attachment.key != primaryKey {
        requests.append(VaultPath.AttachmentFileRequest(key: attachment.key, filename: originalFilename(attachment)))
    }
    let located = VaultPath.attachmentLocations(itemFolderRelativePath: folder, attachments: requests)
    var nameByKey: [String: VaultPath.AttachmentLocation] = [:]
    for location in located where !location.key.isEmpty {
        nameByKey[location.key] = location
    }

    return attachments.map { attachment in
        let linkMode = linkModeName(attachment.linkMode)
        let filename: String
        let relPath: String
        if attachment.key == primaryKey {
            filename = "paper.pdf"
            relPath = folder + "/paper.pdf"
        } else if linkMode == "linked_url" {
            filename = nameByKey[attachment.key]?.fileName ?? originalFilename(attachment)
            relPath = ""
        } else if let location = nameByKey[attachment.key] {
            filename = location.fileName
            relPath = location.relativePath
        } else {
            filename = originalFilename(attachment)
            relPath = folder + "/" + filename
        }
        let source = linkMode == "linked_url" ? nil : resolveSource(attachment, zoteroPath: zoteroPath, extraPath: extraPath)
        return PlannedAttachment(
            key: attachment.key,
            parentKey: attachment.parentKey ?? "",
            filename: filename,
            relPath: linkMode == "linked_url" ? "" : relPath,
            contentType: contentType(attachment, filename: filename),
            linkMode: linkMode,
            sourcePath: source,
            version: attachment.version,
            updatedAt: ZoteroTime.unixSeconds(attachment.dateModified),
            title: nonEmpty(attachment.title),
            url: storedAttachmentURL(linkMode: linkMode, fieldURL: attachment.url)
        )
    }
}

private func resolveSource(
    _ attachment: ZoteroSourceLibrary.Attachment,
    zoteroPath: String,
    extraPath: String?
) -> String? {
    switch attachment.linkMode {
    case 0, 1:
        guard let relative = ZoteroMigrator.importedRelativePath(storedPath: attachment.path) else { return nil }
        let candidate = ZoteroMigrator.joining(
            ZoteroMigrator.joining(ZoteroMigrator.joining(zoteroPath, "storage"), attachment.key),
            relative
        )
        let located = ZoteroMigrator.locate(candidate)
        return located.exists ? located.path : nil
    case 2:
        if let extraPath, let stored = attachment.path,
           let relative = ZoteroMigrator.oneDriveRelativeName(storedPath: stored) {
            let candidate = ZoteroMigrator.joining(extraPath, relative)
            let located = ZoteroMigrator.locate(candidate)
            if located.exists { return located.path }
        }
        if let stored = attachment.path {
            let located = ZoteroMigrator.locate(stored)
            if located.exists { return located.path }
        }
        return nil
    default:
        return nil
    }
}

private func originalFilename(_ attachment: ZoteroSourceLibrary.Attachment) -> String {
    guard let path = attachment.path, !path.isEmpty else { return attachment.key + ".bin" }
    let raw: String
    if path.hasPrefix("storage:") {
        raw = String(path.dropFirst("storage:".count))
    } else {
        raw = path
    }
    let name = (raw as NSString).lastPathComponent
    return name.isEmpty ? attachment.key + ".bin" : name
}

/// `url` is stored only for Zotero link modes that point at a web address.
private func storedAttachmentURL(linkMode: String, fieldURL: String?) -> String? {
    guard linkMode == "imported_url" || linkMode == "linked_url" else { return nil }
    return nonEmpty(fieldURL)
}

private func linkModeName(_ mode: Int) -> String {
    switch mode {
    case 0: return "imported_file"
    case 1: return "imported_url"
    case 2: return "linked_file"
    default: return "linked_url"
    }
}

private func contentType(_ attachment: ZoteroSourceLibrary.Attachment, filename: String) -> String {
    if let type = attachment.contentType, !type.isEmpty { return type }
    if filename.lowercased().hasSuffix(".pdf") { return "application/pdf" }
    return "application/octet-stream"
}

private func familyName(of item: ZoteroSourceLibrary.Item) -> String? {
    let creator = item.creators.first { $0.creatorType == "author" } ?? item.creators.first
    guard let creator else { return nil }
    if !creator.lastName.isEmpty { return creator.lastName }
    return creator.firstName.isEmpty ? nil : creator.firstName
}

private func libraryCreators(_ creators: [ZoteroSourceLibrary.Creator]) -> [LibraryCreator] {
    creators.map { creator in
        if creator.fieldMode == 1 {
            return LibraryCreator(firstName: "", lastName: "", name: creator.lastName, creatorType: creator.creatorType)
        }
        return LibraryCreator(
            firstName: creator.firstName,
            lastName: creator.lastName,
            name: "",
            creatorType: creator.creatorType
        )
    }
}

private func venue(_ fields: [String: String]) -> String? {
    for key in ["publicationTitle", "proceedingsTitle", "conferenceName", "repository"] {
        if let value = nonEmpty(fields[key]) { return value }
    }
    return nil
}

private func nonEmpty(_ value: String?) -> String? {
    guard let value else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

private func itemJSON(_ item: ZoteroSourceLibrary.Item, collectionKeys: [String]) throws -> String {
    var object: [String: Any] = [:]
    for (name, value) in item.fields {
        object[name] = value
    }
    object["key"] = item.key
    object["version"] = item.version
    object["itemType"] = item.itemType
    object["creators"] = libraryCreators(item.creators).map { creator -> [String: Any] in
        if !creator.name.isEmpty && creator.firstName.isEmpty && creator.lastName.isEmpty {
            return ["creatorType": creator.creatorType, "name": creator.name]
        }
        return [
            "creatorType": creator.creatorType,
            "firstName": creator.firstName,
            "lastName": creator.lastName,
        ]
    }
    object["tags"] = item.tags.map { ["tag": $0.name, "type": $0.type] }
    object["collections"] = collectionKeys
    object["relations"] = relationsObject(item.relations)
    if let dateAdded = item.dateAdded { object["dateAdded"] = dateAdded }
    if let dateModified = item.dateModified { object["dateModified"] = dateModified }
    return try StableJSON.string(from: object, pretty: false)
}

private func collectionJSON(_ collection: ZoteroSourceLibrary.Collection, liveParents: Set<String>) -> String {
    let parent: Any = collection.parentKey.flatMap { liveParents.contains($0) ? $0 : nil } ?? false
    let object: [String: Any] = [
        "key": collection.key,
        "name": collection.name,
        "parentCollection": parent,
        "relations": relationsObject(collection.relations),
        "version": collection.version,
    ]
    return (try? StableJSON.string(from: object, pretty: false)) ?? "{}"
}

private func noteJSON(_ note: ZoteroSourceLibrary.Note, parent: String) throws -> String {
    var object: [String: Any] = [
        "collections": [String](),
        "itemType": "note",
        "key": note.key,
        "note": note.html,
        "parentItem": parent,
        "relations": [String: String](),
        "tags": [[String: Any]](),
        "version": note.version,
    ]
    if let dateAdded = note.dateAdded { object["dateAdded"] = dateAdded }
    if let dateModified = note.dateModified { object["dateModified"] = dateModified }
    return try StableJSON.string(from: object, pretty: false)
}

private func relationsObject(_ relations: [String: [String]]) -> [String: Any] {
    var object: [String: Any] = [:]
    for (predicate, values) in relations {
        if values.count == 1 {
            object[predicate] = values[0]
        } else {
            object[predicate] = values
        }
    }
    return object
}

private func pdfPageCount(at path: String) -> Int? {
    guard let document = PDFDocument(url: URL(fileURLWithPath: path)) else { return nil }
    return document.pageCount > 0 ? document.pageCount : nil
}

private func validateApplyTarget(_ vault: URL) throws {
    try EmptyLibrary.requireAbsentOrEmpty(vault)
}

private func copyableAttachmentCount(source: ZoteroSourceLibrary, zoteroPath: String, extraPath: String?) -> Int {
    var total = 0
    for item in source.items {
        let children = source.attachments.filter { attachment in
            !attachment.deleted && attachment.parentKey == item.key
        }
        for attachment in children {
            if linkModeName(attachment.linkMode) == "linked_url" { continue }
            if resolveSource(attachment, zoteroPath: zoteroPath, extraPath: extraPath) != nil {
                total += 1
            }
        }
    }
    return total
}

private func publish(staging: URL, vault: URL) throws {
    let fileManager = FileManager.default
    let parent = vault.deletingLastPathComponent()
    try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
    if fileManager.fileExists(atPath: vault.storagePath) {
        _ = try fileManager.replaceItemAt(vault, withItemAt: staging)
    } else {
        try fileManager.moveItem(at: staging, to: vault)
    }
}

private func countSymlinks(in directory: URL) -> Int {
    guard let enumerator = FileManager.default.enumerator(
        at: directory,
        includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey],
        options: []
    ) else {
        return 0
    }
    var count = 0
    for case let url as URL in enumerator {
        let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        if values?.isSymbolicLink == true {
            count += 1
            // skipDescendants on a file also drops the rest of its parent directory.
            if values?.isDirectory == true {
                enumerator.skipDescendants()
            }
        }
    }
    return count
}
