import Foundation
import QuilloreCore

/// Forwards onboarding progress onto the main actor without capturing the bridge in a sendable closure.
final class OnboardingProgressRelay: @unchecked Sendable {
    nonisolated(unsafe) weak var bridge: QuilloreBridge?

    func send(phase: String, completed: Int, total: Int) {
        let target = bridge
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                target?.emit(
                    name: "onboarding.progress",
                    payload: [
                        "phase": phase,
                        "completed": completed,
                        "total": total,
                    ]
                )
            }
        }
    }
}

struct OnboardingInspection: Encodable {
    var defaultPath: String
    var locationEmpty: Bool
    var freeBytes: Int64?
}

struct OnboardingLocationChoice: Encodable {
    var cancelled: Bool
    var path: String?
    var empty: Bool
    var freeBytes: Int64?
}

enum OnboardingBridge {
    static func inspect() -> SettingsReply {
        let defaultPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Quillore", isDirectory: true).path
        return .success(OnboardingInspection(
            defaultPath: defaultPath,
            locationEmpty: EmptyLibrary.isAbsentOrEmpty(URL(fileURLWithPath: defaultPath, isDirectory: true)),
            freeBytes: freeBytes(at: defaultPath)
        ))
    }

    static func linkedBacklog() -> SettingsReply {
        guard let vault = QuilloreVaultRoot.currentPath() else {
            return .failure(LocalizedBridgeError(message: "还没有文献库", category: "vault"))
        }
        do {
            return .success(try LinkedAttachmentImporter.backlog(vaultRoot: URL(fileURLWithPath: vault, isDirectory: true)))
        } catch {
            return reply(for: error)
        }
    }

    static func importLinked(folder: String?, progress: @escaping @Sendable (Int, Int) -> Void) -> SettingsReply {
        guard let vault = QuilloreVaultRoot.currentPath() else {
            return .failure(LocalizedBridgeError(message: "还没有文献库", category: "vault"))
        }
        do {
            let report = try LinkedAttachmentImporter.importFiles(
                vaultRoot: URL(fileURLWithPath: vault, isDirectory: true),
                folder: folder.map { URL(fileURLWithPath: $0, isDirectory: true) },
                progress: progress
            )
            return .success(report)
        } catch {
            return reply(for: error)
        }
    }

    static func describeLocation(_ path: String) -> SettingsReply {
        let expanded = QuilloreUserConfigStore.absolutePath(path)
        return .success(OnboardingLocationChoice(
            cancelled: false,
            path: expanded,
            empty: EmptyLibrary.isAbsentOrEmpty(URL(fileURLWithPath: expanded, isDirectory: true)),
            freeBytes: freeBytes(at: expanded)
        ))
    }

    static func createEmpty(path: String) -> SettingsReply {
        do {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
            try EmptyLibrary.create(at: url)
            try remember(url.path)
            return .success(VaultChoiceResult.chosen(VaultInspector.inspect(url.path)))
        } catch {
            return reply(for: error)
        }
    }

    static func openExisting(path: String) -> SettingsReply {
        let snapshot = VaultInspector.inspect(path)
        guard snapshot.isVault else {
            return .failure(LocalizedBridgeError(message: "这不是 Quillore 文献库", category: "vault"))
        }
        do {
            try remember(snapshot.path ?? path)
            return .success(VaultChoiceResult.chosen(VaultInspector.inspect(snapshot.path ?? path)))
        } catch {
            return reply(for: error)
        }
    }

    private static func remember(_ path: String) throws {
        let store = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
        try store.setVaultRoot(path)
    }

    static func freeBytes(at path: String) -> Int64? {
        var url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        let manager = FileManager.default
        while !manager.fileExists(atPath: url.path) {
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { break }
            url = parent
        }
        if let important = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage {
            return important
        }
        if let available = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity {
            return Int64(available)
        }
        return nil
    }

    private static func reply(for error: Error) -> SettingsReply {
        .failure(LocalizedBridgeError(message: userMessage(error), category: "vault"))
    }

    private static func userMessage(_ error: Error) -> String {
        switch error as? ZoteroMigrationError {
        case .vaultNotEmpty, .vaultAlreadyExists:
            return "这个位置已经有内容，请换一个文件夹"
        default:
            let detail = error.localizedDescription
            return detail.isEmpty ? "操作没有完成" : "操作没有完成：\(detail)"
        }
    }
}
