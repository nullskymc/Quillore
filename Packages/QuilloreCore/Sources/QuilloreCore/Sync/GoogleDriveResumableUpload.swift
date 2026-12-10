import Foundation

/// Chunked Drive uploads. The chunk size is a multiple of 256 KiB; the last chunk may be shorter.
public struct GoogleDriveTransferOptions: Sendable, Equatable {
    public static let chunkAlignment = 256 * 1024
    public static let defaultChunkSize = 8 * 1024 * 1024
    /// Drive keeps a resumable session for about a week. Reuse stops after six days.
    public static let defaultSessionLifetime: TimeInterval = 6 * 24 * 60 * 60

    public let chunkSize: Int
    public let sessionLifetime: TimeInterval
    public let maxResumeAttempts: Int
    public let resumeDirectory: URL?
    public let downloadChunkSize: Int

    public static let standard = GoogleDriveTransferOptions(
        chunkSize: GoogleDriveTransferOptions.defaultChunkSize,
        sessionLifetime: GoogleDriveTransferOptions.defaultSessionLifetime,
        maxResumeAttempts: 5,
        resumeDirectory: nil,
        downloadChunkSize: GoogleDriveTransferOptions.defaultChunkSize,
        unchecked: true
    )

    public init(
        chunkSize: Int = GoogleDriveTransferOptions.defaultChunkSize,
        sessionLifetime: TimeInterval = GoogleDriveTransferOptions.defaultSessionLifetime,
        maxResumeAttempts: Int = 5,
        resumeDirectory: URL? = nil,
        downloadChunkSize: Int = GoogleDriveTransferOptions.defaultChunkSize
    ) throws {
        guard chunkSize > 0, chunkSize.isMultiple(of: Self.chunkAlignment) else {
            throw BlobStoreError.io("Google Drive upload chunks must be a positive multiple of \(Self.chunkAlignment) bytes")
        }
        guard downloadChunkSize > 0 else {
            throw BlobStoreError.io("Google Drive download chunk size must be positive")
        }
        guard maxResumeAttempts > 0, sessionLifetime > 0 else {
            throw BlobStoreError.io("Google Drive resume attempts and session lifetime must be positive")
        }
        if let resumeDirectory, VaultGuard.isProductionVault(url: resumeDirectory) {
            throw BlobStoreError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        self.chunkSize = chunkSize
        self.sessionLifetime = sessionLifetime
        self.maxResumeAttempts = maxResumeAttempts
        self.resumeDirectory = resumeDirectory
        self.downloadChunkSize = downloadChunkSize
    }

    private init(
        chunkSize: Int,
        sessionLifetime: TimeInterval,
        maxResumeAttempts: Int,
        resumeDirectory: URL?,
        downloadChunkSize: Int,
        unchecked: Bool
    ) {
        self.chunkSize = chunkSize
        self.sessionLifetime = sessionLifetime
        self.maxResumeAttempts = maxResumeAttempts
        self.resumeDirectory = resumeDirectory
        self.downloadChunkSize = downloadChunkSize
    }
}

public struct GoogleDriveUploadCheckpoint: Codable, Equatable, Sendable {
    public var objectKey: String
    public var sha256: String
    public var sessionURI: String
    public var totalBytes: Int64
    public var createdAt: Date

