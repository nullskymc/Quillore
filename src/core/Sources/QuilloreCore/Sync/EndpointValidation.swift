import Foundation

internal struct EndpointValidationFailure: Error, Equatable, Sendable {
    let reason: String
}

internal enum RemoteEndpointValidator: Sendable {
    static func validationError(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host,
              !host.isEmpty else {
            return "must be a valid absolute URL"
        }

        if url.user != nil || url.password != nil {
            return "must not contain userinfo credentials"
        }

        let isHTTPS = scheme == "https"
        let isLoopbackHTTP = scheme == "http" && isLoopbackHost(host)
        guard isHTTPS || isLoopbackHTTP else {
            return "must use HTTPS (http is only permitted for localhost, 127.0.0.1, or ::1)"
        }

        return nil
    }

    static func parse(_ endpoint: String) -> Result<URL, EndpointValidationFailure> {
        let cleaned = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, let url = URL(string: cleaned) else {
            return .failure(EndpointValidationFailure(reason: "must be a valid absolute URL"))
        }
        if let reason = validationError(for: url) {
            return .failure(EndpointValidationFailure(reason: reason))
        }
        return .success(url)
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "localhost"
            || lower == "127.0.0.1"
            || lower == "::1"
            || lower == "[::1]"
    }
}
