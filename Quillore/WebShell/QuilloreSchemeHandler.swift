import Foundation
import QuilloreCore
import WebKit

/// Serves `quillore://local/` (and `quillore://app/`, the same files) from `WebApp/dist`
/// or the bundled fallback page. This slice does not draw a second interface.
@MainActor
final class QuilloreSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "quillore"

    /// The cached `AttachmentMaterializer`. Missing files still return 404 immediately;
    /// the page downloads them with `attachments.materialize`.
    var missingPDFResolver: (any PDFMissingFileResolver)?

    private var activeTasks = Set<ObjectIdentifier>()

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask as AnyObject)
        activeTasks.insert(taskID)
        guard let url = urlSchemeTask.request.url, url.scheme?.lowercased() == Self.scheme else {
            finish(urlSchemeTask, id: taskID, error: URLError(.badURL))
            return
        }
        if url.host?.lowercased() == "pdf" {
            servePDF(urlSchemeTask, id: taskID, url: url)
            return
        }
        guard let resource = WebContentLocator.resource(forLocalURL: url) else {
            finish(urlSchemeTask, id: taskID, error: URLError(.fileDoesNotExist))
            return
        }
        guard activeTasks.contains(taskID) else { return }
        let headers = [
            "Content-Type": resource.mimeType,
            "Content-Length": String(resource.data.count),
            "Cache-Control": "no-store",
            "Access-Control-Allow-Origin": "*",
        ]
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
            finish(urlSchemeTask, id: taskID, error: URLError(.cannotParseResponse))
            return
        }
        guard activeTasks.contains(taskID) else { return }
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(resource.data)
        urlSchemeTask.didFinish()
        activeTasks.remove(taskID)
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        activeTasks.remove(ObjectIdentifier(urlSchemeTask as AnyObject))
    }

    private func finish(_ task: any WKURLSchemeTask, id: ObjectIdentifier, error: any Error) {
        guard activeTasks.remove(id) != nil else { return }
        task.didFailWithError(error)
    }

    private func servePDF(_ task: any WKURLSchemeTask, id: ObjectIdentifier, url: URL) {
        let method = task.request.httpMethod?.uppercased() ?? "GET"
        let range = task.request.value(forHTTPHeaderField: "Range")
        Task { @MainActor in
            guard self.activeTasks.contains(id) else { return }
            if method == "OPTIONS" {
                self.complete(task, id: id, status: 204, headers: PDFScheme.corsHeaders, body: Data())
                return
            }
            guard method == "GET" || method == "HEAD" else {
                let body = PDFScheme.json(["category": "method", "local_state": "missing"])
                self.complete(task, id: id, status: 405, headers: PDFScheme.jsonHeaders, body: body)
                return
            }
            let plan = await Task.detached {
                await PDFScheme.plan(url: url, range: range)
            }.value
            guard self.activeTasks.contains(id) else { return }
            switch plan {
            case .bytes(let status, let headers, let body):
                self.complete(task, id: id, status: status, headers: headers, body: method == "HEAD" ? Data() : body)
            case .file(let file):
                if method == "HEAD" {
                    self.complete(task, id: id, status: file.status, headers: file.headers, body: Data())
                } else {
                    await self.streamFile(task, id: id, file: file)
                }
            }
        }
    }

    private func complete(_ task: any WKURLSchemeTask, id: ObjectIdentifier, status: Int, headers: [String: String], body: Data) {
        guard activeTasks.contains(id) else { return }
        guard let url = task.request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
        else {
            finish(task, id: id, error: URLError(.cannotParseResponse))
            return
        }
        task.didReceive(response)
        if !body.isEmpty {
            task.didReceive(body)
        }
        guard activeTasks.remove(id) != nil else { return }
        task.didFinish()
    }

    /// Reads the requested slice with `FileHandle` and forwards each chunk. The file is not loaded whole.
    private func streamFile(_ task: any WKURLSchemeTask, id: ObjectIdentifier, file: PDFSchemeFile) async {
        guard activeTasks.contains(id), let url = task.request.url,
              let response = HTTPURLResponse(url: url, statusCode: file.status, httpVersion: "HTTP/1.1", headerFields: file.headers)
        else {
            activeTasks.remove(id)
            return
        }
        task.didReceive(response)
        if file.count <= 0 {
            guard activeTasks.remove(id) != nil else { return }
            task.didFinish()
            return
        }
        let source = file.url
        let start = file.start
        let count = file.count
        let chunks = AsyncStream<Data> { continuation in
            let reader = Task.detached {
                do {
                    let handle = try FileHandle(forReadingFrom: source)
                    defer { try? handle.close() }
                    try handle.seek(toOffset: UInt64(start))
                    var left = count
                    while left > 0 {
                        if Task.isCancelled { break }
                        let data = handle.readData(ofLength: Int(min(left, 256 * 1024)))
                        if data.isEmpty { break }
                        left -= Int64(data.count)
                        continuation.yield(data)
                    }
                } catch {
                    continuation.finish()
                    return
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                reader.cancel()
            }
        }
        for await data in chunks {
            if !activeTasks.contains(id) { return }
            task.didReceive(data)
        }
        guard activeTasks.remove(id) != nil else { return }
        task.didFinish()
    }
}

