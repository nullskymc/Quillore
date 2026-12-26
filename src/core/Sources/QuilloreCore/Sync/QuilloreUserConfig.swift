import Foundation
import UniformTypeIdentifiers

public enum QuilloreUserConfigError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidDocument

    public var description: String { "配置文件不是 JSON 对象" }
}

/// `~/.config/quillore/config.json`. The directory is injectable so tests never touch the real file.
/// Only `vaultRoot` is written. Other keys already in the file are kept. Secrets do not belong here.
public struct QuilloreUserConfigStore: Sendable {
    public let directory: URL
    public var fileURL: URL { directory.appendingPathComponent("config.json") }

    public init(directory: URL) {
        self.directory = directory
    }

    public static func defaultDirectory() -> URL {
        #if os(macOS)
        let home = FileManager.default.homeDirectoryForCurrentUser
        #else
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        #endif
        return home
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("quillore", isDirectory: true)
    }

    public func vaultRoot() throws -> String? {
        let object = try readObject()
        guard let value = object["vaultRoot"] as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func setVaultRoot(_ path: String) throws {
        var object = try readObject()
        object["vaultRoot"] = Self.absolutePath(path)
        try writeObject(object)
    }

    /// Reads the authoritative user-level PostgreSQL sync endpoint from user config.
    /// Returns `nil` when unset or invalid. Never reads from untrusted vault files.
    public func postgresSyncURL() throws -> String? {
        let object = try readObject()
        guard let value = object["postgresSyncURL"] as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return try? PostgresSyncClient.normalizedEndpointString(trimmed)
    }

    /// Validates and persists (or clears) the user-level PostgreSQL sync endpoint.
    @discardableResult
    public func setPostgresSyncURL(_ url: String?) throws -> String? {
        var object = try readObject()
        let trimmed = url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            object.removeValue(forKey: "postgresSyncURL")
            try writeObject(object)
            return nil
        }
        let normalized = try PostgresSyncClient.normalizedEndpointString(trimmed)
        object["postgresSyncURL"] = normalized
        try writeObject(object)
        return normalized
    }

    /// Resolves the authoritative user-level PostgreSQL sync endpoint.
    /// If unset and `vaultRoot` has a legacy vault `postgresSyncURL` matching the built-in
    /// default (`PostgresSyncDefaults.defaultEndpoint`), silently migrates it into user-level
    /// config. Non-default legacy vault URLs are never auto-adopted.
    public func resolvePostgresSyncURL(vaultRoot: URL) throws -> String? {
        if let saved = try postgresSyncURL() {
            return saved
        }
        if let legacy = VaultBlobConfig.legacyPostgresSyncURL(vaultRoot: vaultRoot),
           PostgresSyncClient.isDefaultEndpoint(legacy) {
            return try setPostgresSyncURL(PostgresSyncDefaults.defaultEndpoint)
        }
        return nil
    }

    /// Returns a non-default legacy vault `postgresSyncURL` that has not been adopted or dismissed
    /// yet, so the UI can prompt the user before trusting it.
    public func pendingLegacyPostgresSyncURL(vaultRoot: URL) throws -> String? {
        if (try postgresSyncURL()) != nil {
            return nil
        }
        guard let legacy = VaultBlobConfig.legacyPostgresSyncURL(vaultRoot: vaultRoot),
              !PostgresSyncClient.isDefaultEndpoint(legacy) else {
            return nil
        }
        let dismissed = try dismissedLegacyPostgresSyncURLs()
        let key = Self.absolutePath(vaultRoot.path)
        if dismissed[key] == legacy {
            return nil
        }
        return legacy
    }

    /// Records that the user chose to ignore the legacy vault `postgresSyncURL` for `vaultRoot`.
    public func dismissLegacyPostgresSyncURL(vaultRoot: URL) throws {
        guard let legacy = VaultBlobConfig.legacyPostgresSyncURL(vaultRoot: vaultRoot) else {
            return
        }
        var object = try readObject()
        var dismissed = (object["dismissedLegacyPostgresSyncURLs"] as? [String: String]) ?? [:]
        dismissed[Self.absolutePath(vaultRoot.path)] = legacy
        object["dismissedLegacyPostgresSyncURLs"] = dismissed
        try writeObject(object)
    }

