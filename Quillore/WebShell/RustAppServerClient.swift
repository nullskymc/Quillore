import Darwin
import Foundation
import QuilloreCore
import Security

/// Boxes a non-Sendable JSON dictionary/tuple so it can cross concurrency domains.
/// The wrapped value is only read after the hand-off, never mutated concurrently.
struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) {
        self.value = value
    }
}

/// POSIX Unix Domain Socket client for the Rust `quillore app-server` process.
///
/// Protocol framing matches `protocol/rpc-schema.json`:
/// - First line: 32-byte hex auth token (5s server timeout)
/// - Handshake: verifies `identity` fingerprint
/// - `sequence == 0`: one-way notifications (`shutdown`, `vault.changed`, `cancel`)
/// - `sequence > 0`: RPC request/response
/// - `sequence == -1`: server streaming feed (`sync.status`, `ingest.progress`, `model.progress`)
/// - `sequence <= -2`: reverse requests from Rust to macOS shell (`embed.compute` via CoreML ANE)
final class RustAppServerClient: @unchecked Sendable {
    static let expectedIdentityFingerprint =
        "7536d55ebcbd3839ca93e07c69c22023911cbce8721d54fcd4ffc47f41191a88"

    /// Core domain RPCs that can be routed to the Rust `app-server` when active.
    /// Native macOS UI/PDF/window methods (`pdf.*`, `window.*`, `system.*`) stay in Swift.
    static let routableMethods: Set<String> = [
        "library.status",
        "items.list",
        "items.get",
        "items.create",
        "items.update",
        "items.delete",
        "items.purge",
        "collections.list",
        "collections.create",
        "collections.delete",
        "notes.list",
        "notes.create",
        "annotations.list",
        "annotations.create",
        "search.query",
        "sync.status",
        "sync.run",
        "export.bibtex",
    ]

    enum ClientError: Error, LocalizedError {
        case binaryNotFound
        case socketCreationFailed
        case connectTimeout(String)
        case handshakeFailed(String)
        case identityMismatch(String)
        case disconnected

        var errorDescription: String? {
            switch self {
            case .binaryNotFound: return "Rust quillore binary not found"
            case .socketCreationFailed: return "Failed to create AF_UNIX socket"
            case .connectTimeout(let path): return "Timed out connecting to app-server at \(path)"
            case .handshakeFailed(let msg): return "app-server handshake failed: \(msg)"
            case .identityMismatch(let got): return "Protocol identity mismatch: \(got)"
            case .disconnected: return "app-server disconnected"
            }
        }
    }

    var onFeedEvent: (@Sendable (String, [String: Any]) -> Void)?

    private let lock = NSLock()
    private var process: Process?
    private var fd: Int32 = -1
    private var socketPath: String?
    private var nextSeq: Int64 = 1
    typealias CallReply = (Bool, [String: Any]?, [String: Any]?)
    private var pending: [Int64: CheckedContinuation<UncheckedSendable<CallReply>, Error>] = [:]
    private let readQueue = DispatchQueue(label: "site.nullskymc.quillore.rust-app-server.read", qos: .userInitiated)
    private let writeQueue = DispatchQueue(label: "site.nullskymc.quillore.rust-app-server.write", qos: .userInitiated)

