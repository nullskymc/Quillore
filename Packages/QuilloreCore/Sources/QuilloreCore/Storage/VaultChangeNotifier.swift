import Foundation

/// Darwin notification the app observes after a CLI write.
/// The name matches `Quillore/WebShell/VaultDidChangeCenter.swift`.
public protocol VaultChangeNotifying: Sendable {
    func vaultDidChange()
}

public struct DarwinVaultChangeNotifier: VaultChangeNotifying {
    public static let notificationName = "com.nullskymc.quillore.vaultDidChange"

    public init() {}

    public func vaultDidChange() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(Self.notificationName as CFString),
            nil,
            nil,
            true
        )
    }
}

/// Process-wide notifier used by CLI write commands.
///
/// Tests pass their own ``VaultChangeNotifying`` into index and ``VaultWriteNotice``
/// and never call this shared instance, so unit tests do not post a Darwin notification.
public final class VaultChangeNotifier: VaultChangeNotifying, @unchecked Sendable {
    public static let shared = VaultChangeNotifier()

    private let lock = NSLock()
    private var backend: any VaultChangeNotifying

    public init(backend: any VaultChangeNotifying = DarwinVaultChangeNotifier()) {
        self.backend = backend
    }

    public func vaultDidChange() {
        lock.lock()
        let backend = self.backend
        lock.unlock()
        backend.vaultDidChange()
    }

    public func replaceBackend(_ backend: any VaultChangeNotifying) {
        lock.lock()
        self.backend = backend
        lock.unlock()
    }
}

/// Which CLI commands mutate the vault. Read commands do not post.
public enum VaultCommandKind: String, Sendable, CaseIterable {
    case organize
    case noteSet
    case noteAppend
    case noteGet
    case migrateApply
    case migrateDryRun
    case index
    case list
    case show
    case bib
    case search

    public var writesVault: Bool {
        switch self {
        case .organize, .noteSet, .noteAppend, .migrateApply, .index:
            return true
        case .noteGet, .migrateDryRun, .list, .show, .bib, .search:
            return false
        }
    }
}

public enum VaultWriteNotice {
    /// Posts one notification after a successful write command. Read commands no-op.
    public static func finish(_ kind: VaultCommandKind, notifier: any VaultChangeNotifying) {
        if kind.writesVault {
            notifier.vaultDidChange()
        }
    }
}