    private func dismissedLegacyPostgresSyncURLs() throws -> [String: String] {
        let object = try readObject()
        return (object["dismissedLegacyPostgresSyncURLs"] as? [String: String]) ?? [:]
    }

    /// Reads the authoritative user-approved local blob mirror directory for `vaultRoot`.
    /// Returns `nil` when unset or invalid. Never reads from untrusted vault files.
    public func localBlobPath(forVaultRoot vaultRoot: URL) throws -> String? {
        let object = try readObject()
        guard let paths = object["localBlobPaths"] as? [String: String] else { return nil }
        let key = Self.absolutePath(vaultRoot.path)
        guard let raw = paths[key] else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return try? BlobStoreFactory.validateLocalBlobPath(trimmed).path
    }

    /// Validates and persists (or clears) the user-approved local blob mirror directory for `vaultRoot`.
    @discardableResult
    public func setLocalBlobPath(_ path: String?, forVaultRoot vaultRoot: URL) throws -> String? {
        var object = try readObject()
        var paths = (object["localBlobPaths"] as? [String: String]) ?? [:]
        let key = Self.absolutePath(vaultRoot.path)
        let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            if paths.removeValue(forKey: key) != nil {
                if paths.isEmpty {
                    object.removeValue(forKey: "localBlobPaths")
                } else {
                    object["localBlobPaths"] = paths
                }
                try writeObject(object)
            }
            return nil
        }
        let validated = try BlobStoreFactory.validateLocalBlobPath(trimmed)
        let normalized = validated.path
        paths[key] = normalized
        object["localBlobPaths"] = paths
        try writeObject(object)
        return normalized
    }

    /// Returns a legacy vault `localBlobPath` that has not been adopted or dismissed yet,
    /// so the UI can prompt the user before trusting it.
    public func pendingLegacyLocalBlobPath(vaultRoot: URL) throws -> String? {
        if (try localBlobPath(forVaultRoot: vaultRoot)) != nil {
            return nil
        }
        guard let legacy = VaultBlobConfig.legacyLocalBlobPath(vaultRoot: vaultRoot) else {
            return nil
        }
        let dismissed = try dismissedLegacyLocalBlobPaths()
        let key = Self.absolutePath(vaultRoot.path)
        if dismissed[key] == legacy {
            return nil
        }
        return legacy
    }

    /// Records that the user chose to ignore the legacy vault `localBlobPath` for `vaultRoot`.
    public func dismissLegacyLocalBlobPath(vaultRoot: URL) throws {
        guard let legacy = VaultBlobConfig.legacyLocalBlobPath(vaultRoot: vaultRoot) else {
            return
        }
        var object = try readObject()
        var dismissed = (object["dismissedLegacyLocalBlobPaths"] as? [String: String]) ?? [:]
        dismissed[Self.absolutePath(vaultRoot.path)] = legacy
        object["dismissedLegacyLocalBlobPaths"] = dismissed
        try writeObject(object)
    }

    private func dismissedLegacyLocalBlobPaths() throws -> [String: String] {
        let object = try readObject()
        return (object["dismissedLegacyLocalBlobPaths"] as? [String: String]) ?? [:]
    }

    public static func absolutePath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        var standardized = URL(fileURLWithPath: expanded).standardized.path
        if standardized.count > 1, standardized.hasSuffix("/") {
            standardized.removeLast()
        }
        return standardized
    }

    internal func readObject() throws -> [String: Any] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: fileURL.path) else { return [:] }
        let data = try Data(contentsOf: fileURL)
        if data.isEmpty { return [:] }
        let json: Any
        do {
            json = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw QuilloreUserConfigError.invalidDocument
        }
        guard let object = json as? [String: Any] else {
            throw QuilloreUserConfigError.invalidDocument
        }
        return object
    }

    /// Writes a temp file in the same directory, then renames it over `config.json`.
    internal func writeObject(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        if data.last != 0x0A {
            data.append(0x0A)
        }
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".config-\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporary)
            if fileManager.fileExists(atPath: fileURL.path) {
                _ = try fileManager.replaceItemAt(fileURL, withItemAt: temporary)
            } else {
                try fileManager.moveItem(at: temporary, to: fileURL)
            }
        } catch {
            if fileManager.fileExists(atPath: temporary.path) {
                try? fileManager.removeItem(at: temporary)
            }
            throw error
        }
    }

    public func autoExportBibRules() throws -> [AutoExportBibRule] {
        let object = try readObject()
        guard let rawList = object["autoExportBib"] else { return [] }
        let data = try JSONSerialization.data(withJSONObject: rawList)
        return (try? JSONDecoder().decode([AutoExportBibRule].self, from: data)) ?? []
    }

    public func setAutoExportBibRule(_ rule: AutoExportBibRule) throws {
        var rules = try autoExportBibRules()
        var normalized = rule
        normalized.outputPath = Self.absolutePath(rule.outputPath)
        if let idx = rules.firstIndex(where: { $0.collectionKey == normalized.collectionKey }) {
            rules[idx] = normalized
        } else {
            rules.append(normalized)
        }
        try saveAutoExportBibRules(rules)
    }

    public func removeAutoExportBibRule(collectionKey: String) throws {
        var rules = try autoExportBibRules()
        rules.removeAll { $0.collectionKey == collectionKey }
        try saveAutoExportBibRules(rules)
    }

    private func saveAutoExportBibRules(_ rules: [AutoExportBibRule]) throws {
        var object = try readObject()
        if rules.isEmpty {
            object.removeValue(forKey: "autoExportBib")
        } else {
            let data = try JSONEncoder().encode(rules)
            let jsonArray = try JSONSerialization.jsonObject(with: data)
            object["autoExportBib"] = jsonArray
        }
        try writeObject(object)
    }
}

