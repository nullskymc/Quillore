import Foundation
import LocalAuthentication
import Security

public enum KeychainError: Error, Equatable, Sendable, CustomStringConvertible {
    case keychainStatus(Int)

    public var description: String {
        switch self {
        case .keychainStatus(let status):
            return "Keychain status \(status)"
        }
    }
}

public protocol KeychainStore: Sendable {
    func copyPassword(service: String, account: String) throws -> String?
    /// Inserts a generic password, or replaces the value when that account already exists.
    func setPassword(service: String, account: String, value: String) throws
    /// Removes one generic password. Missing items are not an error.
    func deletePassword(service: String, account: String) throws
}

public final class InMemoryKeychain: KeychainStore, @unchecked Sendable {
    public struct Item: Sendable {
        public var service: String
        public var account: String
        public var value: String

        public init(service: String, account: String, value: String) {
            self.service = service
            self.account = account
            self.value = value
        }
    }

    private let lock = NSLock()
    private var storage: [String: String]

    public init(items: [Item] = []) {
        var storage: [String: String] = [:]
        for item in items {
            storage[Self.storageKey(service: item.service, account: item.account)] = item.value
        }
        self.storage = storage
    }

    public func copyPassword(service: String, account: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[Self.storageKey(service: service, account: account)]
    }

    public func setPassword(service: String, account: String, value: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[Self.storageKey(service: service, account: account)] = value
    }

    public func deletePassword(service: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: Self.storageKey(service: service, account: account))
    }

    private static func storageKey(service: String, account: String) -> String {
        service + "\u{1f}" + account
    }
}

public struct SecurityKeychain: KeychainStore {
    public init() {
        Self.disableKeychainUI
    }

    /// The file-based login keychain ignores `interactionNotAllowed` and shows its ACL prompt
    /// when the item was created by a binary with a different cdhash. Only this process-wide
    /// switch makes such reads fail with `errSecAuthFailed` instead of blocking on the prompt.
    private static let disableKeychainUI: Void = {
        #if os(macOS)
        _ = SecKeychainSetUserInteractionAllowed(false)
        #endif
    }()

    public func copyPassword(service: String, account: String) throws -> String? {
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.keychainStatus(Int(status))
        }
        guard let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public func setPassword(service: String, account: String, value: String) throws {
        let query = Self.lookup(service: service, account: account)
        let data = Data(value.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw KeychainError.keychainStatus(Int(updateStatus))
        }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            let retry = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            guard retry == errSecSuccess else {
                throw KeychainError.keychainStatus(Int(retry))
            }
            return
        }
        guard addStatus == errSecSuccess else {
            throw KeychainError.keychainStatus(Int(addStatus))
        }
    }

    public func deletePassword(service: String, account: String) throws {
        let status = SecItemDelete(Self.lookup(service: service, account: account) as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        throw KeychainError.keychainStatus(Int(status))
    }

    private static func lookup(service: String, account: String) -> [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseAuthenticationContext as String: context,
        ]
    }
}

public enum ZoteroWriteToken {
    public static let hexLength = 32

    public static func generate() -> String {
        var generator = SystemRandomNumberGenerator()
        return generate(using: &generator)
    }

    public static func generate(using generator: inout some RandomNumberGenerator) -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in bytes.indices {
            bytes[index] = UInt8.random(in: .min ... .max, using: &generator)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func isValid(_ token: String) -> Bool {
        token.count == hexLength && token.unicodeScalars.allSatisfy { scalar in
            (scalar >= "0" && scalar <= "9") || (scalar >= "a" && scalar <= "f") || (scalar >= "A" && scalar <= "F")
        }
    }
}

public struct SyncUsageError: Error, Equatable, Sendable, CustomStringConvertible {
    public var message: String

    public init(message: String) {
        self.message = message
    }

    public var description: String { message }
}

public enum SyncExitCode {
    public static func code(for error: Error) -> Int32 {
        switch error {
        case is SyncUsageError:
            return 2
        case LibraryError.vaultUnspecified, LibraryError.invalidArgument, LibraryError.ambiguousCollection:
            return 2
        case LibraryError.vaultNotFound, LibraryError.databaseNotFound, LibraryError.itemNotFound, LibraryError.collectionNotFound:
            return 4
        case SyncCommandError.pathDoesNotExist:
            return 4
        case BlobStoreFactoryError.googleDriveNotSignedIn:
            return 3
        case is BlobStoreFactoryError:
            return 2
        case BlobStoreError.unauthorized:
            return 3
        case BlobStoreError.unexpectedStatus(_, let status, _):
            if status == 401 || status == 403 { return 3 }
            if [408, 429, 500, 502, 503, 504].contains(status) { return 5 }
            return 1
        case is URLError:
            return 5
        default:
            return 1
        }
    }
}

public enum QuilloreJSON {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
