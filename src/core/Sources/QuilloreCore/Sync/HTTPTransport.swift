import Foundation

public struct HTTPRequest: Sendable, Equatable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data?

    public init(method: String, url: URL, headers: [String: String] = [:], body: Data? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        if let value = headers[name] { return value }
        return headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

public struct HTTPResponse: Sendable, Equatable {
    public var statusCode: Int
    public var headers: [String: String]
    public var body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    public func header(_ name: String) -> String? {
        if let value = headers[name] { return value }
        return headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    public func intHeader(_ name: String) -> Int? {
        header(name).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

/// Injected HTTP client. Production stores and the sync engine never open a connection themselves.
public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
    func upload(_ request: HTTPRequest, fromFile fileURL: URL) async throws -> HTTPResponse
}

extension HTTPTransport {
    public func upload(_ request: HTTPRequest, fromFile fileURL: URL) async throws -> HTTPResponse {
        var buffered = request
        buffered.body = try Data(contentsOf: fileURL)
        return try await send(buffered)
    }
}

public protocol RetrySleeper: Sendable {
    func sleep(seconds: Int) async throws
}

public struct ImmediateRetrySleeper: RetrySleeper {
    public init() {}
    public func sleep(seconds: Int) async throws {}
}

public protocol SyncClock: Sendable {
    func now() -> Date
}

public struct SystemSyncClock: SyncClock {
    public init() {}
    public func now() -> Date { Date() }
}

public struct FixedSyncClock: SyncClock {
    public let instant: Date
    public init(instant: Date) { self.instant = instant }
    public func now() -> Date { instant }
}

public struct HTTPRetryPolicy: Sendable, Equatable {
    public var retryStatuses: Set<Int>
    public var honorBackoffHeader: Bool
    public var maxAttempts: Int

    public init(retryStatuses: Set<Int>, honorBackoffHeader: Bool, maxAttempts: Int) {
        self.retryStatuses = retryStatuses
        self.honorBackoffHeader = honorBackoffHeader
        self.maxAttempts = maxAttempts
    }

    public static let zotero = HTTPRetryPolicy(
        retryStatuses: [429, 503],
        honorBackoffHeader: true,
        maxAttempts: 4
    )

    public static let blob = HTTPRetryPolicy(
        retryStatuses: [429, 500, 502, 503, 504],
        honorBackoffHeader: true,
        maxAttempts: 4
    )
}

/// Sequential retry helper. `Backoff` delays the next request. `Retry-After` delays a 429/5xx retry.
public final class ResilientHTTPClient: @unchecked Sendable {
    private let transport: any HTTPTransport
    private let sleeper: any RetrySleeper
    private let policy: HTTPRetryPolicy
    private let lock = NSLock()
    private var pendingBackoff = 0

    public init(transport: any HTTPTransport, sleeper: any RetrySleeper, policy: HTTPRetryPolicy) {
        self.transport = transport
        self.sleeper = sleeper
        self.policy = policy
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await execute {
            try await transport.send(request)
        }
    }

    public func upload(_ request: HTTPRequest, fromFile fileURL: URL) async throws -> HTTPResponse {
        try await execute {
            try await transport.upload(request, fromFile: fileURL)
        }
    }

    private func execute(_ operation: () async throws -> HTTPResponse) async throws -> HTTPResponse {
        let backoff = consumeBackoff()
        if backoff > 0 {
            try await sleeper.sleep(seconds: backoff)
        }
        var attempt = 0
        while true {
            attempt += 1
            let response = try await operation()
            if policy.retryStatuses.contains(response.statusCode), attempt < policy.maxAttempts {
                let retryAfter = response.intHeader("Retry-After") ?? min(1 << (attempt - 1), 32)
                if retryAfter > 0 {
                    try await sleeper.sleep(seconds: retryAfter)
                }
                continue
            }
            if policy.honorBackoffHeader, let seconds = response.intHeader("Backoff"), seconds > 0 {
                storeBackoff(seconds)
            }
            return response
        }
    }

    private func consumeBackoff() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let value = pendingBackoff
        pendingBackoff = 0
        return value
    }

    private func storeBackoff(_ seconds: Int) {
        lock.lock()
        pendingBackoff = seconds
        lock.unlock()
    }
}

enum SyncTime {
    static func amzComponents(_ date: Date) -> DateComponents {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    }

    static func amzTimestamp(_ date: Date) -> (full: String, day: String) {
        let parts = amzComponents(date)
        let day = String(format: "%04d%02d%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        let full = String(
            format: "%04d%02d%02dT%02d%02d%02dZ",
            parts.year ?? 0,
            parts.month ?? 0,
            parts.day ?? 0,
            parts.hour ?? 0,
            parts.minute ?? 0,
            parts.second ?? 0
        )
        return (full, day)
    }

    static func parseInternetDate(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) {
            return date
        }
        let basic = ISO8601DateFormatter()
        basic.formatOptions = [.withInternetDateTime]
        if let date = basic.date(from: string) {
            return date
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: string)
    }
}
