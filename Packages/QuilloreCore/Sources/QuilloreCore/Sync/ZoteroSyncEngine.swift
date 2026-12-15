import Foundation

public enum ZoteroHTTP {
    public static let apiVersionHeader = "Zotero-API-Version"
    public static let apiVersion = "3"
    public static let apiKeyHeader = "Zotero-API-Key"
    public static let writeTokenHeader = "Zotero-Write-Token"
    public static let ifModifiedSinceVersion = "If-Modified-Since-Version"
    public static let ifUnmodifiedSinceVersion = "If-Unmodified-Since-Version"
    public static let lastModifiedVersion = "Last-Modified-Version"
    public static let backoff = "Backoff"
    public static let retryAfter = "Retry-After"
}

public enum ZoteroSyncError: Error, Equatable, Sendable, CustomStringConvertible {
    case missingLibraryVersion
    case libraryVersionChangedDuringPull
    case unexpectedStatus(Int, String)

    public var description: String {
        switch self {
        case .missingLibraryVersion:
            return "Zotero response did not include Last-Modified-Version"
        case .libraryVersionChangedDuringPull:
            return "Last-Modified-Version kept changing during pull"
        case .unexpectedStatus(let status, let detail):
            return "Zotero returned HTTP \(status): \(detail)"
        }
    }
}

public struct ZoteroFetchedObject: Equatable, Sendable {
    public var key: String
    public var version: Int
    public var rawJSON: String

    public init(key: String, version: Int, rawJSON: String) {
        self.key = key
        self.version = version
        self.rawJSON = rawJSON
    }
}

public struct ZoteroPullResult: Equatable, Sendable {
    public var libraryVersion: Int
    public var notModified: Bool
    public var collections: [ZoteroFetchedObject]
    public var items: [ZoteroFetchedObject]
    public var deletedCollections: [String]
    public var deletedItems: [String]
    public var deletedTags: [String]

    public init(
        libraryVersion: Int,
        notModified: Bool,
        collections: [ZoteroFetchedObject],
        items: [ZoteroFetchedObject],
        deletedCollections: [String],
        deletedItems: [String],
        deletedTags: [String]
    ) {
        self.libraryVersion = libraryVersion
        self.notModified = notModified
        self.collections = collections
        self.items = items
        self.deletedCollections = deletedCollections
        self.deletedItems = deletedItems
        self.deletedTags = deletedTags
    }
}

public struct ZoteroPushReport: Equatable, Sendable {
    public var sent: [Sent]
    public var conflicts: [Conflict]
    public var failures: [Failure]
    public var remoteLibraryVersion: Int?

    public struct Sent: Equatable, Sendable {
        public var outboxID: Int64
        public var entityType: String
        public var entityKey: String
        public var version: Int
    }

    public struct Conflict: Equatable, Sendable {
        public var outboxID: Int64
        public var entityKey: String
        public var detail: String
    }

    public struct Failure: Equatable, Sendable {
        public var outboxID: Int64
        public var entityKey: String
        public var statusCode: Int
        public var message: String
    }

    public init(sent: [Sent] = [], conflicts: [Conflict] = [], failures: [Failure] = [], remoteLibraryVersion: Int? = nil) {
        self.sent = sent
        self.conflicts = conflicts
        self.failures = failures
        self.remoteLibraryVersion = remoteLibraryVersion
    }
}

public struct OutboxMutationPayload: Codable, Equatable, Sendable {
    public var version: Int
    public var bodyJSON: String?
    public var base: ItemFieldSnapshot?
    public var local: ItemFieldSnapshot?

    public init(version: Int, bodyJSON: String? = nil, base: ItemFieldSnapshot? = nil, local: ItemFieldSnapshot? = nil) {
        self.version = version
        self.bodyJSON = bodyJSON
        self.base = base
        self.local = local
    }
}

public struct ZoteroConflictPayload: Codable, Equatable, Sendable {
    public var statusCode: Int
    public var entityType: String
    public var entityKey: String
    public var localBodyJSON: String?
    public var base: ItemFieldSnapshot?
    public var local: ItemFieldSnapshot?
    public var remoteRawJSON: String
    public var resolvedTitle: String?
    public var resolvedTags: [String]
    public var retainedTags: [String]
    public var tagConflicts: [MembershipConflict]
    public var scalarConflicts: [ScalarConflict]
    public var noteCurrentMarkdown: String?
    public var noteRemoteMarkdown: String?
    public var noteBaseMarkdown: String?
    public var noteConflictFileName: String?
    public var noteConflictFileBody: String?
    public var annotationComment: String?
    public var annotationNeedsConfirmation: Bool

