#if os(macOS)
import Darwin
import Foundation
import Security

public struct ServeLaunchAgentConfig: Codable, Equatable, Sendable {
    public var host: String
    public var port: UInt16
    public var idleTimeoutSeconds: Int
    public var vaultPath: String?

    public init(
        host: String = "0.0.0.0",
        port: UInt16 = 7420,
        idleTimeoutSeconds: Int = 600,
        vaultPath: String? = nil
    ) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.host = cleanHost.isEmpty ? "0.0.0.0" : cleanHost
        self.port = port == 0 ? 7420 : port
        self.idleTimeoutSeconds = max(1, idleTimeoutSeconds)
        let cleanVault = vaultPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.vaultPath = (cleanVault?.isEmpty == false) ? cleanVault : nil
    }
}

public struct ServeLaunchAgentStatus: Codable, Equatable, Sendable {
    public var installed: Bool
    public var running: Bool
    public var plistPath: String
    public var executablePath: String?
    public var host: String
    public var port: UInt16
    public var idleTimeoutSeconds: Int
    public var vaultPath: String?
    public var tokenConfigured: Bool
    public var maskedToken: String?
    public var health: RemoteSearchHealthz?

    public init(
        installed: Bool,
        running: Bool,
        plistPath: String,
        executablePath: String?,
        host: String,
        port: UInt16,
        idleTimeoutSeconds: Int,
        vaultPath: String?,
        tokenConfigured: Bool,
        maskedToken: String?,
        health: RemoteSearchHealthz?
    ) {
        self.installed = installed
        self.running = running
        self.plistPath = plistPath
        self.executablePath = executablePath
        self.host = host
        self.port = port
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.vaultPath = vaultPath
        self.tokenConfigured = tokenConfigured
        self.maskedToken = maskedToken
        self.health = health
    }
}

public enum ServeLaunchAgentError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidExecutable(String)
    case invalidConfiguration(String)
    case tokenGenerationFailed
    case launchctlFailed(String)

    public var description: String {
        switch self {
        case .invalidExecutable(let path):
            return "找不到 quillore 可执行文件：\(path)"
        case .invalidConfiguration(let message):
            return message
        case .tokenGenerationFailed:
            return "生成 Bearer Token 失败"
        case .launchctlFailed(let message):
            return "launchctl 执行失败：\(message)"
        }
    }
}

public enum ServeLaunchAgentManager {
    public static let label = "com.nullskymc.quillore.serve"

    public static func plistURL(home: URL) -> URL {
        home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist", isDirectory: false)
    }

    public static func logURL(home: URL) -> URL {
        home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("Quillore", isDirectory: true)
            .appendingPathComponent("serve.log", isDirectory: false)
    }

    public static func plistData(
        executablePath: String,
        config: ServeLaunchAgentConfig,
        logPath: String,
        homePath: String = NSHomeDirectory()
    ) throws -> Data {
        let cleanExec = executablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanExec.isEmpty else {
            throw ServeLaunchAgentError.invalidExecutable(executablePath)
        }
        guard config.port >= 1 else {
            throw ServeLaunchAgentError.invalidConfiguration("端口号必须在 1–65535 之间")
        }
        var arguments = [
            cleanExec,
            "serve",
            "--host", config.host,
            "--port", String(config.port),
            "--idle-timeout", String(max(1, config.idleTimeoutSeconds)),
        ]
        if let vaultPath = config.vaultPath, !vaultPath.isEmpty {
            arguments.append(contentsOf: ["--vault", vaultPath])
        }
        var plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": arguments,
            "AssociatedBundleIdentifiers": ["com.nullskymc.quillore"],
            "LimitLoadToSessionType": ["Aqua"],
            "ProcessType": "Interactive",
            "RunAtLoad": true,
            "KeepAlive": true,
            "StandardOutPath": logPath,
            "StandardErrorPath": logPath,
        ]
        let cleanHome = homePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanHome.isEmpty {
            plist["EnvironmentVariables"] = ["HOME": cleanHome]
        }
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    public static func parsePlist(data: Data) -> (executablePath: String?, config: ServeLaunchAgentConfig)? {
        guard let raw = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = raw as? [String: Any],
              let args = dict["ProgramArguments"] as? [String],
              !args.isEmpty
        else {
            return nil
        }
        let executablePath = args.first
        var host = "0.0.0.0"
        var port: UInt16 = 7420
        var idleTimeout = 600
        var vaultPath: String?

        var index = 1
        while index < args.count {
            let flag = args[index]
            if index + 1 < args.count {
                let value = args[index + 1]
                switch flag {
                case "--host":
                    host = value
                    index += 2
                    continue
                case "--port":
                    if let parsed = UInt16(value), parsed > 0 {
                        port = parsed
                    }
                    index += 2
                    continue
                case "--idle-timeout":
                    if let parsed = Int(value), parsed >= 1 {
                        idleTimeout = parsed
                    }
                    index += 2
                    continue
                case "--vault":
                    vaultPath = value
                    index += 2
                    continue
                default:
                    break
                }
            }
            index += 1
        }
        return (
            executablePath,
            ServeLaunchAgentConfig(
                host: host,
                port: port,
                idleTimeoutSeconds: idleTimeout,
                vaultPath: vaultPath
            )
        )
    }

