import CryptoKit
import Foundation

public struct S3Configuration: Sendable, Equatable {
    public var endpoint: URL
    public var region: String
    public var bucket: String
    public var keyPrefix: String
    public var accessKeyID: String
    public var secretAccessKey: String
    public var multipartThreshold: Int

    public init(
        endpoint: URL,
        region: String,
        bucket: String,
        keyPrefix: String = "",
        accessKeyID: String,
        secretAccessKey: String,
        multipartThreshold: Int = 16 * 1024 * 1024
    ) {
        self.endpoint = endpoint
        self.region = region
        self.bucket = bucket
        self.keyPrefix = keyPrefix
        self.accessKeyID = accessKeyID
        self.secretAccessKey = secretAccessKey
        self.multipartThreshold = multipartThreshold
    }
}

/// S3-compatible blob store. Requests are signed with SigV4 and sent through the injected transport.
public final class S3BlobStore: BlobStore, @unchecked Sendable {
    public static let keychainService = "com.nullskymc.quillore.s3"
    public let backendKind = "s3"
    public let configuration: S3Configuration
    private let client: ResilientHTTPClient
    private let clock: any SyncClock

    public init(configuration: S3Configuration, transport: any HTTPTransport, sleeper: any RetrySleeper = ImmediateRetrySleeper(), clock: any SyncClock = SystemSyncClock()) throws {
        try Self.validate(configuration)
        self.configuration = configuration
        self.clock = clock
        self.client = ResilientHTTPClient(transport: transport, sleeper: sleeper, policy: .blob)
    }

    public static func production(keychain: any KeychainStore, transport: any HTTPTransport, sleeper: any RetrySleeper = ImmediateRetrySleeper(), clock: any SyncClock = SystemSyncClock()) throws -> S3BlobStore {
        let service = keychainService
        func required(_ account: String) throws -> String {
            guard let value = try keychain.copyPassword(service: service, account: account), !value.isEmpty else {
                throw BlobBackendConfigurationError.missingCredentials(backend: "s3", field: account)
            }
            return value
        }
        let endpointString = try required("endpoint")
        guard let endpoint = URL(string: endpointString) else {
            throw BlobBackendConfigurationError.missingCredentials(backend: "s3", field: "endpoint")
        }
        let prefix = try keychain.copyPassword(service: service, account: "keyPrefix") ?? ""
        let configuration = S3Configuration(
            endpoint: endpoint,
            region: try required("region"),
            bucket: try required("bucket"),
            keyPrefix: prefix,
            accessKeyID: try required("accessKeyId"),
            secretAccessKey: try required("secretAccessKey")
        )
        return try S3BlobStore(configuration: configuration, transport: transport, sleeper: sleeper, clock: clock)
    }

    public func healthCheck() async throws {
        let target = try objectTarget(key: "", query: [("list-type", "2"), ("max-keys", "0")])
        let response = try await signed(method: "GET", target: target, headers: [:], body: Data())
        try accept(response, allowing: [200])
    }

    public func stat(objectKey: String, providerId: String?) async throws -> BlobDescriptor? {
        try BlobObjectKey.validate(objectKey)
        let target = try objectTarget(key: objectKey, query: [])
        let response = try await signed(method: "HEAD", target: target, headers: [:], body: Data())
        if response.statusCode == 404 {
            return nil
        }
        try accept(response, allowing: [200])
        return descriptor(objectKey: objectKey, response: response, fallbackSize: response.intHeader("Content-Length").map(Int64.init))
    }

