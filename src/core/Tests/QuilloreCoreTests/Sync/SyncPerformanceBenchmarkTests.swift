import CryptoKit
import Foundation
import GRDB
import XCTest
@testable import QuilloreCore

final class SyncPerformanceBenchmarkTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    func testBeforeAndAfterMultiItemSyncBenchmark() async throws {
        let itemCount = 12
        let unrelatedDriveFiles = 350
        let requestLatencyNs: UInt64 = 15_000_000 // 15ms per simulated Drive HTTP call

        let rootFolderID = "bench-root"
        let vaultID = GoogleDriveBlobStore.vaultID(for: rootFolderID)

        // Prepare two identical local vaults with `itemCount` items, where remote has notes for each item.
        let baselineVault = try makeVault(itemCount: itemCount)
        let optimizedVault = try makeVault(itemCount: itemCount)

        let baselineDrive = SimulatedDriveTransport(
            rootFolderID: rootFolderID,
            vaultID: vaultID,
            itemCount: itemCount,
            unrelatedFileCount: unrelatedDriveFiles,
            latencyNanoseconds: requestLatencyNs
        )
        let optimizedDrive = SimulatedDriveTransport(
            rootFolderID: rootFolderID,
            vaultID: vaultID,
            itemCount: itemCount,
            unrelatedFileCount: unrelatedDriveFiles,
            latencyNanoseconds: requestLatencyNs
        )

        // Pre-warm folder cache on optimized store so we measure steady-state sync behavior accurately
        // (and even without pre-warming, scoped queries are still vastly fewer than 3 * ceil(363/100) = 12 pages).
        let optimizedStore = try GoogleDriveBlobStore(
            configuration: GoogleDriveConfiguration(
                accessToken: "bench-token",
                rootFolderId: rootFolderID,
                apiBaseURL: URL(string: "https://drive.bench")!,
                uploadBaseURL: URL(string: "https://drive.bench/upload")!
            ),
            transport: optimizedDrive
        )

        // --- Baseline simulation (pre-optimization behavior) ---
        // 1) Unscoped account-wide files.list at pageSize=100 for pull (_sync/), notes (library/), and push (_sync/)
        // 2) Per-item SQLite storedNotes(itemKey:) read transactions
        // 3) Sequential note downloads
        let baselineStart = ContinuousClock.now
        let baselineSQLiteReads = try await runBaselineCycle(
            vaultRoot: baselineVault,
            transport: baselineDrive
        )
        let baselineElapsed = ContinuousClock.now - baselineStart
        let baselineHTTP = baselineDrive.requestCount

        // --- Optimized VaultSync.run ---
        let optCounter = BenchmarkReadCounter()
        let optDBPath = try LibraryStore(vaultRoot: optimizedVault).database.path.standardizedFileURL
        DatabaseStore.setReadObserver { url in
            if url.standardizedFileURL == optDBPath {
                optCounter.increment()
            }
        }
        defer { DatabaseStore.setReadObserver(nil) }

        let optConfig = VaultBlobConfig(activeBlobBackend: "gdrive", cachePolicy: "full")
        try optConfig.save(vaultRoot: optimizedVault)
        let remoteSearchConfig = RemoteSearchConfiguration(
            endpointURL: URL(string: "http://127.0.0.1:7420")!,
            token: "bench-token",
            policy: .remote
        )
        let deps = VaultSyncDependencies(
            transport: optimizedDrive,
            keychain: InMemoryKeychain(),
            blobStore: optimizedStore,
            embedderFactory: { UnitEmbedder() },
            remoteSearchConfigurationProvider: { remoteSearchConfig }
        )

        let optimizedStart = ContinuousClock.now
        let optimizedReport = try await VaultSync.run(
            vaultRoot: optimizedVault,
            options: VaultSyncOptions(),
            dependencies: deps,
            progress: nil
        )
        let optimizedElapsed = ContinuousClock.now - optimizedStart
        let optimizedHTTP = optimizedDrive.requestCount
        let optimizedSQLiteReads = optCounter.value

