import Foundation
import Network

struct GoogleDriveLoopbackEndpoint: Sendable, Equatable {
    var uri: String
}

/// One-shot HTTP server on 127.0.0.1. The browser step stays outside this type.
final class GoogleDriveLoopbackServer: @unchecked Sendable {
    private let expectedState: String
    private let timeout: TimeInterval
    private let queue = DispatchQueue(label: "com.nullskymc.quillore.gdrive.loopback")
    private let lock = NSLock()
    private var listener: NWListener?
    private var waiter: CheckedContinuation<String, Error>?
    private var pending: Result<String, GoogleDriveAuthError>?
    private var completed = false
    private var accepted = false
    private var timeoutWork: DispatchWorkItem?

    init(expectedState: String, timeout: TimeInterval) {
        self.expectedState = expectedState
        self.timeout = timeout
    }

    deinit {
        timeoutWork?.cancel()
        listener?.cancel()
    }

    func start() async throws -> GoogleDriveLoopbackEndpoint {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if let host = IPv4Address("127.0.0.1") {
            parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(host), port: .any)
        }
        let listener = try NWListener(using: parameters)
        self.listener = listener
        return try await withCheckedThrowingContinuation { continuation in
            let box = ContinuationBox(continuation)
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    listener?.stateUpdateHandler = nil
                    guard let port = listener?.port else {
                        box.resume(throwing: GoogleDriveAuthError.loopbackFailed("Listener has no port"))
                        return
                    }
                    box.resume(returning: GoogleDriveLoopbackEndpoint(uri: "http://127.0.0.1:\(port.rawValue)/"))
                case .failed(let error):
                    box.resume(throwing: GoogleDriveAuthError.loopbackFailed(String(describing: error)))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.receive(connection)
            }
            listener.start(queue: queue)
        }
    }

    func waitForCallback() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let pending {
                self.pending = nil
                lock.unlock()
                continuation.resume(with: pending.mapError { $0 as Error })
                return
            }
            if completed {
                lock.unlock()
                continuation.resume(throwing: GoogleDriveAuthError.loopbackFailed("Login listener is already closed"))
                return
            }
            waiter = continuation
            lock.unlock()
            let work = DispatchWorkItem { [weak self] in
                self?.finish(.failure(.timedOut))
            }
            lock.lock()
            timeoutWork = work
            lock.unlock()
            queue.asyncAfter(deadline: .now() + timeout, execute: work)
        }
    }

    func cancel() {
        finish(.failure(.loopbackFailed("cancelled")))
    }

    private func receive(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, buffer: Data())
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var buffer = buffer
            if let data {
                buffer.append(data)
            }
            if let range = buffer.range(of: Data([13, 10, 13, 10])) {
                let head = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
                self.handle(head: head, connection: connection)
                return
            }
            if buffer.count > 16 * 1024 || isComplete || error != nil {
                self.respond(
                    connection,
                    status: 400,
                    message: "登录回调不完整，可以关闭此页。",
                    result: .failure(.loopbackFailed("Incomplete callback"))
                )
                return
            }
            self.read(connection, buffer: buffer)
        }
    }

    private func handle(head: Data, connection: NWConnection) {
        let text = String(decoding: head, as: UTF8.self)
        guard let requestLine = text.components(separatedBy: "\r\n").first else {
            respond(connection, status: 400, message: "登录回调不完整，可以关闭此页。", result: .failure(.loopbackFailed("Incomplete callback")))
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            respond(connection, status: 400, message: "登录回调不完整，可以关闭此页。", result: .failure(.loopbackFailed("Incomplete callback")))
            return
        }
        let method = String(parts[0])
        let target = String(parts[1])
        if target.hasPrefix("/favicon") {
            respond(connection, status: 404, message: "", result: nil)
            return
        }
        guard method == "GET" else {
            respond(connection, status: 405, message: "登录回调无效，可以关闭此页。", result: .failure(.loopbackFailed("Unsupported method")))
            return
        }
        lock.lock()
        if accepted {
            lock.unlock()
            respond(connection, status: 409, message: "登录已结束，可以关闭此页。", result: nil)
            return
        }
        accepted = true
        lock.unlock()

        let items = queryItems(target)
        if (items["state"] ?? "") != expectedState {
            respond(connection, status: 400, message: "登录校验失败，可以关闭此页。", result: .failure(.stateMismatch))
            return
        }
        if let error = items["error"], !error.isEmpty {
            if error == "access_denied" {
                respond(connection, status: 200, message: "授权已取消，可以关闭此页。", result: .failure(.accessDenied))
            } else {
                respond(
                    connection,
                    status: 200,
                    message: "登录未完成，可以关闭此页。",
                    result: .failure(.authorizationFailed(code: error, description: items["error_description"] ?? ""))
                )
            }
            return
        }
        guard let code = items["code"], !code.isEmpty else {
            respond(connection, status: 400, message: "登录回调缺少授权码，可以关闭此页。", result: .failure(.missingAuthorizationCode))
            return
        }
        respond(connection, status: 200, message: "登录已完成，可以关闭此页。", result: .success(code))
    }

    private func queryItems(_ target: String) -> [String: String] {
        let absolute: String
        if target.hasPrefix("http://") || target.hasPrefix("https://") {
            absolute = target
        } else if target.hasPrefix("/") {
            absolute = "http://127.0.0.1" + target
        } else {
            absolute = "http://127.0.0.1/" + target
        }
        guard let components = URLComponents(string: absolute) else { return [:] }
        var items: [String: String] = [:]
        for item in components.queryItems ?? [] {
            items[item.name] = item.value ?? ""
        }
        return items
    }

    private func respond(_ connection: NWConnection, status: Int, message: String, result: Result<String, GoogleDriveAuthError>?) {
        let html = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Quillore</title></head><body><p>\(message)</p></body></html>"
        let body = Data(html.utf8)
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 409: reason = "Conflict"
        default: reason = "Bad Request"
        }
        let header = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Type: text/html; charset=utf-8",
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
            if let result {
                self?.finish(result)
            }
        })
    }

    private func finish(_ result: Result<String, GoogleDriveAuthError>) {
        lock.lock()
        if completed {
            lock.unlock()
            return
        }
        completed = true
        let waiter = self.waiter
        self.waiter = nil
        if waiter == nil {
            pending = result
        }
        let work = timeoutWork
        timeoutWork = nil
        lock.unlock()
        work?.cancel()
        listener?.cancel()
        waiter?.resume(with: result.mapError { $0 as Error })
    }
}

private final class ContinuationBox<T: Sendable>: @unchecked Sendable {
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