    static var isEnabled: Bool {
        let env = ProcessInfo.processInfo.environment["QUILLORE_RUST_CORE"]
        if env == "0" || env == "false" { return false }
        if env == "1" || env == "true" { return locateBinary() != nil }
        // Auto-enable only if a bundled Rust quillore binary exists inside the app bundle.
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            let bundled = execDir.appendingPathComponent("quillore-rust")
            if FileManager.default.isExecutableFile(atPath: bundled.path) {
                return true
            }
        }
        return false
    }

    static func locateBinary() -> URL? {
        if let envPath = ProcessInfo.processInfo.environment["QUILLORE_RUST_BIN"],
           FileManager.default.isExecutableFile(atPath: envPath) {
            return URL(fileURLWithPath: envPath)
        }
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            for name in ["quillore-rust", "quillore"] {
                let cand = execDir.appendingPathComponent(name)
                if FileManager.default.isExecutableFile(atPath: cand.path) {
                    return cand
                }
            }
        }
        for path in ["/usr/local/bin/quillore", "/opt/homebrew/bin/quillore"] {
            if FileManager.default.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    private static func randomHex(bytes count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    func start(vaultPath: String) throws {
        guard let binary = Self.locateBinary() else {
            throw ClientError.binaryNotFound
        }
        let token = Self.randomHex(bytes: 32)
        let sockPath = NSTemporaryDirectory() + "quillore-macos-\(Self.randomHex(bytes: 8)).sock"
        try? FileManager.default.removeItem(atPath: sockPath)

        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["--vault", vaultPath, "app-server", "--socket", sockPath, "--token", token]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        try proc.run()

        let connectedFD = try connectUnixSocket(path: sockPath, timeoutSeconds: 5.0)
        lock.lock()
        self.process = proc
        self.fd = connectedFD
        self.socketPath = sockPath
        lock.unlock()

        try writeRawLine(fd: connectedFD, line: token)
        guard let hsLine = readRawLine(fd: connectedFD),
              let hsData = hsLine.data(using: .utf8),
              let hsObj = try? JSONSerialization.jsonObject(with: hsData) as? [String: Any],
              (hsObj["ok"] as? Bool) == true,
              let result = hsObj["result"] as? [String: Any],
              let identity = result["identity"] as? String
        else {
            stop()
            throw ClientError.handshakeFailed("invalid handshake frame")
        }
        guard identity == Self.expectedIdentityFingerprint else {
            stop()
            throw ClientError.identityMismatch(identity)
        }

        readQueue.async { [weak self] in
            self?.runReadLoop(fd: connectedFD)
        }
    }

    func call(method: String, params boxedParams: UncheckedSendable<[String: Any]>) async throws -> UncheckedSendable<CallReply> {
        let params = boxedParams.value
        let (seq, currentFD): (Int64, Int32) = lock.withLock {
            let s = nextSeq
            nextSeq += 1
            return (s, fd)
        }
        guard currentFD >= 0 else {
            throw ClientError.disconnected
        }
        let frame: [String: Any] = [
            "sequence": seq,
            "method": method,
            "params": params,
        ]
        let data = try JSONSerialization.data(withJSONObject: frame)
        guard let line = String(data: data, encoding: .utf8) else {
            throw ClientError.disconnected
        }

        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                pending[seq] = continuation
            }
            writeQueue.async { [weak self] in
                do {
                    try self?.writeRawLine(fd: currentFD, line: line)
                } catch {
                    if let cont = self?.lock.withLock({ self?.pending.removeValue(forKey: seq) }) {
                        cont.resume(throwing: error)
                    }
                }
            }
        }
    }

    func stop() {
        let (currentFD, proc, sock, leftovers): (Int32, Process?, String?, [CheckedContinuation<UncheckedSendable<CallReply>, Error>]) = lock.withLock {
            let f = fd
            fd = -1
            let p = process
            process = nil
            let s = socketPath
            socketPath = nil
            let conts = Array(pending.values)
            pending.removeAll()
            return (f, p, s, conts)
        }
        for cont in leftovers {
            cont.resume(throwing: ClientError.disconnected)
        }
        if currentFD >= 0 {
            let shutdown = "{\"sequence\":0,\"method\":\"shutdown\",\"params\":{}}"
            try? writeRawLine(fd: currentFD, line: shutdown)
            Darwin.close(currentFD)
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
        if let sock {
            try? FileManager.default.removeItem(atPath: sock)
        }
    }

    deinit {
        stop()
    }

    // MARK: - Read loop & CoreML ANE reverse request handler

    private func runReadLoop(fd: Int32) {
        while let line = readRawLine(fd: fd) {
            guard !line.isEmpty,
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let seqNum = obj["sequence"] as? NSNumber
            else { continue }
            let seq = seqNum.int64Value

            if seq == -1 {
                let method = obj["method"] as? String ?? ""
                let payload = obj["params"] as? [String: Any] ?? [:]
                onFeedEvent?(method, payload)
            } else if seq <= -2 {
                let method = obj["method"] as? String ?? ""
                let boxedParams = UncheckedSendable(obj["params"] as? [String: Any] ?? [:])
                Task { [weak self] in
                    await self?.handleReverseRequest(fd: fd, sequence: seq, method: method, params: boxedParams.value)
                }
            } else if seq > 0 {
                let ok = (obj["ok"] as? Bool) ?? false
                let result = obj["result"] as? [String: Any]
                let error = obj["error"] as? [String: Any]
                if let cont = lock.withLock({ pending.removeValue(forKey: seq) }) {
                    cont.resume(returning: UncheckedSendable((ok, result, error)))
                }
            }
        }
        stop()
    }

    /// Handles `sequence <= -2` reverse requests from Rust core (e.g., `embed.compute` on CoreML ANE).
    private func handleReverseRequest(fd: Int32, sequence: Int64, method: String, params: [String: Any]) async {
        guard method == "embed.compute" else {
            sendReverseReply(fd: fd, sequence: sequence, ok: false, result: nil, errorMessage: "Unsupported reverse method: \(method)")
            return
        }
        let texts = params["texts"] as? [String] ?? []
        let purposeRaw = params["purpose"] as? String ?? "passage"
        let purpose: EmbeddingPurpose = purposeRaw == "query" ? .query : .passage

        do {
            let embedder = try await CoreMLEmbedder.load()
            defer { embedder.release() }
            var vectors: [[Double]] = []
            vectors.reserveCapacity(texts.count)
            for text in texts {
                let vec = try embedder.embed(text: text, purpose: purpose)
                vectors.append(vec.map(Double.init))
            }
            sendReverseReply(fd: fd, sequence: sequence, ok: true, result: ["embeddings": vectors], errorMessage: nil)
        } catch {
            sendReverseReply(fd: fd, sequence: sequence, ok: false, result: nil, errorMessage: error.localizedDescription)
        }
    }

    private func sendReverseReply(fd: Int32, sequence: Int64, ok: Bool, result: [String: Any]?, errorMessage: String?) {
        var frame: [String: Any] = ["sequence": sequence, "ok": ok]
        if let result { frame["result"] = result }
        if let errorMessage { frame["error"] = ["message": errorMessage, "category": "unavailable"] }
        guard let data = try? JSONSerialization.data(withJSONObject: frame),
              let line = String(data: data, encoding: .utf8)
        else { return }
        writeQueue.async { [weak self] in
            try? self?.writeRawLine(fd: fd, line: line)
        }
    }

    // MARK: - POSIX UDS helpers

    private func connectUnixSocket(path: String, timeoutSeconds: Double) throws -> Int32 {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            if sock < 0 { throw ClientError.socketCreationFailed }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            if bytes.count < MemoryLayout.size(ofValue: addr.sun_path) {
                withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
                    for (i, b) in bytes.enumerated() {
                        rawBuf[i] = b
                    }
                    rawBuf[bytes.count] = 0
                }
                let rc = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.connect(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                if rc == 0 {
                    return sock
                }
            }
            Darwin.close(sock)
            Thread.sleep(forTimeInterval: 0.025)
        }
        throw ClientError.connectTimeout(path)
    }

    private func writeRawLine(fd: Int32, line: String) throws {
        let payload = Array((line + "\n").utf8)
        var offset = 0
        while offset < payload.count {
            let written = payload.withUnsafeBytes { buf in
                Darwin.write(fd, buf.baseAddress!.advanced(by: offset), payload.count - offset)
            }
            if written <= 0 { throw ClientError.disconnected }
            offset += written
        }
    }

    private func readRawLine(fd: Int32) -> String? {
        var bytes: [UInt8] = []
        var ch: UInt8 = 0
        while true {
            let n = Darwin.read(fd, &ch, 1)
            if n <= 0 {
                return bytes.isEmpty ? nil : String(bytes: bytes, encoding: .utf8)
            }
            if ch == 0x0A {
                return String(bytes: bytes, encoding: .utf8)
            }
            if ch != 0x0D {
                bytes.append(ch)
            }
        }
    }
}
