#if os(macOS)
import Foundation
import Network

public struct RemoteSearchServerConfiguration: Equatable, Sendable {
    public var host: String
    public var port: UInt16
    public var vaultRoot: URL
    public var bearerToken: String
    public var idleTimeout: Duration
    public var maxRequestBodyBytes: Int

    public init(
        host: String = "127.0.0.1",
        port: UInt16 = 7420,
        vaultRoot: URL,
        bearerToken: String,
        idleTimeout: Duration = .seconds(600),
        maxRequestBodyBytes: Int = 256 * 1024
    ) {
        self.host = host
        self.port = port
        self.vaultRoot = vaultRoot
        self.bearerToken = bearerToken
        self.idleTimeout = idleTimeout
        self.maxRequestBodyBytes = max(1024, maxRequestBodyBytes)
    }
}

public enum RemoteSearchServerError: Error, Equatable, Sendable, CustomStringConvertible {
    case emptyBearerToken
    case invalidHost(String)
    case listenerFailed(String)

    public var description: String {
        switch self {
        case .emptyBearerToken:
            return "Remote search server requires a non-empty Bearer token."
        case .invalidHost(let host):
            return "Invalid listen host: \(host)"
        case .listenerFailed(let detail):
            return "Failed to start listener: \(detail)"
        }
    }
}

/// Lightweight HTTP/1.1 + JSON-RPC 2.0 search server backed by `QuilloreSearchService`.
public final class RemoteSearchServer: @unchecked Sendable {
    public let configuration: RemoteSearchServerConfiguration
    private let searchService: QuilloreSearchService
    private let queue = DispatchQueue(label: "com.nullskymc.quillore.remote-search-server")
    private let lock = NSLock()
    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var stopped = false

    public convenience init(configuration: RemoteSearchServerConfiguration) {
        let service = QuilloreSearchService(
            idle: configuration.idleTimeout,
            remoteConfigurationProvider: { nil }
        )
        self.init(configuration: configuration, searchService: service)
    }

    internal init(configuration: RemoteSearchServerConfiguration, searchService: QuilloreSearchService) {
        self.configuration = configuration
        self.searchService = searchService
    }

    deinit {
        listener?.cancel()
        lock.lock()
        let connections = Array(activeConnections.values)
        activeConnections.removeAll()
        lock.unlock()
        for connection in connections {
            connection.cancel()
        }
    }

    public func start() async throws -> UInt16 {
        let token = configuration.bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw RemoteSearchServerError.emptyBearerToken
        }