    public init(
        statusCode: Int,
        entityType: String,
        entityKey: String,
        localBodyJSON: String? = nil,
        base: ItemFieldSnapshot? = nil,
        local: ItemFieldSnapshot? = nil,
        remoteRawJSON: String,
        resolvedTitle: String? = nil,
        resolvedTags: [String] = [],
        retainedTags: [String] = [],
        tagConflicts: [MembershipConflict] = [],
        scalarConflicts: [ScalarConflict] = [],
        noteCurrentMarkdown: String? = nil,
        noteRemoteMarkdown: String? = nil,
        noteBaseMarkdown: String? = nil,
        noteConflictFileName: String? = nil,
        noteConflictFileBody: String? = nil,
        annotationComment: String? = nil,
        annotationNeedsConfirmation: Bool = false
    ) {
        self.statusCode = statusCode
        self.entityType = entityType
        self.entityKey = entityKey
        self.localBodyJSON = localBodyJSON
        self.base = base
        self.local = local
        self.remoteRawJSON = remoteRawJSON
        self.resolvedTitle = resolvedTitle
        self.resolvedTags = resolvedTags
        self.retainedTags = retainedTags
        self.tagConflicts = tagConflicts
        self.scalarConflicts = scalarConflicts
        self.noteCurrentMarkdown = noteCurrentMarkdown
        self.noteRemoteMarkdown = noteRemoteMarkdown
        self.noteBaseMarkdown = noteBaseMarkdown
        self.noteConflictFileName = noteConflictFileName
        self.noteConflictFileBody = noteConflictFileBody
        self.annotationComment = annotationComment
        self.annotationNeedsConfirmation = annotationNeedsConfirmation
    }
}

public enum SyncJSON {
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}

public enum ZoteroLinkMode {
    public static func consumesZoteroFileQuota(_ linkMode: String) -> Bool {
        linkMode == "imported_file" || linkMode == "0"
    }
}

/// Zotero Web API v3 pull/push against an injected transport. This type does not open sockets.
public struct ZoteroSyncEngine: Sendable {
    public static let defaultPageSize = 100
    public static let defaultPushBatchSize = 50

    private let auth: any ZoteroAuthProvider
    private let transport: any HTTPTransport
    private let sleeper: any RetrySleeper
    private let clock: any SyncClock
    private let baseURL: URL
    private let pageSize: Int
    private let pushBatchSize: Int

    public init(
        auth: any ZoteroAuthProvider,
        transport: any HTTPTransport,
        sleeper: any RetrySleeper = ImmediateRetrySleeper(),
        clock: any SyncClock = SystemSyncClock(),
        baseURL: URL = URL(string: "https://api.zotero.org")!,
        pageSize: Int = ZoteroSyncEngine.defaultPageSize,
        pushBatchSize: Int = ZoteroSyncEngine.defaultPushBatchSize
    ) {
        self.auth = auth
        self.transport = transport
        self.sleeper = sleeper
        self.clock = clock
        self.baseURL = baseURL
        self.pageSize = min(max(pageSize, 1), Self.defaultPageSize)
        self.pushBatchSize = min(max(pushBatchSize, 1), Self.defaultPushBatchSize)
    }

    public func pull(since localVersion: Int) async throws -> ZoteroPullResult {
        let credentials = try await auth.credentials()
        let client = makeClient()
        var restarts = 0
        while true {
            if restarts > 5 {
                throw ZoteroSyncError.libraryVersionChangedDuringPull
            }
            do {
                return try await pullOnce(since: localVersion, credentials: credentials, client: client)
            } catch is PullRestart {
                restarts += 1
            }
        }
    }

    public func push(outbox: SyncOutbox) async throws -> ZoteroPushReport {
        let credentials = try await auth.credentials()
        let client = makeClient()
        let rows = try outbox.pending()
        var report = ZoteroPushReport()
        let upserts = rows.filter { $0.operation == OutboxOperation.upsert.rawValue }
        let deletes = rows.filter { $0.operation == OutboxOperation.delete.rawValue }
        for endpoint in ["collections", "items"] {
            let matching = upserts.filter { self.endpoint(for: $0.entityType) == endpoint }
            let groups = endpoint == "items" ? parentThenChildren(matching) : [matching]
            for group in groups {
                for batch in chunks(group, size: pushBatchSize) {
                    let batchReport = try await post(batch: batch, endpoint: endpoint, credentials: credentials, client: client, outbox: outbox)
                    absorb(batchReport, into: &report)
                }
            }
        }
        for row in deletes {
            let one = try await delete(row: row, credentials: credentials, client: client, outbox: outbox)
            absorb(one, into: &report)
        }
        return report
    }