public struct AutoExportBibRule: Codable, Equatable, Sendable {
    public var collectionKey: String
    public var outputPath: String
    public var enabled: Bool

    public init(collectionKey: String, outputPath: String, enabled: Bool = true) {
        self.collectionKey = collectionKey
        self.outputPath = outputPath
        self.enabled = enabled
    }
}

public enum AutoExportBibRunner {
    @discardableResult
    public static func exportAll(
        vaultRoot: URL,
        configDirectory: URL = QuilloreUserConfigStore.defaultDirectory()
    ) -> Int {
        let storeConfig = QuilloreUserConfigStore(directory: configDirectory)
        guard let rules = try? storeConfig.autoExportBibRules(), !rules.isEmpty else { return 0 }
        guard let store = try? LibraryStore.shared(vaultRoot: vaultRoot) else { return 0 }
        var total = 0
        for rule in rules where rule.enabled {
            if let count = try? export(rule: rule, store: store) {
                total += count
            }
        }
        return total
    }

    @discardableResult
    public static func export(rule: AutoExportBibRule, store: LibraryStore) throws -> Int {
        let dest = URL(fileURLWithPath: QuilloreUserConfigStore.absolutePath(rule.outputPath))
        return try BibTeXExporter.exportAtomic(store: store, collectionKey: rule.collectionKey, to: dest)
    }
}

/// Classifies bridge mutation methods by whether they can change exported BibTeX output.
/// Non-BibTeX mutations (reading state, notes, attachments, tags, collection creates/renames)
/// skip auto-export scheduling to avoid redundant full-library SQLite reads and disk writes.
public enum AutoExportBibMutationPolicy: Sendable {
    public static let nonBibTeXMethods: Set<String> = [
        "items.updateState",
        "notes.save",
        "notes.delete",
        "attachments.addLink",
        "attachments.rename",
        "attachments.setPrimary",
        "attachments.delete",
        "tags.rename",
        "tags.delete",
        "collections.create",
        "collections.rename",
    ]

    public static let bibTeXMethods: Set<String> = [
        "items.create",
        "items.update",
        "items.trash",
        "items.restore",
        "items.purge",
        "items.organize",
        "items.batchOrganize",
        "items.ingest",
        "items.refreshMetadata",
        "collections.delete",
    ]

    public static func triggersAutoExport(forMethod method: String) -> Bool {
        !nonBibTeXMethods.contains(method)
    }
}