private struct PDFSchemeFile: Sendable {
    var url: URL
    var status: Int
    var start: Int64
    var count: Int64
    var headers: [String: String]
}

private enum PDFSchemePlan: Sendable {
    case bytes(status: Int, headers: [String: String], body: Data)
    case file(PDFSchemeFile)
}

/// Looks up `quillore://pdf/<key>` and decides the HTTP response. File bytes are read later.
private enum PDFScheme {
    static let corsHeaders = [
        "Access-Control-Allow-Origin": "*",
        "Access-Control-Allow-Headers": "Range",
        "Access-Control-Expose-Headers": "Accept-Ranges, Content-Length, Content-Range, Content-Type",
        "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
    ]

    static var jsonHeaders: [String: String] {
        var headers = corsHeaders
        headers["Content-Type"] = "application/json"
        headers["Cache-Control"] = "no-store"
        return headers
    }

    static func plan(url: URL, range: String?) async -> PDFSchemePlan {
        guard let key = attachmentKey(url) else {
            return status(400, ["category": "invalid_key", "local_state": "missing"])
        }
        guard let vault = QuilloreVaultRoot.currentPath() else {
            return status(404, ["category": "vault", "local_state": "missing"])
        }
        let root = URL(fileURLWithPath: vault, isDirectory: true)
        let located: PDFAttachmentLocation?
        do {
            located = try LibraryStore.pdfAttachment(vaultRoot: root, key: key)
        } catch {
            return status(404, missing(localState: "missing", downloadable: false))
        }
        guard let located else {
            return status(404, missing(localState: "missing", downloadable: false))
        }
        let relative = located.relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !relative.isEmpty else {
            return status(404, missing(localState: located.localState, downloadable: downloadable(vaultRoot: root, key: key)))
        }
        guard case .allowed(let resolved) = PDFByteRange.resolve(vaultRoot: root, relativePath: relative) else {
            return status(403, ["category": "forbidden", "local_state": located.localState])
        }
        let file = resolved
        if !isRegularFile(file) {
            return status(404, missing(localState: located.localState, downloadable: downloadable(vaultRoot: root, key: key)))
        }
        let length = fileLength(file)
        switch PDFByteRange.parse(header: range, fileLength: length) {
        case .unsatisfiable:
            var headers = corsHeaders
            headers["Content-Type"] = "application/pdf"
            headers["Accept-Ranges"] = "bytes"
            headers["Content-Range"] = "bytes */\(length)"
            headers["Content-Length"] = "0"
            headers["Cache-Control"] = "no-store"
            return .bytes(status: 416, headers: headers, body: Data())
        case .complete:
            noteAccess(vaultRoot: root, key: key)
            return .file(PDFSchemeFile(
                url: file,
                status: 200,
                start: 0,
                count: length,
                headers: fileHeaders(status: 200, start: 0, count: length, total: length)
            ))
        case .partial(let start, let end):
            if start == 0 {
                noteAccess(vaultRoot: root, key: key)
            }
            let count = end - start + 1
            return .file(PDFSchemeFile(
                url: file,
                status: 206,
                start: start,
                count: count,
                headers: fileHeaders(status: 206, start: start, count: count, total: length)
            ))
        }
    }

    private static func noteAccess(vaultRoot: URL, key: String) {
        Task.detached(priority: .utility) {
            try? AttachmentAccessRecorder.record(vaultRoot: vaultRoot, attachmentKey: key)
        }
    }