    public func put(
        localURL: URL,
        objectKey: String,
        contentType: String,
        sha256: String,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> BlobDescriptor {
        try await put(
            localURL: localURL,
            objectKey: objectKey,
            contentType: contentType,
            sha256: sha256,
            expectedSizeBytes: nil,
            onProgress: onProgress
        )
    }

    public func put(
        localURL: URL,
        objectKey: String,
        contentType: String,
        sha256: String,
        expectedSizeBytes: Int64?,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> BlobDescriptor {
        try BlobObjectKey.validate(objectKey)
        let trimmedSHA = sha256.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest: String
        if trimmedSHA.isEmpty {
            digest = try ContentHash.sha256Hex(file: localURL)
        } else {
            digest = trimmedSHA.lowercased()
        }
        let preStat = try fileStat(localURL)
        if let expectedSizeBytes, preStat.size != expectedSizeBytes {
            throw BlobStoreError.io("File size mismatch for \(objectKey): expected \(expectedSizeBytes), got \(preStat.size)")
        }
        onProgress?(BlobTransferProgress(bytesCompleted: 0, totalBytes: preStat.size))
        let descriptor: BlobDescriptor
        if preStat.size > Int64(configuration.multipartThreshold) {
            descriptor = try await putMultipart(
                localURL: localURL,
                fileSize: preStat.size,
                objectKey: objectKey,
                contentType: contentType,
                sha256: digest
            )
        } else {
            descriptor = try await putSingle(
                localURL: localURL,
                fileSize: preStat.size,
                preMtime: preStat.modifiedAt,
                objectKey: objectKey,
                contentType: contentType,
                sha256: digest
            )
        }
        onProgress?(BlobTransferProgress(bytesCompleted: descriptor.sizeBytes, totalBytes: descriptor.sizeBytes))
        return descriptor
    }

    public func get(
        objectKey: String,
        providerId: String?,
        to localURL: URL,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> BlobDescriptor {
        try BlobObjectKey.validate(objectKey)
        try refuseDestination(localURL)
        let target = try objectTarget(key: objectKey, query: [])
        let response = try await signed(method: "GET", target: target, headers: [:], body: Data())
        if response.statusCode == 404 {
            throw BlobStoreError.objectNotFound(objectKey: objectKey)
        }
        try accept(response, allowing: [200])
        if let expected = response.header("x-amz-meta-sha256")?.lowercased() {
            let actual = ContentHash.sha256Hex(data: response.body)
            guard actual == expected else {
                throw BlobStoreError.checksumMismatch(objectKey: objectKey, expected: expected, actual: actual)
            }
        }
        try writeAtomically(response.body, to: localURL)
        onProgress?(BlobTransferProgress(bytesCompleted: Int64(response.body.count), totalBytes: Int64(response.body.count)))
        return descriptor(objectKey: objectKey, response: response, fallbackSize: Int64(response.body.count))
    }

    public func move(from oldKey: String, providerId: String?, to newKey: String) async throws -> BlobDescriptor {
        guard let source = try await stat(objectKey: oldKey, providerId: providerId) else {
            throw BlobStoreError.objectNotFound(objectKey: oldKey)
        }
        try BlobObjectKey.validate(newKey)
        let target = try objectTarget(key: newKey, query: [])
        let copySource = "/" + AWSSigV4.encodeURI(configuration.bucket, encodeSlash: true) + "/" + encodedKey(fullKey(oldKey))
        let response = try await signed(
            method: "PUT",
            target: target,
            headers: ["x-amz-copy-source": copySource],
            body: Data()
        )
        try accept(response, allowing: [200])
        try await delete(objectKey: oldKey, providerId: nil)
        let etag = response.header("ETag") ?? xmlValue("ETag", in: String(decoding: response.body, as: UTF8.self))
        return BlobDescriptor(
            objectKey: newKey,
            sizeBytes: source.sizeBytes,
            etag: stripQuotes(etag),
            sha256: source.sha256,
            providerId: nil,
            modifiedAt: clock.now()
        )
    }

    public func delete(objectKey: String, providerId: String?) async throws {
        try BlobObjectKey.validate(objectKey)
        let target = try objectTarget(key: objectKey, query: [])
        let response = try await signed(method: "DELETE", target: target, headers: [:], body: Data())
        if response.statusCode == 404 {
            return
        }
        try accept(response, allowing: [200, 204])
    }

    public func list(prefix: String) async throws -> [BlobDescriptor] {
        let target = try objectTarget(key: "", query: [("list-type", "2"), ("prefix", fullKey(prefix))])
        let response = try await signed(method: "GET", target: target, headers: [:], body: Data())
        try accept(response, allowing: [200])
        return parseList(response.body).map { entry in
            BlobDescriptor(
                objectKey: logicalKey(entry.key),
                sizeBytes: entry.size,
                etag: entry.etag,
                sha256: nil,
                providerId: nil,
                modifiedAt: entry.modifiedAt
            )
        }
    }

    private func putSingle(
        localURL: URL,
        fileSize: Int64,
        preMtime: Date?,
        objectKey: String,
        contentType: String,
        sha256: String
    ) async throws -> BlobDescriptor {
        let target = try objectTarget(key: objectKey, query: [])
        let response = try await signedUpload(
            method: "PUT",
            target: target,
            headers: [
                "content-type": contentType,
                "x-amz-meta-sha256": sha256,
            ],
            fileURL: localURL,
            fileSize: fileSize,
            payloadHash: sha256
        )
        try accept(response, allowing: [200])
        let postStat = try fileStat(localURL)
        if postStat.size != fileSize || postStat.modifiedAt != preMtime {
            throw BlobStoreError.io("Local file modified during upload for \(objectKey): expected \(fileSize) bytes, got \(postStat.size)")
        }
        return BlobDescriptor(
            objectKey: objectKey,
            sizeBytes: fileSize,
            etag: stripQuotes(response.header("ETag")),
            sha256: sha256,
            providerId: nil,
            modifiedAt: clock.now()
        )
    }

    private func putMultipart(
        localURL: URL,
        fileSize: Int64,
        objectKey: String,
        contentType: String,
        sha256: String
    ) async throws -> BlobDescriptor {
        let partSize = max(1, configuration.multipartThreshold >= 16 * 1024 * 1024 ? 8 * 1024 * 1024 : configuration.multipartThreshold)
        let initiate = try objectTarget(key: objectKey, query: [("uploads", "")])
        let started = try await signed(
            method: "POST",
            target: initiate,
            headers: [
                "content-type": contentType,
                "x-amz-meta-sha256": sha256,
            ],
            body: Data(),
            payloadHash: AWSSigV4.emptyPayloadHash
        )
        try accept(started, allowing: [200])
        let uploadID = xmlValue("UploadId", in: String(decoding: started.body, as: UTF8.self)) ?? ""
        guard !uploadID.isEmpty else {
            throw BlobStoreError.unexpectedStatus(backend: backendKind, status: started.statusCode, detail: "missing UploadId")
        }
        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }
        var fullHasher = SHA256()
        var parts: [(Int, String)] = []
        var offset: Int64 = 0
        var partNumber = 1
        while offset < fileSize {
            let remaining = fileSize - offset
            let expectedLength = Int(min(Int64(partSize), remaining))
            let chunk = try readExact(from: handle, length: expectedLength, offset: offset, fileName: localURL.lastPathComponent)
            fullHasher.update(data: chunk)
            let partHash = ContentHash.sha256Hex(data: chunk)
            let part = try objectTarget(key: objectKey, query: [("partNumber", String(partNumber)), ("uploadId", uploadID)])
            let response = try await signed(
                method: "PUT",
                target: part,
                headers: [:],
                body: chunk,
                payloadHash: partHash
            )
            try accept(response, allowing: [200])
            let etag = response.header("ETag") ?? ""
            parts.append((partNumber, etag))
            offset += Int64(chunk.count)
            partNumber += 1
        }
        let trailing = try handle.read(upToCount: 1)
        if let trailing, !trailing.isEmpty {
            throw BlobStoreError.io("Local file grew during multipart upload for \(objectKey)")
        }
        let actualDigest = fullHasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard actualDigest.caseInsensitiveCompare(sha256) == .orderedSame else {
            throw BlobStoreError.checksumMismatch(objectKey: objectKey, expected: sha256.lowercased(), actual: actualDigest)
        }
        let completeBody = completeXML(parts)
        let complete = try objectTarget(key: objectKey, query: [("uploadId", uploadID)])
        let finished = try await signed(
            method: "POST",
            target: complete,
            headers: ["content-type": "application/xml"],
            body: Data(completeBody.utf8)
        )
        try accept(finished, allowing: [200])
        return BlobDescriptor(
            objectKey: objectKey,
            sizeBytes: fileSize,
            etag: stripQuotes(finished.header("ETag") ?? xmlValue("ETag", in: String(decoding: finished.body, as: UTF8.self))),
            sha256: sha256,
            providerId: nil,
            modifiedAt: clock.now()
        )
    }

    private func signed(
        method: String,
        target: S3Target,
        headers: [String: String],
        body: Data,
        payloadHash: String? = nil
    ) async throws -> HTTPResponse {
        let resolvedHash = payloadHash ?? (body.isEmpty ? AWSSigV4.emptyPayloadHash : ContentHash.sha256Hex(data: body))
        let requestHeaders = signHeaders(method: method, target: target, headers: headers, payloadHash: resolvedHash)
        let request = HTTPRequest(method: method, url: target.url, headers: requestHeaders, body: body.isEmpty && method != "PUT" && method != "POST" ? nil : body)
        return try await client.send(request)
    }

    private func signedUpload(
        method: String,
        target: S3Target,
        headers: [String: String],
        fileURL: URL,
        fileSize: Int64,
        payloadHash: String
    ) async throws -> HTTPResponse {
        var requestHeaders = signHeaders(method: method, target: target, headers: headers, payloadHash: payloadHash)
        requestHeaders["Content-Length"] = String(fileSize)
        let request = HTTPRequest(method: method, url: target.url, headers: requestHeaders, body: nil)
        return try await client.upload(request, fromFile: fileURL)
    }

    private func signHeaders(
        method: String,
        target: S3Target,
        headers: [String: String],
        payloadHash: String
    ) -> [String: String] {
        var signedHeaders = headers
        signedHeaders["host"] = target.host
        signedHeaders["x-amz-content-sha256"] = payloadHash
        let signature = AWSSigV4.sign(AWSSigV4.Input(
            method: method,
            canonicalURI: target.canonicalURI,
            canonicalQuery: target.canonicalQuery,
            headers: signedHeaders,
            payloadHash: payloadHash,
            region: configuration.region,
            service: "s3",
            accessKeyID: configuration.accessKeyID,
            secretAccessKey: configuration.secretAccessKey,
            date: clock.now()
        ))
        var requestHeaders = signedHeaders
        requestHeaders["x-amz-date"] = signature.amzDate
        requestHeaders["Authorization"] = signature.authorization
        return requestHeaders
    }

    private func fileStat(_ url: URL) throws -> (size: Int64, modifiedAt: Date?) {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modifiedAt = attrs[.modificationDate] as? Date
        return (size, modifiedAt)
    }

    private func readExact(from handle: FileHandle, length: Int, offset: Int64, fileName: String) throws -> Data {
        var buffer = Data()
        buffer.reserveCapacity(length)
        while buffer.count < length {
            let slice = try handle.read(upToCount: length - buffer.count)
            guard let slice, !slice.isEmpty else { break }
            buffer.append(slice)
        }
        guard buffer.count == length else {
            throw BlobStoreError.io("Short read at byte \(offset) in \(fileName): expected \(length), got \(buffer.count)")
        }
        return buffer
    }

    private func objectTarget(key: String, query: [(String, String)]) throws -> S3Target {
        try makeTarget(key: key, query: query)
    }

    private func makeTarget(key: String, query: [(String, String)]) throws -> S3Target {
        let listingRoot = key.isEmpty && !query.contains(where: { $0.0 == "uploads" || $0.0 == "uploadId" || $0.0 == "partNumber" })
        let pathKey = listingRoot ? "" : "/" + encodedKey(fullKey(key))
        let canonicalURI = "/" + AWSSigV4.encodeURI(configuration.bucket, encodeSlash: true) + pathKey
        let canonicalQuery = AWSSigV4.canonicalQuery(query)
        let endpoint = configuration.endpoint.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var urlString = endpoint + canonicalURI
        if !canonicalQuery.isEmpty {
            urlString += "?" + canonicalQuery
        }
        guard let url = URL(string: urlString) else {
            throw BlobStoreError.io("Invalid S3 URL")
        }
        let host = url.port.map { "\(url.host ?? ""):\($0)" } ?? (url.host ?? "")
        return S3Target(url: url, host: host, canonicalURI: canonicalURI, canonicalQuery: canonicalQuery)
    }

    private func fullKey(_ key: String) -> String {
        if configuration.keyPrefix.isEmpty { return key }
        if key.isEmpty { return configuration.keyPrefix }
        return configuration.keyPrefix + key
    }

    private func logicalKey(_ stored: String) -> String {
        guard !configuration.keyPrefix.isEmpty, stored.hasPrefix(configuration.keyPrefix) else {
            return stored
        }
        return String(stored.dropFirst(configuration.keyPrefix.count))
    }

    private func encodedKey(_ key: String) -> String {
        key.split(separator: "/", omittingEmptySubsequences: false).map {
            AWSSigV4.encodeURI(String($0), encodeSlash: true)
        }.joined(separator: "/")
    }

    private func descriptor(objectKey: String, response: HTTPResponse, fallbackSize: Int64?) -> BlobDescriptor {
        let size = response.intHeader("Content-Length").map(Int64.init) ?? fallbackSize ?? 0
        return BlobDescriptor(
            objectKey: objectKey,
            sizeBytes: size,
            etag: stripQuotes(response.header("ETag")),
            sha256: response.header("x-amz-meta-sha256"),
            providerId: nil,
            modifiedAt: response.header("Last-Modified").flatMap(SyncTime.parseInternetDate)
        )
    }

    private func accept(_ response: HTTPResponse, allowing: Set<Int>) throws {
        if response.statusCode == 401 || response.statusCode == 403 {
            throw BlobStoreError.unauthorized(backendKind)
        }
        guard allowing.contains(response.statusCode) else {
            throw BlobStoreError.unexpectedStatus(backend: backendKind, status: response.statusCode, detail: truncateDetail(response.body))
        }
    }

    private func refuseDestination(_ localURL: URL) throws {
        if VaultGuard.isProductionVault(url: localURL) || VaultGuard.isProductionVault(url: localURL.deletingLastPathComponent()) {
            throw BlobStoreError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
    }

    private func writeAtomically(_ data: Data, to localURL: URL) throws {
        let parent = localURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let partial = parent.appendingPathComponent(".\(localURL.lastPathComponent).partial")
        do {
            try data.write(to: partial, options: .atomic)
            if FileManager.default.fileExists(atPath: localURL.path) {
                _ = try FileManager.default.replaceItemAt(localURL, withItemAt: partial)
            } else {
                try FileManager.default.moveItem(at: partial, to: localURL)
            }
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw BlobStoreError.io(error.localizedDescription)
        }
    }

    private func completeXML(_ parts: [(Int, String)]) -> String {
        var xml = "<CompleteMultipartUpload>"
        for (number, etag) in parts {
            xml += "<Part><PartNumber>\(number)</PartNumber><ETag>\(etag)</ETag></Part>"
        }
        xml += "</CompleteMultipartUpload>"
        return xml
    }

    private func parseList(_ data: Data) -> [S3ListedObject] {
        let xml = String(decoding: data, as: UTF8.self)
        var results: [S3ListedObject] = []
        for part in xml.components(separatedBy: "<Contents>").dropFirst() {
            let body = part.components(separatedBy: "</Contents>").first ?? ""
            guard let key = xmlValue("Key", in: body) else { continue }
            let size = Int64(xmlValue("Size", in: body) ?? "") ?? 0
            let etag = stripQuotes(xmlValue("ETag", in: body)?.replacingOccurrences(of: "&quot;", with: "\""))
            let modified = xmlValue("LastModified", in: body).flatMap(SyncTime.parseInternetDate)
            results.append(S3ListedObject(key: key, size: size, etag: etag, modifiedAt: modified))
        }
        return results
    }

    private static func validate(_ configuration: S3Configuration) throws {
        if configuration.endpoint.absoluteString.isEmpty || configuration.endpoint.host == nil {
            throw BlobBackendConfigurationError.missingCredentials(backend: "s3", field: "endpoint")
        }
        if configuration.region.isEmpty {
            throw BlobBackendConfigurationError.missingCredentials(backend: "s3", field: "region")
        }
        if configuration.bucket.isEmpty {
            throw BlobBackendConfigurationError.missingCredentials(backend: "s3", field: "bucket")
        }
        if configuration.accessKeyID.isEmpty {
            throw BlobBackendConfigurationError.missingCredentials(backend: "s3", field: "accessKeyId")
        }
        if configuration.secretAccessKey.isEmpty {
            throw BlobBackendConfigurationError.missingCredentials(backend: "s3", field: "secretAccessKey")
        }
    }
}

private struct S3Target {
    var url: URL
    var host: String
    var canonicalURI: String
    var canonicalQuery: String
}

private struct S3ListedObject {
    var key: String
    var size: Int64
    var etag: String?
    var modifiedAt: Date?
}

private func xmlValue(_ tag: String, in xml: String) -> String? {
    guard let start = xml.range(of: "<\(tag)>"), let end = xml.range(of: "</\(tag)>"), start.upperBound <= end.lowerBound else {
        return nil
    }
    return String(xml[start.upperBound..<end.lowerBound])
}

private func stripQuotes(_ value: String?) -> String? {
    guard var value else { return nil }
    value = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
        value = String(value.dropFirst().dropLast())
    }
    return value
}
