import Foundation

/// HTTP helper for ingest. Retries 429/5xx, honors `Retry-After` and `Backoff`, and bounds each attempt.
final class IngestHTTPClient: @unchecked Sendable {
    let transport: any HTTPTransport
    private let sleeper: any RetrySleeper
    let options: IngestOptions
    private let lock = NSLock()
    private var pendingBackoff = 0

    init(transport: any HTTPTransport, sleeper: any RetrySleeper, options: IngestOptions) {
        self.transport = transport
        self.sleeper = sleeper
        self.options = options
    }

    func get(_ url: URL, accept: String, maxBytes: Int) async throws -> HTTPResponse {
        let request = HTTPRequest(
            method: "GET",
            url: url,
            headers: [
                "Accept": accept,
                "User-Agent": options.resolvedUserAgent(),
            ]
        )
        return try await send(request, maxBytes: maxBytes)
    }

    func send(_ request: HTTPRequest, maxBytes: Int) async throws -> HTTPResponse {
        var current = request
        var hops = 0
        while true {
            let response = try await sendWithRetry(current)
            if let next = Self.redirectURL(from: response, previous: current.url) {
                hops += 1
                if hops > 5 {
                    throw IngestError.invalidResponse("Too many redirects requesting \(request.url.absoluteString)")
                }
                current = HTTPRequest(method: "GET", url: next, headers: current.headers, body: nil)
                continue
            }
            let advertised = response.intHeader("Content-Length") ?? 0
            let actual = max(response.body.count, advertised)
            if actual > maxBytes {
                throw IngestError.payloadTooLarge(limit: maxBytes, actual: actual)
            }
            return response
        }
    }

    func sendWithRetry(_ request: HTTPRequest) async throws -> HTTPResponse {
        let backoff = consumeBackoff()
        if backoff > 0 {
            try await sleeper.sleep(seconds: backoff)
        }
        var attempt = 0
        while true {
            attempt += 1
            do {
                let response = try await withTimeout(request.url.absoluteString) {
                    try await self.transport.send(request)
                }
                if options.retryStatuses.contains(response.statusCode), attempt < options.maxAttempts {
                    let wait = response.intHeader("Retry-After") ?? min(1 << (attempt - 1), 32)
                    if wait > 0 {
                        try await sleeper.sleep(seconds: wait)
                    }
                    continue
                }
                if let seconds = response.intHeader("Backoff"), seconds > 0 {
                    storeBackoff(seconds)
                }
                guard (200..<300).contains(response.statusCode) else {
                    throw IngestError.httpStatus(
                        code: response.statusCode,
                        url: request.url.absoluteString,
                        detail: truncateDetail(response.body)
                    )
                }
                return response
            } catch let error as IngestError {
                if case .timedOut = error, attempt < options.maxAttempts {
                    let wait = min(1 << (attempt - 1), 32)
                    if wait > 0 {
                        try await sleeper.sleep(seconds: wait)
                    }
                    continue
                }
                throw error
            }
        }
    }

    func withTimeout<T: Sendable>(
        _ url: String,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let nanos = timeoutNanoseconds
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: nanos)
                throw IngestError.timedOut(url)
            }
            do {
                guard let value = try await group.next() else {
                    group.cancelAll()
                    throw IngestError.timedOut(url)
                }
                group.cancelAll()
                return value
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    private var timeoutNanoseconds: UInt64 {
        let seconds = min(max(options.timeout, 0), 3_600)
        return UInt64(seconds * 1_000_000_000)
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

    func sleepRetry(_ seconds: Int) async throws {
        try await sleeper.sleep(seconds: seconds)
    }

    static func redirectURL(from response: HTTPResponse, previous: URL) -> URL? {
        guard [301, 302, 303, 307, 308].contains(response.statusCode),
              let location = response.header("Location")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !location.isEmpty else {
            return nil
        }
        let resolved: URL?
        if let absolute = URL(string: location), absolute.scheme != nil {
            resolved = absolute
        } else {
            resolved = URL(string: location, relativeTo: previous)?.absoluteURL
        }
        guard let resolved, let scheme = resolved.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        return resolved
    }
}

enum IngestPathGuard {
    static func refusesWrite(_ url: URL) -> Bool {
        let path = VaultGuard.standardized(url: url)
        return forbiddenRoots.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// `~/Zotero` belongs to Zotero for every user; the other two roots are development-only.
    private static var forbiddenRoots: [String] {
        var roots = [VaultGuard.standardized(path: (NSHomeDirectory() as NSString).appendingPathComponent("Zotero"))]
        if VaultGuard.isEnabled {
            roots.append(VaultGuard.standardized(path: VaultGuard.productionVaultPath))
            roots.append(VaultGuard.standardized(path: "/Volumes/Data/AcademicService"))
        }
        return roots
    }
}

enum IngestEndpoints {
    static func arxivQuery(id: String, version: String?) -> URL? {
        var components = URLComponents(string: "https://export.arxiv.org/api/query")
        let listed = version.map { "\(id)\($0)" } ?? id
        components?.queryItems = [URLQueryItem(name: "id_list", value: listed)]
        return components?.url
    }

    static func crossrefWork(doi: String, mailto: String?) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.crossref.org"
        components.path = "/works/\(doi)"
        if let mailto, !mailto.isEmpty {
            components.queryItems = [URLQueryItem(name: "mailto", value: mailto)]
        }
        return components.url
    }

    static func doiContentNegotiation(doi: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "doi.org"
        components.path = "/\(doi)"
        return components.url
    }

    static func arxivAbs(id: String) -> String {
        "https://arxiv.org/abs/\(id)"
    }

    static func arxivPDF(id: String, version: String?) -> URL? {
        let suffix = version ?? ""
        return URL(string: "https://arxiv.org/pdf/\(id)\(suffix)")
    }

    static func dataCiteDOI(id: String) -> String {
        "10.48550/arXiv.\(id)"
    }
}
