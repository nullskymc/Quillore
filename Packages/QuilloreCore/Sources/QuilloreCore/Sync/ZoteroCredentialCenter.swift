import Foundation

public enum ZoteroAPIKeyFormat {
    public static let length = 24

    public static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Zotero personal keys are 24 ASCII letters or digits.
    public static func isValid(_ key: String) -> Bool {
        guard key.count == length else { return false }
        return key.unicodeScalars.allSatisfy { scalar in
            (scalar >= "0" && scalar <= "9") || (scalar >= "A" && scalar <= "Z") || (scalar >= "a" && scalar <= "z")
        }
    }

    /// Last four characters stay visible. The rest of the key is not returned.
    public static func mask(_ key: String) -> String {
        let visible = key.count >= 4 ? String(key.suffix(4)) : ""
        return String(repeating: "•", count: 8) + visible
    }
}

public enum ZoteroCredentialError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidFormat
    case invalidKey
    case insufficientAccess
    case rateLimited(retryAfterSeconds: Int?)
    case network
    case unexpected(String)

    public var category: String {
        switch self {
        case .invalidFormat: return "invalidFormat"
        case .invalidKey: return "invalidKey"
        case .insufficientAccess: return "insufficientAccess"
        case .rateLimited: return "rateLimited"
        case .network: return "network"
        case .unexpected: return "unexpected"
        }
    }

    /// CLI exit codes: 2 usage, 3 authentication, 5 network, 1 anything else.
    public var exitCode: Int32 {
        switch self {
        case .invalidFormat:
            return 2
        case .invalidKey, .insufficientAccess:
            return 3
        case .rateLimited, .network:
            return 5
        case .unexpected:
            return 1
        }
    }

    public var message: String {
        switch self {
        case .invalidFormat:
            return "API Key 格式不正确，应为 24 位字母或数字。"
        case .invalidKey:
            return "Key 无效或已被撤销"
        case .insufficientAccess:
            return "该 Key 无权访问个人文献库"
        case .rateLimited(let seconds):
            if let seconds, seconds > 0 {
                return "Zotero 暂时限制了请求，请在 \(seconds) 秒后重试"
            }
            return "Zotero 暂时不可用，请稍后重试"
        case .network:
            return "无法连接 Zotero"
        case .unexpected(let detail):
            return detail
        }
    }

    public var description: String { message }
}

public struct ZoteroLibraryAccess: Codable, Equatable, Sendable {
    public var library: Bool
    public var files: Bool
    public var notes: Bool
    public var write: Bool

    public init(library: Bool, files: Bool, notes: Bool, write: Bool) {
        self.library = library
        self.files = files
        self.notes = notes
        self.write = write
    }
}

/// What the app and CLI may show. The API key itself is never a field.
public struct ZoteroAccountSnapshot: Equatable, Sendable {
    public var connected: Bool
    public var userID: String?
    public var username: String?
    public var displayName: String?
    public var maskedKey: String?
    public var permissions: ZoteroLibraryAccess?
    public var warnings: [String]?

    public init(
        connected: Bool,
        userID: String? = nil,
        username: String? = nil,
        displayName: String? = nil,
        maskedKey: String? = nil,
        permissions: ZoteroLibraryAccess? = nil,
        warnings: [String]? = nil
    ) {
        self.connected = connected
        self.userID = userID
        self.username = username
        self.displayName = displayName
        self.maskedKey = maskedKey
        self.permissions = permissions
        self.warnings = warnings
    }

    public static let disconnected = ZoteroAccountSnapshot(connected: false)
}

extension ZoteroAccountSnapshot: Codable {
    private enum CodingKeys: String, CodingKey {
        case connected
        case userID
        case username
        case displayName
        case maskedKey
        case permissions
        case warnings
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(connected, forKey: .connected)
        try container.encodeIfPresent(userID, forKey: .userID)
        try container.encodeIfPresent(username, forKey: .username)
        try container.encodeIfPresent(displayName, forKey: .displayName)
        try container.encodeIfPresent(maskedKey, forKey: .maskedKey)
        try container.encodeIfPresent(permissions, forKey: .permissions)
        try container.encodeIfPresent(warnings, forKey: .warnings)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        connected = try container.decode(Bool.self, forKey: .connected)
        userID = try container.decodeIfPresent(String.self, forKey: .userID)
        username = try container.decodeIfPresent(String.self, forKey: .username)
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
        maskedKey = try container.decodeIfPresent(String.self, forKey: .maskedKey)
        permissions = try container.decodeIfPresent(ZoteroLibraryAccess.self, forKey: .permissions)
        warnings = try container.decodeIfPresent([String].self, forKey: .warnings)
    }
}