    public init(objectKey: String, sha256: String, sessionURI: String, totalBytes: Int64, createdAt: Date) {
        self.objectKey = objectKey
        self.sha256 = sha256
        self.sessionURI = sessionURI
        self.totalBytes = totalBytes
        self.createdAt = createdAt
    }
}

public enum GoogleDriveUploadCheckpointStore {
    public static func fileURL(directory: URL, objectKey: String) -> URL {
        let name = ContentHash.sha256Hex(data: Data(objectKey.utf8)) + ".json"
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    public static func load(
        directory: URL?,
        objectKey: String,
        sha256: String,
        totalBytes: Int64,
        now: Date,
        lifetime: TimeInterval
    ) throws -> GoogleDriveUploadCheckpoint? {
        guard let directory else { return nil }
        if VaultGuard.isProductionVault(url: directory) {
            throw BlobStoreError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        let url = fileURL(directory: directory, objectKey: objectKey)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let checkpoint: GoogleDriveUploadCheckpoint
        do {
            let data = try Data(contentsOf: url)
            checkpoint = try decoder().decode(GoogleDriveUploadCheckpoint.self, from: data)
        } catch {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        let fresh = now.timeIntervalSince(checkpoint.createdAt) <= lifetime
        let matches = checkpoint.objectKey == objectKey
            && checkpoint.sha256.caseInsensitiveCompare(sha256) == .orderedSame
            && checkpoint.totalBytes == totalBytes
            && URL(string: checkpoint.sessionURI)?.scheme != nil
        guard fresh, matches else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return checkpoint
    }

    public static func save(_ checkpoint: GoogleDriveUploadCheckpoint, directory: URL?) throws {
        guard let directory else { return }
        if VaultGuard.isProductionVault(url: directory) {
            throw BlobStoreError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = fileURL(directory: directory, objectKey: checkpoint.objectKey)
        let data = try encoder().encode(checkpoint)
        try data.write(to: url, options: .atomic)
    }

    public static func remove(directory: URL?, objectKey: String) throws {
        guard let directory else { return }
        let url = fileURL(directory: directory, objectKey: objectKey)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}

struct GoogleDriveSessionExpired: Error {}

enum GoogleDriveResumeProbe {
    case offset(Int64)
    case finished(Data)
}

struct GoogleDriveResumableUpload: Sendable {
    var chunkSize: Int
    var maxAttempts: Int
    var contentType: String
    var sleeper: any RetrySleeper
    var resumeDirectory: URL?
    var objectKey: String
    var totalBytes: Int64

    func probe(
        sessionURL: URL,
        transmit: @Sendable (HTTPRequest, Int64?, Int) async throws -> HTTPResponse
    ) async throws -> GoogleDriveResumeProbe {
        var attempt = 0
        while true {
            let response: HTTPResponse
            do {
                response = try await transmit(statusRequest(sessionURL: sessionURL), nil, 0)
            } catch let error as GoogleDriveAuthError {
                throw error
            } catch let error as BlobStoreError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                attempt += 1
                if attempt > maxAttempts { throw error }
                try await sleeper.sleep(seconds: retryDelay(attempt: attempt, response: nil))
                continue
            }
            switch try classify(response) {
            case .finished(let body):
                return .finished(body)
            case .offset(let offset):
                return .offset(offset)
            case .retry(let failed):
                attempt += 1
                if attempt > maxAttempts {
                    throw BlobStoreError.unexpectedStatus(backend: "gdrive", status: failed.statusCode, detail: truncateDetail(failed.body))
                }
                try await sleeper.sleep(seconds: retryDelay(attempt: attempt, response: failed))
            }
        }
    }

    func transfer(
        sessionURL: URL,
        from initialOffset: Int64,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?,
        transmit: @Sendable (HTTPRequest, Int64?, Int) async throws -> HTTPResponse
    ) async throws -> Data {
        if totalBytes == 0 {
            let request = HTTPRequest(
                method: "PUT",
                url: sessionURL,
                headers: [
                    "Content-Range": GoogleDriveByteRange.statusQuery(total: 0),
                    "Content-Length": "0",
                    "Content-Type": contentType,
                ],
                body: Data()
            )
            let response = try await transmit(request, nil, 0)
            guard response.statusCode == 200 || response.statusCode == 201 else {
                throw BlobStoreError.unexpectedStatus(backend: "gdrive", status: response.statusCode, detail: truncateDetail(response.body))
            }
            try? GoogleDriveUploadCheckpointStore.remove(directory: resumeDirectory, objectKey: objectKey)
            onProgress?(BlobTransferProgress(bytesCompleted: 0, totalBytes: 0))
            return response.body
        }

        var offset = initialOffset
        var attempt = 0
        onProgress?(BlobTransferProgress(bytesCompleted: min(offset, totalBytes), totalBytes: totalBytes))
        while offset < totalBytes {
            let length = Int(min(Int64(chunkSize), totalBytes - offset))
            let end = offset + Int64(length) - 1
            let request = HTTPRequest(
                method: "PUT",
                url: sessionURL,
                headers: [
                    "Content-Range": GoogleDriveByteRange.contentRange(start: offset, endInclusive: end, total: totalBytes),
                    "Content-Length": String(length),
                    "Content-Type": contentType,
                ],
                body: nil
            )
            let response: HTTPResponse
            do {
                response = try await transmit(request, offset, length)
            } catch let error as GoogleDriveAuthError {
                throw error
            } catch let error as BlobStoreError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let recovered = try await recover(sessionURL: sessionURL, attempt: &attempt, response: nil, transmit: transmit)
                switch recovered {
                case .finished(let body):
                    onProgress?(BlobTransferProgress(bytesCompleted: totalBytes, totalBytes: totalBytes))
                    return body
                case .offset(let next):
                    if next > offset {
                        offset = next
                        attempt = 0
                    } else if attempt >= maxAttempts {
                        throw BlobStoreError.io("Drive upload made no progress for \(objectKey)")
                    }
                    onProgress?(BlobTransferProgress(bytesCompleted: min(offset, totalBytes), totalBytes: totalBytes))
                    continue
                }
            }

            switch try classify(response) {
            case .finished(let body):
                onProgress?(BlobTransferProgress(bytesCompleted: totalBytes, totalBytes: totalBytes))
                return body
            case .offset(let next):
                if next > offset {
                    offset = next
                    attempt = 0
                } else {
                    attempt += 1
                    if attempt >= maxAttempts {
                        throw BlobStoreError.io("Drive upload made no progress for \(objectKey)")
                    }
                }
                onProgress?(BlobTransferProgress(bytesCompleted: min(offset, totalBytes), totalBytes: totalBytes))
            case .retry(let failed):
                let recovered = try await recover(sessionURL: sessionURL, attempt: &attempt, response: failed, transmit: transmit)
                switch recovered {
                case .finished(let body):
                    onProgress?(BlobTransferProgress(bytesCompleted: totalBytes, totalBytes: totalBytes))
                    return body
                case .offset(let next):
                    offset = next
                    attempt = 0
                    onProgress?(BlobTransferProgress(bytesCompleted: min(offset, totalBytes), totalBytes: totalBytes))
                }
            }
        }

        let tail = try await transmit(statusRequest(sessionURL: sessionURL), nil, 0)
        switch try classify(tail) {
        case .finished(let body):
            onProgress?(BlobTransferProgress(bytesCompleted: totalBytes, totalBytes: totalBytes))
            return body
        case .offset, .retry:
            throw BlobStoreError.io("Drive upload finished the byte range without a file resource for \(objectKey)")
        }
    }

    private func recover(
        sessionURL: URL,
        attempt: inout Int,
        response: HTTPResponse?,
        transmit: @Sendable (HTTPRequest, Int64?, Int) async throws -> HTTPResponse
    ) async throws -> GoogleDriveResumeProbe {
        var last = response
        while true {
            attempt += 1
            if attempt > maxAttempts {
                if let last {
                    throw BlobStoreError.unexpectedStatus(backend: "gdrive", status: last.statusCode, detail: truncateDetail(last.body))
                }
                throw BlobStoreError.io("Drive upload failed after \(maxAttempts) attempts for \(objectKey)")
            }
            try await sleeper.sleep(seconds: retryDelay(attempt: attempt, response: last))
            let probed: HTTPResponse
            do {
                probed = try await transmit(statusRequest(sessionURL: sessionURL), nil, 0)
            } catch let error as GoogleDriveAuthError {
                throw error
            } catch let error as BlobStoreError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                last = nil
                continue
            }
            switch try classify(probed) {
            case .finished(let body):
                return .finished(body)
            case .offset(let next):
                return .offset(next)
            case .retry(let failed):
                last = failed
            }
        }
    }

    private enum Classified {
        case finished(Data)
        case offset(Int64)
        case retry(HTTPResponse)
    }

    private func classify(_ response: HTTPResponse) throws -> Classified {
        switch response.statusCode {
        case 200, 201:
            try? GoogleDriveUploadCheckpointStore.remove(directory: resumeDirectory, objectKey: objectKey)
            return .finished(response.body)
        case 308:
            let next = response.header("Range").flatMap(GoogleDriveByteRange.nextOffset(fromRangeHeader:)) ?? 0
            return .offset(min(max(next, 0), totalBytes))
        case 404, 410:
            try? GoogleDriveUploadCheckpointStore.remove(directory: resumeDirectory, objectKey: objectKey)
            throw GoogleDriveSessionExpired()
        case 401:
            throw BlobStoreError.unauthorized("gdrive")
        case 429, 500, 502, 503, 504:
            return .retry(response)
        default:
            throw BlobStoreError.unexpectedStatus(backend: "gdrive", status: response.statusCode, detail: truncateDetail(response.body))
        }
    }

    private func statusRequest(sessionURL: URL) -> HTTPRequest {
        HTTPRequest(
            method: "PUT",
            url: sessionURL,
            headers: [
                "Content-Range": GoogleDriveByteRange.statusQuery(total: totalBytes),
                "Content-Length": "0",
            ],
            body: Data()
        )
    }

    private func retryDelay(attempt: Int, response: HTTPResponse?) -> Int {
        if let response, let retryAfter = response.intHeader("Retry-After"), retryAfter > 0 {
            return retryAfter
        }
        return min(1 << max(attempt - 1, 0), 32)
    }
}
