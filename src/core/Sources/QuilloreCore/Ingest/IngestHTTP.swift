import Darwin
import Foundation

/// Validates ingest URLs against non-HTTP schemes and non-public IP ranges (loopback, RFC 1918,
/// link-local, IPv6 ULA, unspecified, multicast/reserved, and IPv4-mapped IPv6 equivalents).
public struct IngestPublicHostValidator: Sendable {
    public typealias HostResolver = @Sendable (String) throws -> [String]

    public static let live = IngestPublicHostValidator(resolveHost: systemResolveHost)

    private let resolveHost: HostResolver

    public init(resolveHost: @escaping HostResolver) {
        self.resolveHost = resolveHost
    }

    public func validate(_ url: URL) throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw IngestError.disallowedURL(url.absoluteString)
        }
        guard let rawHost = url.host, let host = Self.normalizeHost(rawHost) else {
            throw IngestError.disallowedURL(url.absoluteString)
        }
        if host == "localhost" || host.hasSuffix(".localhost") {
            throw IngestError.disallowedURL(url.absoluteString)
        }
        if let literalPublic = Self.checkLiteralIPAddress(host) {
            guard literalPublic else {
                throw IngestError.disallowedURL(url.absoluteString)
            }
            return
        }
        let resolved: [String]
        do {
            resolved = try resolveHost(host)
        } catch let error as IngestError {
            throw error
        } catch {
            throw IngestError.disallowedURL(url.absoluteString)
        }
        guard !resolved.isEmpty else {
            throw IngestError.disallowedURL(url.absoluteString)
        }
        for address in resolved {
            guard Self.isPublicIPAddress(address) else {
                throw IngestError.disallowedURL(url.absoluteString)
            }
        }
    }

    public static func isPublicIPAddress(_ address: String) -> Bool {
        guard let normalized = normalizeHost(address) else { return false }
        return checkLiteralIPAddress(normalized) ?? false
    }

    public static func systemResolveHost(_ host: String) throws -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &result)
        guard status == 0, let head = result else {
            throw IngestError.disallowedURL("Could not resolve host \(host)")
        }
        defer { freeaddrinfo(head) }

        var addresses: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = head
        while let entry = cursor {
            if let addr = entry.pointee.ai_addr {
                switch Int32(addr.pointee.sa_family) {
                case AF_INET:
                    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    var sinAddr = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                    if inet_ntop(AF_INET, &sinAddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                        let ip = buffer.withUnsafeBufferPointer { ptr in
                            String(cString: ptr.baseAddress!)
                        }
                        addresses.append(ip)
                    }
                case AF_INET6:
                    var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    var sin6Addr = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                    if inet_ntop(AF_INET6, &sin6Addr, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        let ip = buffer.withUnsafeBufferPointer { ptr in
                            String(cString: ptr.baseAddress!)
                        }
                        addresses.append(ip)
                    }
                default:
                    break
                }
            }
            cursor = entry.pointee.ai_next
        }
        return addresses
    }

    private static func normalizeHost(_ rawHost: String) -> String? {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.contains("%") {
            return nil
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        let lower = host.lowercased()
        return lower.isEmpty ? nil : lower
    }

    /// Returns `true` if `host` is a public literal IP, `false` if `host` is a non-public literal IP,
    /// or `nil` if `host` is not a standard literal IPv4/IPv6 address.
    private static func checkLiteralIPAddress(_ host: String) -> Bool? {
        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 {
            let value = UInt32(bigEndian: addr4.s_addr)
            let a = UInt8((value >> 24) & 0xFF)
            let b = UInt8((value >> 16) & 0xFF)
            let c = UInt8((value >> 8) & 0xFF)
            let d = UInt8(value & 0xFF)
            return isPublicIPv4(a, b, c, d)
        }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 {
            let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
            return isPublicIPv6(bytes)
        }
        return nil
    }

    private static func isPublicIPv4(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Bool {
        _ = (c, d)
        if a == 0 { return false }                             // 0.0.0.0/8 (unspecified / this network)
        if a == 10 { return false }                            // 10.0.0.0/8 (RFC 1918)
        if a == 100 && (b & 0xC0) == 64 { return false }       // 100.64.0.0/10 (RFC 6598 CGNAT)
        if a == 127 { return false }                           // 127.0.0.0/8 (loopback)
        if a == 169 && b == 254 { return false }               // 169.254.0.0/16 (link-local / metadata)
        if a == 172 && (b & 0xF0) == 16 { return false }       // 172.16.0.0/12 (RFC 1918)
        if a == 192 && b == 168 { return false }               // 192.168.0.0/16 (RFC 1918)
        if a >= 224 { return false }                           // 224.0.0.0/4 multicast & 240.0.0.0/4 reserved
        return true
    }

    private static func isPublicIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        // Unspecified (::)
        if bytes.allSatisfy({ $0 == 0 }) { return false }
        // Loopback (::1)
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return false }
        // IPv4-mapped IPv6 (::ffff:0:0/96)
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            return isPublicIPv4(bytes[12], bytes[13], bytes[14], bytes[15])
        }
        // NAT64 well-known prefix (64:ff9b::/96)
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy({ $0 == 0 }) {
            return isPublicIPv4(bytes[12], bytes[13], bytes[14], bytes[15])
        }
        // Deprecated IPv4-compatible IPv6 (::/96)
        if bytes[0..<12].allSatisfy({ $0 == 0 }) { return false }
        // IPv6 ULA (fc00::/7)
        if (bytes[0] & 0xFE) == 0xFC { return false }
        // IPv6 Link-Local (fe80::/10)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return false }
        // IPv6 Multicast (ff00::/8)
        if bytes[0] == 0xFF { return false }
        return true
    }
}

