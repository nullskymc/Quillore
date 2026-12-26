import CryptoKit
import Foundation

/// Optional file transfer for `GoogleDriveBlobStore`.
///
/// `HTTPTransport` buffers every request and response body. Adopt this protocol to
/// upload one chunk from a file offset and to download straight into a file.
/// `onBytes` must observe the same bytes, in order, that are written to `fileURL`.
/// The download response should carry an empty body; status and headers are still
/// read. A plain `HTTPTransport` still works: uploads send one chunk per request,
/// and downloads use `Range` once the remote size is known and larger than the
/// configured chunk.
public protocol GoogleDriveStreamingTransport: HTTPTransport, Sendable {
    /// Sends `length` bytes from `fileURL` at `offset`. `request.body` is ignored.
    func uploadFileChunk(_ request: HTTPRequest, fileURL: URL, offset: UInt64, length: Int) async throws -> HTTPResponse

    /// Writes the response body to `fileURL` and forwards each slice to `onBytes`.
    func downloadToFile(
        _ request: HTTPRequest,
        fileURL: URL,
        onBytes: @escaping @Sendable (Data) -> Void
    ) async throws -> HTTPResponse
}

enum GoogleDriveHex {
    static func encode(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

enum GoogleDriveBase64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ value: String) -> Data? {
        var base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: base64)
    }
}

enum GoogleDriveByteRange {
    static func contentRange(start: Int64, endInclusive: Int64, total: Int64) -> String {
        "bytes \(start)-\(endInclusive)/\(total)"
    }

    static func statusQuery(total: Int64) -> String {
        "bytes */\(total)"
    }

    /// Byte offset where the next chunk should start. Drive's `Range` header is inclusive.
    static func nextOffset(fromRangeHeader header: String) -> Int64? {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        let value: String
        if let equals = trimmed.firstIndex(of: "=") {
            value = String(trimmed[trimmed.index(after: equals)...])
        } else if trimmed.lowercased().hasPrefix("bytes ") {
            value = String(trimmed.dropFirst("bytes ".count))
        } else {
            value = trimmed
        }
        let first = value.split(separator: ",").first.map(String.init) ?? value
        let bounds = first.split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return nil }
        let endText = bounds[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !endText.isEmpty, let end = Int64(endText), end >= 0 else { return nil }
        return end + 1
    }
}

enum GoogleDriveChecksum {
    /// `X-Goog-Hash` may carry `md5` as hex or standard/base64url. Missing `md5` is not a failure.
    static func md5MatchesXGoogHash(_ header: String, actualHex: String) -> Bool {
        for token in header.split(separator: ",") {
            let parts = token.split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard parts.count == 2, parts[0].caseInsensitiveCompare("md5") == .orderedSame else { continue }
            let value = parts[1]
            if value.caseInsensitiveCompare(actualHex) == .orderedSame {
                return true
            }
            if let decoded = Data(base64Encoded: value) ?? GoogleDriveBase64URL.decode(value) {
                return GoogleDriveHex.encode(decoded).caseInsensitiveCompare(actualHex) == .orderedSame
            }
            return false
        }
        return true
    }
}

struct GoogleDriveFileDigest: Equatable, Sendable {
    var sha256: String
    var md5: String
    var byteCount: Int64

    static func compute(file url: URL) throws -> GoogleDriveFileDigest {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var sha = SHA256()
        var md5 = Insecure.MD5()
        var count: Int64 = 0
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024)
            guard let chunk, !chunk.isEmpty else { break }
            sha.update(data: chunk)
            md5.update(data: chunk)
            count += Int64(chunk.count)
        }
        if let fileSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(fileSize) != count {
            throw BlobStoreError.io("Read \(count) of \(fileSize) bytes from \(url.lastPathComponent)")
        }
        ContentHash.notifyFileHash(url: url, bytes: count)
        return GoogleDriveFileDigest(
            sha256: GoogleDriveHex.encode(sha.finalize()),
            md5: GoogleDriveHex.encode(md5.finalize()),
            byteCount: count
        )
    }

    static func computeMD5(file url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var md5 = Insecure.MD5()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024)
            guard let chunk, !chunk.isEmpty else { break }
            md5.update(data: chunk)
        }
        return GoogleDriveHex.encode(md5.finalize())
    }

    static func readChunk(file url: URL, offset: Int64, length: Int) throws -> Data {
        precondition(length >= 0)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: length) ?? Data()
        guard data.count == length else {
            throw BlobStoreError.io("Short read at byte \(offset) in \(url.lastPathComponent)")
        }
        return data
    }
}

final class GoogleDriveIncrementalDigest: @unchecked Sendable {
    private let lock = NSLock()
    private var sha = SHA256()
    private var md5 = Insecure.MD5()
    private var count: Int64 = 0

    var byteCount: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func update(_ data: Data) {
        if data.isEmpty { return }
        lock.lock()
        sha.update(data: data)
        md5.update(data: data)
        count += Int64(data.count)
        lock.unlock()
    }

    func reset() {
        lock.lock()
        sha = SHA256()
        md5 = Insecure.MD5()
        count = 0
        lock.unlock()
    }

    func finish() -> (sha256: String, md5: String, count: Int64) {
        lock.lock()
        defer { lock.unlock() }
        return (GoogleDriveHex.encode(sha.finalize()), GoogleDriveHex.encode(md5.finalize()), count)
    }
}

/// Incrementally computes MD5 across uploaded byte ranges without a separate upfront disk pass.
/// Handles overlapping retries by only hashing bytes beyond `nextOffset`.
final class GoogleDriveUploadMD5Tracker: @unchecked Sendable {
    private let lock = NSLock()
    private var md5 = Insecure.MD5()
    private var nextOffset: Int64 = 0

    func observe(offset: Int64, data: Data) {
        if data.isEmpty { return }
        lock.lock()
        defer { lock.unlock() }
        guard offset <= nextOffset else { return }
        let end = offset + Int64(data.count)
        guard end > nextOffset else { return }
        let skip = Int(nextOffset - offset)
        if skip == 0 {
            md5.update(data: data)
        } else {
            md5.update(data: data.dropFirst(skip))
        }
        nextOffset = end
    }

    func finishIfComplete(totalBytes: Int64) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard nextOffset == totalBytes else { return nil }
        return GoogleDriveHex.encode(md5.finalize())
    }
}
