import AppKit
import Foundation
import QuilloreCore

struct SyncStatusSnapshot: Codable, Equatable, Sendable {
    var state: String
    var lastSyncedAt: Double?
    var message: String?
    var conflicts: Int
    var pending: Int
    var phase: String? = nil
    var completed: Int? = nil
    var total: Int? = nil

    static let unconfigured = SyncStatusSnapshot(state: "unconfigured", lastSyncedAt: nil, message: nil, conflicts: 0, pending: 0)
}

/// The only caller of `VaultSync.run` in the app.
/// Timers stay here; `execute` runs pull, files, push, and incremental indexing.
@MainActor
final class BackgroundSync {
    static let shared = BackgroundSync()

    private weak var bridge: QuilloreBridge?
    private var started = false
    private var loop: Task<Void, Never>?
    private var running: Task<SyncStatusSnapshot, Never>?
    private var lastAttempt: Date?
    private var status = SyncStatusSnapshot.unconfigured

    func attach(bridge: QuilloreBridge) {
        self.bridge = bridge
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.foreground()
            }
        }
        loop = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            _ = await self?.perform()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15 * 60 * 1_000_000_000)
                _ = await self?.perform()
            }
        }
    }

    func statusReply() async -> SettingsReply {
        if running == nil {
            await refreshCounts()
        }
        return .success(status)
    }

    func runNow() async -> SettingsReply {
        .success(await perform())
    }

    func refreshCounts() async {
        guard running == nil else { return }
        let gate = await Task.detached { SyncLaunchGate.current() }.value
        guard case .ready(let vault) = gate else {
            publish(SyncStatusSnapshot(
                state: "unconfigured",
                lastSyncedAt: status.lastSyncedAt,
                message: nil,
                conflicts: 0,
                pending: 0
            ))
            return
        }
        let counts = await Task.detached { SyncLaunchGate.counts(vault: vault) }.value
        var next = status
        if next.state == "unconfigured" || next.state == "syncing" {
            next.state = "idle"
        }
        next.conflicts = counts.conflicts
        next.pending = counts.pending
        publish(next)
    }

    private func foreground() async {
        guard let lastAttempt, Date().timeIntervalSince(lastAttempt) >= 5 * 60 else { return }
        _ = await perform()
    }

    private func perform() async -> SyncStatusSnapshot {
        if let running {
            return await running.value
        }
        let task = Task { @MainActor in
            await self.execute()
        }
        running = task
        let value = await task.value
        running = nil
        return value
    }

    private func execute() async -> SyncStatusSnapshot {
        let gate = await Task.detached { SyncLaunchGate.current() }.value
        guard case .ready(let vault) = gate else {
            let idle = SyncStatusSnapshot(state: "unconfigured", lastSyncedAt: status.lastSyncedAt, message: nil, conflicts: 0, pending: 0)
            publish(idle)
            return idle
        }
        lastAttempt = Date()
        publish(SyncStatusSnapshot(
            state: "syncing",
            lastSyncedAt: status.lastSyncedAt,
            message: nil,
            conflicts: status.conflicts,
            pending: status.pending
        ))
        let outcome = await Task.detached {
            await SyncLaunchGate.run(vault: vault) { event in
                let message = SyncProgressText.message(for: event)
                Task { @MainActor in
                    BackgroundSync.shared.noteProgress(
                        message: message,
                        phase: event.phase.rawValue,
                        completed: event.completed,
                        total: event.total
                    )
                }
            }
        }.value
        let counts = await Task.detached { SyncLaunchGate.counts(vault: vault) }.value
        let next: SyncStatusSnapshot
        switch outcome {
        case .synced(let at, let notice, let didWrite):
            if didWrite {
                DarwinVaultChangeNotifier().vaultDidChange()
                Task.detached(priority: .utility) {
                    _ = AutoExportBibRunner.exportAll(vaultRoot: URL(fileURLWithPath: vault, isDirectory: true))
                }
            }
            next = SyncStatusSnapshot(state: "idle", lastSyncedAt: at, message: notice, conflicts: counts.conflicts, pending: counts.pending)
        case .offline:
            next = SyncStatusSnapshot(state: "offline", lastSyncedAt: status.lastSyncedAt, message: "无法连接云存储", conflicts: counts.conflicts, pending: counts.pending)
        case .failed(let message, let didWrite):
            if didWrite {
                DarwinVaultChangeNotifier().vaultDidChange()
                Task.detached(priority: .utility) {
                    _ = AutoExportBibRunner.exportAll(vaultRoot: URL(fileURLWithPath: vault, isDirectory: true))
                }
            }
            next = SyncStatusSnapshot(state: "error", lastSyncedAt: status.lastSyncedAt, message: message, conflicts: counts.conflicts, pending: counts.pending)
        }
        publish(next)
        return next
    }

    fileprivate func noteProgress(message: String, phase: String, completed: Int, total: Int) {
        guard status.state == "syncing" else { return }
        publish(SyncStatusSnapshot(
            state: "syncing",
            lastSyncedAt: status.lastSyncedAt,
            message: message,
            conflicts: status.conflicts,
            pending: status.pending,
            phase: phase,
            completed: completed,
            total: total
        ))
    }

    private func publish(_ next: SyncStatusSnapshot) {
        status = next
        guard let data = try? QuilloreJSON.encode(next),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        bridge?.emit(name: "sync.status", payload: object)
    }
}

