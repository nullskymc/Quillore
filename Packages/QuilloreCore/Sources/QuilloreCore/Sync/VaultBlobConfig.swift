import Foundation

/// Blob and cache settings stored in `<vault>/.quillore/config.json`.
///
/// `load` / `save` keep JSON keys this struct does not model. Secrets never belong in this file.
public struct VaultBlobConfig: Codable, Equatable, Sendable {
    public var activeBlobBackend: String?
    public var cachePolicy: String
    public var maxCacheGB: Double
    public var localBlobPath: String?
    public var postgresSyncURL: String?

    private var additional: [String: VaultJSONValue]

    public init(
        activeBlobBackend: String? = nil,
        cachePolicy: String = "full",
        maxCacheGB: Double = 10,
        localBlobPath: String? = nil,
        postgresSyncURL: String? = nil
    ) {
        self.activeBlobBackend = Self.normalizedBackend(activeBlobBackend)
        self.cachePolicy = cachePolicy.isEmpty ? "full" : cachePolicy
        self.maxCacheGB = maxCacheGB
        self.localBlobPath = localBlobPath
        self.postgresSyncURL = Self.normalizedBackend(postgresSyncURL)
        self.additional = [:]
    }

    public var isOnDemand: Bool { cachePolicy == "on_demand" }

    public static func load(vaultRoot: URL) throws -> VaultBlobConfig {
        let url = VaultLayout(root: vaultRoot).configURL
        guard FileManager.default.fileExists(atPath: url.storagePath) else {
            return VaultBlobConfig()
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else {
            throw VaultBlobConfigError.invalidConfig("config.json is empty")
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw VaultBlobConfigError.invalidConfig("config.json is not JSON")
        }
        guard let object = parsed as? [String: Any] else {
            throw VaultBlobConfigError.invalidConfig("config.json must be an object")
        }
        return try decode(object)
    }

    public func save(vaultRoot: URL) throws {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        let url = VaultLayout(root: vaultRoot).configURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var object: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: url.storagePath),
           let existingData = try? Data(contentsOf: url),
           let existing = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any] {
            object = existing
        }
        for (key, value) in additional where !Self.managedKeys.contains(key) {
            object[key] = value.foundationObject
        }
        if let activeBlobBackend, !activeBlobBackend.isEmpty {
            object["activeBlobBackend"] = activeBlobBackend
        } else {
            object.removeValue(forKey: "activeBlobBackend")
        }
        object["cachePolicy"] = cachePolicy
        object["maxCacheGB"] = maxCacheGB
        if let localBlobPath {
            object["localBlobPath"] = localBlobPath
        } else {
            object.removeValue(forKey: "localBlobPath")
        }
        if let postgresSyncURL, !postgresSyncURL.isEmpty {
            object["postgresSyncURL"] = postgresSyncURL
        } else {
            object.removeValue(forKey: "postgresSyncURL")
        }
        var data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        data.append(0x0A)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".config.\(UUID().uuidString).json")
        do {
            try data.write(to: temporary, options: .atomic)
            if FileManager.default.fileExists(atPath: url.storagePath) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private static let managedKeys: Set<String> = [
        "activeBlobBackend", "cachePolicy", "maxCacheGB", "localBlobPath", "postgresSyncURL",
    ]

    private static func decode(_ object: [String: Any]) throws -> VaultBlobConfig {
        let backend = try optionalString(object["activeBlobBackend"], key: "activeBlobBackend")
        let policy = try optionalString(object["cachePolicy"], key: "cachePolicy") ?? "full"
        let cache: Double
        if object.keys.contains("maxCacheGB"), !(object["maxCacheGB"] is NSNull) {
            guard let number = object["maxCacheGB"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
                throw VaultBlobConfigError.invalidConfig("maxCacheGB must be a number")
            }
            cache = number.doubleValue
        } else {
            cache = 10
        }
        let local = try optionalString(object["localBlobPath"], key: "localBlobPath")
        let pgURL = try optionalString(object["postgresSyncURL"], key: "postgresSyncURL")
        var config = VaultBlobConfig(
            activeBlobBackend: backend,
            cachePolicy: policy.isEmpty ? "full" : policy,
            maxCacheGB: cache,
            localBlobPath: local,
            postgresSyncURL: pgURL
        )
        var extra: [String: VaultJSONValue] = [:]
        for (key, value) in object where !managedKeys.contains(key) {
            extra[key] = VaultJSONValue(foundation: value)
        }
        config.additional = extra
        return config
    }

    private static func optionalString(_ value: Any?, key: String) throws -> String? {
        if value == nil || value is NSNull { return nil }
        guard let text = value as? String else {
            throw VaultBlobConfigError.invalidConfig("\(key) must be a string")
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func normalizedBackend(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private enum CodingKeys: String, CodingKey {
        case activeBlobBackend
        case cachePolicy
        case maxCacheGB
        case localBlobPath
        case postgresSyncURL
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: VaultConfigCodingKey.self)
        let backend = try container.decodeIfPresent(String.self, forKey: VaultConfigCodingKey("activeBlobBackend"))
        let policy = try container.decodeIfPresent(String.self, forKey: VaultConfigCodingKey("cachePolicy")) ?? "full"
        let cache = try container.decodeIfPresent(Double.self, forKey: VaultConfigCodingKey("maxCacheGB")) ?? 10
        let local = try container.decodeIfPresent(String.self, forKey: VaultConfigCodingKey("localBlobPath"))
        let pgURL = try container.decodeIfPresent(String.self, forKey: VaultConfigCodingKey("postgresSyncURL"))
        self.init(activeBlobBackend: backend, cachePolicy: policy, maxCacheGB: cache, localBlobPath: local, postgresSyncURL: pgURL)
        var extra: [String: VaultJSONValue] = [:]
        for key in container.allKeys where !Self.managedKeys.contains(key.stringValue) {
            extra[key.stringValue] = try container.decode(VaultJSONValue.self, forKey: key)
        }
        additional = extra
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: VaultConfigCodingKey.self)
        try container.encodeIfPresent(activeBlobBackend, forKey: VaultConfigCodingKey("activeBlobBackend"))
        try container.encode(cachePolicy, forKey: VaultConfigCodingKey("cachePolicy"))
        try container.encode(maxCacheGB, forKey: VaultConfigCodingKey("maxCacheGB"))
        try container.encodeIfPresent(localBlobPath, forKey: VaultConfigCodingKey("localBlobPath"))
        try container.encodeIfPresent(postgresSyncURL, forKey: VaultConfigCodingKey("postgresSyncURL"))
        for (key, value) in additional where !Self.managedKeys.contains(key) {
            try container.encode(value, forKey: VaultConfigCodingKey(key))
        }
    }
}

/// Keychain storage helpers for the self-hosted PostgreSQL / PostgREST sync JWT.
public enum PostgresSyncCredentials {
    public static let service = "com.nullskymc.quillore.postgres-sync"
    public static let account = "jwt"

    public static func loadToken(from keychain: any KeychainStore) throws -> String? {
        guard let token = try keychain.copyPassword(service: service, account: account)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return nil
        }
        return token
    }

    public static func saveToken(_ token: String, to keychain: any KeychainStore) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        try keychain.setPassword(service: service, account: account, value: trimmed)
    }

    public static func deleteToken(from keychain: any KeychainStore) throws {
        try keychain.deletePassword(service: service, account: account)
    }
}

