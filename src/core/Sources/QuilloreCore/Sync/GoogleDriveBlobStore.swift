import Foundation

public struct GoogleDriveConfiguration: Sendable, Equatable {
    public var accessToken: String
    public var rootFolderId: String
    /// Public Drive API host. Tests inject their own host. This is not a client id.
    public var apiBaseURL: URL
    public var uploadBaseURL: URL

    public init(
        accessToken: String,
        rootFolderId: String,
        apiBaseURL: URL = URL(string: "https://www.googleapis.com")!,
        uploadBaseURL: URL = URL(string: "https://www.googleapis.com/upload")!
    ) {
        self.accessToken = accessToken
        self.rootFolderId = rootFolderId
        self.apiBaseURL = apiBaseURL
        self.uploadBaseURL = uploadBaseURL
    }
}

/// Drive v3 blob store.
///
/// Pass `tokenProvider` for OAuth refresh, or a configuration access token for tests.
/// This type does not embed a client id and does not open a browser. Uploads use
/// resumable sessions and read the file one chunk at a time.
public final class GoogleDriveBlobStore: BlobStore, @unchecked Sendable {
    public static let keychainService = "com.nullskymc.quillore.gdrive"
    private static let maxAppPropertyBytes = 124
    private static let objectKeyProperty = "quillore_object_key"
    private static let objectKeyHashProperty = "quillore_key_sha256"
    private static let vaultIDProperty = "quillore_vault_id"
    private static let listPageSize = 1000
    private static let maxParentsPerQuery = 20
    public let backendKind = "gdrive"
    public let configuration: GoogleDriveConfiguration
    public let transfer: GoogleDriveTransferOptions
    private let tokens: any GoogleDriveAccessTokenProviding
    private let transport: any HTTPTransport
    private let client: ResilientHTTPClient
    private let sleeper: any RetrySleeper
    private let clock: any SyncClock
    private final class FolderWaiter: @unchecked Sendable {
        let id = UUID()
        var continuation: CheckedContinuation<String, Error>?
        var canceled = false
        var resumed = false
    }

    private final class InFlightFolderResolution: @unchecked Sendable {
        let id = UUID()
        var task: Task<String, Error>?
        var waiters: [UUID: FolderWaiter] = [:]
        var result: Result<String, Error>?
    }

    private enum FolderResolution {
        case cached(String)
        case inFlight(InFlightFolderResolution)
    }

    private let cacheLock = NSLock()
    private var folderIDs: [String: String] = [:]
    private var inFlightFolders: [String: InFlightFolderResolution] = [:]

    public init(
        configuration: GoogleDriveConfiguration,
        transport: any HTTPTransport,
        sleeper: any RetrySleeper = ImmediateRetrySleeper(),
        tokenProvider: (any GoogleDriveAccessTokenProviding)? = nil,
        transfer: GoogleDriveTransferOptions = .standard,
        clock: any SyncClock = SystemSyncClock()
    ) throws {
        if let tokenProvider {
            self.tokens = tokenProvider
        } else {
            if configuration.accessToken.isEmpty {
                throw BlobBackendConfigurationError.missingCredentials(backend: "gdrive", field: "accessToken")
            }
            self.tokens = GoogleDriveStaticAccessToken(token: configuration.accessToken)
        }
        if configuration.rootFolderId.isEmpty {
            throw BlobBackendConfigurationError.missingCredentials(backend: "gdrive", field: "rootFolderId")
        }
        self.configuration = configuration
        self.transfer = transfer
        self.transport = transport
        self.sleeper = sleeper
        self.clock = clock
        self.client = ResilientHTTPClient(transport: transport, sleeper: sleeper, policy: .blob)
    }

    public static func production(
        keychain: any KeychainStore,
        transport: any HTTPTransport,
        sleeper: any RetrySleeper = ImmediateRetrySleeper()
    ) throws -> GoogleDriveBlobStore {
        let service = keychainService
        func required(_ account: String) throws -> String {
            guard let value = try keychain.copyPassword(service: service, account: account), !value.isEmpty else {
                throw BlobBackendConfigurationError.missingCredentials(backend: "gdrive", field: account)
            }
            return value
        }
        let configuration = GoogleDriveConfiguration(
            accessToken: try required(GoogleDriveKeychainAccount.accessToken),
            rootFolderId: try required(GoogleDriveKeychainAccount.rootFolderId)
        )
        return try GoogleDriveBlobStore(configuration: configuration, transport: transport, sleeper: sleeper)
    }

    public func healthCheck() async throws {
        let url = try filesURL(path: configuration.rootFolderId, query: [URLQueryItem(name: "fields", value: "id,name")])
        let response = try await send(method: "GET", url: url, body: nil)
        try accept(response, allowing: [200])
    }