private enum SyncProgressText {
    static func message(for event: VaultSyncProgress) -> String {
        switch event.phase {
        case .pullingMetadata:
            return "正在拉取云端元数据"
        case .transferringFiles:
            if event.total > 0 {
                return "正在同步附件 \(event.completed)/\(event.total)"
            }
            return "正在同步附件与笔记"
        case .pushingMetadata:
            return "正在推送云端元数据"
        case .indexing:
            return "正在建索引"
        case .done:
            return "同步完成"
        }
    }
}

private enum SyncLaunchGate {
    enum Gate: Sendable {
        case unconfigured
        case ready(String)
    }

    enum Outcome: Sendable {
        case synced(at: Double, notice: String?, didWrite: Bool)
        case offline
        case failed(String, didWrite: Bool = false)

    }

    static func current() -> Gate {
        guard let path = QuilloreVaultRoot.currentPath() else { return .unconfigured }
        let inspected = VaultInspector.inspect(path)
        guard inspected.exists, inspected.isVault else { return .unconfigured }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        guard let config = try? VaultBlobConfig.load(vaultRoot: root),
              let backend = config.activeBlobBackend,
              !backend.isEmpty,
              backend != "none" else {
            return .unconfigured
        }
        return .ready(path)
    }

    static func counts(vault: String) -> (conflicts: Int, pending: Int) {
        let root = URL(fileURLWithPath: vault, isDirectory: true)
        guard !VaultGuard.isProductionVault(url: root),
              let store = try? LibraryStore.shared(vaultRoot: root),
              let outbox = try? SyncOutbox(database: store.database)
        else { return (0, 0) }
        let conflicts = SyncConflictResolver.count(vaultRoot: root)
        let pending = (try? outbox.pending().count) ?? 0
        return (conflicts, pending)
    }

    static func run(vault: String, progress: @escaping @Sendable (VaultSyncProgress) -> Void) async -> Outcome {
        let root = URL(fileURLWithPath: vault, isDirectory: true)
        let materializer = await AttachmentDownloadCenter.shared.sharedMaterializer(vaultRoot: root)
        do {
            let report = try await VaultSync.run(
                vaultRoot: root,
                options: VaultSyncOptions(),
                dependencies: VaultSyncDependencies(
                    transport: URLSessionHTTPTransport(),
                    keychain: QuilloreCredentials.production(),
                    sleeper: TaskRetrySleeper(),
                    clock: SystemSyncClock(),
                    materializer: materializer
                ),
                progress: progress
            )
            if !report.files.failed.isEmpty {
                return .failed("有附件没有完成传输", didWrite: report.didWrite)
            }
            let notice = report.warnings.isEmpty ? nil : report.warnings.joined(separator: "\n")
            return .synced(at: Date().timeIntervalSince1970 * 1000, notice: notice, didWrite: report.didWrite)
        } catch {
            if isOffline(error) { return .offline }
            if error is SyncCommandError { return .failed("不能写入受保护的文献库") }
            return .failed("同步没有完成：\(describe(error))")
        }
    }

    private static func describe(_ error: Error) -> String {
        let text = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        return String(text.prefix(300))
    }

    private static func isOffline(_ error: Error) -> Bool {
        if error is URLError { return true }
        if case BlobStoreError.unexpectedStatus(_, let status, _) = error {
            return [408, 429, 500, 502, 503, 504].contains(status)
        }
        return SyncExitCode.code(for: error) == 5
    }
}