    public func downloadImportedFile(itemKey: String) async throws -> Data {
        let credentials = try await auth.credentials()
        let client = makeClient()
        let url = try makeURL(path: "/users/\(credentials.userID)/items/\(itemKey)/file", query: [])
        let response = try await client.send(HTTPRequest(method: "GET", url: url, headers: authHeaders(credentials)))
        if response.statusCode == 404 {
            throw BlobStoreError.objectNotFound(objectKey: itemKey)
        }
        guard response.statusCode == 200 else {
            throw ZoteroSyncError.unexpectedStatus(response.statusCode, truncateDetail(response.body))
        }
        return response.body
    }

    public func relayImportedFileToBlobStore(
        itemKey: String,
        objectKey: String,
        contentType: String,
        blobStore: any BlobStore,
        workingDirectory: URL
    ) async throws -> BlobDescriptor {
        if VaultGuard.isProductionVault(url: workingDirectory) {
            throw BlobStoreError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        let data = try await downloadImportedFile(itemKey: itemKey)
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        let fileURL = workingDirectory.appendingPathComponent("\(itemKey).download")
        try data.write(to: fileURL, options: .atomic)
        let sha256 = ContentHash.sha256Hex(data: data)
        return try await blobStore.put(
            localURL: fileURL,
            objectKey: objectKey,
            contentType: contentType,
            sha256: sha256,
            onProgress: nil
        )
    }

    private func pullOnce(since localVersion: Int, credentials: ZoteroCredentials, client: ResilientHTTPClient) async throws -> ZoteroPullResult {
        let probe = try await client.send(HTTPRequest(
            method: "GET",
            url: try makeURL(path: "/users/\(credentials.userID)/items", query: [
                URLQueryItem(name: "since", value: String(localVersion)),
                URLQueryItem(name: "format", value: "versions"),
            ]),
            headers: authHeaders(credentials, extra: [ZoteroHTTP.ifModifiedSinceVersion: String(localVersion)])
        ))
        if probe.statusCode == 304 {
            return ZoteroPullResult(
                libraryVersion: localVersion,
                notModified: true,
                collections: [],
                items: [],
                deletedCollections: [],
                deletedItems: [],
                deletedTags: []
            )
        }
        guard probe.statusCode == 200 else {
            throw ZoteroSyncError.unexpectedStatus(probe.statusCode, truncateDetail(probe.body))
        }
        guard let target = probe.intHeader(ZoteroHTTP.lastModifiedVersion) else {
            throw ZoteroSyncError.missingLibraryVersion
        }
        let collections = try await pages(
            path: "/users/\(credentials.userID)/collections",
            since: localVersion,
            expectedVersion: target,
            credentials: credentials,
            client: client
        )
        let items = try await pages(
            path: "/users/\(credentials.userID)/items",
            since: localVersion,
            expectedVersion: target,
            credentials: credentials,
            client: client
        )
        let deletedResponse = try await client.send(HTTPRequest(
            method: "GET",
            url: try makeURL(path: "/users/\(credentials.userID)/deleted", query: [
                URLQueryItem(name: "since", value: String(localVersion)),
            ]),
            headers: authHeaders(credentials)
        ))
        guard deletedResponse.statusCode == 200 else {
            throw ZoteroSyncError.unexpectedStatus(deletedResponse.statusCode, truncateDetail(deletedResponse.body))
        }
        try requireVersion(deletedResponse, expected: target)
        let deleted = parseDeleted(deletedResponse.body)
        return ZoteroPullResult(
            libraryVersion: target,
            notModified: false,
            collections: collections,
            items: items,
            deletedCollections: deleted.collections,
            deletedItems: deleted.items,
            deletedTags: deleted.tags
        )
    }

    private func pages(
        path: String,
        since localVersion: Int,
        expectedVersion: Int,
        credentials: ZoteroCredentials,
        client: ResilientHTTPClient
    ) async throws -> [ZoteroFetchedObject] {
        var start = 0
        var collected: [ZoteroFetchedObject] = []
        while true {
            let response = try await client.send(HTTPRequest(
                method: "GET",
                url: try makeURL(path: path, query: [
                    URLQueryItem(name: "since", value: String(localVersion)),
                    URLQueryItem(name: "limit", value: String(pageSize)),
                    URLQueryItem(name: "start", value: String(start)),
                ]),
                headers: authHeaders(credentials)
            ))
            guard response.statusCode == 200 else {
                throw ZoteroSyncError.unexpectedStatus(response.statusCode, truncateDetail(response.body))
            }
            try requireVersion(response, expected: expectedVersion)
            let page = try parseObjects(response.body)
            collected.append(contentsOf: page)
            if page.isEmpty {
                break
            }
            if let next = Self.nextStart(link: response.header("Link"), current: start, pageCount: page.count) {
                start = next
            } else if response.header("Link") != nil {
                break
            } else {
                start += page.count
                if let total = response.intHeader("Total-Results"), start >= total {
                    break
                }
                if response.intHeader("Total-Results") == nil, page.count < pageSize {
                    break
                }
            }
            if start > pageSize * 10_000 {
                throw ZoteroSyncError.unexpectedStatus(200, "pagination did not terminate")
            }
        }
        return collected
    }

    private func post(
        batch: [OutboxEntry],
        endpoint: String,
        credentials: ZoteroCredentials,
        client: ResilientHTTPClient,
        outbox: SyncOutbox
    ) async throws -> ZoteroPushReport {
        var report = ZoteroPushReport()
        var bodies: [Any] = []
        var included: [OutboxEntry] = []
        var versions: [Int] = []
        for row in batch {
            guard let change = mutation(for: row), let object = change.object else {
                try outbox.recordFailure(id: row.id, message: "missing Zotero JSON body")
                report.failures.append(.init(outboxID: row.id, entityKey: row.entityKey, statusCode: 0, message: "missing Zotero JSON body"))
                continue
            }
            bodies.append(object)
            included.append(row)
            versions.append(change.version)
        }
        guard !included.isEmpty else { return report }
        let body = try JSONSerialization.data(withJSONObject: bodies)
        let headers = [
            ZoteroHTTP.writeTokenHeader: included[0].writeToken,
            "Content-Type": "application/json",
        ]
        let response = try await client.send(HTTPRequest(
            method: "POST",
            url: try makeURL(path: "/users/\(credentials.userID)/\(endpoint)", query: []),
            headers: authHeaders(credentials, extra: headers),
            body: body
        ))
        if let libraryVersion = response.intHeader(ZoteroHTTP.lastModifiedVersion) {
            report.remoteLibraryVersion = libraryVersion
        }
        if response.statusCode == 412 {
            let rotatedToken = (try? outbox.rotateWriteToken(id: included[0].id)) ?? included[0].writeToken
            for (offset, row) in included.enumerated() {
                let effectiveRow = offset == 0 ? withWriteToken(row, token: rotatedToken) : row
                absorb(try await recover(row: effectiveRow, statusCode: 412, credentials: credentials, client: client, outbox: outbox), into: &report)
            }
            return report
        }
        guard response.statusCode == 200 || response.statusCode == 201 else {
            let message = truncateDetail(response.body)
            for row in included {
                try outbox.recordFailure(id: row.id, message: message)
                report.failures.append(.init(outboxID: row.id, entityKey: row.entityKey, statusCode: response.statusCode, message: message))
            }
            return report
        }
        guard let parsed = parseWrite(response.body) else {
            for row in included {
                try outbox.recordFailure(id: row.id, message: "invalid write response")
                report.failures.append(.init(outboxID: row.id, entityKey: row.entityKey, statusCode: response.statusCode, message: "invalid write response"))
            }
            return report
        }
        for (offset, row) in included.enumerated() {
            if let success = parsed.successful[offset] {
                try outbox.markSent(id: row.id)
                let version = success.version == 0 ? (mutation(for: row)?.version ?? 0) : success.version
                report.sent.append(.init(outboxID: row.id, entityType: row.entityType, entityKey: success.key.isEmpty ? row.entityKey : success.key, version: version))
            } else if parsed.unchanged.contains(offset) {
                try outbox.markSent(id: row.id)
                report.sent.append(.init(outboxID: row.id, entityType: row.entityType, entityKey: row.entityKey, version: mutation(for: row)?.version ?? 0))
            } else if let failure = parsed.failed[offset] {
                let effectiveRow: OutboxEntry
                if offset == 0 {
                    let rotatedToken = (try? outbox.rotateWriteToken(id: row.id)) ?? row.writeToken
                    effectiveRow = withWriteToken(row, token: rotatedToken)
                } else {
                    effectiveRow = row
                }
                if failure.code == 412 {
                    absorb(try await recover(row: effectiveRow, statusCode: 412, credentials: credentials, client: client, outbox: outbox), into: &report)
                } else {
                    try outbox.recordFailure(id: row.id, message: failure.message)
                    report.failures.append(.init(outboxID: row.id, entityKey: row.entityKey, statusCode: failure.code, message: failure.message))
                }
            } else {
                try outbox.recordFailure(id: row.id, message: "missing write result")
                report.failures.append(.init(outboxID: row.id, entityKey: row.entityKey, statusCode: response.statusCode, message: "missing write result"))
            }
        }
        return report
    }

    private func delete(
        row: OutboxEntry,
        credentials: ZoteroCredentials,
        client: ResilientHTTPClient,
        outbox: SyncOutbox
    ) async throws -> ZoteroPushReport {
        guard let change = mutation(for: row) else {
            try outbox.recordFailure(id: row.id, message: "missing delete payload")
            return ZoteroPushReport(failures: [.init(outboxID: row.id, entityKey: row.entityKey, statusCode: 0, message: "missing delete payload")])
        }
        let path = "/users/\(credentials.userID)/\(endpoint(for: row.entityType))/\(row.entityKey)"
        let response = try await client.send(HTTPRequest(
            method: "DELETE",
            url: try makeURL(path: path, query: []),
            headers: authHeaders(credentials, extra: [
                ZoteroHTTP.ifUnmodifiedSinceVersion: String(change.version),
                ZoteroHTTP.writeTokenHeader: row.writeToken,
            ])
        ))
        if response.statusCode == 200 || response.statusCode == 204 {
            try outbox.markSent(id: row.id)
            return ZoteroPushReport(
                sent: [.init(outboxID: row.id, entityType: row.entityType, entityKey: row.entityKey, version: change.version)],
                remoteLibraryVersion: response.intHeader(ZoteroHTTP.lastModifiedVersion)
            )
        }
        if response.statusCode == 412 {
            return try await recover(row: row, statusCode: 412, credentials: credentials, client: client, outbox: outbox)
        }
        let message = truncateDetail(response.body)
        try outbox.recordFailure(id: row.id, message: message)
        return ZoteroPushReport(failures: [.init(outboxID: row.id, entityKey: row.entityKey, statusCode: response.statusCode, message: message)])
    }

    private func recover(
        row: OutboxEntry,
        statusCode: Int,
        credentials: ZoteroCredentials,
        client: ResilientHTTPClient,
        outbox: SyncOutbox
    ) async throws -> ZoteroPushReport {
        let payload = mutation(for: row)
        let path = "/users/\(credentials.userID)/\(endpoint(for: row.entityType))/\(row.entityKey)"
        let remote = try await client.send(HTTPRequest(
            method: "GET",
            url: try makeURL(path: path, query: []),
            headers: authHeaders(credentials)
        ))
        let remoteRaw = String(decoding: remote.body, as: UTF8.self)
        let localBody = payload?.object.flatMap { try? StableJSON.string(from: $0, pretty: false) }
        var record = ZoteroConflictPayload(
            statusCode: statusCode,
            entityType: row.entityType,
            entityKey: row.entityKey,
            localBodyJSON: localBody,
            base: payload?.base,
            local: payload?.local,
            remoteRawJSON: remoteRaw
        )
        var retryObject: [String: Any]?
        var retryVersion = remoteVersion(remote.body) ?? payload?.version ?? 0
        if remote.statusCode == 200, let base = payload?.base, let local = payload?.local {
            let remoteSnapshot = overlay(local: local, json: remote.body)
            let merge = ThreeWayMerge.mergeFields(base: base, local: local, remote: remoteSnapshot, now: clock.now())
            record.resolvedTitle = merge.title
            record.resolvedTags = merge.tags.merged.sorted()
            record.retainedTags = merge.tags.retained.sorted()
            record.tagConflicts = merge.tags.conflicts
            record.scalarConflicts = merge.scalarConflicts
            let noteConflict: Bool
            switch merge.note {
            case .resolved(let markdown):
                record.noteCurrentMarkdown = markdown
                noteConflict = false
            case .conflict(let note):
                record.noteCurrentMarkdown = note.currentMarkdown
                record.noteRemoteMarkdown = note.remoteMarkdown
                record.noteBaseMarkdown = note.baseMarkdown
                record.noteConflictFileName = note.conflictFileName
                record.noteConflictFileBody = note.conflictFileBody
                noteConflict = true
            }
            var annotationBlocked = false
            if let annotation = merge.annotation {
                switch annotation {
                case .resolved(let text):
                    record.annotationComment = text
                    record.annotationNeedsConfirmation = false
                case .needsConfirmation(let text):
                    record.annotationComment = text
                    record.annotationNeedsConfirmation = true
                    annotationBlocked = true
                }
            }
            if merge.scalarConflicts.isEmpty, merge.tags.conflicts.isEmpty, !noteConflict, !annotationBlocked {
                retryObject = mergedWriteObject(local: payload?.object, remote: remote.body, merge: merge, version: retryVersion)
            }
        }
        if let retryObject {
            let retried = try await writeOne(
                row: row,
                object: retryObject,
                version: retryVersion,
                endpoint: endpoint(for: row.entityType),
                credentials: credentials,
                client: client,
                outbox: outbox
            )
            if !retried.sent.isEmpty || !retried.failures.isEmpty {
                return retried
            }
        }
        let data = try SyncJSON.encoder().encode(record)
        let detail = String(decoding: data, as: UTF8.self)
        try outbox.markConflict(id: row.id, detail: detail)
        return ZoteroPushReport(conflicts: [.init(outboxID: row.id, entityKey: row.entityKey, detail: "conflict:" + detail)])
    }

    private func overlay(local: ItemFieldSnapshot, json: Data) -> ItemFieldSnapshot {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            return local
        }
        let data = object["data"] as? [String: Any] ?? object
        var snapshot = local
        if let title = data["title"] as? String {
            snapshot.title = HTMLEntities.decode(title)
        }
        if let doi = data["DOI"] as? String {
            snapshot.doi = doi
        }
        if let venue = ZoteroVenue.extract(from: data) {
            snapshot.venue = venue
        }
        if let date = data["date"] as? String {
            snapshot.year = year(from: date)
        }
        if let tagValues = data["tags"] as? [Any] {
            snapshot.tags = tagValues.compactMap { element in
                (element as? [String: Any])?["tag"] as? String
            }
        }
        if let note = data["note"] as? String {
            snapshot.noteMarkdown = NoteMarkup.htmlToMarkdown(note)
        }
        if let comment = data["comment"] as? String {
            snapshot.annotationComment = comment
        }
        if let modified = data["dateModified"] as? String, let date = SyncTime.parseInternetDate(modified) {
            snapshot.modifiedAt = date
        }
        return snapshot
    }

