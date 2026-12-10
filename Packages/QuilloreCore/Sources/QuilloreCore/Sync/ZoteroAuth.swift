import Foundation
import LocalAuthentication
import Security

public struct ZoteroCredentials: Sendable, Equatable {
    public let userID: String
    public let apiKey: String

    public init(userID: String, apiKey: String) {
        self.userID = userID
        self.apiKey = apiKey
    }
}

public protocol ZoteroAuthProvider: Sendable {
    func credentials() async throws -> ZoteroCredentials
}

/// Personal API key stored in the Keychain. A future OAuth 1.0a login conforms to
/// `ZoteroAuthProvider` the same way and writes the exchanged key into these accounts.
/// This module does not implement the OAuth handshake.
public protocol PersonalKeyAuthProvider: ZoteroAuthProvider {
    static var keychainService: String { get }
}

extension PersonalKeyAuthProvider {
    public static var keychainService: String { "com.nullskymc.quillore.zotero" }
}

public enum ZoteroAuthError: Error, Equatable, Sendable, CustomStringConvertible {
    case missingKeychainItem(service: String, account: String)
    case keychainStatus(Int)

    public var description: String {
        switch self {
        case .missingKeychainItem(let service, let account):
            return "Missing Keychain item \(service) / \(account)"
        case .keychainStatus(let status) where status == Int(errSecAuthFailed):
            return "Keychain item belongs to another build of Quillore; sign in again from this program"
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

/// Headers and user id shared by a Personal API Key and a future OAuth 1.0a provider.
public struct ZoteroAuthorization: Sendable, Equatable {
    public var userID: String
    public var headers: [String: String]

    public init(userID: String, headers: [String: String]) {
        self.userID = userID
        self.headers = headers
    }
}

extension ZoteroAuthProvider {
    /// `Zotero-API-Version` and `Zotero-API-Key` for one user. The sync engine keeps
    /// building those headers itself; this is the extension point for other clients.
    public func authorization() async throws -> ZoteroAuthorization {
        let credentials = try await credentials()
        return ZoteroAuthorization(
            userID: credentials.userID,
            headers: [
                ZoteroHTTP.apiVersionHeader: ZoteroHTTP.apiVersion,
                ZoteroHTTP.apiKeyHeader: credentials.apiKey,
            ]
        )
    }
}

public struct KeychainPersonalKeyAuthProvider: PersonalKeyAuthProvider {
    public static let userIDAccount = "userID"
    public static let apiKeyAccount = "Zotero-API-Key"
    /// Zotero username for display. The API key stays in `apiKeyAccount` only.
    public static let usernameAccount = "username"
    private let keychain: any KeychainStore

    public init(keychain: any KeychainStore) {
        self.keychain = keychain
    }

    /// Reads `~/.config/quillore/credentials.json`, importing a legacy keychain item once.
    public static func production() -> KeychainPersonalKeyAuthProvider {
        KeychainPersonalKeyAuthProvider(keychain: QuilloreCredentials.production())
    }

    public func credentials() async throws -> ZoteroCredentials {
        let service = Self.keychainService
        guard let userID = try keychain.copyPassword(service: service, account: Self.userIDAccount), !userID.isEmpty else {
            throw ZoteroAuthError.missingKeychainItem(service: service, account: Self.userIDAccount)
        }
        guard let apiKey = try keychain.copyPassword(service: service, account: Self.apiKeyAccount), !apiKey.isEmpty else {
            throw ZoteroAuthError.missingKeychainItem(service: service, account: Self.apiKeyAccount)
        }
        return ZoteroCredentials(userID: userID, apiKey: apiKey)
    }
}

public struct InMemoryPersonalKeyAuthProvider: PersonalKeyAuthProvider {
    private let stored: ZoteroCredentials

    public init(userID: String, apiKey: String) {
        stored = ZoteroCredentials(userID: userID, apiKey: apiKey)
    }

    public func credentials() async throws -> ZoteroCredentials {
        stored
    }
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
        _ = SecKeychainSetUserInteractionAllowed(false)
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
            throw ZoteroAuthError.keychainStatus(Int(status))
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
            throw ZoteroAuthError.keychainStatus(Int(updateStatus))
        }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            let retry = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            guard retry == errSecSuccess else {
                throw ZoteroAuthError.keychainStatus(Int(retry))
            }
            return
        }
        guard addStatus == errSecSuccess else {
            throw ZoteroAuthError.keychainStatus(Int(addStatus))
        }
    }

    public func deletePassword(service: String, account: String) throws {
        let status = SecItemDelete(Self.lookup(service: service, account: account) as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        throw ZoteroAuthError.keychainStatus(Int(status))
    }

    /// Same item class the reader queries, without a UI prompt.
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