    public static func ensureBearerToken(
        credentials: any KeychainStore = QuilloreCredentials.production(),
        rotate: Bool = false
    ) throws -> String {
        if !rotate,
           let existing = try credentials.copyPassword(
               service: RemoteSearchConfiguration.credentialService,
               account: RemoteSearchConfiguration.credentialAccount
           )?.trimmingCharacters(in: .whitespacesAndNewlines),
           !existing.isEmpty {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw ServeLaunchAgentError.tokenGenerationFailed
        }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        try credentials.setPassword(
            service: RemoteSearchConfiguration.credentialService,
            account: RemoteSearchConfiguration.credentialAccount,
            value: token
        )
        return token
    }

    public static func maskToken(_ token: String?) -> String? {
        guard let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed.count <= 8 {
            return "••••••••"
        }
        return "\(trimmed.prefix(4))••••••••\(trimmed.suffix(4))"
    }

    public static func installAndStart(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        executablePath: String,
        config: ServeLaunchAgentConfig,
        credentials: any KeychainStore = QuilloreCredentials.production()
    ) throws {
        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            throw ServeLaunchAgentError.invalidExecutable(executablePath)
        }
        _ = try ensureBearerToken(credentials: credentials, rotate: false)
        let plist = plistURL(home: home)
        let log = logURL(home: home)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let domain = guiDomain()
        let wasLoaded = isServiceLoaded(domain: domain)
        if wasLoaded {
            _ = runLaunchctl(["bootout", "\(domain)/\(label)"])
            _ = runLaunchctl(["bootout", domain, plist.path])
            Thread.sleep(forTimeInterval: 0.15)
        }

        let data = try plistData(
            executablePath: executablePath,
            config: config,
            logPath: log.path,
            homePath: home.path
        )
        try data.write(to: plist, options: .atomic)

        let boot = runLaunchctl(["bootstrap", domain, plist.path])
        if boot.exitCode != 0 {
            throw ServeLaunchAgentError.launchctlFailed(boot.output)
        }
        _ = runLaunchctl(["kickstart", "-k", "\(domain)/\(label)"])
    }

    public static func stopAndUninstall(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        let plist = plistURL(home: home)
        let domain = guiDomain()
        _ = runLaunchctl(["bootout", domain, plist.path])
        _ = runLaunchctl(["bootout", "\(domain)/\(label)"])
        if FileManager.default.fileExists(atPath: plist.path) {
            try FileManager.default.removeItem(at: plist)
        }
    }

    public static func restartIfLoaded(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        let domain = guiDomain()
        guard isServiceLoaded(domain: domain) else { return }
        _ = runLaunchctl(["kickstart", "-k", "\(domain)/\(label)"])
    }

    public static func status(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        credentials: any KeychainStore = QuilloreCredentials.production()
    ) async -> ServeLaunchAgentStatus {
        let plist = plistURL(home: home)
        let installed = FileManager.default.fileExists(atPath: plist.path)
        var parsedExec: String?
        var parsedConfig = ServeLaunchAgentConfig()
        if installed,
           let data = try? Data(contentsOf: plist),
           let parsed = parsePlist(data: data) {
            parsedExec = parsed.executablePath
            parsedConfig = parsed.config
        }

        let token = try? credentials.copyPassword(
            service: RemoteSearchConfiguration.credentialService,
            account: RemoteSearchConfiguration.credentialAccount
        )
        let tokenConfigured = token?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false

        let domain = guiDomain()
        let loaded = installed && isServiceLoaded(domain: domain)
        let health = installed ? await probeHealthz(host: parsedConfig.host, port: parsedConfig.port) : nil
        let running = loaded && (health != nil || isServiceRunning(domain: domain))

        return ServeLaunchAgentStatus(
            installed: installed,
            running: running,
            plistPath: plist.path,
            executablePath: parsedExec,
            host: parsedConfig.host,
            port: parsedConfig.port,
            idleTimeoutSeconds: parsedConfig.idleTimeoutSeconds,
            vaultPath: parsedConfig.vaultPath,
            tokenConfigured: tokenConfigured,
            maskedToken: maskToken(token),
            health: health
        )
    }

    public static func probeHealthz(host: String, port: UInt16) async -> RemoteSearchHealthz? {
        let targetHost: String
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "0.0.0.0" || trimmed == "::" {
            targetHost = "127.0.0.1"
        } else if trimmed.contains(":") && !trimmed.hasPrefix("[") {
            targetHost = "[\(trimmed)]"
        } else {
            targetHost = trimmed
        }
        guard let url = URL(string: "http://\(targetHost):\(port)") else {
            return nil
        }
        let client = RemoteSearchClient(
            configuration: RemoteSearchConfiguration(endpointURL: url, token: "probe", policy: .remote, timeout: 1.5),
            transport: URLSessionHTTPTransport(timeout: 1.5, resourceTimeout: 1.5)
        )
        return try? await client.healthz()
    }

    private static func guiDomain() -> String {
        "gui/\(getuid())"
    }

    private static func isServiceLoaded(domain: String) -> Bool {
        runLaunchctl(["print", "\(domain)/\(label)"]).exitCode == 0
    }

    private static func isServiceRunning(domain: String) -> Bool {
        let result = runLaunchctl(["print", "\(domain)/\(label)"])
        guard result.exitCode == 0 else { return false }
        return result.output.contains("state = running")
    }

    private static func runLaunchctl(_ arguments: [String]) -> (exitCode: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
            process.waitUntilExit()
            let outData = stdout.fileHandleForReading.readDataToEndOfFile()
            let errData = stderr.fileHandleForReading.readDataToEndOfFile()
            let outText = String(data: outData, encoding: .utf8) ?? ""
            let errText = String(data: errData, encoding: .utf8) ?? ""
            let combined = [outText, errText]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            return (process.terminationStatus, combined)
        } catch {
            return (1, error.localizedDescription)
        }
    }
}
#endif
