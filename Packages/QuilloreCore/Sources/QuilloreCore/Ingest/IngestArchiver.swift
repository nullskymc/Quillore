import Foundation
import GRDB
import PDFKit

public struct IngestArchiveOptions: Equatable, Sendable {
    public var dryRun: Bool

    public init(dryRun: Bool = false) {
        self.dryRun = dryRun
    }
}

public struct IngestArchivedPDF: Equatable, Sendable {
    public var sha256: String
    public var sizeBytes: Int64
    public var pageCount: Int?

    public init(sha256: String, sizeBytes: Int64, pageCount: Int?) {
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.pageCount = pageCount
    }
}

public struct IngestArchiveResult: Equatable, Sendable {
    public var key: String
    public var citeKey: String
    public var folderPath: String
    public var title: String
    public var duplicate: Bool
    public var attachedToExisting: Bool
    public var attachmentKey: String?
    public var pdf: IngestArchivedPDF?
    public var needsReview: Bool
    public var warnings: [String]

    public init(
        key: String,
        citeKey: String,
        folderPath: String,
        title: String,
        duplicate: Bool,
        attachedToExisting: Bool,
        attachmentKey: String?,
        pdf: IngestArchivedPDF?,
        needsReview: Bool,
        warnings: [String]
    ) {
        self.key = key
        self.citeKey = citeKey
        self.folderPath = folderPath
        self.title = title
        self.duplicate = duplicate
        self.attachedToExisting = attachedToExisting
        self.attachmentKey = attachmentKey
        self.pdf = pdf
        self.needsReview = needsReview
        self.warnings = warnings
    }
}

/// Copies a PDF into `library/<folder>/paper.pdf`, writes the item, and enqueues Zotero creates.
public struct IngestArchiver: Sendable {
    public var vaultRoot: URL
    /// Throws inside the write transaction after rows are inserted. The database rolls back and any new PDF is removed.
    var beforeCommit: (@Sendable () throws -> Void)?
    private let keys: any IngestKeyGenerator
    private let clock: any SyncClock

    public init(
        vaultRoot: URL,
        keys: any IngestKeyGenerator = ZoteroKeyGenerator(),
        clock: any SyncClock = SystemSyncClock()
    ) {
        self.vaultRoot = vaultRoot
        self.keys = keys
        self.clock = clock
        self.beforeCommit = nil
    }

    public func archive(
        _ candidate: IngestCandidate,
        localPDF: URL?,
        collections: [String],
        tags: [String],
        options: IngestArchiveOptions
    ) throws -> IngestArchiveResult {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        try VaultWriteGuard.refuse(vaultRoot)
        let store = try LibraryStore(vaultRoot: vaultRoot)
        let collectionKeys = try resolveCollections(collections, store: store)
        let mergedTags = mergedTags(candidate: candidate, extras: tags)
        if options.dryRun {
            return try dryRun(candidate, store: store, collectionKeys: collectionKeys, tags: mergedTags)
        }

        let identity = IngestIdentity.of(candidate)
        let preview = try store.database.read { db in
            try lookup(identity, db: db)
        }
        let freshItemKey = try store.database.read { db -> String? in
            guard preview == nil else { return nil }
            return try preferredItemKey(candidate.zoteroKey, db: db)
        }
        let folderForFile = try folderForPlacement(candidate: candidate, preview: preview, freshItemKey: freshItemKey, store: store)
        let shouldPlace = localPDF != nil && folderForFile != nil && (preview?.hasPDF != true)
        let placed: PlacedPDF?
        if shouldPlace, let localPDF, let folderForFile {
            placed = try placePDF(from: localPDF, folderRelativePath: folderForFile)
        } else {
            placed = nil
        }

        do {
            let outcome = try store.database.write { db -> WriteOutcome in
                try commit(
                    candidate,
                    db: db,
                    collectionKeys: collectionKeys,
                    tags: mergedTags,
                    placed: placed,
                    remotePDF: remotePDF(candidate, localPDF: localPDF),
                    freshItemKey: freshItemKey
                )
            }
            if let placed {
                if outcome.keepFile {
                    try placed.finish()
                } else {
                    try placed.rollback()
                }
            }
            if outcome.wrote {
                _ = try VaultProjector(vaultRoot: vaultRoot).project(store: store, itemKeys: [outcome.result.key])
            }
            return outcome.result
        } catch {
            if let placed {
                try? placed.rollback()
            }
            throw error
        }
    }

