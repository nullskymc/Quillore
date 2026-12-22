import Foundation

/// Cross-process Darwin notification posted by the CLI after a vault write.
/// The name is exactly `com.nullskymc.quillore.vaultDidChange`.
final class VaultDidChangeCenter: @unchecked Sendable {
    static let darwinName = "com.nullskymc.quillore.vaultDidChange"

    private weak var bridge: QuilloreBridge?
    private var installed = false

    @MainActor
    func start(bridge: QuilloreBridge) {
        self.bridge = bridge
        guard !installed else { return }
        installed = true
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            quilloreVaultDarwinCallback,
            Self.darwinName as CFString,
            nil,
            .deliverImmediately
        )
    }

    fileprivate func fire() {
        let bridge = bridge
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                bridge?.notifyVaultDidChangeFromDarwin()
            }
        }
    }

    deinit {
        guard installed else { return }
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            CFNotificationName(Self.darwinName as CFString),
            nil
        )
    }
}

private func quilloreVaultDarwinCallback(
    _ center: CFNotificationCenter?,
    _ observer: UnsafeMutableRawPointer?,
    _ name: CFNotificationName?,
    _ object: UnsafeRawPointer?,
    _ userInfo: CFDictionary?
) {
    guard let observer else { return }
    let box = Unmanaged<VaultDidChangeCenter>.fromOpaque(observer).takeUnretainedValue()
    box.fire()
}