/// HTTP helper for ingest. Retries 429/5xx, honors `Retry-After` and `Backoff`, and bounds each attempt.
final class IngestHTTPClient: @unchecked Sendable {
    let transport: any HTTPTransport
    private let sleeper: any RetrySleeper
    let options: IngestOptions
    let hostValidator: IngestPublicHostValidator
    private let lock = NSLock()
    private var pendingBackoff = 0

    init(
        transport: any HTTPTransport,
        sleeper: any RetrySleeper,
        options: IngestOptions,
        hostValidator: IngestPublicHostValidator = .live
    ) {
        self.transport = transport
        self.sleeper = sleeper
        self.options = options
        self.hostValidator = hostValidator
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
            try hostValidator.validate(current.url)
            let response = try await sendWithRetry(current)
            if Self.isRedirectStatus(response.statusCode) {
                guard let location = response.header("Location")?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !location.isEmpty else {
                    throw IngestError.httpStatus(
                        code: response.statusCode,
                        url: current.url.absoluteString,
                        detail: truncateDetail(response.body)
                    )
                }
                guard let next = Self.redirectURL(from: response, previous: current.url, validator: hostValidator) else {
                    throw IngestError.disallowedURL(location)
                }
                hops += 1
                if hops > 5 {
                    throw IngestError.invalidResponse("Too many redirects requesting \(request.url.absoluteString)")
                }
                var nextHeaders = current.headers
                if current.url.host?.lowercased() != next.host?.lowercased()
                    || next.scheme?.lowercased() != "https" {
                    nextHeaders = nextHeaders.filter { $0.key.caseInsensitiveCompare("Authorization") != .orderedSame }
                }
                current = HTTPRequest(method: "GET", url: next, headers: nextHeaders, body: nil)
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
                if Self.isRedirectStatus(response.statusCode) {
                    return response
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

    static func isRedirectStatus(_ statusCode: Int) -> Bool {
        [301, 302, 303, 307, 308].contains(statusCode)
    }

    static func redirectURL(
        from response: HTTPResponse,
        previous: URL,
        validator: IngestPublicHostValidator = .live
    ) -> URL? {
        guard isRedirectStatus(response.statusCode),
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
        guard let resolved,
              let scheme = resolved.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              (try? validator.validate(resolved)) != nil else {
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