/// Coalesces BibTeX auto-export triggers per vault onto a single-flight background worker
/// with a trailing debounce window.
///
/// Export I/O runs inside a detached utility task so actor isolation is never held across
/// SQLite reads or atomic file writes, and `@MainActor` callers are never blocked.
public actor AutoExportBibScheduler {
    public static let shared = AutoExportBibScheduler()
    public static let defaultDebounceDelay: Duration = .milliseconds(300)

    public typealias ExportHandler = @Sendable (URL) async -> Void

    private struct VaultState {
        var vaultRoot: URL
        var generation: UInt64 = 0
        var pending: Bool = false
        var running: Bool = false
        var flushRequested: Bool = false
        var debounceTask: Task<Void, Never>?
        var idleWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let debounceDelay: Duration
    private let exportHandler: ExportHandler
    private var states: [String: VaultState] = [:]
    private var totalExportPassCount: Int = 0

    /// Total number of export passes started by this scheduler instance.
    public var exportPassCount: Int {
        totalExportPassCount
    }

    public init(
        debounceDelay: Duration = AutoExportBibScheduler.defaultDebounceDelay,
        configDirectory: URL = QuilloreUserConfigStore.defaultDirectory(),
        exportHandler: ExportHandler? = nil
    ) {
        self.debounceDelay = debounceDelay < .zero ? .zero : debounceDelay
        if let exportHandler {
            self.exportHandler = exportHandler
        } else {
            self.exportHandler = { vaultRoot in
                await Task.detached(priority: .utility) {
                    _ = AutoExportBibRunner.exportAll(vaultRoot: vaultRoot, configDirectory: configDirectory)
                }.value
            }
        }
    }

    /// Schedules a debounced background BibTeX auto-export pass for `vaultRoot`.
    /// Rapid triggers coalesce into a single trailing pass; triggers arriving while a pass is
    /// actively running schedule one trailing pass after the active pass finishes.
    public func schedule(vaultRoot: URL) {
        let key = Self.vaultKey(for: vaultRoot)
        var state = states[key] ?? VaultState(vaultRoot: vaultRoot)
        state.vaultRoot = vaultRoot
        state.pending = true
        state.generation &+= 1

        if state.running {
            states[key] = state
            return
        }

        startDebounce(key: key, state: &state)
        states[key] = state
    }

    /// Cancels any pending (not yet started) debounced export pass for `vaultRoot`,
    /// e.g. when switching vaults.
    public func cancelPending(vaultRoot: URL) {
        let key = Self.vaultKey(for: vaultRoot)
        guard var state = states[key] else { return }

        state.pending = false
        state.flushRequested = false
        state.generation &+= 1
        state.debounceTask?.cancel()
        state.debounceTask = nil

        if !state.running {
            let waiters = state.idleWaiters
            state.idleWaiters.removeAll()
            states.removeValue(forKey: key)
            for waiter in waiters {
                waiter.resume()
            }
        } else {
            states[key] = state
        }
    }

    /// Deterministically flushes pending or in-flight auto-export work, bypassing any remaining
    /// debounce delay and awaiting completion of active and trailing passes.
    public func flush(vaultRoot: URL? = nil) async {
        if let vaultRoot {
            await flushKey(Self.vaultKey(for: vaultRoot))
            return
        }
        let keys = Array(states.keys)
        for key in keys {
            await flushKey(key)
        }
    }

    private func flushKey(_ key: String) async {
        guard var state = states[key], state.pending || state.running else {
            return
        }

        if state.pending && !state.running {
            state.debounceTask?.cancel()
            state.debounceTask = nil
            state.generation &+= 1
            state.running = true
            state.pending = false
            state.flushRequested = true
            states[key] = state
            Task { [weak self] in
                await self?.runLoop(key: key)
            }
        } else if state.running {
            state.flushRequested = true
            states[key] = state
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if var current = states[key], current.pending || current.running {
                current.idleWaiters.append(continuation)
                states[key] = current
            } else {
                continuation.resume()
            }
        }
    }

    private func startDebounce(key: String, state: inout VaultState) {
        state.debounceTask?.cancel()
        state.debounceTask = nil
        let generation = state.generation
        let delay = debounceDelay
        state.debounceTask = Task { [weak self] in
            if delay > .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            await self?.debounceFired(key: key, generation: generation)
        }
    }

    private func debounceFired(key: String, generation: UInt64) async {
        guard var state = states[key] else { return }
        guard state.generation == generation, state.pending, !state.running else { return }

        state.debounceTask = nil
        state.running = true
        state.pending = false
        state.flushRequested = false
        states[key] = state

        await runLoop(key: key)
    }

    private func runLoop(key: String) async {
        while true {
            guard let vaultRoot = states[key]?.vaultRoot else { return }
            totalExportPassCount += 1
            await exportHandler(vaultRoot)

            guard var state = states[key] else { return }
            if state.pending {
                if state.flushRequested || !state.idleWaiters.isEmpty || debounceDelay == .zero {
                    state.pending = false
                    state.flushRequested = false
                    states[key] = state
                    continue
                }

                state.running = false
                startDebounce(key: key, state: &state)
                states[key] = state
                return
            }

            state.running = false
            state.flushRequested = false
            let waiters = state.idleWaiters
            state.idleWaiters.removeAll()
            states.removeValue(forKey: key)
            for waiter in waiters {
                waiter.resume()
            }
            return
        }
    }

    private static func vaultKey(for vaultRoot: URL) -> String {
        vaultRoot.standardizedFileURL.path
    }
}

public struct VaultSnapshot: Codable, Equatable, Sendable {
    public var path: String?
    public var exists: Bool
    public var isVault: Bool
    public var cachePolicy: String?
    public var activeBlobBackend: String?

    public init(path: String?, exists: Bool, isVault: Bool, cachePolicy: String?, activeBlobBackend: String?) {
        self.path = path
        self.exists = exists
        self.isVault = isVault
        self.cachePolicy = cachePolicy
        self.activeBlobBackend = activeBlobBackend
    }

    public static let unset = VaultSnapshot(path: nil, exists: false, isVault: false, cachePolicy: nil, activeBlobBackend: nil)
}

/// Read-only look at a vault root. A Quillore vault has `.quillore/library.sqlite`.
/// `cachePolicy` and `activeBlobBackend` come from `.quillore/config.json` and are not modified.
public enum VaultInspector {
    public static func inspect(_ root: String?) -> VaultSnapshot {
        guard let root else { return .unset }
        let trimmed = root.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unset }
        let path = QuilloreUserConfigStore.absolutePath(trimmed)
        let rootURL = URL(fileURLWithPath: path, isDirectory: true)
        let exists = FileManager.default.fileExists(atPath: path)
        let quillore = rootURL.appendingPathComponent(".quillore", isDirectory: true)
        let database = quillore.appendingPathComponent("library.sqlite")
        let isVault = FileManager.default.fileExists(atPath: database.path)
        var cachePolicy: String?
        var activeBlobBackend: String?
        let configURL = quillore.appendingPathComponent("config.json")
        if let data = try? Data(contentsOf: configURL),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let value = object["cachePolicy"] as? String {
                let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedValue.isEmpty { cachePolicy = trimmedValue }
            }
            if let value = object["activeBlobBackend"] as? String {
                let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedValue.isEmpty { activeBlobBackend = trimmedValue }
            }
        }
        return VaultSnapshot(
            path: path,
            exists: exists,
            isVault: isVault,
            cachePolicy: cachePolicy,
            activeBlobBackend: activeBlobBackend
        )
    }
}

