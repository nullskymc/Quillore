import Foundation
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
                return .success(try store.itemMembership(id: request.itemKey))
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
                return .success(try store.saveNote(itemKey: request.itemKey, noteKey: request.noteKey, markdown: request.markdown))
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
                try store.deleteNote(noteKey: noteKey)
                return .success(DeletedNote(noteKey: noteKey))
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
                return .success(ItemKeyResult(itemKey: itemKey))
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
                return .success(ItemKeyResult(itemKey: key))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func deleteItem(key: String) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                try store.deleteItem(key: key)
                return .success(ItemKeyResult(itemKey: key))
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
                return .success(summary)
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
                return .success(
                    ImportedPDFResult(
                        cancelled: false,
                        itemKey: summary.itemKey,
                        title: summary.title,
                        duplicate: summary.duplicate
                    )
                )
            } catch {
                return reply(for: error)
            }
        }
    }

    static func attachPDF(itemKey: String, sourceURL: URL) -> SettingsReply {
        switch openStore() {
        case .reply(let reply):
            return reply
        case .store(let store):
            do {
                let attachmentKey = try store.attachLocalPDF(itemKey: itemKey, sourceURL: sourceURL)
                return .success(AttachedPDFResult(cancelled: false, attachmentKey: attachmentKey))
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
                try store.deleteAttachment(attachmentKey: attachmentKey)
                return .success(AttachmentKeyResult(attachmentKey: attachmentKey))
            } catch {
                return reply(for: error)
            }
        }
    }

    static func resolveAttachmentURL(attachmentKey: String) -> Result<URL, SettingsReply> {
        switch openStore() {
        case .reply(let reply):
            return .failure(reply)
        case .store(let store):
            do {
                guard let url = try store.attachmentFileURL(attachmentKey: attachmentKey) else {
                    return .failure(.failure(LocalizedBridgeError(message: "找不到本地附件文件", category: "notFound")))
                }
                return .success(url)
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
                return .success(created)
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
                return .success(RenamedCollectionResult(key: collectionKey, name: name))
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
                try store.deleteCollection(key: collectionKey)
                return .success(DeletedCollectionResult(collectionKey: collectionKey))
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
                return .store(try LibraryStore(vaultRoot: url))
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

private struct DeletedNote: Encodable {
    var noteKey: String
}

private struct ItemKeyResult: Encodable {
    var itemKey: String
}

private struct ImportedPDFResult: Encodable {
    var cancelled: Bool
    var itemKey: String
    var title: String
    var duplicate: Bool
}

private struct AttachedPDFResult: Encodable {
    var cancelled: Bool
    var attachmentKey: String
}

private struct AttachmentKeyResult: Encodable {
    var attachmentKey: String
}

private struct RenamedCollectionResult: Encodable {
    var key: String
    var name: String
}

private struct DeletedCollectionResult: Encodable {
    var collectionKey: String
}