public enum VaultBlobConfigError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidConfig(String)

    public var description: String {
        switch self {
        case .invalidConfig(let message):
            return message
        }
    }
}

struct VaultConfigCodingKey: CodingKey, Hashable {
    var stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        nil
    }

    init(_ string: String) {
        self.stringValue = string
    }
}

public enum VaultJSONValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: VaultJSONValue])
    case array([VaultJSONValue])
    case null

    init(foundation value: Any) {
        if value is NSNull {
            self = .null
            return
        }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            self = .bool(number.boolValue)
            return
        }
        if let text = value as? String {
            self = .string(text)
            return
        }
        if let number = value as? NSNumber {
            self = .number(number.doubleValue)
            return
        }
        if let object = value as? [String: Any] {
            self = .object(object.mapValues { VaultJSONValue(foundation: $0) })
            return
        }
        if let array = value as? [Any] {
            self = .array(array.map { VaultJSONValue(foundation: $0) })
            return
        }
        self = .string(String(describing: value))
    }

    var foundationObject: Any {
        switch self {
        case .string(let value):
            return value
        case .number(let value):
            return value
        case .bool(let value):
            return value
        case .object(let value):
            return value.mapValues(\.foundationObject)
        case .array(let value):
            return value.map(\.foundationObject)
        case .null:
            return NSNull()
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: VaultJSONValue].self) {
            self = .object(value)
        } else if let value = try? container.decode([VaultJSONValue].self) {
            self = .array(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }
}
