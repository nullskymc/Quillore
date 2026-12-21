#if os(macOS)
import CoreML
import CryptoKit
import Foundation

public struct ModelStatus: Codable, Equatable, Sendable {
    public var embedderID: String
    public var installed: Bool
    public var isManagedInstall: Bool
    public var neuralEngineAvailable: Bool
    public var path: String
    public var installDirectory: String
    public var diskBytes: Int64
    public var downloadURL: String
    public var expectedDownloadBytes: Int64
    public var expectedSHA256: String

    public init(
        embedderID: String,
        installed: Bool,
        isManagedInstall: Bool,
        neuralEngineAvailable: Bool,
        path: String,
        installDirectory: String,
        diskBytes: Int64,
        downloadURL: String,
        expectedDownloadBytes: Int64,
        expectedSHA256: String
    ) {
        self.embedderID = embedderID
        self.installed = installed
        self.isManagedInstall = isManagedInstall
        self.neuralEngineAvailable = neuralEngineAvailable
        self.path = path
        self.installDirectory = installDirectory
        self.diskBytes = diskBytes
        self.downloadURL = downloadURL
        self.expectedDownloadBytes = expectedDownloadBytes
        self.expectedSHA256 = expectedSHA256
    }
}

public struct ModelDownloadProgress: Codable, Equatable, Sendable {
    public var phase: String
    public var bytesCompleted: Int64
    public var totalBytes: Int64

    public init(phase: String, bytesCompleted: Int64, totalBytes: Int64) {
        self.phase = phase
        self.bytesCompleted = bytesCompleted
        self.totalBytes = totalBytes
    }
}

public enum ModelInstallerError: Error, Equatable, Sendable, CustomStringConvertible {
    case unsupportedURL(String)
    case downloadFailed(String)
    case cancelled
    case checksumMismatch(expected: String, actual: String)
    case invalidArchive(String)
    case ioFailed(String)

    public var description: String {
        switch self {
        case .unsupportedURL(let text):
            return "不支持的模型下载地址：\(text)"
        case .downloadFailed(let detail):
            return "下载语义模型失败：\(detail)"
        case .cancelled:
            return "已取消下载"
        case .checksumMismatch(let expected, let actual):
            return "模型校验和不一致（期望 \(expected.prefix(12))…，实际 \(actual.prefix(12))…）"
        case .invalidArchive(let detail):
            return "模型压缩包无效：\(detail)"
        case .ioFailed(let detail):
            return "安装模型文件失败：\(detail)"
        }
    }
}

public enum ModelInstaller {
    public static func isNeuralEngineAvailable() -> Bool {
        MLComputeDevice.allComputeDevices.contains { device in
            if case .neuralEngine = device { return true }
            return false
        }
    }