    private struct WriteOutcome {
        var result: IngestArchiveResult
        var wrote: Bool
        var keepFile: Bool
    }

    private struct RemotePDF {
        var title: String
        var url: String?
    }

    private func remotePDF(_ candidate: IngestCandidate, localPDF: URL?) -> RemotePDF {
        switch candidate.pdf {
        case .remote(let url):
            return RemotePDF(title: "Full Text PDF", url: url.absoluteString)
        case .local(let url):
            return RemotePDF(title: url.lastPathComponent, url: nil)
        case nil:
            let name = localPDF?.lastPathComponent ?? "paper.pdf"
            return RemotePDF(title: name, url: nil)
        }
    }

    private func resolveCollections(_ specs: [String], store: LibraryStore) throws -> [String] {
        var keys: [String] = []
        for spec in specs {
            let key = try store.resolveCollectionKey(spec)
            if !keys.contains(key) {
                keys.append(key)
            }
        }
        return keys
    }

    private func dryRun(
        _ candidate: IngestCandidate,
        store: LibraryStore,
        collectionKeys: [String],
        tags: [ZoteroTag]
    ) throws -> IngestArchiveResult {
        try store.database.read { db in
            let identity = IngestIdentity.of(candidate)
            if let existing = try lookup(identity, db: db) {
                return result(
                    key: existing.key,
                    citeKey: existing.citeKey,
                    folder: existing.folder,
                    title: existing.title,
                    duplicate: true,
                    attachedToExisting: false,
                    attachmentKey: nil,
                    pdf: nil,
                    needsReview: candidate.needsReview,
                    warnings: candidate.warnings
                )
            }
            let drafted = try draftItem(
                candidate,
                db: db,
                collectionKeys: collectionKeys,
                tags: tags,
                itemKey: try preferredItemKey(candidate.zoteroKey, db: db)
            )
            return result(
                key: drafted.itemKey,
                citeKey: drafted.citeKey,
                folder: drafted.folder,
                title: drafted.title,
                duplicate: false,
                attachedToExisting: false,
                attachmentKey: nil,
                pdf: nil,
                needsReview: candidate.needsReview,
                warnings: candidate.warnings
            )
        }
    }

    private func folderForPlacement(
        candidate: IngestCandidate,
        preview: ExistingItem?,
        freshItemKey: String?,
        store: LibraryStore
    ) throws -> String? {
        if let preview {
            return preview.hasPDF ? nil : preview.folder
        }
        guard let freshItemKey else { return nil }
        return try store.database.read { db in
            try draftItem(candidate, db: db, collectionKeys: [], tags: [], itemKey: freshItemKey).folder
        }
    }

    private func commit(
        _ candidate: IngestCandidate,
        db: Database,
        collectionKeys: [String],
        tags: [ZoteroTag],
        placed: PlacedPDF?,
        remotePDF: RemotePDF,
        freshItemKey: String?
    ) throws -> WriteOutcome {
        let now = Int64(clock.now().timeIntervalSince1970)
        let identity = IngestIdentity.of(candidate)
        if let existing = try lookup(identity, db: db) {
            if existing.hasPDF || placed == nil {
                return WriteOutcome(
                    result: result(
                        key: existing.key,
                        citeKey: existing.citeKey,
                        folder: existing.folder,
                        title: existing.title,
                        duplicate: true,
                        attachedToExisting: false,
                        attachmentKey: nil,
                        pdf: nil,
                        needsReview: candidate.needsReview,
                        warnings: candidate.warnings
                    ),
                    wrote: false,
                    keepFile: false
                )
            }
            let pdf = try insertAttachment(
                parent: existing.key,
                folder: existing.folder,
                placed: placed,
                remote: remotePDF,
                db: db,
                now: now
            )
            if let beforeCommit {
                try beforeCommit()
            }
            return WriteOutcome(
                result: result(
                    key: existing.key,
                    citeKey: existing.citeKey,
                    folder: existing.folder,
                    title: existing.title,
                    duplicate: true,
                    attachedToExisting: true,
                    attachmentKey: pdf.key,
                    pdf: pdf.file,
                    needsReview: candidate.needsReview,
                    warnings: candidate.warnings
                ),
                wrote: true,
                keepFile: true
            )
        }

        let itemKey = try freshItemKey ?? preferredItemKey(candidate.zoteroKey, db: db)
        if try keyTaken(itemKey, db: db) {
            throw LibraryError.invalidArgument("Zotero key \(itemKey) was claimed while ingesting")
        }
        let drafted = try draftItem(candidate, db: db, collectionKeys: collectionKeys, tags: tags, itemKey: itemKey)
        try insertItem(drafted, db: db, now: now)
        var warnings = candidate.warnings
        if candidate.needsReview {
            warnings.append("Tagged needs-review")
        }
        let attachment: (key: String, file: IngestArchivedPDF)?
        if let placed {
            attachment = try insertAttachment(
                parent: drafted.itemKey,
                folder: drafted.folder,
                placed: placed,
                remote: remotePDF,
                db: db,
                now: now
            )
        } else {
            attachment = nil
        }
        if let beforeCommit {
            try beforeCommit()
        }
        return WriteOutcome(
            result: result(
                key: drafted.itemKey,
                citeKey: drafted.citeKey,
                folder: drafted.folder,
                title: drafted.title,
                duplicate: false,
                attachedToExisting: false,
                attachmentKey: attachment?.key,
                pdf: attachment?.file,
                needsReview: candidate.needsReview,
                warnings: warnings
            ),
            wrote: true,
            keepFile: placed != nil
        )
    }

