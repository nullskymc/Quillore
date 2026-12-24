import Foundation
import PDFKit
import QuilloreCore
import WebKit

/// Serves `quillore://local/` (and `quillore://app/`, the same files) from `WebApp/dist`
/// or the bundled fallback page. This slice does not draw a second interface.
@MainActor
final class QuilloreSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "quillore"

    private var activeTasks = Set<ObjectIdentifier>()

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask as AnyObject)
        activeTasks.insert(taskID)
        guard let url = urlSchemeTask.request.url, url.scheme?.lowercased() == Self.scheme else {
            finish(urlSchemeTask, id: taskID, error: URLError(.badURL))
            return
        }
        if url.host?.lowercased() == "figure" {
            serveFigure(urlSchemeTask, id: taskID, url: url)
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

    private func serveFigure(_ task: any WKURLSchemeTask, id: ObjectIdentifier, url: URL) {
        Task { @MainActor in
            guard self.activeTasks.contains(id) else { return }
            let raw = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let key = raw.removingPercentEncoding ?? raw
            guard !key.isEmpty, !key.contains("/"), ZoteroKey.isValid(key) else {
                self.finish(task, id: id, error: URLError(.fileDoesNotExist))
                return
            }
            let pngData: Data? = await Task.detached {
                Self.loadOrRenderFigure(annotationKey: key)
            }.value
            guard self.activeTasks.contains(id) else { return }
            guard let pngData else {
                self.finish(task, id: id, error: URLError(.fileDoesNotExist))
                return
            }
            let headers = [
                "Content-Type": "image/png",
                "Content-Length": String(pngData.count),
                "Cache-Control": "private, max-age=3600",
                "Access-Control-Allow-Origin": "*",
            ]
            self.complete(task, id: id, status: 200, headers: headers, body: pngData)
        }
    }

    private nonisolated static func loadOrRenderFigure(annotationKey: String) -> Data? {
        guard let vaultPath = QuilloreVaultRoot.currentPath() else { return nil }
        let vaultRoot = URL(fileURLWithPath: vaultPath, isDirectory: true)
        let cachedURL = PDFFigureRenderer.cacheURL(vaultRoot: vaultRoot, annotationKey: annotationKey)
        if FileManager.default.fileExists(atPath: cachedURL.path),
           let existing = try? Data(contentsOf: cachedURL),
           !existing.isEmpty {
            return existing
        }
        guard let store = try? AnnotationStore(vaultRoot: vaultRoot),
              let annotation = try? store.annotation(key: annotationKey),
              let located = try? LibraryStore.pdfAttachment(vaultRoot: vaultRoot, key: annotation.attachmentKey),
              case .allowed(let pdfURL) = PDFByteRange.resolve(vaultRoot: vaultRoot, relativePath: located.relativePath),
              FileManager.default.fileExists(atPath: pdfURL.path),
              let document = PDFDocument(url: pdfURL),
              annotation.pageIndex >= 0,
              annotation.pageIndex < document.pageCount,
              let page = document.page(at: annotation.pageIndex) else {
            return nil
        }
        let cgRects: [CGRect] = annotation.rects.compactMap { row in
            guard row.count >= 4 else { return nil }
            return CGRect(
                x: min(row[0], row[2]),
                y: min(row[1], row[3]),
                width: max(1, abs(row[2] - row[0])),
                height: max(1, abs(row[3] - row[1]))
            )
        }
        guard let first = cgRects.first else { return nil }
        let pdfRect = cgRects.dropFirst().reduce(first) { $0.union($1) }
        guard let rendered = PDFFigureRenderer.renderPNG(page: page, pdfRect: pdfRect, scale: 2.5) else {
            return nil
        }
        try? PDFFigureRenderer.saveCache(data: rendered, vaultRoot: vaultRoot, annotationKey: annotationKey)
        return rendered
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
}

/// One `AttachmentMaterializer` per vault configuration. Concurrent calls for the same key
/// share the actor's in-flight download.
actor AttachmentMaterializerCache {
    private var fingerprint: String?
    private var materializer: AttachmentMaterializer?

    func materializer(for vaultRoot: URL) async throws -> AttachmentMaterializer? {
        let config = try VaultBlobConfig.load(vaultRoot: vaultRoot)
        let userConfig = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
        let localBlobPath = (try? userConfig.localBlobPath(forVaultRoot: vaultRoot)) ?? ""
        let next = [
            vaultRoot.standardizedFileURL.path,
            config.activeBlobBackend ?? "",
            localBlobPath,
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

    private let bridges = NSHashTable<QuilloreBridge>.weakObjects()
    private let cache = AttachmentMaterializerCache()
    private let clock = ContinuousClock()
    private var lastEmit: [String: ContinuousClock.Instant] = [:]
    private var closedEpochs: Set<String> = []
    private var nextEpoch = 0

    func attach(bridge: QuilloreBridge) {
        bridges.add(bridge)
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
        for bridge in bridges.allObjects {
            bridge.emit(name: "attachment.download", payload: payload)
        }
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