    public static func status(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> ModelStatus {
        let managed = EmbeddingContract.defaultInstallDirectory(home: home)
        let resolved = EmbeddingContract.resolvedModelDirectory(
            environment: environment,
            home: home,
            fileManager: fileManager
        )
        let installed = EmbeddingContract.isModelDirectoryReady(resolved, fileManager: fileManager)
        let isManaged = installed && resolved.standardizedFileURL.path == managed.standardizedFileURL.path
        let diskBytes = installed ? directorySize(at: resolved, fileManager: fileManager) : 0
        let url = EmbeddingContract.defaultDownloadURL(environment: environment)
        return ModelStatus(
            embedderID: EmbeddingContract.embedderID,
            installed: installed,
            isManagedInstall: isManaged,
            neuralEngineAvailable: isNeuralEngineAvailable(),
            path: resolved.path,
            installDirectory: managed.path,
            diskBytes: diskBytes,
            downloadURL: url.absoluteString,
            expectedDownloadBytes: EmbeddingContract.defaultArchiveBytes,
            expectedSHA256: EmbeddingContract.defaultArchiveSHA256
        )
    }

    public static func install(
        from sourceURL: URL? = nil,
        expectedSHA256: String? = EmbeddingContract.defaultArchiveSHA256,
        destination: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        progress: (@Sendable (ModelDownloadProgress) -> Void)? = nil
    ) async throws -> ModelStatus {
        let url = sourceURL ?? EmbeddingContract.defaultDownloadURL(environment: environment)
        let scheme = url.scheme?.lowercased() ?? ""
        guard ["https", "http", "file"].contains(scheme) else {
            throw ModelInstallerError.unsupportedURL(url.absoluteString)
        }

        let targetDir = destination ?? EmbeddingContract.defaultInstallDirectory(home: home)
        let parentDir = targetDir.deletingLastPathComponent()
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw ModelInstallerError.ioFailed(error.localizedDescription)
        }

        let tempArchive = parentDir.appendingPathComponent(".\(EmbeddingContract.archiveFileName).\(UUID().uuidString).part")
        let stagingDir = parentDir.appendingPathComponent(".qwen3_ane.staging.\(UUID().uuidString)", isDirectory: true)
        defer {
            try? fileManager.removeItem(at: tempArchive)
            try? fileManager.removeItem(at: stagingDir)
        }

        if url.isFileURL {
            try copyLocalArchive(from: url, to: tempArchive, progress: progress)
        } else {
            try await downloadRemoteArchive(
                from: url,
                to: tempArchive,
                fallbackExpectedBytes: EmbeddingContract.defaultArchiveBytes,
                progress: progress
            )
        }

        try Task.checkCancellation()
        progress?(ModelDownloadProgress(phase: "verifying", bytesCompleted: 0, totalBytes: 0))
        if let expected = expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !expected.isEmpty {
            let actual = try sha256Hex(file: tempArchive)
            guard actual == expected else {
                throw ModelInstallerError.checksumMismatch(expected: expected, actual: actual)
            }
        }

        try Task.checkCancellation()
        progress?(ModelDownloadProgress(phase: "extracting", bytesCompleted: 0, totalBytes: 0))
        try validateArchiveEntries(archive: tempArchive)
        try fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        try extractArchive(archive: tempArchive, into: stagingDir)

        guard let payloadDir = locatePayloadDirectory(in: stagingDir, fileManager: fileManager) else {
            throw ModelInstallerError.invalidArchive("未找到 \(EmbeddingContract.modelFileName) 与 \(EmbeddingContract.tokenizerFileName)")
        }

        do {
            if fileManager.fileExists(atPath: targetDir.path) {
                _ = try fileManager.replaceItemAt(targetDir, withItemAt: payloadDir)
            } else {
                try fileManager.moveItem(at: payloadDir, to: targetDir)
            }
        } catch {
            throw ModelInstallerError.ioFailed(error.localizedDescription)
        }

        progress?(ModelDownloadProgress(phase: "done", bytesCompleted: 1, totalBytes: 1))
        let resolvedEnv = environment
        if destination != nil && resolvedEnv["QUILLORE_MODEL_DIR"] == nil {
            return status(environment: ["QUILLORE_MODEL_DIR": targetDir.path], home: home, fileManager: fileManager)
        }
        return status(environment: resolvedEnv, home: home, fileManager: fileManager)
    }

    @discardableResult
    public static func uninstall(
        installDirectory: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) throws -> ModelStatus {
        let managed = installDirectory ?? EmbeddingContract.defaultInstallDirectory(home: home)
        if fileManager.fileExists(atPath: managed.path) {
            do {
                try fileManager.removeItem(at: managed)
            } catch {
                throw ModelInstallerError.ioFailed(error.localizedDescription)
            }
        }
        return status(environment: environment, home: home, fileManager: fileManager)
    }