    private struct DraftedItem {
        var itemKey: String
        var citeKey: String
        var folder: String
        var title: String
        var itemType: String
        var creatorsJSON: String
        var year: Int?
        var dateRaw: String?
        var venue: String?
        var doi: String?
        var arxivID: String?
        var url: String?
        var abstract: String?
        var extra: String?
        var rawJSON: String
        var collectionKeys: [String]
        var tags: [ZoteroTag]
    }

    private func draftItem(
        _ candidate: IngestCandidate,
        db: Database,
        collectionKeys: [String],
        tags: [ZoteroTag],
        itemKey: String
    ) throws -> DraftedItem {
        var item = candidate.itemData
        item.key = itemKey
        let creators = libraryCreators(item.creators)
        let author = (creators.first { $0.creatorType == "author" } ?? creators.first)?.familyName
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled" : item.title
        item.title = title
        let year = PublicationYear.parse(item.date)
        let preferred = CiteKey.preferred(
            extra: item.extra,
            citationKeyField: item.fields["citationKey"],
            authorLastName: author,
            year: year,
            title: title
        )
        let cite = try uniqueCiteKey(db, preferred: preferred, owner: itemKey)
        applyCiteKey(cite, to: &item)
        let doi = IngestIdentity.doi(item.DOI ?? candidate.identifiers.doi)
        if let doi {
            item.setField("DOI", doi)
        }
        item.collections = collectionKeys
        item.tags = tags
        let raw = try zoteroJSON(item)
        let creatorsJSON = try LibraryCreator.jsonText(creators)
        let arxiv = IngestIdentity.arxiv(
            candidate.identifiers.arxivId
                ?? ArxivIdentifier.parse(url: item.url, doi: doi, extra: item.extra, archiveID: item.archiveID)
        )
        return DraftedItem(
            itemKey: itemKey,
            citeKey: cite,
            folder: VaultPath.libraryFolderRelativePath(year: year, firstAuthorLastName: author, title: title, zoteroKey: itemKey),
            title: title,
            itemType: item.itemType.isEmpty ? "document" : item.itemType,
            creatorsJSON: creatorsJSON,
            year: year,
            dateRaw: item.date,
            venue: venue(item),
            doi: doi,
            arxivID: arxiv,
            url: item.url,
            abstract: item.abstractNote,
            extra: item.extra,
            rawJSON: raw,
            collectionKeys: collectionKeys,
            tags: tags
        )
    }

    private func insertItem(_ drafted: DraftedItem, db: Database, now: Int64) throws {
        try db.execute(
            sql: """
            INSERT INTO items (
                zotero_key, item_type, title, creators_json, year, date_raw, venue, doi, arxiv_id, url,
                abstract, cite_key, folder_rel_path, extra, raw_zotero_json, version, sync_state,
                last_synced_json, created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 'dirty', NULL, ?, ?)
            """,
            arguments: [
                drafted.itemKey,
                drafted.itemType,
                drafted.title,
                drafted.creatorsJSON,
                drafted.year,
                drafted.dateRaw,
                drafted.venue,
                drafted.doi,
                drafted.arxivID,
                drafted.url,
                drafted.abstract,
                drafted.citeKey,
                drafted.folder,
                drafted.extra,
                drafted.rawJSON,
                now,
                now,
            ]
        )
        for key in drafted.collectionKeys {
            let exists = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM collections WHERE zotero_key = ?", arguments: [key]) ?? 0
            if exists == 0 {
                throw LibraryError.collectionNotFound(key)
            }
            try db.execute(
                sql: "INSERT INTO collection_items (collection_key, item_key) VALUES (?, ?)",
                arguments: [key, drafted.itemKey]
            )
        }
        for tag in drafted.tags {
            try db.execute(sql: "INSERT OR IGNORE INTO tags (name) VALUES (?)", arguments: [tag.tag])
            try db.execute(
                sql: "INSERT INTO item_tags (item_key, tag_name, tag_type) VALUES (?, ?, ?)",
                arguments: [drafted.itemKey, tag.tag, tag.type]
            )
        }
        try LibraryStore.refreshSearchIndex(db, itemKey: drafted.itemKey)
        try LibraryStore.markDirty(db, entityType: "item", entityKey: drafted.itemKey, table: "items", payload: drafted.rawJSON, now: now)
    }

