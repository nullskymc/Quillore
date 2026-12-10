import Foundation
import QuilloreCore

/// Item organize and per-note save/delete. Writes run off the main thread.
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

    static func reply(for error: Error) -> SettingsReply {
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

    private static func openStore() -> OpenedLibrary {
        guard let path = QuilloreVaultRoot.currentPath() else {
            return .reply(.failure(LocalizedBridgeError(message: "尚未连接文献库", category: "vault")))
        }
        let inspected = VaultInspector.inspect(path)
        guard inspected.exists, inspected.isVault else {
            return .reply(.failure(LocalizedBridgeError(message: "文献库无效，找不到数据库", category: "vault")))
        }
        do {
            return .store(try LibraryStore(vaultRoot: URL(fileURLWithPath: path, isDirectory: true)))
        } catch {
            return .reply(.failure(LocalizedBridgeError(message: "无法读取文献库", category: "vault")))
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