        let host = try Self.resolveHost(configuration.host)
        let port: NWEndpoint.Port
        if configuration.port == 0 {
            port = .any
        } else if let resolvedPort = NWEndpoint.Port(rawValue: configuration.port) {
            port = resolvedPort
        } else {
            throw RemoteSearchServerError.listenerFailed("Invalid port \(configuration.port)")
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: host, port: port)

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw RemoteSearchServerError.listenerFailed(String(describing: error))
        }

        lock.withLock {
            self.listener = listener
            self.stopped = false
        }

        return try await withCheckedThrowingContinuation { continuation in
            let box = ServerContinuationBox<UInt16>(continuation)
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    listener?.stateUpdateHandler = nil
                    let bound = listener?.port?.rawValue ?? self.configuration.port
                    box.resume(returning: bound)
                case .failed(let error):
                    listener?.stateUpdateHandler = nil
                    box.resume(throwing: RemoteSearchServerError.listenerFailed(String(describing: error)))
                case .cancelled:
                    listener?.stateUpdateHandler = nil
                    box.resume(throwing: RemoteSearchServerError.listenerFailed("Listener cancelled"))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }
    }

    public func stop() async {
        let (currentListener, connections) = lock.withLock { () -> (NWListener?, [NWConnection]) in
            stopped = true
            let currentListener = listener
            listener = nil
            let connections = Array(activeConnections.values)
            activeConnections.removeAll()
            return (currentListener, connections)
        }

        currentListener?.cancel()
        for connection in connections {
            connection.cancel()
        }
        await searchService.invalidateEmbedder()
    }

    // MARK: - Connection lifecycle

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        lock.lock()
        if stopped {
            lock.unlock()
            connection.cancel()
            return
        }
        activeConnections[id] = connection
        lock.unlock()

        let timeout = ConnectionTimeout(queue: queue, seconds: 10) { [weak self, weak connection] in
            guard let connection else { return }
            self?.sendErrorAndClose(connection, status: 408, reason: "Request Timeout", message: "request timed out")
        }

        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                timeout.cancel()
                self?.releaseConnection(connection)
            } else if case .cancelled = state {
                timeout.cancel()
                self?.releaseConnection(connection)
            }
        }
        connection.start(queue: queue)
        readHeaders(connection: connection, buffer: Data(), timeout: timeout)
    }

    private func releaseConnection(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        lock.withLock {
            _ = activeConnections.removeValue(forKey: id)
        }
    }

    private func readHeaders(connection: NWConnection, buffer: Data, timeout: ConnectionTimeout) {
        let maxHeaderBytes = 16 * 1024
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else {
                timeout.cancel()
                connection.cancel()
                return
            }
            var buffer = buffer
            if let data {
                buffer.append(data)
            }
            if let delimiter = buffer.range(of: Data([13, 10, 13, 10])) {
                let headerData = buffer.subdata(in: buffer.startIndex..<delimiter.lowerBound)
                let initialBody = buffer.subdata(in: delimiter.upperBound..<buffer.endIndex)
                self.parseHeadersAndReadBody(
                    connection: connection,
                    headerData: headerData,
                    initialBody: initialBody,
                    timeout: timeout
                )
                return
            }
            if buffer.count > maxHeaderBytes {
                timeout.cancel()
                self.sendErrorAndClose(connection, status: 431, reason: "Request Header Fields Too Large", message: "headers too large")
                return
            }
            if isComplete || error != nil {
                timeout.cancel()
                self.sendErrorAndClose(connection, status: 400, reason: "Bad Request", message: "incomplete HTTP request")
                return
            }
            self.readHeaders(connection: connection, buffer: buffer, timeout: timeout)
        }
    }

    private func parseHeadersAndReadBody(
        connection: NWConnection,
        headerData: Data,
        initialBody: Data,
        timeout: ConnectionTimeout
    ) {
        let headerText = String(decoding: headerData, as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            timeout.cancel()
            sendErrorAndClose(connection, status: 400, reason: "Bad Request", message: "missing request line")
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            timeout.cancel()
            sendErrorAndClose(connection, status: 400, reason: "Bad Request", message: "malformed request line")
            return
        }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = Self.extractPath(from: rawTarget)

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            headers[name] = value
        }

        if let transferEncoding = headers["transfer-encoding"],
           transferEncoding.lowercased().contains("chunked") {
            timeout.cancel()
            sendErrorAndClose(connection, status: 400, reason: "Bad Request", message: "chunked transfer encoding is not supported")
            return
        }

        let contentLength: Int
        if let rawLength = headers["content-length"] {
            guard let parsed = Int(rawLength), parsed >= 0 else {
                timeout.cancel()
                sendErrorAndClose(connection, status: 400, reason: "Bad Request", message: "invalid Content-Length")
                return
            }
            guard parsed <= configuration.maxRequestBodyBytes else {
                timeout.cancel()
                sendErrorAndClose(connection, status: 413, reason: "Payload Too Large", message: "request body exceeds limit")
                return
            }
            contentLength = parsed
        } else {
            contentLength = 0
        }

        if initialBody.count >= contentLength {
            timeout.cancel()
            let body = contentLength == 0 ? Data() : Data(initialBody.prefix(contentLength))
            dispatchRequest(connection: connection, method: method, path: path, headers: headers, body: body)
            return
        }

        readBody(
            connection: connection,
            method: method,
            path: path,
            headers: headers,
            bodyBuffer: initialBody,
            expectedLength: contentLength,
            timeout: timeout
        )
    }

    private func readBody(
        connection: NWConnection,
        method: String,
        path: String,
        headers: [String: String],
        bodyBuffer: Data,
        expectedLength: Int,
        timeout: ConnectionTimeout
    ) {
        let remaining = expectedLength - bodyBuffer.count
        connection.receive(minimumIncompleteLength: 1, maximumLength: max(1, remaining)) { [weak self] data, _, isComplete, error in
            guard let self else {
                timeout.cancel()
                connection.cancel()
                return
            }
            var bodyBuffer = bodyBuffer
            if let data {
                bodyBuffer.append(data)
            }
            if bodyBuffer.count >= expectedLength {
                timeout.cancel()
                let exact = Data(bodyBuffer.prefix(expectedLength))
                self.dispatchRequest(connection: connection, method: method, path: path, headers: headers, body: exact)
                return
            }
            if isComplete || error != nil {
                timeout.cancel()
                self.sendErrorAndClose(connection, status: 400, reason: "Bad Request", message: "incomplete request body")
                return
            }
            self.readBody(
                connection: connection,
                method: method,
                path: path,
                headers: headers,
                bodyBuffer: bodyBuffer,
                expectedLength: expectedLength,
                timeout: timeout
            )
        }
    }

    // MARK: - Routing & JSON-RPC

    private func dispatchRequest(
        connection: NWConnection,
        method: String,
        path: String,
        headers: [String: String],
        body: Data
    ) {
        Task {
            let reply = await route(method: method, path: path, headers: headers, body: body)
            self.sendJSONResponse(connection, status: reply.status, reason: reply.reason, body: reply.body)
        }
    }

    private func route(
        method: String,
        path: String,
        headers: [String: String],
        body: Data
    ) async -> (status: Int, reason: String, body: Data) {
        if path == "/healthz" {
            guard method == "GET" else {
                return (405, "Method Not Allowed", Self.errorBody("method not allowed"))
            }
            let payload = await makeHealthz()
            let data = (try? JSONEncoder().encode(payload)) ?? Data("{}".utf8)
            return (200, "OK", data)
        }

        if path == "/rpc" {
            guard method == "POST" else {
                return (405, "Method Not Allowed", Self.errorBody("method not allowed"))
            }
            guard isAuthorized(headers["authorization"]) else {
                return (401, "Unauthorized", Self.errorBody("unauthorized"))
            }
            let rpcData = await handleRPC(body: body)
            return (200, "OK", rpcData)
        }

        return (404, "Not Found", Self.errorBody("not found"))
    }

    private func makeHealthz() async -> RemoteSearchHealthz {
        let status = await searchService.status
        return RemoteSearchHealthz(
            status: "ok",
            version: QuilloreVersion.current,
            modelLoaded: status.modelLoaded,
            matrixLoaded: status.matrixLoaded,
            idleSeconds: status.idleSeconds
        )
    }

    private func handleRPC(body: Data) async -> Data {
        let rawJSON: Any
        do {
            rawJSON = try JSONSerialization.jsonObject(with: body)
        } catch {
            return encodeRPCError(id: .null, code: JSONRPCErrorObject.parseError, message: "Parse error")
        }

        guard let envelope = rawJSON as? [String: Any] else {
            return encodeRPCError(id: .null, code: JSONRPCErrorObject.invalidRequest, message: "Invalid Request")
        }

        let rpcID: JSONRPCID
        if let rawID = envelope["id"] {
            if rawID is NSNull {
                rpcID = .null
            } else if let text = rawID as? String {
                rpcID = .string(text)
            } else if let num = rawID as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                rpcID = .int(num.intValue)
            } else {
                return encodeRPCError(id: .null, code: JSONRPCErrorObject.invalidRequest, message: "Invalid Request id")
            }
        } else {
            rpcID = .null
        }

        guard (envelope["jsonrpc"] as? String) == "2.0",
              let method = envelope["method"] as? String,
              !method.isEmpty
        else {
            return encodeRPCError(id: rpcID, code: JSONRPCErrorObject.invalidRequest, message: "Invalid Request")
        }

        switch method {
        case "health.ping":
            let healthz = await makeHealthz()
            let response = JSONRPCResponse(id: rpcID, result: healthz)
            return (try? JSONEncoder().encode(response)) ?? Data("{}".utf8)

        case "search.query":
            guard let rawParams = envelope["params"] as? [String: Any],
                  let paramsData = try? JSONSerialization.data(withJSONObject: rawParams),
                  let params = try? JSONDecoder().decode(RemoteSearchParams.self, from: paramsData)
            else {
                return encodeRPCError(id: rpcID, code: JSONRPCErrorObject.invalidParams, message: "Invalid params")
            }

            do {
                let result = try await searchService.search(
                    vaultRoot: configuration.vaultRoot,
                    query: params.query,
                    mode: params.mode ?? .hybrid,
                    top: params.top ?? 8,
                    collection: params.collection,
                    tag: params.tag,
                    year: params.year,
                    fallbackToLocalLexicalOnEmbedderError: true
                )
                let rpcResult = RemoteSearchResult(response: result.response, warning: result.warning)
                let response = JSONRPCResponse(id: rpcID, result: rpcResult)
                return (try? JSONEncoder().encode(response)) ?? Data("{}".utf8)
            } catch let error as SearchError {
                return encodeRPCError(id: rpcID, code: JSONRPCErrorObject.invalidParams, message: error.description)
            } catch let error as LibraryError {
                switch error {
                case .collectionNotFound, .invalidArgument:
                    return encodeRPCError(id: rpcID, code: JSONRPCErrorObject.invalidParams, message: error.description)
                default:
                    return encodeRPCError(id: rpcID, code: JSONRPCErrorObject.internalError, message: error.description)
                }
            } catch {
                return encodeRPCError(id: rpcID, code: JSONRPCErrorObject.internalError, message: String(describing: error))
            }

        default:
            return encodeRPCError(id: rpcID, code: JSONRPCErrorObject.methodNotFound, message: "Method not found: \(method)")
        }
    }

    private func encodeRPCError(id: JSONRPCID, code: Int, message: String) -> Data {
        let response = JSONRPCResponse<RemoteSearchResult>(
            id: id,
            error: JSONRPCErrorObject(code: code, message: message)
        )
        return (try? JSONEncoder().encode(response)) ?? Data("{}".utf8)
    }

    // MARK: - Auth & Response Helpers

    private func isAuthorized(_ headerValue: String?) -> Bool {
        guard let headerValue else { return false }
        let trimmed = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 7 else { return false }
        let prefix = String(trimmed.prefix(7))
        guard prefix.caseInsensitiveCompare("Bearer ") == .orderedSame else { return false }
        let provided = String(trimmed.dropFirst(7))
        return Self.constantTimeEquals(provided, configuration.bearerToken)
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        var diff: UInt8 = a.count == b.count ? 0 : 1
        let count = max(a.count, b.count)
        for index in 0..<count {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            diff |= (x ^ y)
        }
        return diff == 0
    }

    private func sendErrorAndClose(_ connection: NWConnection, status: Int, reason: String, message: String) {
        sendJSONResponse(connection, status: status, reason: reason, body: Self.errorBody(message))
    }

    private func sendJSONResponse(_ connection: NWConnection, status: Int, reason: String, body: Data) {
        let header = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(body.count)",
            "Connection: close",
            "Cache-Control: no-store",
            "",
            "",
        ].joined(separator: "\r\n")
        var packet = Data(header.utf8)
        packet.append(body)
        connection.send(content: packet, completion: .contentProcessed { [weak self] _ in
            connection.cancel()
            self?.releaseConnection(connection)
        })
    }

    private static func errorBody(_ message: String) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["error": message])) ?? Data("{\"error\":\"error\"}".utf8)
    }

    private static func extractPath(from rawTarget: String) -> String {
        if let qIndex = rawTarget.firstIndex(of: "?") {
            return String(rawTarget[..<qIndex])
        }
        return rawTarget
    }

    private static func resolveHost(_ host: String) throws -> NWEndpoint.Host {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw RemoteSearchServerError.invalidHost(host)
        }
        if let ipv4 = IPv4Address(trimmed) {
            return .ipv4(ipv4)
        }
        if let ipv6 = IPv6Address(trimmed) {
            return .ipv6(ipv6)
        }
        if trimmed.caseInsensitiveCompare("localhost") == .orderedSame,
           let loopback = IPv4Address("127.0.0.1") {
            return .ipv4(loopback)
        }
        throw RemoteSearchServerError.invalidHost(host)
    }
}

private final class ConnectionTimeout: @unchecked Sendable {
    private let workItem: DispatchWorkItem

    init(queue: DispatchQueue, seconds: TimeInterval, handler: @escaping @Sendable () -> Void) {
        let item = DispatchWorkItem(block: handler)
        self.workItem = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func cancel() {
        workItem.cancel()
    }
}

private final class ServerContinuationBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(throwing: error)
    }
}
#endif