    private func insertAttachment(
        parent: String,
        folder: String,
        placed: PlacedPDF?,
        remote: RemotePDF,
        db: Database,
        now: Int64
    ) throws -> (key: String, file: IngestArchivedPDF) {
        guard let placed else {
            throw IngestError.invalidResponse("PDF was not placed in the vault")
        }
        let file = try placed.descriptor()
        let key = try allocateKey(db: db)
        let relPath = folder + "/paper.pdf"
        let payload = try attachmentJSON(
            key: key,
            parent: parent,
            title: remote.title,
            url: remote.url,
            sha256: file.sha256
        )
        try db.execute(
            sql: """
            INSERT INTO attachments (
                zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes, page_count,
                local_state, zotero_link_mode, version, sync_state, updated_at, title, url
            ) VALUES (?, ?, 'paper.pdf', 'application/pdf', ?, ?, ?, ?, 'present', 'imported_file', 0, 'dirty', ?, ?, ?)
            """,
            arguments: [
                key,
                parent,
                relPath,
                file.sha256,
                file.sizeBytes,
                file.pageCount,
                now,
                remote.title,
                remote.url,
            ]
        )
        try LibraryStore.markDirty(db, entityType: "attachment", entityKey: key, table: "attachments", payload: payload, now: now)
        return (key, file)
    }

    private func attachmentJSON(key: String, parent: String, title: String, url: String?, sha256: String) throws -> String {
        var object: [String: Any] = [
            "collections": [String](),
            "contentType": "application/pdf",
            "extra": "quillore_sha256: \(sha256)",
            "filename": "paper.pdf",
            "itemType": "attachment",
            "key": key,
            "linkMode": "imported_file",
            "parentItem": parent,
            "relations": [String: String](),
            "tags": [Any](),
            "title": title,
            "version": 0,
        ]
        if let url {
            object["url"] = url
        }
        return try StableJSON.string(from: object, pretty: false)
    }