    private static func copyLocalArchive(
        from source: URL,
        to destination: URL,
        progress: (@Sendable (ModelDownloadProgress) -> Void)?
    ) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: source.path) else {
            throw ModelInstallerError.downloadFailed("找不到本地文件 \(source.path)")
        }
        let attrs = try? fileManager.attributesOfItem(atPath: source.path)
        let total = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        progress?(ModelDownloadProgress(phase: "downloading", bytesCompleted: 0, totalBytes: total))

        guard let reader = FileHandle(forReadingAtPath: source.path) else {
            throw ModelInstallerError.ioFailed("无法读取 \(source.path)")
        }
        defer { try? reader.close() }
        fileManager.createFile(atPath: destination.path, contents: nil)
        guard let writer = FileHandle(forWritingAtPath: destination.path) else {
            throw ModelInstallerError.ioFailed("无法创建临时文件 \(destination.path)")
        }
        defer { try? writer.close() }

        var copied: Int64 = 0
        while true {
            if Task.isCancelled { throw ModelInstallerError.cancelled }
            let chunk = try reader.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            try writer.write(contentsOf: chunk)
            copied += Int64(chunk.count)
            progress?(ModelDownloadProgress(phase: "downloading", bytesCompleted: copied, totalBytes: max(total, copied)))
        }
    }

    private static func downloadRemoteArchive(
        from url: URL,
        to destination: URL,
        fallbackExpectedBytes: Int64,
        progress: (@Sendable (ModelDownloadProgress) -> Void)?
    ) async throws {
        let holder = DownloadDelegateHolder(
            destination: destination,
            fallbackTotalBytes: fallbackExpectedBytes,
            progress: progress
        )
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config, delegate: holder, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue("Quillore/\(QuilloreVersion.current)", forHTTPHeaderField: "User-Agent")

        let task = session.downloadTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                holder.attach(continuation: continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private static func sha256Hex(file: URL) throws -> String {
        guard let handle = FileHandle(forReadingAtPath: file.path) else {
            throw ModelInstallerError.ioFailed("无法读取校验文件")
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func validateArchiveEntries(archive: URL) throws {
        let output = try runTar(["-tzf", archive.path])
        let lines = output
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else {
            throw ModelInstallerError.invalidArchive("压缩包为空")
        }
        for entry in lines {
            if entry.hasPrefix("/") {
                throw ModelInstallerError.invalidArchive("压缩包包含绝对路径：\(entry)")
            }
            let components = entry.split(separator: "/").map(String.init)
            if components.contains("..") {
                throw ModelInstallerError.invalidArchive("压缩包包含越界路径：\(entry)")
            }
        }
    }

    private static func extractArchive(archive: URL, into directory: URL) throws {
        _ = try runTar(["-xzf", archive.path, "-C", directory.path])
    }

    private static func runTar(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            throw ModelInstallerError.ioFailed("无法执行 tar：\(error.localizedDescription)")
        }
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "tar exit \(process.terminationStatus)"
            throw ModelInstallerError.invalidArchive(errText)
        }
        return String(data: outData, encoding: .utf8) ?? ""
    }

    private static func locatePayloadDirectory(in staging: URL, fileManager: FileManager) -> URL? {
        if EmbeddingContract.isModelDirectoryReady(staging, fileManager: fileManager) {
            return staging
        }
        guard let children = try? fileManager.contentsOfDirectory(
            at: staging,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for child in children {
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: child.path, isDirectory: &isDir),
               isDir.boolValue,
               EmbeddingContract.isModelDirectoryReady(child, fileManager: fileManager) {
                return child
            }
        }
        return nil
    }

    private static func directorySize(at url: URL, fileManager: FileManager) -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true,
               let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}

private final class DownloadDelegateHolder: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let fallbackTotalBytes: Int64
    private let progress: (@Sendable (ModelDownloadProgress) -> Void)?
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var completed = false
    private var lastReportedTime: CFAbsoluteTime = 0
    private var moveError: Error?

    init(
        destination: URL,
        fallbackTotalBytes: Int64,
        progress: (@Sendable (ModelDownloadProgress) -> Void)?
    ) {
        self.destination = destination
        self.fallbackTotalBytes = fallbackTotalBytes
        self.progress = progress
    }

    func attach(continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
        progress?(ModelDownloadProgress(phase: "downloading", bytesCompleted: 0, totalBytes: fallbackTotalBytes))
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        guard !completed, let cont = continuation else {
            lock.unlock()
            return
        }
        completed = true
        continuation = nil
        lock.unlock()
        cont.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let shouldEmit = (now - lastReportedTime) >= 0.15
        if shouldEmit { lastReportedTime = now }
        lock.unlock()
        guard shouldEmit else { return }
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : max(fallbackTotalBytes, totalBytesWritten)
        progress?(ModelDownloadProgress(phase: "downloading", bytesCompleted: totalBytesWritten, totalBytes: expected))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            lock.lock()
            moveError = ModelInstallerError.downloadFailed("HTTP \(http.statusCode)")
            lock.unlock()
            return
        }
        let fileManager = FileManager.default
        do {
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: location, to: destination)
        } catch {
            lock.lock()
            moveError = ModelInstallerError.ioFailed(error.localizedDescription)
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
                finish(.failure(ModelInstallerError.cancelled))
            } else {
                finish(.failure(ModelInstallerError.downloadFailed(error.localizedDescription)))
            }
            return
        }
        lock.lock()
        let err = moveError
        lock.unlock()
        if let err {
            finish(.failure(err))
            return
        }
        let written = task.countOfBytesReceived > 0 ? task.countOfBytesReceived : fallbackTotalBytes
        progress?(ModelDownloadProgress(phase: "downloading", bytesCompleted: written, totalBytes: max(written, fallbackTotalBytes)))
        finish(.success(()))
    }
}
#endif
