import Foundation

/// `URLSession` transport for Zotero and later sync calls.
///
/// `URLSessionConfiguration.default` picks up the system proxy. Responses are not
/// stored in `URLCache`, so a body that echoes an API key is not written to disk.
public struct URLSessionHTTPTransport: HTTPTransport {
    public static let defaultTimeout: TimeInterval = 20
    /// Whole-transfer ceiling. Large attachment downloads must not hit the idle timeout's value.
    public static let defaultResourceTimeout: TimeInterval = 6 * 60 * 60

    public let session: URLSession
    private let hostValidator: IngestPublicHostValidator?

    /// `timeout` is the idle interval between packets, not the total transfer time.
    public init(
        configuration: URLSessionConfiguration? = nil,
        timeout: TimeInterval = URLSessionHTTPTransport.defaultTimeout,
        resourceTimeout: TimeInterval = URLSessionHTTPTransport.defaultResourceTimeout,
        hostValidator: IngestPublicHostValidator? = nil
    ) {
        let configuration = (configuration?.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = max(timeout, resourceTimeout)
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        self.hostValidator = hostValidator
        // The session retains the delegate for its lifetime.
        session = URLSession(
            configuration: configuration,
            delegate: RedirectGuard(hostValidator: hostValidator),
            delegateQueue: nil
        )
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        if let hostValidator {
            try hostValidator.validate(request.url)
        }
        var urlRequest = URLRequest(url: request.url, timeoutInterval: session.configuration.timeoutIntervalForRequest)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        for (field, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: field)
        }
        let (data, response) = try await session.data(for: urlRequest)
        return try buildResponse(data: data, response: response)
    }

    public func upload(_ request: HTTPRequest, fromFile fileURL: URL) async throws -> HTTPResponse {
        if let hostValidator {
            try hostValidator.validate(request.url)
        }
        var urlRequest = URLRequest(url: request.url, timeoutInterval: session.configuration.timeoutIntervalForRequest)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = nil
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        for (field, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: field)
        }
        let (data, response) = try await session.upload(for: urlRequest, fromFile: fileURL)
        return try buildResponse(data: data, response: response)
    }

    private func buildResponse(data: Data, response: URLResponse) throws -> HTTPResponse {
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        var headers: [String: String] = [:]
        for (field, value) in http.allHeaderFields {
            headers[String(describing: field)] = String(describing: value)
        }
        return HTTPResponse(statusCode: http.statusCode, headers: headers, body: data)
    }
}

/// Follows redirects, strips credentials when the redirect leaves the original host,
/// and optionally blocks redirects to non-public hosts.
final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let credentialHeaders = ["Authorization"]
    private let hostValidator: IngestPublicHostValidator?

    init(hostValidator: IngestPublicHostValidator? = nil) {
        self.hostValidator = hostValidator
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        if let hostValidator {
            guard let targetURL = request.url, (try? hostValidator.validate(targetURL)) != nil else {
                return nil
            }
        }
        var forwarded = request
        forwarded.cachePolicy = .reloadIgnoringLocalCacheData
        let original = task.originalRequest?.url?.host?.lowercased()
        let next = request.url?.host?.lowercased()
        if original == nil || original != next || request.url?.scheme?.lowercased() != "https" {
            for header in Self.credentialHeaders {
                forwarded.setValue(nil, forHTTPHeaderField: header)
            }
        }
        return forwarded
    }
}
