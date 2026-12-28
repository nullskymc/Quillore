import Foundation
import GRDB
import QuilloreCore

/// Item/collection/attachment CRUD, ingest, and per-note save/delete. Database and network work runs off the main thread.
enum EditBridge {
    static func organize(_ request: ItemOrganizeRequest) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                _ = try store.organize(
                    id: request.itemKey,
                    addCollections: request.addCollections,
                    removeCollections: request.removeCollections,
                    addTags: request.addTags,
                    removeTags: request.removeTags
                )
                let membership = try store.itemMembership(id: request.itemKey)
                let updated = try store.appItem(key: membership.itemKey)
                return .success(OrganizeItemResult(
                    itemKey: membership.itemKey,
                    tags: membership.tags,
                    collectionKeys: membership.collectionKeys,
                    delta: updated.map { AppLibraryDelta(upsertItems: [$0]) }
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func getNote(noteKey: String) -> SettingsReply {
        switch validatedVaultURL() {
        case .failure(let reply):
            return reply
        case .success(let vaultRoot):
            do {
                guard let note = try LibraryStore.note(vaultRoot: vaultRoot, key: noteKey) else {
                    return .failure(LocalizedBridgeError(message: "找不到这条笔记", category: "notFound"))
                }
                return .success(note)
            } catch {
                return reply(for: error)
            }
        }
    }

    static func saveNote(_ request: NoteSaveRequest) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                let saved = try store.saveNote(itemKey: request.itemKey, noteKey: request.noteKey, markdown: request.markdown)
                let updated = try store.appItem(key: saved.itemKey)
                return .success(SavedNoteResult(
                    noteKey: saved.noteKey,
                    itemKey: saved.itemKey,
                    title: saved.title,
                    preview: saved.preview,
                    updatedAt: saved.updatedAt,
                    delta: updated.map { AppLibraryDelta(upsertItems: [$0]) }
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func deleteNote(noteKey: String) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                let parentKey = try store.database.read { db in
                    try String.fetchOne(db, sql: "SELECT parent_item_key FROM notes WHERE zotero_key = ?", arguments: [noteKey])
                }
                try store.deleteNote(noteKey: noteKey)
                let updated = try parentKey.flatMap { try store.appItem(key: $0) }
                return .success(DeletedNote(
                    noteKey: noteKey,
                    delta: updated.map { AppLibraryDelta(upsertItems: [$0]) }
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func createItem(_ input: CreateItemInput) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                let itemKey = try store.createItem(input)
                let created = try store.appItem(key: itemKey)
                return .success(ItemKeyResult(
                    itemKey: itemKey,
                    delta: created.map { AppLibraryDelta(upsertItems: [$0]) }
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func updateItem(key: String, patch: UpdateItemInput) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                try store.updateItem(key: key, patch: patch)
                let updated = try store.appItem(key: key)
                return .success(ItemKeyResult(
                    itemKey: key,
                    delta: updated.map { AppLibraryDelta(upsertItems: [$0]) }
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func updateItemState(
        key: String,
        starred: Bool?,
        readStatus: PatchField<String>,
        coverAnnotationKey: PatchField<String>
    ) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                try store.updateItemState(
                    key: key,
                    starred: starred,
                    readStatus: readStatus,
                    coverAnnotationKey: coverAnnotationKey
                )
                let updated = try store.appItem(key: key)
                return .success(ItemKeyResult(
                    itemKey: key,
                    delta: updated.map { AppLibraryDelta(upsertItems: [$0]) }
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func trashItems(keys: [String]) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                try store.trashItems(keys: keys)
                let updated = try store.appItems(keys: keys)
                return .success(ItemKeysResult(
                    itemKeys: keys,
                    delta: AppLibraryDelta(upsertItems: updated)
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func restoreItems(keys: [String]) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                try store.restoreItems(keys: keys)
                let updated = try store.appItems(keys: keys)
                return .success(ItemKeysResult(
                    itemKeys: keys,
                    delta: AppLibraryDelta(upsertItems: updated)
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func purgeItems(keys: [String]) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                try store.purgeItems(keys: keys)
                return .success(ItemKeysResult(
                    itemKeys: keys,
                    delta: AppLibraryDelta(removeItemKeys: keys)
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func batchOrganize(_ request: BatchOrganizeRequest) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                try store.batchOrganize(
                    itemKeys: request.itemKeys,
                    addCollections: request.addCollections,
                    removeCollections: request.removeCollections,
                    addTags: request.addTags,
                    removeTags: request.removeTags
                )
                let updated = try store.appItems(keys: request.itemKeys)
                return .success(ItemKeysResult(
                    itemKeys: request.itemKeys,
                    delta: AppLibraryDelta(upsertItems: updated)
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func renameTag(from: String, to: String) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                let affectedKeys = try store.database.read { db in
                    try String.fetchAll(
                        db,
                        sql: "SELECT DISTINCT item_key FROM item_tags WHERE tag_name = ?",
                        arguments: [from]
                    )
                }
                try store.renameTag(from: from, to: to)
                let updated = try store.appItems(keys: affectedKeys)
                return .success(TagRenameResult(
                    from: from,
                    to: to,
                    delta: AppLibraryDelta(upsertItems: updated)
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func deleteTag(_ tag: String) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                let affectedKeys = try store.database.read { db in
                    try String.fetchAll(
                        db,
                        sql: "SELECT DISTINCT item_key FROM item_tags WHERE tag_name = ?",
                        arguments: [tag]
                    )
                }
                try store.deleteTag(tag)
                let updated = try store.appItems(keys: affectedKeys)
                return .success(TagDeleteResult(
                    tag: tag,
                    delta: AppLibraryDelta(upsertItems: updated)
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func ingest(source: String, collectionKeys: [String], tags: [String]) async -> SettingsReply {
        switch validatedVaultURL() {
        case .failure(let reply):
            return reply
        case .success(let vaultRoot):
            do {
                let summary = try await LibraryStore.ingestSourceIntoVault(
                    vaultRoot: vaultRoot,
                    source: source,
                    collectionKeys: collectionKeys,
                    tags: tags
                )
                let store = try? LibraryStore.shared(vaultRoot: vaultRoot)
                let item = try? store?.appItem(key: summary.itemKey)
                return .success(IngestItemResult(
                    itemKey: summary.itemKey,
                    title: summary.title,
                    duplicate: summary.duplicate,
                    delta: item.map { AppLibraryDelta(upsertItems: [$0]) }
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func importPDF(fileURL: URL, collectionKeys: [String], tags: [String]) async -> SettingsReply {
        switch validatedVaultURL() {
        case .failure(let reply):
            return reply
        case .success(let vaultRoot):
            do {
                let summary = try await LibraryStore.ingestSourceIntoVault(
                    vaultRoot: vaultRoot,
                    source: fileURL.path,
                    collectionKeys: collectionKeys,
                    tags: tags
                )
                let store = try? LibraryStore.shared(vaultRoot: vaultRoot)
                let item = try? store?.appItem(key: summary.itemKey)
                return .success(
                    ImportedPDFResult(
                        cancelled: false,
                        itemKey: summary.itemKey,
                        title: summary.title,
                        duplicate: summary.duplicate,
                        delta: item.map { AppLibraryDelta(upsertItems: [$0]) }
                    )
                )
            } catch {
                return reply(for: error)
            }
        }
    }

    static func attachPDF(itemKey: String, sourceURL: URL) -> SettingsReply {
        attachFile(itemKey: itemKey, sourceURL: sourceURL, title: nil)
    }

    static func attachFile(itemKey: String, sourceURL: URL, title: String?) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                let attachmentKey = try store.attachLocalFile(itemKey: itemKey, sourceURL: sourceURL, title: title)
                let updated = try store.appItem(key: itemKey)
                return .success(AttachedPDFResult(
                    cancelled: false,
                    attachmentKey: attachmentKey,
                    delta: updated.map { AppLibraryDelta(upsertItems: [$0]) }
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func attachFiles(itemKey: String, sourceURLs: [URL]) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            let beforeLinks = (try? store.projectionLinks(forItemKeys: [itemKey])) ?? []
            var keys: [String] = []
            var firstError: Error?
            for url in sourceURLs {
                do {
                    keys.append(try store.attachLocalFile(
                        itemKey: itemKey,
                        sourceURL: url,
                        title: nil,
                        projectSymlinks: false
                    ))
                } catch {
                    if firstError == nil { firstError = error }
                }
            }
            if keys.isEmpty, let firstError {
                return reply(for: firstError)
            }
            if !keys.isEmpty {
                try? store.reconcileIncrementalProjection(before: beforeLinks, forItemKeys: [itemKey])
            }
            let updated = try? store.appItem(key: itemKey)
            return .success(AttachedFilesResult(
                cancelled: false,
                attachmentKey: keys.first ?? "",
                attachmentKeys: keys,
                delta: updated.map { AppLibraryDelta(upsertItems: [$0]) }
            ))
        }
    }

    static func addLinkAttachment(itemKey: String, url: String, title: String?) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                let attachmentKey = try store.addLinkAttachment(itemKey: itemKey, url: url, title: title)
                let updated = try store.appItem(key: itemKey)
                return .success(AttachedPDFResult(
                    cancelled: false,
                    attachmentKey: attachmentKey,
                    delta: updated.map { AppLibraryDelta(upsertItems: [$0]) }
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func renameAttachment(attachmentKey: String, title: String) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                let parentKey = try store.database.read { db in
                    try String.fetchOne(db, sql: "SELECT parent_item_key FROM attachments WHERE zotero_key = ?", arguments: [attachmentKey])
                }
                try store.renameAttachment(attachmentKey: attachmentKey, title: title)
                let updated = try parentKey.flatMap { try store.appItem(key: $0) }
                return .success(RenamedAttachmentResult(
                    attachmentKey: attachmentKey,
                    title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                    delta: updated.map { AppLibraryDelta(upsertItems: [$0]) }
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func setPrimaryAttachment(itemKey: String, attachmentKey: String) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                try store.setPrimaryAttachment(itemKey: itemKey, attachmentKey: attachmentKey)
                let updated = try store.appItem(key: itemKey)
                return .success(PrimaryAttachmentResult(
                    itemKey: itemKey,
                    primaryAttachmentKey: attachmentKey,
                    delta: updated.map { AppLibraryDelta(upsertItems: [$0]) }
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func deleteAttachment(attachmentKey: String) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                let parentKey = try store.database.read { db in
                    try String.fetchOne(db, sql: "SELECT parent_item_key FROM attachments WHERE zotero_key = ?", arguments: [attachmentKey])
                }
                try store.deleteAttachment(attachmentKey: attachmentKey)
                let updated = try parentKey.flatMap { try store.appItem(key: $0) }
                return .success(DeletedAttachmentResult(
                    attachmentKey: attachmentKey,
                    delta: updated.map { AppLibraryDelta(upsertItems: [$0]) }
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    enum AttachmentOpenTarget {
        case url(URL)
        case file(url: URL, localState: String, isPDF: Bool)
    }

    static func resolveAttachmentTarget(attachmentKey: String) -> Result<AttachmentOpenTarget, SettingsReply> {
        switch openStore() {
        case .reply(let reply):
            return .failure(reply)
        case .store(let store):
            do {
                let row: (linkMode: String, relPath: String, contentType: String, filename: String, localState: String, url: String?)? = try store.database.read { db in
                    guard let r = try Row.fetchOne(
                        db,
                        sql: "SELECT zotero_link_mode, rel_path, content_type, filename, local_state, url FROM attachments WHERE zotero_key = ?",
                        arguments: [attachmentKey]
                    ) else { return nil }
                    return (
                        r["zotero_link_mode"],
                        r["rel_path"],
                        r["content_type"],
                        r["filename"],
                        r["local_state"],
                        r["url"]
                    )
                }
                guard let row else {
                    return .failure(.failure(LocalizedBridgeError(message: "找不到这个附件", category: "notFound")))
                }
                if row.linkMode == "linked_url" {
                    guard let rawURL = row.url,
                          let parsed = ExternalURLPolicy.webURL(rawURL) else {
                        return .failure(.failure(LocalizedBridgeError(message: "链接地址无效，仅支持 http:// 或 https:// 链接", category: "invalidFormat")))
                    }
                    return .success(.url(parsed))
                }
                guard !row.relPath.isEmpty else {
                    return .failure(.failure(LocalizedBridgeError(message: "该附件没有本地文件路径", category: "notFound")))
                }
                let fileURL = try VaultLayout(root: store.vaultRoot).url(relativePath: row.relPath)
                let isPDF = row.contentType.lowercased().hasPrefix("application/pdf") || row.filename.lowercased().hasSuffix(".pdf")
                return .success(.file(url: fileURL, localState: row.localState, isPDF: isPDF))
            } catch {
                return .failure(reply(for: error))
            }
        }
    }

    static func resolveItemFolderURL(itemKey: String) -> Result<URL, SettingsReply> {
        switch openStore() {
        case .reply(let reply):
            return .failure(reply)
        case .store(let store):
            do {
                guard let url = try store.itemFolderURL(itemKey: itemKey) else {
                    return .failure(.failure(LocalizedBridgeError(message: "找不到该文献的本地文件夹", category: "notFound")))
                }
                return .success(url)
            } catch {
                return .failure(reply(for: error))
            }
        }
    }

    static func createCollection(name: String, parentKey: String?) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                let created = try store.createCollection(name: name, parentKey: parentKey)
                let col = AppCollection(key: created.key, name: created.name, parentKey: created.parentKey)
                return .success(CreatedCollectionResult(
                    key: created.key,
                    name: created.name,
                    parentKey: created.parentKey,
                    delta: AppLibraryDelta(upsertCollections: [col])
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func renameCollection(collectionKey: String, name: String) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                try store.renameCollection(key: collectionKey, name: name)
                let updated = try store.appCollection(key: collectionKey)
                return .success(RenamedCollectionResult(
                    key: collectionKey,
                    name: name,
                    delta: updated.map { AppLibraryDelta(upsertCollections: [$0]) }
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func deleteCollection(collectionKey: String) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                let removedKeys = try store.descendantCollectionKeys(rootKey: collectionKey)
                try store.deleteCollection(key: collectionKey)
                return .success(DeletedCollectionResult(
                    collectionKey: collectionKey,
                    delta: AppLibraryDelta(removeCollectionKeys: removedKeys)
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    // MARK: - Request Parsing

    static func parseCreateItem(_ params: [String: Any]) throws -> CreateItemInput {
        let title = try requiredString(params, key: "title", message: "请输入文献标题")
        let itemType = try optionalPatchString(params, key: "itemType")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let arxivRaw = try optionalPatchString(params, key: "arxiv") ?? optionalPatchString(params, key: "arxivID")
        return CreateItemInput(
            itemType: (itemType?.isEmpty == false ? itemType! : "journalArticle"),
            title: title,
            authors: try stringList(params["authors"], message: "作者参数格式不正确"),
            year: intParam(params["year"]),
            dateRaw: try optionalPatchString(params, key: "dateRaw"),
            venue: try optionalPatchString(params, key: "venue"),
            publisher: try optionalPatchString(params, key: "publisher"),
            pages: try optionalPatchString(params, key: "pages"),
            volume: try optionalPatchString(params, key: "volume"),
            issue: try optionalPatchString(params, key: "issue"),
            place: try optionalPatchString(params, key: "place"),
            doi: try optionalPatchString(params, key: "doi"),
            arxivID: arxivRaw,
            url: try optionalPatchString(params, key: "url"),
            abstract: try optionalPatchString(params, key: "abstract"),
            collectionKeys: try stringList(params["collectionKeys"], message: "分类参数格式不正确"),
            tags: try stringList(params["tags"], message: "标签参数格式不正确")
        )
    }

    static func parseUpdateItem(_ params: [String: Any]) throws -> (itemKey: String, patch: UpdateItemInput) {
        let itemKey = try requiredString(params, key: "itemKey", message: "请指定文献")
        let authors: [String]?
        if let rawAuthors = params["authors"], !(rawAuthors is NSNull) {
            authors = try stringList(rawAuthors, message: "作者参数格式不正确")
        } else {
            authors = nil
        }
        let arxivRaw = try optionalPatchString(params, key: "arxiv") ?? optionalPatchString(params, key: "arxivID")
        let patch = UpdateItemInput(
            itemType: try optionalPatchString(params, key: "itemType"),
            title: try optionalPatchString(params, key: "title"),
            authors: authors,
            year: intParam(params["year"]),
            dateRaw: try optionalPatchString(params, key: "dateRaw"),
            venue: try optionalPatchString(params, key: "venue"),
            publisher: try optionalPatchString(params, key: "publisher"),
            pages: try optionalPatchString(params, key: "pages"),
            volume: try optionalPatchString(params, key: "volume"),
            issue: try optionalPatchString(params, key: "issue"),
            place: try optionalPatchString(params, key: "place"),
            doi: try optionalPatchString(params, key: "doi"),
            arxivID: arxivRaw,
            url: try optionalPatchString(params, key: "url"),
            abstract: try optionalPatchString(params, key: "abstract")
        )
        return (itemKey, patch)
    }

    static func parseIngest(_ params: [String: Any]) throws -> (source: String, collectionKeys: [String], tags: [String]) {
        let source = try requiredString(params, key: "source", message: "请输入 DOI、arXiv ID 或论文 URL")
        let collectionKeys = try stringList(params["collectionKeys"], message: "分类参数格式不正确")
        let tags = try stringList(params["tags"], message: "标签参数格式不正确")
        return (source, collectionKeys, tags)
    }

    static func parseImportPDF(_ params: [String: Any]) throws -> (collectionKeys: [String], tags: [String]) {
        let collectionKeys = try stringList(params["collectionKeys"], message: "分类参数格式不正确")
        let tags = try stringList(params["tags"], message: "标签参数格式不正确")
        return (collectionKeys, tags)
    }

    static func parseCreateCollection(_ params: [String: Any]) throws -> (name: String, parentKey: String?) {
        let name = try requiredString(params, key: "name", message: "请输入分类名称")
        let rawParent = try optionalPatchString(params, key: "parentKey")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parentKey = (rawParent?.isEmpty == false) ? rawParent : nil
        return (name, parentKey)
    }

    static func parseRenameCollection(_ params: [String: Any]) throws -> (collectionKey: String, name: String) {
        let collectionKey = try requiredString(params, key: "collectionKey", message: "请指定分类")
        let name = try requiredString(params, key: "name", message: "请输入分类名称")
        return (collectionKey, name)
    }

    static func parseUpdateItemState(_ params: [String: Any]) throws -> (
        itemKey: String,
        starred: Bool?,
        readStatus: PatchField<String>,
        coverAnnotationKey: PatchField<String>
    ) {
        let itemKey = try requiredString(params, key: "itemKey", message: "请指定文献")
        let starred: Bool?
        if let rawStarred = params["starred"], !(rawStarred is NSNull) {
            guard let boolVal = rawStarred as? Bool else {
                throw LibraryError.invalidArgument("星标参数格式不正确")
            }
            starred = boolVal
        } else {
            starred = nil
        }
        let readStatus = try parsePatchString(params, key: "readStatus")
        let coverAnnotationKey = try parsePatchString(params, key: "coverAnnotationKey")
        return (itemKey, starred, readStatus, coverAnnotationKey)
    }

    static func parseItemKeys(_ params: [String: Any]) throws -> [String] {
        let keys = try stringList(params["itemKeys"], message: "文献列表格式不正确")
        guard !keys.isEmpty else {
            throw LibraryError.invalidArgument("请至少选择一篇文献")
        }
        return keys
    }

    static func parseBatchOrganize(_ params: [String: Any]) throws -> BatchOrganizeRequest {
        let itemKeys = try parseItemKeys(params)
        return BatchOrganizeRequest(
            itemKeys: itemKeys,
            addCollections: try stringList(params["addCollections"], message: "分类参数格式不正确"),
            removeCollections: try stringList(params["removeCollections"], message: "分类参数格式不正确"),
            addTags: try stringList(params["addTags"], message: "标签参数格式不正确"),
            removeTags: try stringList(params["removeTags"], message: "标签参数格式不正确")
        )
    }

    static func parseRenameTag(_ params: [String: Any]) throws -> (from: String, to: String) {
        let from = try requiredString(params, key: "from", message: "请指定原标签名")
        let to = try requiredString(params, key: "to", message: "请输入新标签名")
        return (from, to)
    }

    private static func parsePatchString(_ params: [String: Any], key: String) throws -> PatchField<String> {
        guard params.keys.contains(key), let value = params[key] else {
            return .unchanged
        }
        if value is NSNull {
            return .clear
        }
        guard let text = value as? String else {
            throw LibraryError.invalidArgument("参数 \(key) 格式不正确")
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? .clear : .set(trimmed)
    }

    static func requiredString(_ params: [String: Any], key: String, message: String) throws -> String {
        guard let value = params[key], !(value is NSNull), let text = value as? String else {
            throw LibraryError.invalidArgument(message)
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LibraryError.invalidArgument(message)
        }
        return trimmed
    }

    private static func optionalPatchString(_ params: [String: Any], key: String) throws -> String? {
        guard let value = params[key], !(value is NSNull) else { return nil }
        guard let text = value as? String else {
            throw LibraryError.invalidArgument("参数 \(key) 格式不正确")
        }
        return text
    }

    private static func stringList(_ value: Any?, message: String) throws -> [String] {
        if value == nil || value is NSNull { return [] }
        let items: [Any]
        if let list = value as? [String] {
            return list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        } else if let list = value as? [Any] {
            items = list
        } else if let list = value as? NSArray {
            items = list.map { $0 }
        } else {
            throw LibraryError.invalidArgument(message)
        }
        var texts: [String] = []
        texts.reserveCapacity(items.count)
        for item in items {
            guard let text = item as? String else {
                throw LibraryError.invalidArgument(message)
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { texts.append(trimmed) }
        }
        return texts
    }

    private static func intParam(_ value: Any?) -> Int? {
        if value == nil || value is NSNull { return nil }
        if let number = value as? Int { return number }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.intValue }
        if let text = value as? String { return Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    // MARK: - Error & Vault Helpers

    static func reply(for error: Error) -> SettingsReply {
        if let error = error as? IngestError {
            return .failure(localizedIngestError(error))
        }
        if error is URLError {
            return .failure(LocalizedBridgeError(message: "网络请求失败，请检查网络连接", category: "network"))
        }
        guard let error = error as? LibraryError else {
            return .failure(error)
        }
        switch error {
        case .itemNotFound:
            return .failure(LocalizedBridgeError(message: "找不到这篇文献", category: "notFound"))
        case .collectionNotFound:
            return .failure(LocalizedBridgeError(message: "找不到这个分类", category: "notFound"))
        case .ambiguousCollection:
            return .failure(LocalizedBridgeError(message: "分类名称对应多个分类", category: "invalidFormat"))
        case .invalidArgument(let message):
            if message.contains("organize requires") {
                return .failure(LocalizedBridgeError(message: "请指定要添加或移除的分类或标签", category: "invalidFormat"))
            }
            if message.unicodeScalars.contains(where: { $0.value > 127 }) {
                return .failure(LocalizedBridgeError(message: message, category: "invalidFormat"))
            }
            return .failure(LocalizedBridgeError(message: "参数不正确", category: "invalidFormat"))
        case .vaultUnspecified, .vaultNotFound, .databaseNotFound:
            return .failure(LocalizedBridgeError(message: "文献库无效，找不到数据库", category: "vault"))
        }
    }

    private static func localizedIngestError(_ error: IngestError) -> LocalizedBridgeError {
        switch error {
        case .unrecognizedInput:
            return LocalizedBridgeError(message: "无法识别该 DOI、arXiv 编号或链接", category: "invalidFormat")
        case .fileNotFound:
            return LocalizedBridgeError(message: "找不到指定的本地 PDF 文件", category: "notFound")
        case .notAPDF, .notPDFContent:
            return LocalizedBridgeError(message: "文件或下载内容不是有效的 PDF", category: "invalidFormat")
        case .httpStatus(let code, _, _):
            return LocalizedBridgeError(message: "抓取元数据或 PDF 失败（HTTP \(code)）", category: "network")
        case .invalidResponse:
            return LocalizedBridgeError(message: "元数据服务返回了无法解析的响应", category: "network")
        case .payloadTooLarge:
            return LocalizedBridgeError(message: "远程 PDF 文件体积超出限制", category: "unexpected")
        case .timedOut:
            return LocalizedBridgeError(message: "抓取元数据或下载 PDF 超时", category: "network")
        case .refusedPath:
            return LocalizedBridgeError(message: "不能从受保护路径读取或写入", category: "unexpected")
        case .disallowedURL:
            return LocalizedBridgeError(message: "出于安全限制，不允许访问该地址或内网主机", category: "invalidFormat")
        }
    }

    private static func validatedVaultURL() -> Result<URL, SettingsReply> {
        guard let path = QuilloreVaultRoot.currentPath() else {
            return .failure(.failure(LocalizedBridgeError(message: "尚未连接文献库", category: "vault")))
        }
        let inspected = VaultInspector.inspect(path)
        guard inspected.exists, inspected.isVault else {
            return .failure(.failure(LocalizedBridgeError(message: "文献库无效，找不到数据库", category: "vault")))
        }
        return .success(URL(fileURLWithPath: path, isDirectory: true))
    }

    private static func openStore() -> OpenedLibrary {
        switch validatedVaultURL() {
        case .failure(let reply):
            return .reply(reply)
        case .success(let url):
            do {
                return .store(try LibraryStore.shared(vaultRoot: url))
            } catch {
                return .reply(.failure(LocalizedBridgeError(message: "无法读取文献库", category: "vault")))
            }
        }
    }
}

private enum OpenedLibrary {
    case store(LibraryStore)
    case reply(SettingsReply)
}

private struct OrganizeItemResult: Encodable {
    var itemKey: String
    var tags: [String]
    var collectionKeys: [String]
    var delta: AppLibraryDelta?
}

private struct SavedNoteResult: Encodable {
    var noteKey: String
    var itemKey: String
    var title: String
    var preview: String
    var updatedAt: String
    var delta: AppLibraryDelta?
}

private struct DeletedNote: Encodable {
    var noteKey: String
    var delta: AppLibraryDelta?
}

private struct ItemKeyResult: Encodable {
    var itemKey: String
    var delta: AppLibraryDelta?
}

private struct IngestItemResult: Encodable {
    var itemKey: String
    var title: String
    var duplicate: Bool
    var delta: AppLibraryDelta?
}

private struct ImportedPDFResult: Encodable {
    var cancelled: Bool
    var itemKey: String
    var title: String
    var duplicate: Bool
    var delta: AppLibraryDelta?
}

private struct AttachedPDFResult: Encodable {
    var cancelled: Bool
    var attachmentKey: String
    var delta: AppLibraryDelta?
}

private struct AttachedFilesResult: Encodable {
    var cancelled: Bool
    var attachmentKey: String
    var attachmentKeys: [String]
    var delta: AppLibraryDelta?
}

private struct RenamedAttachmentResult: Encodable {
    var attachmentKey: String
    var title: String
    var delta: AppLibraryDelta?
}

private struct PrimaryAttachmentResult: Encodable {
    var itemKey: String
    var primaryAttachmentKey: String
    var delta: AppLibraryDelta?
}

private struct DeletedAttachmentResult: Encodable {
    var attachmentKey: String
    var delta: AppLibraryDelta?
}

private struct CreatedCollectionResult: Encodable {
    var key: String
    var name: String
    var parentKey: String?
    var delta: AppLibraryDelta?
}

private struct RenamedCollectionResult: Encodable {
    var key: String
    var name: String
    var delta: AppLibraryDelta?
}

private struct DeletedCollectionResult: Encodable {
    var collectionKey: String
    var delta: AppLibraryDelta?
}

private struct ItemKeysResult: Encodable {
    var itemKeys: [String]
    var delta: AppLibraryDelta?
}

struct BatchOrganizeRequest: Sendable {
    var itemKeys: [String]
    var addCollections: [String]
    var removeCollections: [String]
    var addTags: [String]
    var removeTags: [String]
}

private struct TagRenameResult: Encodable {
    var from: String
    var to: String
    var delta: AppLibraryDelta?
}

private struct TagDeleteResult: Encodable {
    var tag: String
    var delta: AppLibraryDelta?
}

extension EditBridge {
    static func refreshMetadata(itemKey: String, apply: Bool) async -> SettingsReply {
        switch validatedVaultURL() {
        case .failure(let reply):
            return reply
        case .success(let vaultRoot):
            do {
                let service = IngestService(transport: URLSessionHTTPTransport(hostValidator: .live))
                let proposal = try await service.proposeMetadataRefresh(vaultRoot: vaultRoot, itemKey: itemKey)
                var delta: AppLibraryDelta?
                if apply, !proposal.changes.isEmpty {
                    let store = try LibraryStore.shared(vaultRoot: vaultRoot)
                    try store.updateItem(key: itemKey, patch: proposal.patch)
                    if let updated = try store.appItem(key: itemKey) {
                        delta = AppLibraryDelta(upsertItems: [updated])
                    }
                }
                return .success(MetadataRefreshReply(
                    source: proposal.source,
                    changes: proposal.changes,
                    applied: apply && !proposal.changes.isEmpty,
                    delta: delta
                ))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func setAutoExportBib(collectionKey: String, outputPath: String?, enabled: Bool) -> SettingsReply {
        let configStore = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
        do {
            if !enabled {
                try configStore.removeAutoExportBibRule(collectionKey: collectionKey)
                let rules = try configStore.autoExportBibRules()
                return .success(AutoExportBibSetReply(cancelled: false, rule: nil, rules: rules))
            }
            guard let outputPath, !outputPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(LocalizedBridgeError(message: "请选择导出 refs.bib 路径", category: "invalidFormat"))
            }
            let rule = AutoExportBibRule(collectionKey: collectionKey, outputPath: outputPath, enabled: true)
            try configStore.setAutoExportBibRule(rule)
            if let vault = QuilloreVaultRoot.currentPath(),
               let store = try? LibraryStore.shared(vaultRoot: URL(fileURLWithPath: vault, isDirectory: true)) {
                _ = try? AutoExportBibRunner.export(rule: rule, store: store)
            }
            let rules = try configStore.autoExportBibRules()
            return .success(AutoExportBibSetReply(cancelled: false, rule: rule, rules: rules))
        } catch {
            return reply(for: error)
        }
    }

    static func listConflicts() -> SettingsReply {
        switch validatedVaultURL() {
        case .failure(let reply):
            return reply
        case .success(let vaultRoot):
            do {
                let entries = try SyncConflictResolver.list(vaultRoot: vaultRoot, reconcile: true)
                return .success(ConflictListReply(conflicts: entries))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func resolveConflict(id: String, strategyRaw: String, mergedContent: String?) -> SettingsReply {
        guard let strategy = SyncConflictResolutionStrategy(rawValue: strategyRaw) else {
            return .failure(LocalizedBridgeError(message: "未知的冲突解决策略", category: "invalidFormat"))
        }
        switch validatedVaultURL() {
        case .failure(let reply):
            return reply
        case .success(let vaultRoot):
            do {
                try SyncConflictResolver.resolve(
                    vaultRoot: vaultRoot,
                    id: id,
                    strategy: strategy,
                    mergedContent: mergedContent
                )
                return .success(ConflictResolveReply(id: id, resolved: true))
            } catch {
                return reply(for: error)
            }
        }
    }
}

private struct MetadataRefreshReply: Encodable {
    var source: String
    var changes: [MetadataFieldDiff]
    var applied: Bool
    var delta: AppLibraryDelta?
}

private struct AutoExportBibSetReply: Encodable {
    var cancelled: Bool
    var rule: AutoExportBibRule?
    var rules: [AutoExportBibRule]
}

private struct ConflictListReply: Encodable {
    var conflicts: [SyncConflictEntry]
}

private struct ConflictResolveReply: Encodable {
    var id: String
    var resolved: Bool
}

/// Manages background batch ingest of `.pdf`, `.bib`, and deep-link `quillore://ingest` jobs.
@MainActor
final class IngestQueueManager {
    static let shared = IngestQueueManager()

    private struct JobSpec: Sendable {
        var jobId: String
        var source: String
        var title: String
        var isBibTeX: Bool
        var fromDeepLink: Bool
        var collectionKeys: [String]
        var tags: [String]
    }

    private weak var bridge: QuilloreBridge?
    private var pending: [JobSpec] = []
    private var activeCount = 0
    private let maxConcurrent = 2

    private init() {}

    func attach(bridge: QuilloreBridge) {
        self.bridge = bridge
    }

    func enqueueFiles(_ urls: [URL], collectionKeys: [String], tags: [String]) {
        for url in urls {
            let ext = url.pathExtension.lowercased()
            let jobId = UUID().uuidString
            let spec = JobSpec(
                jobId: jobId,
                source: url.path,
                title: url.lastPathComponent,
                isBibTeX: ext == "bib",
                fromDeepLink: false,
                collectionKeys: collectionKeys,
                tags: tags
            )
            pending.append(spec)
            emit(jobId: jobId, source: spec.source, title: spec.title, status: "queued")
        }
        pump()
    }

    func enqueueSources(
        _ sources: [String],
        collectionKeys: [String],
        tags: [String],
        fromDeepLink: Bool = false
    ) {
        for raw in sources {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if fromDeepLink, !QuilloreDeepLink.isAllowedIngestSource(trimmed) {
                continue
            }
            let isBib = !fromDeepLink && trimmed.lowercased().hasSuffix(".bib")
            let jobId = UUID().uuidString
            let label = URL(string: trimmed)?.lastPathComponent.isEmpty == false
                ? (URL(string: trimmed)?.lastPathComponent ?? trimmed)
                : trimmed
            let spec = JobSpec(
                jobId: jobId,
                source: trimmed,
                title: label,
                isBibTeX: isBib,
                fromDeepLink: fromDeepLink,
                collectionKeys: collectionKeys,
                tags: tags
            )
            pending.append(spec)
            emit(jobId: jobId, source: trimmed, title: label, status: "queued")
        }
        pump()
    }

    private func pump() {
        while activeCount < maxConcurrent, !pending.isEmpty {
            let spec = pending.removeFirst()
            activeCount += 1
            emit(jobId: spec.jobId, source: spec.source, title: spec.title, status: "running")
            Task { @MainActor [weak self] in
                await self?.execute(spec)
            }
        }
    }

    private func execute(_ spec: JobSpec) async {
        defer {
            activeCount = max(0, activeCount - 1)
            pump()
        }
        guard let vaultPath = QuilloreVaultRoot.currentPath() else {
            emit(jobId: spec.jobId, source: spec.source, title: spec.title, status: "failed", error: "尚未连接文献库")
            return
        }
        let vaultRoot = URL(fileURLWithPath: vaultPath, isDirectory: true)
        if spec.isBibTeX {
            if spec.fromDeepLink {
                emit(jobId: spec.jobId, source: spec.source, title: spec.title, status: "failed", error: "外部链接不允许导入本地 BibTeX 文件")
                return
            }
            let outcome = await Task.detached { () -> Result<BibTeXImportSummary, Error> in
                do {
                    let store = try LibraryStore.shared(vaultRoot: vaultRoot)
                    let summary = try store.importBibTeX(
                        from: URL(fileURLWithPath: spec.source),
                        collectionKeys: spec.collectionKeys,
                        tags: spec.tags
                    )
                    return .success(summary)
                } catch {
                    return .failure(error)
                }
            }.value
            switch outcome {
            case .success(let summary):
                emit(
                    jobId: spec.jobId,
                    source: spec.source,
                    title: "\(spec.title) (\(summary.importedCount))",
                    status: "done",
                    itemKey: summary.itemKeys.first,
                    duplicate: summary.importedCount == 0 && summary.duplicateCount > 0
                )
                notifyVaultUpdated()
                await AutoExportBibScheduler.shared.schedule(vaultRoot: vaultRoot)
            case .failure(let error):
                emit(jobId: spec.jobId, source: spec.source, title: spec.title, status: "failed", error: String(describing: error))
            }
            return
        }

        let outcome = await Task.detached { () -> Result<IngestedItemSummary, Error> in
            do {
                let summary = try await LibraryStore.ingestSourceIntoVault(
                    vaultRoot: vaultRoot,
                    source: spec.source,
                    collectionKeys: spec.collectionKeys,
                    tags: spec.tags,
                    allowLocalFiles: !spec.fromDeepLink
                )
                return .success(summary)
            } catch {
                return .failure(error)
            }
        }.value

        switch outcome {
        case .success(let summary):
            emit(
                jobId: spec.jobId,
                source: spec.source,
                title: summary.title,
                status: "done",
                itemKey: summary.itemKey,
                duplicate: summary.duplicate
            )
            notifyVaultUpdated()
            await AutoExportBibScheduler.shared.schedule(vaultRoot: vaultRoot)
        case .failure(let error):
            let msg = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            emit(jobId: spec.jobId, source: spec.source, title: spec.title, status: "failed", error: msg)
        }
    }

    private func notifyVaultUpdated() {
        bridge?.notifyVaultDidChange()
        DarwinVaultChangeNotifier().vaultDidChange()
    }

    private func emit(
        jobId: String,
        source: String,
        title: String,
        status: String,
        itemKey: String? = nil,
        duplicate: Bool? = nil,
        error: String? = nil
    ) {
        var payload: [String: Any] = [
            "jobId": jobId,
            "source": source,
            "title": title,
            "status": status,
        ]
        if let itemKey { payload["itemKey"] = itemKey }
        if let duplicate { payload["duplicate"] = duplicate }
        if let error { payload["error"] = error }
        bridge?.emit(name: "ingest.progress", payload: payload)
    }
}