public enum QuilloreJSON {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}

/// Validates a Zotero personal API key and stores it in the injected credential store.
///
/// Pass an in-memory store and a mock transport in tests. `production()` reads
/// `~/.config/quillore/credentials.json` and may import a legacy keychain item once.
public struct ZoteroCredentialCenter: Sendable {
    public static let defaultKeyURL = URL(string: "https://api.zotero.org/keys/current")!

    public static let writeWarning = "无法双向同步修改"
    public static let notesWarning = "无法同步笔记"
    public static let filesWarning = "无法读取 Zotero 存储的附件"

    private let keychain: any KeychainStore
    private let service: String
    private let transport: any HTTPTransport
    private let keyURL: URL

    public init(keychain: any KeychainStore, service: String = KeychainPersonalKeyAuthProvider.keychainService, transport: any HTTPTransport, keyURL: URL = ZoteroCredentialCenter.defaultKeyURL) {
        self.keychain = keychain
        self.service = service
        self.transport = transport
        self.keyURL = keyURL
    }

    public static func production() -> ZoteroCredentialCenter {
        ZoteroCredentialCenter(keychain: QuilloreCredentials.production(), transport: URLSessionHTTPTransport())
    }

    /// Keychain account written when a key is saved. `status()` reads this and does not call Zotero.
    public static let permissionsAccount = "permissions"

    public func status() throws -> ZoteroAccountSnapshot {
        let userID = try read(KeychainPersonalKeyAuthProvider.userIDAccount)
        let apiKey = try read(KeychainPersonalKeyAuthProvider.apiKeyAccount)
        guard let userID, !userID.isEmpty, let apiKey, !apiKey.isEmpty else {
            return .disconnected
        }
        let username = try read(KeychainPersonalKeyAuthProvider.usernameAccount)
        let permissions = try storedPermissions()
        return ZoteroAccountSnapshot(
            connected: true,
            userID: userID,
            username: blankToNil(username),
            maskedKey: ZoteroAPIKeyFormat.mask(apiKey),
            permissions: permissions,
            warnings: permissions.map(Self.warnings(for:))
        )
    }

    /// Checks the key with Zotero. Nothing is written when this throws.
    public func verify(apiKey: String) async throws -> ZoteroAccountSnapshot {
        let key = ZoteroAPIKeyFormat.normalize(apiKey)
        guard ZoteroAPIKeyFormat.isValid(key) else {
            throw ZoteroCredentialError.invalidFormat
        }
        let response: HTTPResponse
        do {
            response = try await transport.send(HTTPRequest(
                method: "GET",
                url: keyURL,
                headers: [
                    ZoteroHTTP.apiVersionHeader: ZoteroHTTP.apiVersion,
                    ZoteroHTTP.apiKeyHeader: key,
                ]
            ))
        } catch let error as ZoteroCredentialError {
            throw error
        } catch is CancellationError {
            throw ZoteroCredentialError.network
        } catch {
            throw ZoteroCredentialError.network
        }
        var snapshot = try interpret(response)
        snapshot.maskedKey = ZoteroAPIKeyFormat.mask(key)
        return snapshot
    }

    /// Verifies, then writes `userID`, `Zotero-API-Key`, and `username`.
    public func verifyAndSave(apiKey: String) async throws -> ZoteroAccountSnapshot {
        let key = ZoteroAPIKeyFormat.normalize(apiKey)
        let snapshot = try await verify(apiKey: key)
        guard let userID = snapshot.userID, !userID.isEmpty else {
            throw ZoteroCredentialError.unexpected("Zotero 没有返回 userID")
        }
        try write(account: KeychainPersonalKeyAuthProvider.userIDAccount, value: userID)
        try write(account: KeychainPersonalKeyAuthProvider.apiKeyAccount, value: key)
        if let username = snapshot.username, !username.isEmpty {
            try write(account: KeychainPersonalKeyAuthProvider.usernameAccount, value: username)
        } else {
            try remove(KeychainPersonalKeyAuthProvider.usernameAccount)
        }
        if let permissions = snapshot.permissions {
            let data = try QuilloreJSON.encode(permissions)
            try write(account: Self.permissionsAccount, value: String(decoding: data, as: UTF8.self))
        } else {
            try remove(Self.permissionsAccount)
        }
        return snapshot
    }

    /// Local status, or a fresh `keys/current` check when a key is already saved.
    /// Does not delete the key when Zotero rejects it.
    public func verifyStored() async throws -> ZoteroAccountSnapshot {
        let current = try status()
        guard current.connected else { return current }
        guard let apiKey = try read(KeychainPersonalKeyAuthProvider.apiKeyAccount), !apiKey.isEmpty else {
            return .disconnected
        }
        return try await verifyAndSave(apiKey: apiKey)
    }