        // Verify identical sync outcomes: every item has its remote note applied identically.
        let baseLib = try LibraryStore(vaultRoot: baselineVault)
        let optLib = try LibraryStore(vaultRoot: optimizedVault)
        XCTAssertEqual(optimizedReport.notes?.downloaded, itemCount)
        XCTAssertTrue(optimizedReport.notes?.failed.isEmpty == true)
        for i in 1...itemCount {
            let key = String(format: "ITEM%04d", i)
            let baseNotes = try baseLib.storedNotes(itemKey: key)
            let optNotes = try optLib.storedNotes(itemKey: key)
            XCTAssertEqual(baseNotes.count, 1)
            XCTAssertEqual(optNotes.count, 1)
            XCTAssertEqual(optNotes[0].markdown, baseNotes[0].markdown)
        }

        let baseMs = durationMilliseconds(baselineElapsed)
        let optMs = durationMilliseconds(optimizedElapsed)
        print(
            String(
                format: "[SyncBenchmark] baseline: http=%d sqlite_reads=%d elapsed=%.1fms | optimized: http=%d sqlite_reads=%d elapsed=%.1fms",
                baselineHTTP, baselineSQLiteReads, baseMs,
                optimizedHTTP, optimizedSQLiteReads, optMs
            )
        )

        XCTAssertLessThan(optimizedHTTP, baselineHTTP)
        XCTAssertLessThan(optimizedSQLiteReads, baselineSQLiteReads)
        XCTAssertLessThan(optMs, baseMs)
    }

    func testBeforeAndAfter50MBS3UploadBenchmark() async throws {
        let fileSize = 50 * 1024 * 1024
        let dir = try SyncTestDirectory.make()
        tempDirs.append(dir)
        let fileURL = dir.appendingPathComponent("bench-50mb.pdf")
        let oneMB = Data(repeating: 0x42, count: 1024 * 1024)
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        let writeHandle = try FileHandle(forWritingTo: fileURL)
        for _ in 0..<50 {
            try writeHandle.write(contentsOf: oneMB)
        }
        try writeHandle.close()

        // BEFORE (legacy): caller hashes once, then S3BlobStore.put buffers full file with Data(contentsOf:)
        // and hashes a 2nd time, then signed() hashes a 3rd time for x-amz-content-sha256.
        let beforeStart = ContinuousClock.now
        let beforePeakBufferedBytes: Int = try {
            let callerSha = try ContentHash.sha256Hex(file: fileURL)
            let buffered = try Data(contentsOf: fileURL)
            let secondSha = ContentHash.sha256Hex(data: buffered)
            XCTAssertEqual(secondSha, callerSha)
            let thirdSha = ContentHash.sha256Hex(data: buffered)
            XCTAssertEqual(thirdSha, callerSha)
            return buffered.count
        }()
        let beforeElapsed = ContinuousClock.now - beforeStart

        // AFTER (streaming): caller hashes once, then S3BlobStore.put streams from localURL via upload(_:fromFile:)
        // and reuses the caller SHA-256 without loading the file into memory or rehashing.
        let streamingTransport = StreamingSinkTransport()
        let store = try S3BlobStore(
            configuration: S3Configuration(
                endpoint: URL(string: "https://s3.bench")!,
                region: "auto",
                bucket: "bench-bucket",
                accessKeyID: "bench-ak",
                secretAccessKey: "bench-sk",
                multipartThreshold: 64 * 1024 * 1024
            ),
            transport: streamingTransport,
            clock: FixedSyncClock(instant: syncFixedDate())
        )

        let recorder = FileHashRecorder()
        ContentHash.setFileHashObserver { url, bytes in
            recorder.record(url: url, bytes: bytes)
        }
        defer { ContentHash.setFileHashObserver(nil) }

        let afterStart = ContinuousClock.now
        let callerSha = try ContentHash.sha256Hex(file: fileURL)
        let uploaded = try await store.put(
            localURL: fileURL,
            objectKey: "library/ITEM1/bench-50mb.pdf",
            contentType: "application/pdf",
            sha256: callerSha,
            expectedSizeBytes: Int64(fileSize),
            onProgress: nil
        )
        let afterElapsed = ContinuousClock.now - afterStart

        XCTAssertEqual(uploaded.sizeBytes, Int64(fileSize))
        XCTAssertEqual(uploaded.sha256, callerSha)
        XCTAssertEqual(recorder.calls, 1)
        XCTAssertEqual(streamingTransport.maxBufferedBodyBytes, 0)
        XCTAssertEqual(streamingTransport.streamedFileUploads, 1)

        let beforeMs = durationMilliseconds(beforeElapsed)
        let afterMs = durationMilliseconds(afterElapsed)
        print(
            String(
                format: "[S3UploadBenchmark 50MB] before: buffered=%dB hashes=3 elapsed=%.1fms | after: buffered=%dB hashes=%d elapsed=%.1fms",
                beforePeakBufferedBytes, beforeMs,
                streamingTransport.maxBufferedBodyBytes, recorder.calls, afterMs
            )
        )
        XCTAssertEqual(beforePeakBufferedBytes, fileSize)
        XCTAssertLessThan(afterMs, beforeMs)
    }

    private func runBaselineCycle(vaultRoot: URL, transport: SimulatedDriveTransport) async throws -> Int {
        let library = try LibraryStore(vaultRoot: vaultRoot)
        let counter = BenchmarkReadCounter()
        let targetPath = library.database.path.standardizedFileURL
        DatabaseStore.setReadObserver { url in
            if url.standardizedFileURL == targetPath {
                counter.increment()
            }
        }
        defer { DatabaseStore.setReadObserver(nil) }

        // 1. Unscoped pull _sync/ listing at pageSize=100
        _ = try await unscopedList100(transport: transport)

        // 2. Unscoped notes library/ listing at pageSize=100
        let allFiles = try await unscopedList100(transport: transport)
        let items = try library.database.read { db in
            try Row.fetchAll(db, sql: "SELECT zotero_key, folder_rel_path FROM items ORDER BY zotero_key").map {
                (key: $0["zotero_key"] as String, folder: $0["folder_rel_path"] as String)
            }
        }

        // Per-item SQLite read + sequential note download
        for item in items {
            _ = try library.storedNotes(itemKey: item.key)
            let desiredKey = "\(item.folder)/notes.md"
            if let file = allFiles.first(where: { $0.objectKey == desiredKey }) {
                let url = URL(string: "https://drive.bench/drive/v3/files/\(file.id)?alt=media")!
                let resp = try await transport.send(HTTPRequest(method: "GET", url: url, headers: [:], body: nil))
                let text = String(decoding: resp.body, as: UTF8.self)
                let parsed = NoteText.parseNotesFile(text)
                try library.database.write { db in
                    try db.execute(sql: "DELETE FROM notes WHERE parent_item_key = ?", arguments: [item.key])
                    for (idx, block) in parsed.enumerated() {
                        try db.execute(
                            sql: """
                            INSERT INTO notes (
                                zotero_key, parent_item_key, title, markdown, html_raw, version, sync_state, last_synced_json, updated_at
                            ) VALUES (?, ?, ?, ?, ?, 0, 'synced', NULL, ?)
                            """,
                            arguments: [block.key, item.key, NoteText.title(from: block.markdown), block.markdown, NoteText.html(from: block.markdown), Int64(idx + 1)]
                        )
                    }
                }
            }
        }

        // 3. Duplicate unscoped push _sync/ listing at pageSize=100
        _ = try await unscopedList100(transport: transport)

        return counter.value
    }

    private func unscopedList100(transport: SimulatedDriveTransport) async throws -> [(id: String, objectKey: String)] {
        var token: String?
        var results: [(id: String, objectKey: String)] = []
        repeat {
            var comps = URLComponents(string: "https://drive.bench/drive/v3/files")!
            var items = [
                URLQueryItem(name: "q", value: "trashed = false and mimeType != 'application/vnd.google-apps.folder'"),
                URLQueryItem(name: "pageSize", value: "100"),
                URLQueryItem(name: "spaces", value: "drive"),
            ]
            if let token {
                items.append(URLQueryItem(name: "pageToken", value: token))
            }
            comps.queryItems = items
            let resp = try await transport.send(HTTPRequest(method: "GET", url: comps.url!, headers: [:], body: nil))
            let obj = try JSONSerialization.jsonObject(with: resp.body) as? [String: Any] ?? [:]
            let files = obj["files"] as? [[String: Any]] ?? []
            for file in files {
                if let id = file["id"] as? String,
                   let props = file["appProperties"] as? [String: String],
                   let key = props["quillore_object_key"] {
                    results.append((id: id, objectKey: key))
                }
            }
            token = obj["nextPageToken"] as? String
        } while token != nil
        return results
    }

    private func makeVault(itemCount: Int) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-bench-\(UUID().uuidString)", isDirectory: true)
        tempDirs.append(root)
        try VaultLayout(root: root).prepare()
        let store = try LibraryStore(vaultRoot: root)
        try store.database.write { db in
            // Mark metadata sync as already initialized so benchmark focuses on steady-state pull + notes + push.
            try db.execute(
                sql: "INSERT INTO sync_state (key, value, updated_at) VALUES ('blob_sync_initialized', '1', 1)"
            )
            try db.execute(
                sql: "INSERT INTO sync_state (key, value, updated_at) VALUES ('blob_sync_device_id', 'benchdev', 1)"
            )
            for i in 1...itemCount {
                let key = String(format: "ITEM%04d", i)
                let title = "Paper \(i)"
                let folder = VaultPath.libraryFolderRelativePath(year: 2024, firstAuthorLastName: nil, title: title, zoteroKey: key)
                let dir = try VaultLayout(root: root).url(relativePath: folder)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try db.execute(
                    sql: """
                    INSERT INTO items (
                        zotero_key, item_type, title, creators_json, year, folder_rel_path, raw_zotero_json, created_at, updated_at
                    ) VALUES (?, 'conferencePaper', ?, '[]', 2024, ?, '{}', 1, 1)
                    """,
                    arguments: [key, title, folder]
                )
            }
        }
        return root
    }

    private func durationMilliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1000.0 + Double(components.attoseconds) / 1e15
    }
}

