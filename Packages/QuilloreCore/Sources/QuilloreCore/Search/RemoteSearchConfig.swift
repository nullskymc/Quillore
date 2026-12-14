import Foundation

public enum RemoteSearchPolicy: String, Codable, Equatable, Sendable, CaseIterable {
    case off
    case remote
}

public struct RemoteSearchConfiguration: Equatable, Sendable {
    public static let defaultTimeout: TimeInterval = 3.0
    public static let credentialService = "com.nullskymc.quillore.remote-search"
    public static let credentialAccount = "bearer-token"

    public var endpointURL: URL
    public var token: String
    public var policy: RemoteSearchPolicy
    public var timeout: TimeInterval

    public init(
        endpointURL: URL,
        token: String,
        policy: RemoteSearchPolicy = .remote,
        timeout: TimeInterval = RemoteSearchConfiguration.defaultTimeout
    ) {
        self.endpointURL = endpointURL
        self.token = token
        self.policy = policy
        self.timeout = max(0.2, timeout)
    }

    public var isEnabled: Bool {
        policy != .off && !token.isEmpty
    }

    public var rpcURL: URL {
        let base = normalizedBaseURL
        if hasRPCSuffix(base) {
            return base
        }
        return base.appendingPathComponent("rpc", isDirectory: false)
    }

    public var healthzURL: URL {
        let base = normalizedBaseURL
        if hasRPCSuffix(base) {
            return base.deletingLastPathComponent().appendingPathComponent("healthz", isDirectory: false)
        }
        return base.appendingPathComponent("healthz", isDirectory: false)
    }

    public static func load(
        configStore: QuilloreUserConfigStore = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory()),
        credentials: (any KeychainStore)? = QuilloreCredentials.production(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> RemoteSearchConfiguration? {
        let remoteSection = readRemoteSearchSection(from: configStore.fileURL)

        let rawPolicy = trimmed(environment["QUILLORE_REMOTE_POLICY"])
            ?? trimmed(remoteSection?["policy"] as? String)
            ?? RemoteSearchPolicy.remote.rawValue
        guard let policy = RemoteSearchPolicy(rawValue: rawPolicy.lowercased()), policy != .off else {
            return nil
        }

        guard let rawURL = trimmed(environment["QUILLORE_REMOTE_URL"])
            ?? trimmed(remoteSection?["url"] as? String),
            let url = validatedEndpointURL(rawURL)
        else {
            return nil
        }

        let envToken = trimmed(environment["QUILLORE_REMOTE_TOKEN"])
        let credentialToken = trimmed(try? credentials?.copyPassword(
            service: credentialService,
            account: credentialAccount
        ))
        let configToken = trimmed(remoteSection?["token"] as? String)
        let token = envToken ?? credentialToken ?? configToken ?? ""

        let timeoutValue: TimeInterval
        if let rawEnvTimeout = trimmed(environment["QUILLORE_REMOTE_TIMEOUT"]),
           let parsed = TimeInterval(rawEnvTimeout),
           parsed.isFinite {
            timeoutValue = parsed
        } else if let number = remoteSection?["timeoutSeconds"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite {
            timeoutValue = number.doubleValue
        } else {
            timeoutValue = defaultTimeout
        }

        return RemoteSearchConfiguration(
            endpointURL: url,
            token: token,
            policy: policy,
            timeout: max(0.2, timeoutValue)
        )
    }

    private var normalizedBaseURL: URL {
        guard var components = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false) else {
            return endpointURL
        }
        while components.path.count > 1, components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        if components.path == "/" {
            components.path = ""
        }
        return components.url ?? endpointURL
    }

    private func hasRPCSuffix(_ url: URL) -> Bool {
        let path = url.path
        return path == "/rpc" || path.hasSuffix("/rpc")
    }

    private static func readRemoteSearchSection(from fileURL: URL) -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              !data.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let remote = root["remoteSearch"] as? [String: Any]
        else {
            return nil
        }
        return remote
    }

    private static func validatedEndpointURL(_ raw: String) -> URL? {
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              let url = components.url
        else {
            return nil
        }
        return url
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? nil : clean
    }
}

public struct RemoteSearchStoredSettings: Codable, Equatable, Sendable {
    public var url: String
    public var policy: RemoteSearchPolicy
    public var timeoutSeconds: Double

    public init(
        url: String,
        policy: RemoteSearchPolicy = .remote,
        timeoutSeconds: Double = RemoteSearchConfiguration.defaultTimeout
    ) {
        self.url = url.trimmingCharacters(in: .whitespacesAndNewlines)
        self.policy = policy
        self.timeoutSeconds = max(0.2, timeoutSeconds)
    }
}

public extension QuilloreUserConfigStore {
    func remoteSearchSettings() throws -> RemoteSearchStoredSettings? {
        let object = try readObject()
        guard let raw = object["remoteSearch"] as? [String: Any] else {
            return nil
        }
        let url = (raw["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawPolicy = (raw["policy"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "remote"
        let policy = RemoteSearchPolicy(rawValue: rawPolicy) ?? .remote
        let timeout: Double
        if let number = raw["timeoutSeconds"] as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID(),
           number.doubleValue.isFinite {
            timeout = max(0.2, number.doubleValue)
        } else {
            timeout = RemoteSearchConfiguration.defaultTimeout
        }
        return RemoteSearchStoredSettings(url: url, policy: policy, timeoutSeconds: timeout)
    }

    func setRemoteSearchSettings(_ settings: RemoteSearchStoredSettings?) throws {
        var object = try readObject()
        if let settings {
            let cleanURL = settings.url.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanURL.isEmpty && settings.policy == .off {
                object.removeValue(forKey: "remoteSearch")
            } else {
                object["remoteSearch"] = [
                    "policy": settings.policy.rawValue,
                    "timeoutSeconds": max(0.2, settings.timeoutSeconds),
                    "url": cleanURL,
                ]
            }
        } else {
            object.removeValue(forKey: "remoteSearch")
        }
        try writeObject(object)
    }
}