    /// Deletes the local keychain items. Does not call `DELETE /keys/current`.
    public func disconnect() throws {
        try remove(KeychainPersonalKeyAuthProvider.userIDAccount)
        try remove(KeychainPersonalKeyAuthProvider.apiKeyAccount)
        try remove(KeychainPersonalKeyAuthProvider.usernameAccount)
        try remove(Self.permissionsAccount)
    }

    private func interpret(_ response: HTTPResponse) throws -> ZoteroAccountSnapshot {
        switch response.statusCode {
        case 200 ... 299:
            return try parseKey(response.body)
        case 401, 403:
            throw ZoteroCredentialError.invalidKey
        case 429, 503:
            throw ZoteroCredentialError.rateLimited(retryAfterSeconds: retryDelay(response))
        default:
            throw ZoteroCredentialError.unexpected("Zotero 返回了无法处理的响应（HTTP \(response.statusCode)）")
        }
    }

    private func parseKey(_ body: Data) throws -> ZoteroAccountSnapshot {
        let json = try? JSONSerialization.jsonObject(with: body)
        guard let object = json as? [String: Any] else {
            throw ZoteroCredentialError.unexpected("Zotero 返回了无法处理的响应")
        }
        guard let userID = stringField(object["userID"]) else {
            throw ZoteroCredentialError.unexpected("Zotero 返回了无法处理的响应")
        }
        let user = (object["access"] as? [String: Any])?["user"] as? [String: Any]
        let library = boolField(user?["library"])
        guard library else {
            throw ZoteroCredentialError.insufficientAccess
        }
        let files = boolField(user?["files"])
        let notes = boolField(user?["notes"])
        let write = boolField(user?["write"])
        let access = ZoteroLibraryAccess(library: library, files: files, notes: notes, write: write)
        return ZoteroAccountSnapshot(
            connected: true,
            userID: userID,
            username: stringField(object["username"]),
            displayName: stringField(object["displayName"]),
            permissions: access,
            warnings: Self.warnings(for: access)
        )
    }

    private static func warnings(for access: ZoteroLibraryAccess) -> [String] {
        var warnings: [String] = []
        if !access.write { warnings.append(writeWarning) }
        if !access.notes { warnings.append(notesWarning) }
        if !access.files { warnings.append(filesWarning) }
        return warnings
    }

    private func storedPermissions() throws -> ZoteroLibraryAccess? {
        guard let raw = try read(Self.permissionsAccount), let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ZoteroLibraryAccess.self, from: data)
    }

    private func retryDelay(_ response: HTTPResponse) -> Int? {
        if let retry = response.intHeader(ZoteroHTTP.retryAfter), retry > 0 { return retry }
        if let backoff = response.intHeader(ZoteroHTTP.backoff), backoff > 0 { return backoff }
        return nil
    }

    private func stringField(_ value: Any?) -> String? {
        switch value {
        case let string as String:
            return blankToNil(string.trimmingCharacters(in: .whitespacesAndNewlines))
        case let number as NSNumber:
            // JSON booleans are NSNumber too. Only numeric user IDs become strings.
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            return number.stringValue
        default:
            return nil
        }
    }

    private func boolField(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            return false
        }
        return number.boolValue
    }

    private func blankToNil(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private func read(_ account: String) throws -> String? {
        do {
            return try keychain.copyPassword(service: service, account: account)
        } catch let error as ZoteroAuthError {
            throw ZoteroCredentialError.unexpected(Self.keychainMessage(error))
        } catch {
            throw ZoteroCredentialError.unexpected("无法访问本机凭据")
        }
    }

    private func write(account: String, value: String) throws {
        do {
            try keychain.setPassword(service: service, account: account, value: value)
        } catch let error as ZoteroAuthError {
            throw ZoteroCredentialError.unexpected(Self.keychainMessage(error))
        } catch {
            throw ZoteroCredentialError.unexpected("无法访问本机凭据")
        }
    }

    private func remove(_ account: String) throws {
        do {
            try keychain.deletePassword(service: service, account: account)
        } catch let error as ZoteroAuthError {
            throw ZoteroCredentialError.unexpected(Self.keychainMessage(error))
        } catch {
            throw ZoteroCredentialError.unexpected("无法访问本机凭据")
        }
    }

    private static func keychainMessage(_ error: ZoteroAuthError) -> String {
        switch error {
        case .keychainStatus(let status):
            return "无法访问本机凭据（状态 \(status)）"
        case .missingKeychainItem:
            return "无法访问本机凭据"
        }
    }
}