    private func zoteroJSON(_ item: ZoteroItemData) throws -> String {
        let data = try item.encodedJSON()
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw IngestError.invalidResponse("Could not encode the Zotero item")
        }
        object["version"] = 0
        return try StableJSON.string(from: object, pretty: false)
    }

    private func applyCiteKey(_ cite: String, to item: inout ZoteroItemData) {
        let label = "citation key:"
        var lines = item.extra?.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) ?? []
        var replaced = false
        for index in lines.indices {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix(label) {
                lines[index] = "Citation Key: \(cite)"
                replaced = true
                break
            }
        }
        if !replaced {
            lines.append("Citation Key: \(cite)")
        }
        item.setField("extra", lines.joined(separator: "\n"))
        item.setField("citationKey", cite)
    }

    private func venue(_ item: ZoteroItemData) -> String? {
        for key in ["publicationTitle", "proceedingsTitle", "conferenceName", "repository"] {
            if let value = item.fields[key], !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private func libraryCreators(_ creators: [ZoteroCreator]) -> [LibraryCreator] {
        creators.map { creator in
            LibraryCreator(
                firstName: creator.firstName,
                lastName: creator.lastName,
                name: creator.name ?? "",
                creatorType: creator.creatorType
            )
        }
    }

    private func mergedTags(candidate: IngestCandidate, extras: [String]) -> [ZoteroTag] {
        var merged: [ZoteroTag] = []
        var seen = Set<String>()
        func add(_ tag: ZoteroTag) {
            let name = tag.tag.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty || seen.contains(name) { return }
            seen.insert(name)
            merged.append(ZoteroTag(tag: name, type: tag.type))
        }
        for tag in candidate.itemData.tags {
            add(tag)
        }
        for name in extras {
            add(ZoteroTag(tag: name, type: 0))
        }
        if candidate.needsReview {
            add(ZoteroTag(tag: "needs-review", type: 0))
        }
        return merged
    }

    private struct ExistingItem {
        var key: String
        var citeKey: String
        var folder: String
        var title: String
        var hasPDF: Bool
    }

    private func lookup(_ identity: (doi: String?, arxiv: String?), db: Database) throws -> ExistingItem? {
        guard let key = try existingKey(doi: identity.doi, arxiv: identity.arxiv, db: db) else {
            return nil
        }
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT cite_key, folder_rel_path, title FROM items WHERE zotero_key = ?",
            arguments: [key]
        ) else {
            return nil
        }
        let cite: String? = row["cite_key"]
        return ExistingItem(
            key: key,
            citeKey: cite ?? key,
            folder: row["folder_rel_path"],
            title: row["title"],
            hasPDF: try hasPDF(key, db: db)
        )
    }

    private func existingKey(doi: String?, arxiv: String?, db: Database) throws -> String? {
        if let wanted = IngestIdentity.doiKey(doi) {
            let rows = try Row.fetchAll(db, sql: "SELECT zotero_key, doi FROM items WHERE doi IS NOT NULL AND doi != ''")
            for row in rows {
                let stored: String = row["doi"]
                if IngestIdentity.doiKey(stored) == wanted {
                    return row["zotero_key"]
                }
            }
        }
        if let wanted = IngestIdentity.arxiv(arxiv) {
            let rows = try Row.fetchAll(db, sql: "SELECT zotero_key, arxiv_id FROM items WHERE arxiv_id IS NOT NULL AND arxiv_id != ''")
            for row in rows {
                let stored: String = row["arxiv_id"]
                if IngestIdentity.arxiv(stored) == wanted {
                    return row["zotero_key"]
                }
            }
        }
        return nil
    }

    private func hasPDF(_ itemKey: String, db: Database) throws -> Bool {
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT filename, content_type FROM attachments WHERE parent_item_key = ?",
            arguments: [itemKey]
        )
        return rows.contains { row in
            LibraryStore.isPDF(contentType: row["content_type"], filename: row["filename"])
        }
    }

    private func preferredItemKey(_ preferred: String, db: Database) throws -> String {
        if ZoteroKey.isValid(preferred), try !keyTaken(preferred, db: db) {
            return preferred
        }
        return try allocateKey(db: db)
    }

    private func allocateKey(db: Database) throws -> String {
        for _ in 0..<64 {
            let key = keys.nextKey()
            if ZoteroKey.isValid(key), try !keyTaken(key, db: db) {
                return key
            }
        }
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<64 {
            let key = ZoteroKey.generate(using: &generator)
            if try !keyTaken(key, db: db) {
                return key
            }
        }
        throw LibraryError.invalidArgument("could not allocate a Zotero key")
    }

    private func keyTaken(_ key: String, db: Database) throws -> Bool {
        let used = try Int.fetchOne(
            db,
            sql: """
            SELECT
                (SELECT COUNT(*) FROM items WHERE zotero_key = ?)
              + (SELECT COUNT(*) FROM collections WHERE zotero_key = ?)
              + (SELECT COUNT(*) FROM notes WHERE zotero_key = ?)
              + (SELECT COUNT(*) FROM attachments WHERE zotero_key = ?)
              + (SELECT COUNT(*) FROM annotations WHERE zotero_key = ?)
            """,
            arguments: [key, key, key, key, key]
        ) ?? 1
        return used > 0
    }

    private func result(
        key: String,
        citeKey: String,
        folder: String,
        title: String,
        duplicate: Bool,
        attachedToExisting: Bool,
        attachmentKey: String?,
        pdf: IngestArchivedPDF?,
        needsReview: Bool,
        warnings: [String]
    ) -> IngestArchiveResult {
        IngestArchiveResult(
            key: key,
            citeKey: citeKey,
            folderPath: folder,
            title: title,
            duplicate: duplicate,
            attachedToExisting: attachedToExisting,
            attachmentKey: attachmentKey,
            pdf: pdf,
            needsReview: needsReview,
            warnings: warnings
        )
    }

    private func placePDF(from source: URL, folderRelativePath: String) throws -> PlacedPDF {
        let folder = try VaultLayout(root: vaultRoot).url(relativePath: folderRelativePath)
        let destination = folder.appendingPathComponent("paper.pdf")
        if source.standardizedFileURL.storagePath == destination.standardizedFileURL.storagePath {
            return PlacedPDF(destination: destination, backup: nil, createdDirectories: [], ownsDestination: false)
        }
        let created = missingDirectories(upTo: folder)
        let destinationExisted = FileManager.default.fileExists(atPath: destination.storagePath)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temp = folder.appendingPathComponent(".paper-\(UUID().uuidString).pdf.partial")
        var backup: URL?
        do {
            try FileManager.default.copyItem(at: source, to: temp)
            if destinationExisted {
                let aside = folder.appendingPathComponent(".paper-\(UUID().uuidString).pdf.backup")
                try FileManager.default.moveItem(at: destination, to: aside)
                backup = aside
            }
            try FileManager.default.moveItem(at: temp, to: destination)
            return PlacedPDF(destination: destination, backup: backup, createdDirectories: created, ownsDestination: true)
        } catch {
            if FileManager.default.fileExists(atPath: temp.storagePath) {
                try? FileManager.default.removeItem(at: temp)
            }
            if let backup {
                if FileManager.default.fileExists(atPath: destination.storagePath) {
                    try? FileManager.default.removeItem(at: destination)
                }
                try? FileManager.default.moveItem(at: backup, to: destination)
            } else if !destinationExisted {
                try? PlacedPDF(destination: destination, backup: nil, createdDirectories: created, ownsDestination: true).rollback()
            }
            throw IngestError.invalidResponse("Could not copy PDF: \(error.localizedDescription)")
        }
    }

    private func missingDirectories(upTo directory: URL) -> [URL] {
        var missing: [URL] = []
        var current = directory.standardizedFileURL
        let root = vaultRoot.standardizedFileURL.storagePath
        while current.storagePath != root && current.storagePath.hasPrefix(root + "/") {
            var isDirectory = ObjCBool(false)
            if FileManager.default.fileExists(atPath: current.storagePath, isDirectory: &isDirectory) {
                break
            }
            missing.append(current)
            current = current.deletingLastPathComponent().standardizedFileURL
        }
        return missing
    }
}