    private func year(from date: String) -> String? {
        let prefix = date.prefix(4)
        guard prefix.count == 4, prefix.allSatisfy(\.isNumber) else { return nil }
        return String(prefix)
    }

    private func requireVersion(_ response: HTTPResponse, expected: Int) throws {
        guard let version = response.intHeader(ZoteroHTTP.lastModifiedVersion) else {
            throw ZoteroSyncError.missingLibraryVersion
        }
        if version != expected {
            throw PullRestart()
        }
    }

    private func parseObjects(_ data: Data) throws -> [ZoteroFetchedObject] {
        let json = try JSONSerialization.jsonObject(with: data)
        guard let array = json as? [Any] else {
            throw ZoteroSyncError.unexpectedStatus(200, "expected a JSON array")
        }
        return try array.map { element in
            guard let object = element as? [String: Any], let key = object["key"] as? String else {
                throw ZoteroSyncError.unexpectedStatus(200, "object is missing key")
            }
            let version = jsonInt(object["version"]) ?? 0
            let raw = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            return ZoteroFetchedObject(key: key, version: version, rawJSON: String(decoding: raw, as: UTF8.self))
        }
    }

    private func parseDeleted(_ data: Data) -> (collections: [String], items: [String], tags: [String]) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ([], [], [])
        }
        func strings(_ key: String) -> [String] {
            object[key] as? [String] ?? []
        }
        return (strings("collections"), strings("items"), strings("tags"))
    }

    private struct ParsedWrite {
        var successful: [Int: (key: String, version: Int)] = [:]
        var unchanged: Set<Int> = []
        var failed: [Int: (code: Int, message: String)] = [:]
    }

    private func parseWrite(_ data: Data) -> ParsedWrite? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        guard object["successful"] != nil || object["failed"] != nil || object["unchanged"] != nil else { return nil }
        var parsed = ParsedWrite()
        if let successful = object["successful"] as? [String: Any] {
            for (index, value) in successful {
                guard let offset = Int(index), let item = value as? [String: Any] else { continue }
                parsed.successful[offset] = (item["key"] as? String ?? "", jsonInt(item["version"]) ?? 0)
            }
        }
        if let unchanged = object["unchanged"] as? [String: Any] {
            for index in unchanged.keys {
                if let offset = Int(index) {
                    parsed.unchanged.insert(offset)
                }
            }
        }
        if let failed = object["failed"] as? [String: Any] {
            for (index, value) in failed {
                guard let offset = Int(index) else { continue }
                let item = value as? [String: Any] ?? [:]
                parsed.failed[offset] = (jsonInt(item["code"]) ?? 0, item["message"] as? String ?? "")
            }
        }
        return parsed
    }

    private struct Mutation {
        var version: Int
        var object: [String: Any]?
        var base: ItemFieldSnapshot?
        var local: ItemFieldSnapshot?
    }

    /// M1 stores a Zotero data object. Older tests store an `OutboxMutationPayload` wrapper.
    private func mutation(for row: OutboxEntry) -> Mutation? {
        guard let payloadJSON = row.payloadJSON, let data = payloadJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let wrapper = object["bodyJSON"] != nil || object["base"] != nil || object["local"] != nil
        if wrapper {
            guard let payload = try? SyncJSON.decoder().decode(OutboxMutationPayload.self, from: data) else { return nil }
            var body: [String: Any]?
            if let bodyJSON = payload.bodyJSON, let bodyData = bodyJSON.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                body = ZoteroItemSchema.sanitizeOutboxObject(parsed, entityType: row.entityType)
            }
            return Mutation(version: payload.version, object: body, base: payload.base, local: payload.local)
        }
        let sanitized = ZoteroItemSchema.sanitizeOutboxObject(object, entityType: row.entityType)
        return Mutation(version: jsonInt(sanitized["version"]) ?? 0, object: sanitized, base: nil, local: nil)
    }

    private func writeOne(
        row: OutboxEntry,
        object: [String: Any],
        version: Int,
        endpoint: String,
        credentials: ZoteroCredentials,
        client: ResilientHTTPClient,
        outbox: SyncOutbox
    ) async throws -> ZoteroPushReport {
        let body = try JSONSerialization.data(withJSONObject: [object])
        let retryToken = (try? outbox.rotateWriteToken(id: row.id)) ?? ZoteroWriteToken.generate()
        let headers = [
            ZoteroHTTP.writeTokenHeader: retryToken,
            "Content-Type": "application/json",
        ]
        let response = try await client.send(HTTPRequest(
            method: "POST",
            url: try makeURL(path: "/users/\(credentials.userID)/\(endpoint)", query: []),
            headers: authHeaders(credentials, extra: headers),
            body: body
        ))
        if response.statusCode == 200 || response.statusCode == 201 {
            let parsed = parseWrite(response.body)
            let key = parsed?.successful[0]?.key
            let returned = parsed?.successful[0]?.version
            let unchanged = parsed?.unchanged.contains(0) == true
            if parsed == nil && !response.body.isEmpty {
                let message = truncateDetail(response.body)
                try outbox.recordFailure(id: row.id, message: message)
                return ZoteroPushReport(failures: [.init(outboxID: row.id, entityKey: row.entityKey, statusCode: response.statusCode, message: message)])
            }
            if parsed?.failed[0]?.code == 412 {
                return ZoteroPushReport(conflicts: [.init(outboxID: row.id, entityKey: row.entityKey, detail: "conflict:retry")])
            }
            if key != nil || unchanged || response.body.isEmpty || parsed?.successful[0] != nil {
                try outbox.markSent(id: row.id)
                let written = (returned ?? 0) == 0 ? version : (returned ?? version)
                return ZoteroPushReport(
                    sent: [.init(outboxID: row.id, entityType: row.entityType, entityKey: (key?.isEmpty == false ? key! : row.entityKey), version: written)],
                    remoteLibraryVersion: response.intHeader(ZoteroHTTP.lastModifiedVersion)
                )
            }
        }
        if response.statusCode == 412 {
            return ZoteroPushReport(conflicts: [.init(outboxID: row.id, entityKey: row.entityKey, detail: "conflict:retry")])
        }
        let message = truncateDetail(response.body)
        try outbox.recordFailure(id: row.id, message: message)
        return ZoteroPushReport(failures: [.init(outboxID: row.id, entityKey: row.entityKey, statusCode: response.statusCode, message: message)])
    }

    private func mergedWriteObject(local: [String: Any]?, remote: Data, merge: FieldMerge, version: Int) -> [String: Any] {
        var object: [String: Any] = [:]
        if let parsed = try? JSONSerialization.jsonObject(with: remote) as? [String: Any] {
            object = parsed["data"] as? [String: Any] ?? parsed
        }
        if let local {
            for key in ["key", "itemType", "parentItem", "collections", "relations"] {
                if let value = local[key] { object[key] = value }
            }
        }
        if let title = merge.title { object["title"] = title }
        if let year = merge.year { object["date"] = year }
        if let doi = merge.doi { object["DOI"] = doi }
        if let venue = merge.venue {
            let itemType = (object["itemType"] as? String) ?? ""
            let venueKey = ZoteroItemSchema.venueFieldKey(for: itemType)
            object[venueKey] = venue
        }
        object["tags"] = merge.tags.retained.sorted().map { ["tag": $0, "type": 0] }
        if case .resolved(let markdown) = merge.note {
            let isNote = (object["itemType"] as? String) == "note" || (local?["itemType"] as? String) == "note"
            if isNote || object["note"] != nil {
                object["note"] = NoteMarkup.markdownToHTML(markdown)
            }
        }
        object["version"] = version
        return ZoteroItemSchema.sanitizeItemObject(object)
    }

    private func remoteVersion(_ data: Data) -> Int? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let version = jsonInt(object["version"]) { return version }
        if let inner = object["data"] as? [String: Any] { return jsonInt(inner["version"]) }
        return nil
    }

    private func absorb(_ part: ZoteroPushReport, into report: inout ZoteroPushReport) {
        report.sent.append(contentsOf: part.sent)
        report.conflicts.append(contentsOf: part.conflicts)
        report.failures.append(contentsOf: part.failures)
        if let version = part.remoteLibraryVersion {
            report.remoteLibraryVersion = max(report.remoteLibraryVersion ?? version, version)
        }
    }

    private static func nextStart(link: String?, current: Int, pageCount: Int) -> Int? {
        guard let link else { return nil }
        for raw in link.split(separator: ",") {
            let part = String(raw)
            let lower = part.lowercased()
            let isNext = lower.contains("rel=\"next\"") || lower.contains("rel='next'") || lower.contains("rel=next")
            guard isNext else { continue }
            if let range = part.range(of: "start=") {
                let digits = part[range.upperBound...].prefix { $0.isNumber }
                if let value = Int(digits), !digits.isEmpty {
                    return value
                }
            }
            return current + pageCount
        }
        return nil
    }

    /// Attachments are posted after items and notes, then annotations, so a new child can name its parent.
    /// Notes stay in the item batch; existing pushes already send those together.
    private func parentThenChildren(_ rows: [OutboxEntry]) -> [[OutboxEntry]] {
        var itemsAndNotes: [OutboxEntry] = []
        var attachments: [OutboxEntry] = []
        var annotations: [OutboxEntry] = []
        for row in rows {
            switch row.entityType {
            case OutboxEntityType.attachment.rawValue:
                attachments.append(row)
            case OutboxEntityType.annotation.rawValue:
                annotations.append(row)
            default:
                itemsAndNotes.append(row)
            }
        }
        return [itemsAndNotes, attachments, annotations].filter { !$0.isEmpty }
    }

    private func endpoint(for entityType: String) -> String {
        entityType == OutboxEntityType.collection.rawValue ? "collections" : "items"
    }

    private func authHeaders(_ credentials: ZoteroCredentials, extra: [String: String] = [:]) -> [String: String] {
        var headers = extra
        headers[ZoteroHTTP.apiVersionHeader] = ZoteroHTTP.apiVersion
        headers[ZoteroHTTP.apiKeyHeader] = credentials.apiKey
        return headers
    }

    private func makeURL(path: String, query: [URLQueryItem]) throws -> URL {
        let root = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard var components = URLComponents(string: root + path) else {
            throw ZoteroSyncError.unexpectedStatus(0, "invalid URL")
        }
        if !query.isEmpty {
            components.queryItems = query
        }
        guard let url = components.url else {
            throw ZoteroSyncError.unexpectedStatus(0, "invalid URL")
        }
        return url
    }

    private func makeClient() -> ResilientHTTPClient {
        ResilientHTTPClient(transport: transport, sleeper: sleeper, policy: .zotero)
    }

    private func chunks<T>(_ values: [T], size: Int) -> [[T]] {
        guard !values.isEmpty else { return [] }
        var result: [[T]] = []
        var index = 0
        while index < values.count {
            let end = min(index + size, values.count)
            result.append(Array(values[index..<end]))
            index = end
        }
        return result
    }

    private func withWriteToken(_ row: OutboxEntry, token: String) -> OutboxEntry {
        OutboxEntry(
            id: row.id,
            entityType: row.entityType,
            entityKey: row.entityKey,
            operation: row.operation,
            writeToken: token,
            payloadJSON: row.payloadJSON,
            attempts: row.attempts,
            lastError: row.lastError,
            createdAt: row.createdAt
        )
    }

    private func jsonInt(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber { return number.intValue }
        return nil
    }
}

private struct PullRestart: Error {}