    private static func attachmentKey(_ url: URL) -> String? {
        let raw = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !raw.isEmpty, !raw.contains("/") else { return nil }
        let key = raw.removingPercentEncoding ?? raw
        return ZoteroKey.isValid(key) ? key : nil
    }

    private static func missing(localState: String, downloadable: Bool) -> [String: Any] {
        [
            "category": "missing",
            "downloadable": downloadable,
            "local_state": localState,
        ]
    }

    /// Backend configured, and either a remote blob record or a Zotero imported file with credentials.
    private static func downloadable(vaultRoot: URL, key: String) -> Bool {
        guard let facts = try? PDFAttachmentAvailability.facts(vaultRoot: vaultRoot, key: key) else { return false }
        let config = (try? VaultBlobConfig.load(vaultRoot: vaultRoot)) ?? VaultBlobConfig()
        return PDFAttachmentAvailability.isDownloadable(
            backendConfigured: PDFAttachmentAvailability.backendConfigured(config),
            remoteBackend: facts.remoteBackend,
            linkMode: facts.linkMode,
            zoteroConfigured: zoteroConfigured()
        )
    }

    private static func zoteroConfigured() -> Bool {
        let store = QuilloreCredentials.production()
        let service = KeychainPersonalKeyAuthProvider.keychainService
        let user = (try? store.copyPassword(service: service, account: KeychainPersonalKeyAuthProvider.userIDAccount)) ?? ""
        let key = (try? store.copyPassword(service: service, account: KeychainPersonalKeyAuthProvider.apiKeyAccount)) ?? ""
        return !user.isEmpty && !key.isEmpty
    }

    private static func status(_ code: Int, _ object: [String: Any]) -> PDFSchemePlan {
        var headers = jsonHeaders
        let body = json(object)
        headers["Content-Length"] = String(body.count)
        return .bytes(status: code, headers: headers, body: body)
    }

