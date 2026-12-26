import Foundation

/// Debounces and coalesces background sync requests on the main actor.
///
/// Rapid edits while idle coalesce into a single sync pass after `debounceNanoseconds`.
/// Edits made while a sync pass is already running set `hasPendingSync` so that one
/// follow-up sync pass executes immediately after the active pass succeeds.
@MainActor
public final class DeferredSyncScheduler {
    private let debounceNanoseconds: UInt64
    private let onSyncingChanged: @MainActor (Bool) -> Void
    private let performSync: @MainActor () async -> Bool
    private var scheduledTask: Task<Void, Never>?

    public private(set) var isSyncing = false
    public private(set) var hasPendingSync = false

    public init(
        debounceNanoseconds: UInt64 = 500_000_000,
        onSyncingChanged: @escaping @MainActor (Bool) -> Void = { _ in },
        performSync: @escaping @MainActor () async -> Bool
    ) {
        self.debounceNanoseconds = debounceNanoseconds
        self.onSyncingChanged = onSyncingChanged
        self.performSync = performSync
    }

    /// Schedules a debounced background sync pass, or marks a follow-up pass pending if
    /// a sync is currently running.
    public func schedule() {
        hasPendingSync = true
        guard !isSyncing else { return }
        scheduledTask?.cancel()
        let delay = debounceNanoseconds
        scheduledTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled else { return }
            await self?.runDeferredIfNeeded()
        }
    }

    /// Runs a sync pass immediately, canceling any pending debounce timer. If edits arrive
    /// while the pass is in flight, runs one coalesced follow-up pass per wave after success.
    public func runNow() async {
        guard !isSyncing else { return }
        scheduledTask?.cancel()
        scheduledTask = nil
        isSyncing = true
        onSyncingChanged(true)
        defer {
            isSyncing = false
            onSyncingChanged(false)
        }

        while true {
            hasPendingSync = false
            let succeeded = await performSync()
            if !succeeded || !hasPendingSync {
                break
            }
        }
    }

    /// Cancels any scheduled debounced sync task and clears the pending flag.
    public func cancelPending() {
        scheduledTask?.cancel()
        scheduledTask = nil
        hasPendingSync = false
    }

    private func runDeferredIfNeeded() async {
        scheduledTask = nil
        guard hasPendingSync else { return }
        await runNow()
    }
}
