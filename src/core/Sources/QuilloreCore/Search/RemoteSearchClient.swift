import Foundation

public enum RemoteSearchError: Error, Equatable, Sendable, CustomStringConvertible {
    case unauthorized
    case timeout
    case unreachable(String)
    case httpError(statusCode: Int, message: String)
    case rpcError(code: Int, message: String)
    case invalidResponse(String)

    public var description: String {
        switch self {
        case .unauthorized:
            return "Remote search rejected the Bearer token (401/403)."
        case .timeout:
            return "Remote search timed out."
        case .unreachable(let detail):
            return "Remote search host unreachable: \(detail)"
        case .httpError(let statusCode, let message):
            return "Remote search HTTP \(statusCode): \(message)"
        case .rpcError(let code, let message):
            return "Remote search RPC error \(code): \(message)"
        case .invalidResponse(let detail):
            return "Invalid remote search response: \(detail)"
        }
    }
}

public struct RemoteSearchClient: Sendable {
    public let configuration: RemoteSearchConfiguration
    private let transport: any HTTPTransport

    public init(configuration: RemoteSearchConfiguration, transport: (any HTTPTransport)? = nil) {
        self.configuration = configuration
        self.transport = transport ?? URLSessionHTTPTransport(
            timeout: configuration.timeout,
            resourceTimeout: configuration.timeout
        )
    }

    public func search(_ params: RemoteSearchParams) async throws -> RemoteSearchResult {
        let envelope = JSONRPCRequest(
            id: .string(UUID().uuidString),
            method: "search.query",
            params: params
        )
        let body: Data
        do {
            body = try JSONEncoder().encode(envelope)
        } catch {
            throw RemoteSearchError.invalidResponse("failed to encode request: \(error.localizedDescription)")
        }
        let request = HTTPRequest(
            method: "POST",
            url: configuration.rpcURL,
            headers: [
                "Content-Type": "application/json",
                "Accept": "application/json",
                "Authorization": "Bearer \(configuration.token)",
            ],
            body: body
        )
        let response = try await perform(request)
        if response.statusCode == 401 || response.statusCode == 403 {
            throw RemoteSearchError.unauthorized
        }
        guard response.statusCode == 200 else {
            let text = String(decoding: response.body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw RemoteSearchError.httpError(statusCode: response.statusCode, message: text)
        }
        let decoded: JSONRPCResponse<RemoteSearchResult>
        do {
            decoded = try JSONDecoder().decode(JSONRPCResponse<RemoteSearchResult>.self, from: response.body)
        } catch {
            throw RemoteSearchError.invalidResponse("failed to decode JSON-RPC response: \(error.localizedDescription)")
        }
        if let rpcError = decoded.error {
            throw RemoteSearchError.rpcError(code: rpcError.code, message: rpcError.message)
        }
        guard let result = decoded.result else {
            throw RemoteSearchError.invalidResponse("missing result in JSON-RPC response")
        }
        return result
    }

    public func healthz() async throws -> RemoteSearchHealthz {
        let request = HTTPRequest(
            method: "GET",
            url: configuration.healthzURL,
            headers: ["Accept": "application/json"]
        )
        let response = try await perform(request)
        if response.statusCode == 401 || response.statusCode == 403 {
            throw RemoteSearchError.unauthorized
        }
        guard response.statusCode == 200 else {
            let text = String(decoding: response.body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw RemoteSearchError.httpError(statusCode: response.statusCode, message: text)
        }
        do {
            return try JSONDecoder().decode(RemoteSearchHealthz.self, from: response.body)
        } catch {
            throw RemoteSearchError.invalidResponse("failed to decode healthz response: \(error.localizedDescription)")
        }
    }

    private func perform(_ request: HTTPRequest) async throws -> HTTPResponse {
        do {
            return try await transport.send(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            if error.code == .timedOut {
                throw RemoteSearchError.timeout
            }
            throw RemoteSearchError.unreachable(error.localizedDescription)
        } catch {
            throw RemoteSearchError.unreachable(error.localizedDescription)
        }
    }
}