/// Result of the folder panel. Cancellation is only `{ "cancelled": true }`.
public struct VaultChoiceResult: Equatable, Sendable {
    public var cancelled: Bool
    public var vault: VaultSnapshot?

    public init(cancelled: Bool, vault: VaultSnapshot?) {
        self.cancelled = cancelled
        self.vault = vault
    }

    public static let cancelledChoice = VaultChoiceResult(cancelled: true, vault: nil)

    public static func chosen(_ vault: VaultSnapshot) -> VaultChoiceResult {
        VaultChoiceResult(cancelled: false, vault: vault)
    }
}

extension VaultChoiceResult: Encodable {
    private enum CodingKeys: String, CodingKey {
        case cancelled
        case path
        case exists
        case isVault
        case cachePolicy
        case activeBlobBackend
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(cancelled, forKey: .cancelled)
        guard !cancelled, let vault else { return }
        if let path = vault.path {
            try container.encode(path, forKey: .path)
        } else {
            try container.encodeNil(forKey: .path)
        }
        try container.encode(vault.exists, forKey: .exists)
        try container.encode(vault.isVault, forKey: .isVault)
        if let cachePolicy = vault.cachePolicy {
            try container.encode(cachePolicy, forKey: .cachePolicy)
        } else {
            try container.encodeNil(forKey: .cachePolicy)
        }
        if let activeBlobBackend = vault.activeBlobBackend {
            try container.encode(activeBlobBackend, forKey: .activeBlobBackend)
        } else {
            try container.encodeNil(forKey: .activeBlobBackend)
        }
    }
}

