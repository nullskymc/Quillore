import Darwin
import Foundation

public enum FileCredentialStoreError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidDocument(String)
    case io(String)

    public var description: String {
        switch self {
        case .invalidDocument(let path):
            return "凭据文件不是有效的 JSON：\(path)"
        case .io(let message):
            return message
        }
    }
}

/// `~/.config/quillore/credentials.json`, shared by Quillore.app and the `quillore` CLI.
///
/// Layout: `{"version": 1, "services": {"<service>": {"<account>": "<value>"}}}`.
/// The directory is `0700` and the file `0600`; looser modes are tightened on every access.
/// Writes take an advisory `flock` on a sibling lock file so the app and the CLI can write
/// concurrently, then replace the file with an atomic rename.
public struct FileCredentialStore: KeychainStore {
    public static let fileName = "credentials.json"
    public static let formatVersion = 1

    public let directory: URL
    public var fileURL: URL { directory.appendingPathComponent(Self.fileName) }
    private var lockURL: URL { directory.appendingPathComponent(".credentials.lock") }

    private static let processLock = NSLock()

    public init(directory: URL) {
        self.directory = directory
    }

    public static func defaultDirectory() -> URL {
        QuilloreUserConfigStore.defaultDirectory()
    }

    public func copyPassword(service: String, account: String) throws -> String? {
        try withLock {
            let services = try readServices()
            guard let value = services[service]?[account], !value.isEmpty else { return nil }
            return value
        }
    }

    public func setPassword(service: String, account: String, value: String) throws {
        try withLock {
            var services = try readServices()
            services[service, default: [:]][account] = value
            try writeServices(services)
        }
    }

    public func deletePassword(service: String, account: String) throws {
        try withLock {
            var services = try readServices()
            guard services[service]?[account] != nil else { return }
            services[service]?.removeValue(forKey: account)
            if services[service]?.isEmpty == true {
                services.removeValue(forKey: service)
            }
            try writeServices(services)
        }
    }

    // MARK: - File access

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        Self.processLock.lock()
        defer { Self.processLock.unlock() }
        try ensureDirectory()
        let descriptor = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw FileCredentialStoreError.io("无法打开凭据锁文件：\(String(cString: strerror(errno)))")
        }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else {
            throw FileCredentialStoreError.io("无法锁定凭据文件：\(String(cString: strerror(errno)))")
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    private func ensureDirectory() throws {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        if manager.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw FileCredentialStoreError.io("凭据目录不是文件夹：\(directory.path)")
            }
        } else {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        tighten(directory.path, to: 0o700)
    }

    private func readServices() throws -> [String: [String: String]] {
        let path = fileURL.path
        guard FileManager.default.fileExists(atPath: path) else { return [:] }
        tighten(path, to: 0o600)
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw FileCredentialStoreError.io("无法读取凭据文件：\(path)")
        }
        if data.isEmpty { return [:] }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FileCredentialStoreError.invalidDocument(path)
        }
        guard let rawServices = object["services"] else { return [:] }
        guard let services = rawServices as? [String: Any] else {
            throw FileCredentialStoreError.invalidDocument(path)
        }
        var result: [String: [String: String]] = [:]
        for (service, rawAccounts) in services {
            guard let accounts = rawAccounts as? [String: Any] else { continue }
            var values: [String: String] = [:]
            for (account, value) in accounts {
                if let text = value as? String { values[account] = text }
            }
            if !values.isEmpty { result[service] = values }
        }
        return result
    }

    private func writeServices(_ services: [String: [String: String]]) throws {
        let object: [String: Any] = ["version": Self.formatVersion, "services": services]
        var data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        let temporary = directory.appendingPathComponent(".credentials-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw FileCredentialStoreError.io("无法写入凭据文件：\(String(cString: strerror(errno)))")
        }
        var written = 0
        let ok = data.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return true }
            while written < buffer.count {
                let result = write(descriptor, base + written, buffer.count - written)
                if result < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                written += result
            }
            return fsync(descriptor) == 0
        }
        close(descriptor)
        guard ok else {
            unlink(temporary.path)
            throw FileCredentialStoreError.io("无法写入凭据文件：\(String(cString: strerror(errno)))")
        }
        guard rename(temporary.path, fileURL.path) == 0 else {
            let message = String(cString: strerror(errno))
            unlink(temporary.path)
            throw FileCredentialStoreError.io("无法替换凭据文件：\(message)")
        }
    }

    private func tighten(_ path: String, to mode: mode_t) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        if info.st_mode & 0o777 != mode {
            chmod(path, mode)
        }
    }
}

/// Reads `credentials.json`; when an account is absent there, imports it once from the
/// legacy login-keychain item written by earlier builds. Deletes clear both places so a
/// logout is not undone by the next import.
public struct MigratingCredentialStore: KeychainStore {
    public let primary: FileCredentialStore
    public let legacy: any KeychainStore

    public init(primary: FileCredentialStore, legacy: any KeychainStore) {
        self.primary = primary
        self.legacy = legacy
    }

    public func copyPassword(service: String, account: String) throws -> String? {
        if let value = try primary.copyPassword(service: service, account: account) {
            return value
        }
        guard let imported = try? legacy.copyPassword(service: service, account: account), !imported.isEmpty else {
            return nil
        }
        try primary.setPassword(service: service, account: account, value: imported)
        return imported
    }

    public func setPassword(service: String, account: String, value: String) throws {
        try primary.setPassword(service: service, account: account, value: value)
    }

    public func deletePassword(service: String, account: String) throws {
        try primary.deletePassword(service: service, account: account)
        try? legacy.deletePassword(service: service, account: account)
    }
}

public enum QuilloreCredentials {
    /// The store every production code path uses.
    public static func production() -> any KeychainStore {
        MigratingCredentialStore(
            primary: FileCredentialStore(directory: FileCredentialStore.defaultDirectory()),
            legacy: SecurityKeychain()
        )
    }
}