    static func json(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    private static func fileHeaders(status: Int, start: Int64, count: Int64, total: Int64) -> [String: String] {
        var headers = corsHeaders
        headers["Content-Type"] = "application/pdf"
        headers["Accept-Ranges"] = "bytes"
        headers["Content-Length"] = String(count)
        headers["Cache-Control"] = "no-store"
        if status == 206 {
            let end = count > 0 ? start + count - 1 : start
            headers["Content-Range"] = "bytes \(start)-\(end)/\(total)"
        }
        return headers
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private static func fileLength(_ url: URL) -> Int64 {
        let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        return Int64(size ?? 0)
    }
}

/// One `AttachmentMaterializer` per vault configuration. Concurrent calls for the same key
/// share the actor's in-flight download.
actor AttachmentMaterializerCache {
    private var fingerprint: String?
    private var materializer: AttachmentMaterializer?

    func materializer(for vaultRoot: URL) async throws -> AttachmentMaterializer? {
        let config = try VaultBlobConfig.load(vaultRoot: vaultRoot)
        let next = [
            vaultRoot.standardizedFileURL.path,
            config.activeBlobBackend ?? "",
            config.localBlobPath ?? "",
            config.cachePolicy,
            String(config.maxCacheGB),
        ].joined(separator: "\n")
        if next == fingerprint {
            return materializer
        }
        let made = try await AttachmentMaterializer.make(
            vaultRoot: vaultRoot,
            transport: URLSessionHTTPTransport(),
            keychain: QuilloreCredentials.production()
        )
        fingerprint = next
        materializer = made
        return made
    }
}

private struct MaterializedAttachment: Encodable {
    var attachmentKey: String
    var localState: String
}

private final class DownloadByteBox: @unchecked Sendable {
    private let lock = NSLock()
    private var completed: Int64 = 0
    private var total: Int64 = 0

    func update(_ progress: BlobTransferProgress) {
        lock.lock()
        completed = progress.bytesCompleted
        total = progress.totalBytes
        lock.unlock()
    }

    func snapshot() -> (Int64, Int64) {
        lock.lock()
        defer { lock.unlock() }
        return (completed, total)
    }
}

@MainActor
final class AttachmentDownloadCenter {
    static let shared = AttachmentDownloadCenter()

    private weak var bridge: QuilloreBridge?
    private weak var schemeHandler: QuilloreSchemeHandler?
    private let cache = AttachmentMaterializerCache()
    private let clock = ContinuousClock()
    private var lastEmit: [String: ContinuousClock.Instant] = [:]
    private var closedEpochs: Set<String> = []
    private var nextEpoch = 0

    func attach(bridge: QuilloreBridge, schemeHandler: QuilloreSchemeHandler) {
        self.bridge = bridge
        self.schemeHandler = schemeHandler
        Task { await self.refreshResolver() }
    }

    func materialize(attachmentKey: String) async -> SettingsReply {
        guard ZoteroKey.isValid(attachmentKey) else {
            return .failure(LocalizedBridgeError(message: "附件标识不正确", category: "invalidFormat"))
        }
        guard let path = QuilloreVaultRoot.currentPath() else {
            return .failure(LocalizedBridgeError(message: "还没有选择文献库", category: "vault"))
        }
        let epoch = openEpoch(attachmentKey)
        emit(key: attachmentKey, epoch: epoch, state: "downloading", bytes: 0, total: 0, message: nil, force: true)
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let box = DownloadByteBox()
        do {
            let made = try await cache.materializer(for: root)
            schemeHandler?.missingPDFResolver = made
            guard let made else {
                let reply = SettingsReply.failure(LocalizedBridgeError(message: "未配置附件存储，无法下载", category: "unavailable"))
                emit(key: attachmentKey, epoch: epoch, state: "failed", bytes: 0, total: 0, message: Self.replyMessage(reply), force: true)
                return reply
            }
            _ = try await made.materialize(attachmentKey: attachmentKey) { progress in
                box.update(progress)
                let completed = progress.bytesCompleted
                let total = progress.totalBytes
                Task { @MainActor in
                    AttachmentDownloadCenter.shared.emit(
                        key: attachmentKey,
                        epoch: epoch,
                        state: "downloading",
                        bytes: completed,
                        total: total,
                        message: nil,
                        force: false
                    )
                }
            }
            let (completed, total) = box.snapshot()
            emit(key: attachmentKey, epoch: epoch, state: "done", bytes: completed, total: total, message: nil, force: true)
            return .success(MaterializedAttachment(attachmentKey: attachmentKey, localState: "present"))
        } catch {
            let reply = SettingsReply.failure(error)
            let (completed, total) = box.snapshot()
            emit(key: attachmentKey, epoch: epoch, state: "failed", bytes: completed, total: total, message: Self.replyMessage(reply), force: true)
            return reply
        }
    }

    func sharedMaterializer(vaultRoot: URL) async -> AttachmentMaterializer? {
        try? await cache.materializer(for: vaultRoot)
    }

    private func refreshResolver() async {
        guard let path = QuilloreVaultRoot.currentPath() else {
            schemeHandler?.missingPDFResolver = nil
            return
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        do {
            schemeHandler?.missingPDFResolver = try await cache.materializer(for: root)
        } catch {
            schemeHandler?.missingPDFResolver = nil
        }
    }

    private func openEpoch(_ key: String) -> Int {
        _ = key
        nextEpoch += 1
        return nextEpoch
    }

    private func emit(key: String, epoch: Int, state: String, bytes: Int64, total: Int64, message: String?, force: Bool) {
        let token = "\(key)#\(epoch)"
        if state == "downloading", closedEpochs.contains(token) { return }
        if !shouldEmit(key: key, force: force) { return }
        if state == "done" || state == "failed" {
            closedEpochs.insert(token)
        }
        var payload: [String: Any] = [
            "attachmentKey": key,
            "bytesCompleted": NSNumber(value: bytes),
            "state": state,
            "totalBytes": NSNumber(value: total),
        ]
        if let message, !message.isEmpty {
            payload["message"] = message
        }
        bridge?.emit(name: "attachment.download", payload: payload)
    }

    private func shouldEmit(key: String, force: Bool) -> Bool {
        let now = clock.now
        if !force, let previous = lastEmit[key], now - previous < .milliseconds(150) {
            return false
        }
        lastEmit[key] = now
        return true
    }

    private static func replyMessage(_ reply: SettingsReply) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: reply.json) as? [String: Any],
              let message = object["message"] as? String,
              !message.isEmpty
        else { return "附件没有下载完成" }
        return message
    }
}