    public func stat(objectKey: String, providerId: String?) async throws -> BlobDescriptor? {
        try BlobObjectKey.validate(objectKey)
        if let providerId, !providerId.isEmpty {
            let url = try filesURL(
                path: providerId,
                query: [URLQueryItem(name: "fields", value: "id,name,size,md5Checksum,modifiedTime,appProperties,description")]
            )
            let response = try await send(method: "GET", url: url, body: nil)
            if response.statusCode == 404 {
                return nil
            }
            try accept(response, allowing: [200])
            return try descriptor(objectKey: objectKey, json: response.body)
        }
        let query: String
        if Self.fitsAppProperty(key: Self.objectKeyProperty, value: objectKey) {
            query = "appProperties has { key='\(Self.objectKeyProperty)' and value='\(escapeQuery(objectKey))' } and trashed = false"
        } else {
            query = "appProperties has { key='\(Self.objectKeyHashProperty)' and value='\(Self.objectKeyHash(objectKey))' } and trashed = false"
        }
        let files = try await listFiles(query: query)
        guard let file = files.first else { return nil }
        return try descriptor(objectKey: objectKey, file: file)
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
        let resolvedSHA: String
        let totalBytes: Int64
        let precomputedMD5: String?
        let preMtime: Date?
        if trimmedSHA.isEmpty {
            let computed = try GoogleDriveFileDigest.compute(file: localURL)
            resolvedSHA = computed.sha256
            totalBytes = computed.byteCount
            precomputedMD5 = computed.md5
            preMtime = try fileStat(localURL).modifiedAt
        } else {
            let stat = try fileStat(localURL)
            resolvedSHA = trimmedSHA.lowercased()
            totalBytes = stat.size
            precomputedMD5 = nil
            preMtime = stat.modifiedAt
        }
        if let expectedSizeBytes, totalBytes != expectedSizeBytes {
            throw BlobStoreError.io("File size mismatch for \(objectKey): expected \(expectedSizeBytes), got \(totalBytes)")
        }
        onProgress?(BlobTransferProgress(bytesCompleted: 0, totalBytes: totalBytes))
        let engine = GoogleDriveResumableUpload(
            chunkSize: transfer.chunkSize,
            maxAttempts: transfer.maxResumeAttempts,
            contentType: contentType,
            sleeper: sleeper,
            resumeDirectory: transfer.resumeDirectory,
            objectKey: objectKey,
            totalBytes: totalBytes
        )
        let md5Tracker = GoogleDriveUploadMD5Tracker()
        let transmit: @Sendable (HTTPRequest, Int64?, Int) async throws -> HTTPResponse = { [self] request, offset, length in
            try await self.transmitUpload(request, fileURL: localURL, offset: offset, length: length, md5Tracker: md5Tracker)
        }
        let body = try await uploadBody(
            engine: engine,
            sha256: resolvedSHA,
            totalBytes: totalBytes,
            objectKey: objectKey,
            contentType: contentType,
            onProgress: onProgress,
            transmit: transmit
        )
        let postStat = try fileStat(localURL)
        if postStat.size != totalBytes || postStat.modifiedAt != preMtime {
            throw BlobStoreError.io("Local file modified during upload for \(objectKey): expected \(totalBytes) bytes, got \(postStat.size)")
        }
        let descriptor = try completeUpload(
            data: body,
            localURL: localURL,
            objectKey: objectKey,
            sha256: resolvedSHA,
            precomputedMD5: precomputedMD5,
            md5Tracker: md5Tracker,
            totalBytes: totalBytes
        )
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
        if VaultGuard.isProductionVault(url: localURL) || VaultGuard.isProductionVault(url: localURL.deletingLastPathComponent()) {
            throw BlobStoreError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        let fileID: String
        var expectedSHA: String?
        var knownSize: Int64?
        if let providerId, !providerId.isEmpty {
            fileID = providerId
        } else if let existing = try await stat(objectKey: objectKey, providerId: nil), let provider = existing.providerId {
            fileID = provider
            expectedSHA = existing.sha256
            if existing.sizeBytes > 0 {
                knownSize = existing.sizeBytes
            }
        } else {
            throw BlobStoreError.objectNotFound(objectKey: objectKey)
        }

        let parent = localURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let partial = parent.appendingPathComponent(".\(localURL.lastPathComponent).\(UUID().uuidString).partial")
        FileManager.default.createFile(atPath: partial.path, contents: nil)
        var committed = false
        defer {
            if !committed {
                try? FileManager.default.removeItem(at: partial)
            }
        }

        let digest = GoogleDriveIncrementalDigest()
        let mediaURL = try filesURL(path: fileID, query: [URLQueryItem(name: "alt", value: "media")])
        onProgress?(BlobTransferProgress(bytesCompleted: 0, totalBytes: knownSize ?? 0))
        let response = try await download(
            url: mediaURL,
            fileID: fileID,
            objectKey: objectKey,
            partial: partial,
            knownSize: knownSize,
            digest: digest,
            onProgress: onProgress
        )
        if response.statusCode == 404 {
            throw BlobStoreError.objectNotFound(objectKey: objectKey)
        }
        let finished = digest.finish()
        if let streamedSize = try? partial.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(streamedSize) != finished.count {
            throw BlobStoreError.io("Downloaded byte count does not match the hashed bytes for \(objectKey)")
        }
        if let knownSize, finished.count != knownSize {
            throw BlobStoreError.io("Download size mismatch for \(objectKey): expected \(knownSize), got \(finished.count)")
        }
        if let length = response.intHeader("Content-Length"), knownSize == nil || knownSize! <= Int64(transfer.downloadChunkSize), Int64(length) != finished.count {
            throw BlobStoreError.io("Download size mismatch for \(objectKey): expected \(length), got \(finished.count)")
        }
        if let expectedSHA, !expectedSHA.isEmpty, finished.sha256.caseInsensitiveCompare(expectedSHA) != .orderedSame {
            throw BlobStoreError.checksumMismatch(objectKey: objectKey, expected: expectedSHA.lowercased(), actual: finished.sha256)
        }
        if let hashHeader = response.header("X-Goog-Hash"), !GoogleDriveChecksum.md5MatchesXGoogHash(hashHeader, actualHex: finished.md5) {
            throw BlobStoreError.checksumMismatch(objectKey: objectKey, expected: "md5", actual: finished.md5)
        }
        try commitDownload(partial: partial, to: localURL)
        committed = true
        onProgress?(BlobTransferProgress(bytesCompleted: finished.count, totalBytes: finished.count))
        return BlobDescriptor(
            objectKey: objectKey,
            sizeBytes: finished.count,
            etag: nil,
            sha256: finished.sha256,
            providerId: fileID,
            modifiedAt: nil
        )
    }

    public func move(from oldKey: String, providerId: String?, to newKey: String) async throws -> BlobDescriptor {
        guard let existing = try await stat(objectKey: oldKey, providerId: providerId), let fileID = existing.providerId ?? providerId else {
            throw BlobStoreError.objectNotFound(objectKey: oldKey)
        }
        try BlobObjectKey.validate(newKey)
        let parent = try await ensureParentFolder(objectKey: newKey)
        let fileName = newKey.split(separator: "/").last.map(String.init) ?? newKey
        let infoURL = try filesURL(path: fileID, query: [URLQueryItem(name: "fields", value: "id,parents")])
        let info = try await send(method: "GET", url: infoURL, body: nil)
        try accept(info, allowing: [200])
        let parents = (try jsonObject(info.body)["parents"] as? [String]) ?? []
        var query = [
            URLQueryItem(name: "addParents", value: parent),
            URLQueryItem(name: "fields", value: "id,name,size,md5Checksum,modifiedTime,appProperties,description"),
        ]
        if let remove = parents.first {
            query.append(URLQueryItem(name: "removeParents", value: remove))
        }
        let patchURL = try filesURL(path: fileID, query: query)
        let built = Self.fileMetadataProperties(
            objectKey: newKey,
            sha256: existing.sha256,
            rootFolderId: configuration.rootFolderId,
            clearOversizedObjectKey: true
        )
        var patchMetadata: [String: Any] = [
            "name": fileName,
            "appProperties": built.appProperties,
        ]
        if let description = built.description {
            patchMetadata["description"] = description
        }
        let body = try JSONSerialization.data(withJSONObject: patchMetadata, options: [.sortedKeys])
        let response = try await send(method: "PATCH", url: patchURL, body: body)
        try accept(response, allowing: [200])
        return try descriptor(objectKey: newKey, json: response.body, fallbackSHA256: existing.sha256, fallbackSize: existing.sizeBytes)
    }

    public func delete(objectKey: String, providerId: String?) async throws {
        try BlobObjectKey.validate(objectKey)
        let fileID: String
        if let providerId, !providerId.isEmpty {
            fileID = providerId
        } else if let existing = try await stat(objectKey: objectKey, providerId: nil), let provider = existing.providerId {
            fileID = provider
        } else {
            return
        }
        let url = try filesURL(path: fileID, query: [])
        let response = try await send(method: "DELETE", url: url, body: nil)
        if response.statusCode == 404 {
            return
        }
        try accept(response, allowing: [200, 204])
    }

    public func list(prefix: String) async throws -> [BlobDescriptor] {
        if prefix == BlobMetadataSync.syncPrefix || prefix.hasPrefix(BlobMetadataSync.syncPrefix) {
            return try await listSyncScoped(prefix: prefix)
        }
        if prefix.hasSuffix("/notes.md") || prefix == "notes.md" {
            let query = "name = 'notes.md' and mimeType != 'application/vnd.google-apps.folder' and trashed = false"
            let files = try await listFiles(query: query)
            return try filterAndBuildDescriptors(from: files, prefix: prefix)
        }
        let query = "trashed = false and mimeType != 'application/vnd.google-apps.folder'"
        let files = try await listFiles(query: query)
        return try filterAndBuildDescriptors(from: files, prefix: prefix)
    }

    public func listNotes() async throws -> [BlobDescriptor] {
        let query = "name = 'notes.md' and mimeType != 'application/vnd.google-apps.folder' and trashed = false"
        let files = try await listFiles(query: query)
        return try filterAndBuildDescriptors(from: files, prefix: "library/", suffix: "/notes.md")
    }

    private func listSyncScoped(prefix: String) async throws -> [BlobDescriptor] {
        guard let syncFolderID = try await findFolder(named: "_sync", parentID: configuration.rootFolderId, relativePath: "_sync") else {
            return []
        }

        if prefix.hasPrefix(BlobMetadataSync.opsPrefix) {
            guard let opsFolderID = try await findFolder(named: "ops", parentID: syncFolderID, relativePath: "_sync/ops") else {
                return []
            }
            let suffix = String(prefix.dropFirst(BlobMetadataSync.opsPrefix.count))
            if let slash = suffix.firstIndex(of: "/") {
                let deviceName = String(suffix[..<slash])
                if !deviceName.isEmpty {
                    guard let deviceFolderID = try await findFolder(
                        named: deviceName,
                        parentID: opsFolderID,
                        relativePath: "_sync/ops/\(deviceName)"
                    ) else {
                        return []
                    }
                    let files = try await listDirectFiles(inFolderIDs: [deviceFolderID])
                    return try filterAndBuildDescriptors(from: files, prefix: prefix)
                }
            }
            let deviceFolders = try await listChildFolders(inParentID: opsFolderID)
            for folder in deviceFolders {
                if let name = folder.name, !name.isEmpty {
                    storeFolder("_sync/ops/\(name)", id: folder.id)
                }
            }
            let folderIDs = [opsFolderID] + deviceFolders.map(\.id)
            let files = try await listDirectFiles(inFolderIDs: folderIDs)
            return try filterAndBuildDescriptors(from: files, prefix: prefix)
        }

        var folderIDs = [syncFolderID]
        if let opsFolderID = try await findFolder(named: "ops", parentID: syncFolderID, relativePath: "_sync/ops") {
            folderIDs.append(opsFolderID)
            let deviceFolders = try await listChildFolders(inParentID: opsFolderID)
            for folder in deviceFolders {
                if let name = folder.name, !name.isEmpty {
                    storeFolder("_sync/ops/\(name)", id: folder.id)
                }
            }
            folderIDs.append(contentsOf: deviceFolders.map(\.id))
        }
        let files = try await listDirectFiles(inFolderIDs: folderIDs)
        return try filterAndBuildDescriptors(from: files, prefix: prefix)
    }

    private func filterAndBuildDescriptors(
        from files: [DriveFile],
        prefix: String,
        suffix: String? = nil
    ) throws -> [BlobDescriptor] {
        let expectedVaultID = Self.vaultID(for: configuration.rootFolderId)
        var seenIDs = Set<String>()
        var descriptors: [BlobDescriptor] = []
        for file in files {
            guard seenIDs.insert(file.id).inserted else { continue }
            guard file.appProperties?[Self.objectKeyProperty] != nil
                || file.appProperties?[Self.objectKeyHashProperty] != nil else {
                continue
            }
            if let fileVaultID = file.appProperties?[Self.vaultIDProperty],
               !fileVaultID.isEmpty,
               fileVaultID != expectedVaultID {
                continue
            }
            let key = file.appProperties?[Self.objectKeyProperty] ?? file.description
            guard let key, key.hasPrefix(prefix) else { continue }
            if let suffix, !key.hasSuffix(suffix) { continue }
            descriptors.append(try descriptor(objectKey: key, file: file))
        }
        return descriptors.sorted { $0.objectKey < $1.objectKey }
    }

    private func uploadBody(
        engine: GoogleDriveResumableUpload,
        sha256: String,
        totalBytes: Int64,
        objectKey: String,
        contentType: String,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?,
        transmit: @Sendable (HTTPRequest, Int64?, Int) async throws -> HTTPResponse
    ) async throws -> Data {
        if let saved = try GoogleDriveUploadCheckpointStore.load(
            directory: transfer.resumeDirectory,
            objectKey: objectKey,
            sha256: sha256,
            totalBytes: totalBytes,
            now: clock.now(),
            lifetime: transfer.sessionLifetime
        ), let sessionURL = URL(string: saved.sessionURI) {
            do {
                switch try await engine.probe(sessionURL: sessionURL, transmit: transmit) {
                case .finished(let body):
                    return body
                case .offset(let offset):
                    return try await engine.transfer(sessionURL: sessionURL, from: offset, onProgress: onProgress, transmit: transmit)
                }
            } catch is GoogleDriveSessionExpired {
                // The expired session was removed. Start another one below.
            }
        }
        let sessionURL = try await openUploadSession(
            objectKey: objectKey,
            contentType: contentType,
            totalBytes: totalBytes,
            sha256: sha256
        )
        return try await engine.transfer(sessionURL: sessionURL, from: 0, onProgress: onProgress, transmit: transmit)
    }

    private func openUploadSession(objectKey: String, contentType: String, totalBytes: Int64, sha256: String) async throws -> URL {
        let existing = try await stat(objectKey: objectKey, providerId: nil)
        let fileID = existing?.providerId
        var parent: String?
        if fileID == nil {
            parent = try await ensureParentFolder(objectKey: objectKey)
        }
        let fileName = objectKey.split(separator: "/").last.map(String.init) ?? objectKey
        let built = Self.fileMetadataProperties(
            objectKey: objectKey,
            sha256: sha256,
            rootFolderId: configuration.rootFolderId
        )
        var metadata: [String: Any] = [
            "name": fileName,
            "appProperties": built.appProperties,
        ]
        if let description = built.description {
            metadata["description"] = description
        }
        if let parent {
            metadata["parents"] = [parent]
        }
        let body = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
        let response = try await send(
            method: fileID == nil ? "POST" : "PATCH",
            url: try uploadStartURL(fileID: fileID),
            headers: [
                "Content-Type": "application/json; charset=UTF-8",
                "X-Upload-Content-Type": contentType,
                "X-Upload-Content-Length": String(totalBytes),
            ],
            body: body
        )
        try accept(response, allowing: [200, 201])
        guard let location = response.header("Location")?.trimmingCharacters(in: .whitespacesAndNewlines),
              let sessionURL = URL(string: location), sessionURL.scheme != nil else {
            throw BlobStoreError.missingUploadLocation
        }
        let checkpoint = GoogleDriveUploadCheckpoint(
            objectKey: objectKey,
            sha256: sha256,
            sessionURI: sessionURL.absoluteString,
            totalBytes: totalBytes,
            createdAt: clock.now()
        )
        try GoogleDriveUploadCheckpointStore.save(checkpoint, directory: transfer.resumeDirectory)
        return sessionURL
    }

    private func uploadStartURL(fileID: String?) throws -> URL {
        let root = configuration.uploadBaseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let suffix: String
        if let fileID {
            suffix = "/drive/v3/files/\(AWSSigV4.encodeURI(fileID, encodeSlash: true))"
        } else {
            suffix = "/drive/v3/files"
        }
        guard var components = URLComponents(string: root + suffix) else {
            throw BlobStoreError.io("Invalid Drive upload URL")
        }
        components.queryItems = [
            URLQueryItem(name: "uploadType", value: "resumable"),
            URLQueryItem(name: "fields", value: "id,name,size,md5Checksum,modifiedTime,appProperties,description"),
        ]
        guard let url = components.url else {
            throw BlobStoreError.io("Invalid Drive upload URL")
        }
        return url
    }

    private func transmitUpload(
        _ request: HTTPRequest,
        fileURL: URL,
        offset: Int64?,
        length: Int,
        md5Tracker: GoogleDriveUploadMD5Tracker
    ) async throws -> HTTPResponse {
        if let offset, length > 0, let streaming = transport as? GoogleDriveStreamingTransport {
            return try await sendStreamingChunk(streaming, request: request, fileURL: fileURL, offset: UInt64(offset), length: length)
        }
        var request = request
        if let offset, length > 0 {
            let data = try GoogleDriveFileDigest.readChunk(file: fileURL, offset: offset, length: length)
            md5Tracker.observe(offset: offset, data: data)
            request.body = data
            request.headers["Content-Length"] = String(data.count)
        } else if request.body == nil {
            request.body = Data()
        }
        return try await sendOnce(request)
    }

    private func sendStreamingChunk(
        _ streaming: any GoogleDriveStreamingTransport,
        request: HTTPRequest,
        fileURL: URL,
        offset: UInt64,
        length: Int
    ) async throws -> HTTPResponse {
        let token = try await tokens.accessToken()
        var first = request
        first.body = nil
        first.headers["Authorization"] = "Bearer \(token)"
        let response = try await streaming.uploadFileChunk(first, fileURL: fileURL, offset: offset, length: length)
        if response.statusCode != 401 {
            return response
        }
        let refreshed = try await tokens.forceRefresh()
        var second = request
        second.body = nil
        second.headers["Authorization"] = "Bearer \(refreshed)"
        return try await streaming.uploadFileChunk(second, fileURL: fileURL, offset: offset, length: length)
    }

    private func completeUpload(
        data: Data,
        localURL: URL,
        objectKey: String,
        sha256: String,
        precomputedMD5: String?,
        md5Tracker: GoogleDriveUploadMD5Tracker,
        totalBytes: Int64
    ) throws -> BlobDescriptor {
        let file = try decodeFile(data)
        guard let sizeText = file.size, let size = Int64(sizeText), size == totalBytes else {
            throw BlobStoreError.io("Drive upload size mismatch for \(objectKey): expected \(totalBytes), got \(file.size ?? "missing")")
        }
        let remoteSHA = file.appProperties?["quillore_sha256"] ?? ""
        guard remoteSHA.caseInsensitiveCompare(sha256) == .orderedSame else {
            throw BlobStoreError.checksumMismatch(objectKey: objectKey, expected: sha256, actual: remoteSHA.lowercased())
        }
        if let remoteMD5 = file.md5Checksum?.trimmingCharacters(in: .whitespacesAndNewlines), !remoteMD5.isEmpty {
            let expectedMD5: String
            if let precomputedMD5 {
                expectedMD5 = precomputedMD5
            } else if let incrementalMD5 = md5Tracker.finishIfComplete(totalBytes: totalBytes) {
                expectedMD5 = incrementalMD5
            } else {
                expectedMD5 = try GoogleDriveFileDigest.computeMD5(file: localURL)
            }
            guard remoteMD5.caseInsensitiveCompare(expectedMD5) == .orderedSame else {
                throw BlobStoreError.checksumMismatch(objectKey: objectKey, expected: expectedMD5, actual: remoteMD5.lowercased())
            }
        }
        return try descriptor(objectKey: objectKey, file: file, fallbackSHA256: sha256, fallbackSize: totalBytes)
    }

    private func fileStat(_ url: URL) throws -> (size: Int64, modifiedAt: Date?) {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modifiedAt = attrs[.modificationDate] as? Date
        return (size, modifiedAt)
    }

    private func download(
        url: URL,
        fileID: String,
        objectKey: String,
        partial: URL,
        knownSize: Int64?,
        digest: GoogleDriveIncrementalDigest,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> HTTPResponse {
        if let streaming = transport as? GoogleDriveStreamingTransport {
            return try await streamingDownload(streaming, url: url, partial: partial, digest: digest, onProgress: onProgress, knownSize: knownSize)
        }
        if let knownSize, knownSize > Int64(transfer.downloadChunkSize) {
            try await rangedDownload(fileID: fileID, objectKey: objectKey, partial: partial, knownSize: knownSize, digest: digest, onProgress: onProgress)
            return HTTPResponse(statusCode: 200)
        }
        let response = try await send(method: "GET", url: url, body: nil)
        if response.statusCode == 404 {
            return response
        }
        try accept(response, allowing: [200])
        try writeDownload(response.body, to: partial, digest: digest)
        onProgress?(BlobTransferProgress(bytesCompleted: Int64(response.body.count), totalBytes: Int64(response.body.count)))
        return response
    }

    private func streamingDownload(
        _ streaming: any GoogleDriveStreamingTransport,
        url: URL,
        partial: URL,
        digest: GoogleDriveIncrementalDigest,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?,
        knownSize: Int64?
    ) async throws -> HTTPResponse {
        func once(_ token: String) async throws -> HTTPResponse {
            digest.reset()
            FileManager.default.createFile(atPath: partial.path, contents: nil)
            let request = HTTPRequest(method: "GET", url: url, headers: ["Authorization": "Bearer \(token)"], body: nil)
            return try await streaming.downloadToFile(request, fileURL: partial) { data in
                digest.update(data)
                let received = digest.byteCount
                onProgress?(BlobTransferProgress(bytesCompleted: received, totalBytes: knownSize ?? received))
            }
        }
        let token = try await tokens.accessToken()
        let first = try await once(token)
        if first.statusCode != 401 {
            return first
        }
        let refreshed = try await tokens.forceRefresh()
        return try await once(refreshed)
    }

    private func rangedDownload(
        fileID: String,
        objectKey: String,
        partial: URL,
        knownSize: Int64,
        digest: GoogleDriveIncrementalDigest,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws {
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        var offset: Int64 = 0
        while offset < knownSize {
            let length = min(Int64(transfer.downloadChunkSize), knownSize - offset)
            let end = offset + length - 1
            let url = try filesURL(path: fileID, query: [URLQueryItem(name: "alt", value: "media")])
            let response = try await send(method: "GET", url: url, headers: ["Range": "bytes=\(offset)-\(end)"], body: nil)
            if response.statusCode == 404 {
                throw BlobStoreError.objectNotFound(objectKey: objectKey)
            }
            if response.statusCode == 200 && offset == 0 {
                try handle.write(contentsOf: response.body)
                digest.update(response.body)
                onProgress?(BlobTransferProgress(bytesCompleted: Int64(response.body.count), totalBytes: knownSize))
                return
            }
            try accept(response, allowing: [206])
            if response.body.isEmpty {
                throw BlobStoreError.io("Empty Drive range for \(objectKey)")
            }
            try handle.write(contentsOf: response.body)
            digest.update(response.body)
            offset += Int64(response.body.count)
            onProgress?(BlobTransferProgress(bytesCompleted: min(offset, knownSize), totalBytes: knownSize))
        }
    }

    private func writeDownload(_ data: Data, to url: URL, digest: GoogleDriveIncrementalDigest) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        var offset = 0
        let step = 1024 * 1024
        while offset < data.count {
            let end = min(offset + step, data.count)
            let slice = data.subdata(in: offset..<end)
            try handle.write(contentsOf: slice)
            digest.update(slice)
            offset = end
        }
    }

    private func commitDownload(partial: URL, to destination: URL) throws {
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: partial)
            } else {
                try FileManager.default.moveItem(at: partial, to: destination)
            }
        } catch {
            throw BlobStoreError.io(error.localizedDescription)
        }
    }

    private func ensureParentFolder(objectKey: String) async throws -> String {
        let parts = objectKey.split(separator: "/").map(String.init).dropLast()
        var parent = configuration.rootFolderId
        var walked: [String] = []
        for part in parts {
            walked.append(part)
            let relative = walked.joined(separator: "/")
            parent = try await resolveFolderSegment(relative: relative, part: part, parent: parent)
        }
        return parent
    }

    private func resolveFolderSegment(relative: String, part: String, parent: String) async throws -> String {
        try Task.checkCancellation()
        let waiter = FolderWaiter()
        switch acquireFolderResolution(relative: relative, part: part, parent: parent, waiter: waiter) {
        case .cached(let id):
            return id
        case .inFlight(let flight):
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    attachFolderWaiter(waiter, continuation: continuation, to: flight)
                }
            } onCancel: {
                cancelFolderWaiter(waiter, relative: relative, flight: flight)
            }
        }
    }

    private func acquireFolderResolution(
        relative: String,
        part: String,
        parent: String,
        waiter: FolderWaiter
    ) -> FolderResolution {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached = folderIDs[relative] {
            return .cached(cached)
        }
        if let existing = inFlightFolders[relative] {
            existing.waiters[waiter.id] = waiter
            return .inFlight(existing)
        }
        let flight = InFlightFolderResolution()
        flight.waiters[waiter.id] = waiter
        inFlightFolders[relative] = flight
        flight.task = Task<String, Error> { [self, flight] in
            do {
                let id = try await self.lookupOrCreateFolder(part: part, parent: parent)
                self.finishFolderResolution(relative: relative, flight: flight, result: .success(id))
                return id
            } catch {
                self.finishFolderResolution(relative: relative, flight: flight, result: .failure(error))
                throw error
            }
        }
        return .inFlight(flight)
    }

    private func attachFolderWaiter(
        _ waiter: FolderWaiter,
        continuation: CheckedContinuation<String, Error>,
        to flight: InFlightFolderResolution
    ) {
        let immediateResult: Result<String, Error>?
        cacheLock.lock()
        if waiter.canceled {
            waiter.resumed = true
            flight.waiters.removeValue(forKey: waiter.id)
            immediateResult = .failure(CancellationError())
        } else if let result = flight.result {
            waiter.resumed = true
            flight.waiters.removeValue(forKey: waiter.id)
            immediateResult = result
        } else {
            waiter.continuation = continuation
            immediateResult = nil
        }
        cacheLock.unlock()

        if let immediateResult {
            continuation.resume(with: immediateResult)
        }
    }

    private func cancelFolderWaiter(
        _ waiter: FolderWaiter,
        relative: String,
        flight: InFlightFolderResolution
    ) {
        var continuationToResume: CheckedContinuation<String, Error>?
        var taskToCancel: Task<String, Error>?

        cacheLock.lock()
        if !waiter.resumed && !waiter.canceled {
            waiter.canceled = true
            flight.waiters.removeValue(forKey: waiter.id)
            if let continuation = waiter.continuation {
                waiter.resumed = true
                waiter.continuation = nil
                continuationToResume = continuation
            }
            if flight.waiters.isEmpty && flight.result == nil {
                if let current = inFlightFolders[relative], current.id == flight.id {
                    inFlightFolders.removeValue(forKey: relative)
                }
                taskToCancel = flight.task
            }
        }
        cacheLock.unlock()

        continuationToResume?.resume(throwing: CancellationError())
        taskToCancel?.cancel()
    }

    private func finishFolderResolution(
        relative: String,
        flight: InFlightFolderResolution,
        result: Result<String, Error>
    ) {
        var continuations: [CheckedContinuation<String, Error>] = []
        cacheLock.lock()
        if case .success(let folderID) = result {
            folderIDs[relative] = folderID
        }
        flight.result = result
        flight.task = nil
        if let current = inFlightFolders[relative], current.id == flight.id {
            inFlightFolders.removeValue(forKey: relative)
        }
        for waiter in flight.waiters.values where !waiter.resumed && !waiter.canceled {
            if let continuation = waiter.continuation {
                waiter.resumed = true
                waiter.continuation = nil
                continuations.append(continuation)
            }
        }
        flight.waiters.removeAll()
        cacheLock.unlock()

        for continuation in continuations {
            continuation.resume(with: result)
        }
    }

    private func lookupOrCreateFolder(part: String, parent: String) async throws -> String {
        let query = "name = '\(escapeQuery(part))' and mimeType = 'application/vnd.google-apps.folder' and '\(escapeQuery(parent))' in parents and trashed = false"
        let existing = try await listFiles(query: query)
        if let found = existing.first {
            return found.id
        }
        let body = try JSONSerialization.data(withJSONObject: [
            "name": part,
            "mimeType": "application/vnd.google-apps.folder",
            "parents": [parent],
        ], options: [.sortedKeys])
        let url = try filesURL(path: "", query: [])
        let response = try await send(method: "POST", url: url, headers: ["Content-Type": "application/json; charset=UTF-8"], body: body)
        try accept(response, allowing: [200, 201])
        let created = try decodeFile(response.body)
        return created.id
    }

    private func findFolder(named name: String, parentID: String, relativePath: String) async throws -> String? {
        if let cached = cachedFolder(relativePath) {
            return cached
        }
        let query = "name = '\(escapeQuery(name))' and mimeType = 'application/vnd.google-apps.folder' and '\(escapeQuery(parentID))' in parents and trashed = false"
        let existing = try await listFiles(query: query)
        guard let found = existing.first else {
            return nil
        }
        storeFolder(relativePath, id: found.id)
        return found.id
    }

    private func listChildFolders(inParentID parentID: String) async throws -> [DriveFile] {
        let query = "'\(escapeQuery(parentID))' in parents and mimeType = 'application/vnd.google-apps.folder' and trashed = false"
        return try await listFiles(query: query)
    }

    private func listDirectFiles(inFolderIDs folderIDs: [String]) async throws -> [DriveFile] {
        guard !folderIDs.isEmpty else { return [] }
        var allFiles: [DriveFile] = []
        var offset = 0
        while offset < folderIDs.count {
            let end = min(offset + Self.maxParentsPerQuery, folderIDs.count)
            let batch = folderIDs[offset..<end]
            let parentClause: String
            if batch.count == 1, let only = batch.first {
                parentClause = "'\(escapeQuery(only))' in parents"
            } else {
                let clauses = batch.map { "'\(escapeQuery($0))' in parents" }.joined(separator: " or ")
                parentClause = "(\(clauses))"
            }
            let query = "\(parentClause) and mimeType != 'application/vnd.google-apps.folder' and trashed = false"
            let files = try await listFiles(query: query)
            allFiles.append(contentsOf: files)
            offset = end
        }
        return allFiles
    }

    private func listFiles(query: String) async throws -> [DriveFile] {
        var pageToken: String?
        var files: [DriveFile] = []
        repeat {
            var queryItems = [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,size,md5Checksum,modifiedTime,appProperties,description)"),
                URLQueryItem(name: "pageSize", value: String(Self.listPageSize)),
                URLQueryItem(name: "spaces", value: "drive"),
            ]
            if let pageToken {
                queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            let url = try filesURL(path: "", query: queryItems)
            let response = try await send(method: "GET", url: url, body: nil)
            try accept(response, allowing: [200])
            let page = try JSONDecoder().decode(DriveList.self, from: response.body)
            files.append(contentsOf: page.files ?? [])
            pageToken = page.nextPageToken
        } while pageToken != nil
        return files
    }

    private func filesURL(path: String, query: [URLQueryItem]) throws -> URL {
        let base = configuration.apiBaseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let suffix = path.isEmpty ? "/drive/v3/files" : "/drive/v3/files/\(AWSSigV4.encodeURI(path, encodeSlash: true))"
        guard var components = URLComponents(string: base + suffix) else {
            throw BlobStoreError.io("Invalid Drive URL")
        }
        if !query.isEmpty {
            components.queryItems = query
        }
        guard let url = components.url else {
            throw BlobStoreError.io("Invalid Drive URL")
        }
        return url
    }

    private func send(method: String, url: URL, headers: [String: String] = [:], body: Data?) async throws -> HTTPResponse {
        try await perform(HTTPRequest(method: method, url: url, headers: headers, body: body), resilient: true)
    }

    private func sendOnce(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await perform(request, resilient: false)
    }

    private func perform(_ request: HTTPRequest, resilient: Bool) async throws -> HTTPResponse {
        let token = try await tokens.accessToken()
        let first = try await dispatch(request, token: token, resilient: resilient)
        if first.statusCode != 401 {
            return first
        }
        let refreshed = try await tokens.forceRefresh()
        return try await dispatch(request, token: refreshed, resilient: resilient)
    }

    private func dispatch(_ request: HTTPRequest, token: String, resilient: Bool) async throws -> HTTPResponse {
        var request = request
        request.headers["Authorization"] = "Bearer \(token)"
        if resilient {
            return try await client.send(request)
        }
        return try await transport.send(request)
    }

    private func accept(_ response: HTTPResponse, allowing: Set<Int>) throws {
        if response.statusCode == 401 || response.statusCode == 403 {
            throw BlobStoreError.unauthorized(backendKind)
        }
        guard allowing.contains(response.statusCode) else {
            throw BlobStoreError.unexpectedStatus(backend: backendKind, status: response.statusCode, detail: truncateDetail(response.body))
        }
    }

    private func descriptor(objectKey: String, json: Data, fallbackSHA256: String? = nil, fallbackSize: Int64? = nil) throws -> BlobDescriptor {
        try descriptor(objectKey: objectKey, file: decodeFile(json), fallbackSHA256: fallbackSHA256, fallbackSize: fallbackSize)
    }

    private func descriptor(objectKey: String, file: DriveFile, fallbackSHA256: String? = nil, fallbackSize: Int64? = nil) throws -> BlobDescriptor {
        let size = file.size.flatMap(Int64.init) ?? fallbackSize ?? 0
        return BlobDescriptor(
            objectKey: objectKey,
            sizeBytes: size,
            etag: file.md5Checksum,
            sha256: fallbackSHA256 ?? file.appProperties?["quillore_sha256"],
            providerId: file.id,
            modifiedAt: file.modifiedTime.flatMap(SyncTime.parseInternetDate)
        )
    }

    private func decodeFile(_ data: Data) throws -> DriveFile {
        do {
            return try JSONDecoder().decode(DriveFile.self, from: data)
        } catch {
            throw BlobStoreError.io("Drive file JSON: \(error.localizedDescription)")
        }
    }

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private func cachedFolder(_ relative: String) -> String? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return folderIDs[relative]
    }

    private func storeFolder(_ relative: String, id: String) {
        cacheLock.lock()
        folderIDs[relative] = id
        cacheLock.unlock()
    }

    private func escapeQuery(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
    }

    private static func fitsAppProperty(key: String, value: String) -> Bool {
        key.utf8.count + value.utf8.count <= maxAppPropertyBytes
    }

    private static func objectKeyHash(_ objectKey: String) -> String {
        ContentHash.sha256Hex(data: Data(objectKey.utf8))
    }

    static func vaultID(for rootFolderId: String) -> String {
        ContentHash.sha256Hex(data: Data(rootFolderId.utf8))
    }

    /// Google Drive limits each `appProperties` entry (`key + value`) to 124 UTF-8 bytes.
    /// Oversized object keys are indexed by `quillore_key_sha256` and stored verbatim in `description`.
    private static func fileMetadataProperties(
        objectKey: String,
        sha256: String?,
        rootFolderId: String? = nil,
        clearOversizedObjectKey: Bool = false
    ) -> (appProperties: [String: Any], description: String?) {
        var properties: [String: Any] = [
            objectKeyHashProperty: objectKeyHash(objectKey),
        ]
        if let rootFolderId, !rootFolderId.isEmpty {
            let vaultTag = vaultID(for: rootFolderId)
            if fitsAppProperty(key: vaultIDProperty, value: vaultTag) {
                properties[vaultIDProperty] = vaultTag
            }
        }
        if let sha256, !sha256.isEmpty {
            properties["quillore_sha256"] = sha256
        }
        if let zoteroKey = ZoteroObjectKey.zoteroKey(in: objectKey),
           fitsAppProperty(key: "quillore_zotero_key", value: zoteroKey) {
            properties["quillore_zotero_key"] = zoteroKey
        }
        if fitsAppProperty(key: objectKeyProperty, value: objectKey) {
            properties[objectKeyProperty] = objectKey
            return (properties, nil)
        }
        if clearOversizedObjectKey {
            properties[objectKeyProperty] = NSNull()
        }
        return (properties, objectKey)
    }
}

enum ZoteroObjectKey {
    static func zoteroKey(in objectKey: String) -> String? {
        guard let open = objectKey.lastIndex(of: "["), let close = objectKey.lastIndex(of: "]"), open < close else {
            return nil
        }
        let key = String(objectKey[objectKey.index(after: open)..<close])
        return ZoteroKey.isValid(key) ? key : nil
    }
}

private struct DriveList: Decodable {
    var nextPageToken: String?
    var files: [DriveFile]?
}

private struct DriveFile: Decodable {
    var id: String
    var name: String?
    var size: String?
    var md5Checksum: String?
    var modifiedTime: String?
    var appProperties: [String: String]?
    var description: String?
}