private struct PlacedPDF {
    var destination: URL
    var backup: URL?
    var createdDirectories: [URL]
    var ownsDestination: Bool

    func descriptor() throws -> IngestArchivedPDF {
        let sha = try ContentHash.sha256Hex(file: destination)
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.storagePath)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let pages = PDFDocument(url: destination)?.pageCount
        let pageCount = (pages ?? 0) > 0 ? pages : nil
        return IngestArchivedPDF(sha256: sha, sizeBytes: size, pageCount: pageCount)
    }

    func finish() throws {
        if let backup, FileManager.default.fileExists(atPath: backup.storagePath) {
            try FileManager.default.removeItem(at: backup)
        }
    }

    func rollback() throws {
        guard ownsDestination else { return }
        if FileManager.default.fileExists(atPath: destination.storagePath) {
            try FileManager.default.removeItem(at: destination)
        }
        if let backup, FileManager.default.fileExists(atPath: backup.storagePath) {
            try FileManager.default.moveItem(at: backup, to: destination)
        }
        for directory in createdDirectories where FileManager.default.fileExists(atPath: directory.storagePath) {
            let contents = try FileManager.default.contentsOfDirectory(atPath: directory.storagePath)
            if contents.isEmpty {
                try FileManager.default.removeItem(at: directory)
            }
        }
    }
}

enum IngestIdentity {
    static func of(_ candidate: IngestCandidate) -> (doi: String?, arxiv: String?) {
        let doi = doi(candidate.identifiers.doi ?? candidate.itemData.DOI)
        let arxiv = arxiv(
            candidate.identifiers.arxivId
                ?? ArxivIdentifier.parse(
                    url: candidate.itemData.url,
                    doi: candidate.itemData.DOI,
                    extra: candidate.itemData.extra,
                    archiveID: candidate.itemData.archiveID
                )
        )
        return (doi, arxiv)
    }

    static func doi(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let lower = text.lowercased()
        let prefixes = [
            "https://doi.org/",
            "http://doi.org/",
            "https://dx.doi.org/",
            "http://dx.doi.org/",
            "doi:",
        ]
        for prefix in prefixes where lower.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        return text.isEmpty ? nil : text
    }

    static func doiKey(_ raw: String?) -> String? {
        doi(raw)?.lowercased()
    }

    static func arxiv(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let normalized = ArxivIdentifier.normalize(raw)
        return normalized.isEmpty ? nil : normalized
    }
}