public enum ExternalURLPolicy {
    public static let allowedHosts: Set<String> = [
        "arxiv.org",
        "doi.org",
        "drive.google.com",
    ]

    /// `https` only, exact host match, no userinfo.
    public static func allowedURL(_ string: String) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host?.lowercased(),
              allowedHosts.contains(host),
              let url = components.url
        else { return nil }
        return url
    }

    /// General web link policy: `http` or `https` only, non-empty host, no userinfo.
    public static func webURL(_ string: String) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host,
              !host.isEmpty,
              let url = components.url
        else { return nil }
        return url
    }

    /// General web link policy for an already-parsed URL.
    public static func webURL(_ url: URL) -> URL? {
        webURL(url.absoluteString)
    }

    /// External link activation policy for WebView link clicks: allows validated `http`/`https`
    /// URLs and non-empty `mailto:` URLs, blocking `file://` and arbitrary custom schemes.
    public static func linkActivatedURL(_ url: URL) -> URL? {
        if let safeWebURL = webURL(url) {
            return safeWebURL
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "mailto" else {
            return nil
        }
        let hasRecipient = !components.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasQuery = !(components.queryItems ?? []).isEmpty
        guard hasRecipient || hasQuery else { return nil }
        return components.url
    }
}

/// Classifies local attachment files before external launch so executable bundles,
/// installers, disk images, and scripts are revealed in Finder instead of executed.
public enum SafeFileOpenPolicy {
    public static let unsafeExtensions: Set<String> = [
        "app",
        "command",
        "sh",
        "scpt",
        "scptd",
        "applescript",
        "workflow",
        "action",
        "pkg",
        "mpkg",
        "terminal",
        "dmg",
        "iso",
        "img",
        "sparseimage",
        "sparsebundle",
        "zsh",
        "bash",
        "csh",
        "tcsh",
        "fish",
        "ksh",
        "py",
        "rb",
        "pl",
        "php",
        "jar",
        "jnlp",
        "tool",
        "out",
        "run",
        "bin",
        "osax",
        "prefpane",
        "qlgenerator",
        "kext",
        "plugin",
        "bundle",
        "xpc",
        "appex",
        "inetloc",
        "webloc",
        "fileloc",
        "exe",
        "bat",
        "cmd",
        "msi",
        "vbs",
        "ps1",
        "scr",
        "com",
    ]

    /// Returns `true` when `fileURL` should be revealed in Finder rather than opened directly.
    public static func shouldRevealInsteadOfOpen(_ fileURL: URL) -> Bool {
        let resolvedURL = fileURL.resolvingSymlinksInPath()
        let candidates = resolvedURL.path == fileURL.path ? [fileURL] : [fileURL, resolvedURL]

        for candidate in candidates {
            let ext = candidate.pathExtension.lowercased()
            if !ext.isEmpty {
                if unsafeExtensions.contains(ext) {
                    return true
                }
                if let typeFromExt = UTType(filenameExtension: ext),
                   isUnsafeType(typeFromExt) {
                    return true
                }
            }

            if isUnsafeOnDisk(candidate, pathExtension: ext) {
                return true
            }
        }

        return false
    }

    public static func isUnsafeType(_ type: UTType) -> Bool {
        if type.conforms(to: .executable)
            || type.conforms(to: .application)
            || type.conforms(to: .script) {
            return true
        }
        if let diskImage = UTType("public.disk-image"), type.conforms(to: diskImage) {
            return true
        }
        if let installerPkg = UTType("com.apple.installer-package-archive"), type.conforms(to: installerPkg) {
            return true
        }
        return false
    }

    private static func isUnsafeOnDisk(_ fileURL: URL, pathExtension: String) -> Bool {
        #if os(macOS)
        let keys: Set<URLResourceKey> = [.contentTypeKey, .isApplicationKey, .isDirectoryKey, .isExecutableKey]
        #else
        let keys: Set<URLResourceKey> = [.contentTypeKey, .isDirectoryKey, .isExecutableKey]
        #endif

        guard let values = try? fileURL.resourceValues(forKeys: keys) else {
            return false
        }
        #if os(macOS)
        if values.isApplication == true {
            return true
        }
        #endif
        if let contentType = values.contentType, isUnsafeType(contentType) {
            return true
        }
        if pathExtension.isEmpty && values.isDirectory != true && values.isExecutable == true {
            return true
        }
        return false
    }
}