private final class BenchmarkReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class SimulatedDriveTransport: HTTPTransport, @unchecked Sendable {
    private struct FileEntry: Sendable {
        var id: String
        var name: String
        var parentID: String
        var isFolder: Bool
        var objectKey: String?
        var content: Data
        var sha256: String
        var md5: String
        var vaultID: String?
    }

    private let entries: [FileEntry]
    private let latencyNanoseconds: UInt64
    private let lock = NSLock()
    private var requests = 0

    init(rootFolderID: String, vaultID: String, itemCount: Int, unrelatedFileCount: Int, latencyNanoseconds: UInt64) {
        self.latencyNanoseconds = latencyNanoseconds
        var list: [FileEntry] = [
            FileEntry(id: "fld-sync", name: "_sync", parentID: rootFolderID, isFolder: true, objectKey: nil, content: Data(), sha256: "", md5: "", vaultID: nil),
            FileEntry(id: "fld-ops", name: "ops", parentID: "fld-sync", isFolder: true, objectKey: nil, content: Data(), sha256: "", md5: "", vaultID: nil),
        ]

        for i in 1...itemCount {
            let key = String(format: "ITEM%04d", i)
            let noteKey = String(format: "NOTE%04d", i)
            let folder = VaultPath.libraryFolderRelativePath(year: 2024, firstAuthorLastName: nil, title: "Paper \(i)", zoteroKey: key)
            let objectKey = "\(folder)/notes.md"
            let bodyText = NoteText.notesFile(notes: [(key: noteKey, markdown: "# Benchmark Note \(i)\n\nContent for \(key)")])
            let data = Data(bodyText.utf8)
            let sha = ContentHash.sha256Hex(data: data)
            let md5 = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
            list.append(FileEntry(
                id: "note-\(i)",
                name: "notes.md",
                parentID: "fld-item-\(i)",
                isFolder: false,
                objectKey: objectKey,
                content: data,
                sha256: sha,
                md5: md5,
                vaultID: vaultID
            ))
        }

        for i in 1...unrelatedFileCount {
            list.append(FileEntry(
                id: "other-\(i)",
                name: "photo-\(i).jpg",
                parentID: "unrelated-folder",
                isFolder: false,
                objectKey: nil,
                content: Data(),
                sha256: "",
                md5: "",
                vaultID: nil
            ))
        }
        self.entries = list
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        recordRequest()
        if latencyNanoseconds > 0 {
            try await Task.sleep(nanoseconds: latencyNanoseconds)
        }
        let comps = URLComponents(url: request.url, resolvingAgainstBaseURL: false)
        let queryItems = comps?.queryItems ?? []

        if queryItems.first(where: { $0.name == "alt" })?.value == "media" {
            let fileID = request.url.lastPathComponent
            guard let entry = entries.first(where: { $0.id == fileID }) else {
                return HTTPResponse(statusCode: 404, body: Data())
            }
            return HTTPResponse(statusCode: 200, headers: ["Content-Length": String(entry.content.count)], body: entry.content)
        }

        let q = queryItems.first(where: { $0.name == "q" })?.value ?? ""
        let pageSize = Int(queryItems.first(where: { $0.name == "pageSize" })?.value ?? "100") ?? 100
        let offset = Int(queryItems.first(where: { $0.name == "pageToken" })?.value ?? "0") ?? 0

        let matched = entries.filter { entry in
            if q.contains("mimeType = 'application/vnd.google-apps.folder'") {
                guard entry.isFolder else { return false }
            } else if q.contains("mimeType != 'application/vnd.google-apps.folder'") {
                guard !entry.isFolder else { return false }
            }
            if q.contains("name = 'notes.md'") && entry.name != "notes.md" {
                return false
            }
            if q.contains("name = '_sync'") && entry.name != "_sync" {
                return false
            }
            if q.contains("name = 'ops'") && entry.name != "ops" {
                return false
            }
            if q.contains("in parents") {
                if !q.contains("'\(entry.parentID)' in parents") {
                    return false
                }
            }
            return true
        }

        let sliceEnd = min(offset + pageSize, matched.count)
        let page = offset < matched.count ? Array(matched[offset..<sliceEnd]) : []
        let nextToken = sliceEnd < matched.count ? String(sliceEnd) : nil

        let filesJSON: [[String: Any]] = page.map { entry in
            var dict: [String: Any] = [
                "id": entry.id,
                "name": entry.name,
                "size": String(entry.content.count),
                "md5Checksum": entry.md5,
            ]
            if let key = entry.objectKey {
                var props: [String: String] = [
                    "quillore_object_key": key,
                    "quillore_key_sha256": ContentHash.sha256Hex(data: Data(key.utf8)),
                    "quillore_sha256": entry.sha256,
                ]
                if let vid = entry.vaultID {
                    props["quillore_vault_id"] = vid
                }
                dict["appProperties"] = props
            }
            return dict
        }

        var responseObj: [String: Any] = ["files": filesJSON]
        if let nextToken {
            responseObj["nextPageToken"] = nextToken
        }
        let body = try JSONSerialization.data(withJSONObject: responseObj)
        return HTTPResponse(statusCode: 200, body: body)
    }

    private func recordRequest() {
        lock.lock()
        requests += 1
        lock.unlock()
    }
}

private final class StreamingSinkTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var maxBuffered = 0
    private var fileUploads = 0

    var maxBufferedBodyBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return maxBuffered
    }

    var streamedFileUploads: Int {
        lock.lock()
        defer { lock.unlock() }
        return fileUploads
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        recordSend(bodySize: request.body?.count ?? 0)
        return HTTPResponse(statusCode: 200, headers: ["ETag": "\"bench-etag\""], body: Data())
    }

    func upload(_ request: HTTPRequest, fromFile fileURL: URL) async throws -> HTTPResponse {
        recordUpload(bodySize: request.body?.count ?? 0)

        // Drain the file in bounded 256 KiB chunks to simulate streaming upload I/O without full-file buffering.
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
            _ = chunk.count
        }
        return HTTPResponse(statusCode: 200, headers: ["ETag": "\"bench-etag\""], body: Data())
    }

    private func recordSend(bodySize: Int) {
        lock.lock()
        maxBuffered = max(maxBuffered, bodySize)
        lock.unlock()
    }

    private func recordUpload(bodySize: Int) {
        lock.lock()
        maxBuffered = max(maxBuffered, bodySize)
        fileUploads += 1
        lock.unlock()
    }
}

