import Foundation
import XCTest
@testable import QuilloreCore

final class SyncGoogleDriveResumableTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    func testChunkSizeMustBeAligned() {
        XCTAssertThrowsError(try GoogleDriveTransferOptions(chunkSize: 1000))
        XCTAssertNoThrow(try GoogleDriveTransferOptions(chunkSize: 256 * 1024))
    }

    func testRangeHeaderParsing() {
        XCTAssertEqual(GoogleDriveByteRange.nextOffset(fromRangeHeader: "bytes=0-42"), 43)
        XCTAssertEqual(GoogleDriveByteRange.nextOffset(fromRangeHeader: "bytes=0-524287"), 524288)
        XCTAssertEqual(GoogleDriveByteRange.nextOffset(fromRangeHeader: "bytes=100-199"), 200)
        XCTAssertEqual(GoogleDriveByteRange.contentRange(start: 0, endInclusive: 255, total: 1024), "bytes 0-255/1024")
        XCTAssertEqual(GoogleDriveByteRange.statusQuery(total: 1024), "bytes */1024")
    }

    func testChunkedContentRangeSequence() async throws {
        let chunk = 256 * 1024
        let total = chunk * 2
        let file = try makeFile(bytes: total)
        let digest = try GoogleDriveFileDigest.compute(file: file)
        let transport = DriveScript()
        transport.handler = { request in
            if request.method == "GET" {
                return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
            }
            if request.url.absoluteString.contains("uploadType=resumable") {
                return HTTPResponse(statusCode: 200, headers: ["Location": "https://drive.test/upload-session"])
            }
            let range = request.header("Content-Range") ?? ""
            guard let parsed = contentRange(range) else {
                return HTTPResponse(statusCode: 400)
            }
            if parsed.end < parsed.total - 1 {
                return HTTPResponse(statusCode: 308, headers: ["Range": "bytes=0-\(parsed.end)"])
            }
            return HTTPResponse(statusCode: 200, body: fileResource(digest: digest))
        }
        let progress = ProgressBox()
        let store = try makeStore(transport: transport, chunkSize: chunk)
        let uploaded = try await store.put(
            localURL: file,
            objectKey: "paper.pdf",
            contentType: "application/pdf",
            sha256: digest.sha256,
            onProgress: { progress.add($0) }
        )
        XCTAssertEqual(uploaded.providerId, "file-1")
        XCTAssertEqual(uploaded.sizeBytes, Int64(total))
        let puts = transport.recorded().filter { $0.url.contains("upload-session") && $0.contentRange?.contains("*") != true }
        XCTAssertEqual(puts.map(\.contentRange), [
            "bytes 0-262143/524288",
            "bytes 262144-524287/524288",
        ])
        XCTAssertEqual(puts.map(\.bodyCount), [chunk, chunk])
        XCTAssertEqual(progress.values.last?.bytesCompleted, Int64(total))
        XCTAssertTrue(progress.values.allSatisfy { $0.bytesCompleted <= $0.totalBytes })
    }

    func testNetworkErrorQueriesProgressAndResumesPartialChunk() async throws {
        let chunk = 256 * 1024
        let file = try makeFile(bytes: chunk)
        let digest = try GoogleDriveFileDigest.compute(file: file)
        let transport = DriveScript()
        let sleeper = RecordingSleeper()
        transport.handler = { request in
            if request.method == "GET" {
                return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
            }
            if request.url.absoluteString.contains("uploadType=resumable") {
                return HTTPResponse(statusCode: 200, headers: ["Location": "https://drive.test/upload-session"])
            }
            let range = request.header("Content-Range") ?? ""
            if range.contains("*") {
                return HTTPResponse(statusCode: 308, headers: ["Range": "bytes=0-131071"])
            }
            if (request.body?.count ?? 0) == chunk {
                throw URLError(.networkConnectionLost)
            }
            return HTTPResponse(statusCode: 200, body: fileResource(digest: digest))
        }
        let store = try makeStore(transport: transport, chunkSize: chunk, sleeper: sleeper)
        let uploaded = try await store.put(
            localURL: file,
            objectKey: "paper.pdf",
            contentType: "application/octet-stream",
            sha256: digest.sha256,
            onProgress: nil
        )
        XCTAssertEqual(uploaded.sha256, digest.sha256)
        let session = transport.recorded().filter { $0.url.contains("upload-session") }
        XCTAssertEqual(session.map(\.contentRange), [
            "bytes 0-262143/\(chunk)",
            "bytes */\(chunk)",
            "bytes 131072-262143/\(chunk)",
        ])
        XCTAssertEqual(session.map(\.bodyCount), [chunk, 0, chunk / 2])
        XCTAssertFalse(sleeper.recorded().isEmpty)
    }

    func testServerErrorQueriesStatusBeforeContinuing() async throws {
        let file = try writeText("pdf!")
        let digest = try GoogleDriveFileDigest.compute(file: file)
        let transport = DriveScript()
        transport.handler = { request in
            if request.method == "GET" {
                return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
            }
            if request.url.absoluteString.contains("uploadType=resumable") {
                return HTTPResponse(statusCode: 200, headers: ["Location": "https://drive.test/upload-session"])
            }
            let range = request.header("Content-Range") ?? ""
            if range.contains("*") {
                return HTTPResponse(statusCode: 308, headers: ["Range": "bytes=0-1"])
            }
            if (request.body?.count ?? 0) == 4 {
                return HTTPResponse(statusCode: 503)
            }
            return HTTPResponse(statusCode: 200, body: fileResource(digest: digest))
        }
        let store = try makeStore(transport: transport)
        _ = try await store.put(localURL: file, objectKey: "paper.pdf", contentType: "application/pdf", sha256: digest.sha256, onProgress: nil)
        let ranges = transport.recorded().filter { $0.url.contains("upload-session") }.map(\.contentRange)
        XCTAssertEqual(ranges, ["bytes 0-3/4", "bytes */4", "bytes 2-3/4"])
    }

    func testExpiredSessionStartsOver() async throws {
        let file = try writeText("pdf!")
        let digest = try GoogleDriveFileDigest.compute(file: file)
        let directory = try tempRoot()
        let clock = FixedSyncClock(instant: Date(timeIntervalSince1970: 1_700_000_000))
        try GoogleDriveUploadCheckpointStore.save(
            GoogleDriveUploadCheckpoint(
                objectKey: "paper.pdf",
                sha256: digest.sha256,
                sessionURI: "https://drive.test/expired-session",
                totalBytes: digest.byteCount,
                createdAt: clock.instant
            ),
            directory: directory
        )
        let transport = DriveScript()
        transport.handler = { request in
            if request.url.absoluteString.contains("expired-session") {
                return HTTPResponse(statusCode: 404)
            }
            if request.method == "GET" {
                return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
            }
            if request.url.absoluteString.contains("uploadType=resumable") {
                return HTTPResponse(statusCode: 200, headers: ["Location": "https://drive.test/new-session"])
            }
            return HTTPResponse(statusCode: 200, body: fileResource(digest: digest))
        }
        let options = try GoogleDriveTransferOptions(resumeDirectory: directory)
        let store = try makeStore(transport: transport, transfer: options, clock: clock)
        _ = try await store.put(localURL: file, objectKey: "paper.pdf", contentType: "application/pdf", sha256: digest.sha256, onProgress: nil)
        XCTAssertTrue(transport.recorded().contains { $0.url.contains("expired-session") && ($0.contentRange?.contains("*") == true) })
        XCTAssertTrue(transport.recorded().contains { $0.url.contains("uploadType=resumable") && $0.method == "POST" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: GoogleDriveUploadCheckpointStore.fileURL(directory: directory, objectKey: "paper.pdf").path))
    }

    func testCheckpointResumesAcrossInstances() async throws {
        let file = try writeText("pdf!")
        let digest = try GoogleDriveFileDigest.compute(file: file)
        let directory = try tempRoot()
        let options = try GoogleDriveTransferOptions(maxResumeAttempts: 1, resumeDirectory: directory)
        let failing = DriveScript()
        failing.handler = { request in
            if request.method == "GET" {
                return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
            }
            if request.url.absoluteString.contains("uploadType=resumable") {
                return HTTPResponse(statusCode: 200, headers: ["Location": "https://drive.test/session-a"])
            }
            throw URLError(.networkConnectionLost)
        }
        let first = try makeStore(transport: failing, transfer: options)
        do {
            _ = try await first.put(localURL: file, objectKey: "paper.pdf", contentType: "application/pdf", sha256: digest.sha256, onProgress: nil)
            XCTFail("expected the first attempt to stop")
        } catch {
            XCTAssertTrue(FileManager.default.fileExists(atPath: GoogleDriveUploadCheckpointStore.fileURL(directory: directory, objectKey: "paper.pdf").path))
        }

        let resuming = DriveScript()
        resuming.handler = { request in
            let range = request.header("Content-Range") ?? ""
            if range.contains("*") {
                return HTTPResponse(statusCode: 308, headers: ["Range": "bytes=0-1"])
            }
            if request.url.absoluteString.contains("uploadType=resumable") {
                return HTTPResponse(statusCode: 500)
            }
            return HTTPResponse(statusCode: 200, body: fileResource(digest: digest))
        }
        let second = try makeStore(transport: resuming, transfer: options)
        let uploaded = try await second.put(localURL: file, objectKey: "paper.pdf", contentType: "application/pdf", sha256: digest.sha256, onProgress: nil)
        XCTAssertEqual(uploaded.providerId, "file-1")
        XCTAssertEqual(resuming.recorded().first?.contentRange, "bytes */4")
        XCTAssertEqual(resuming.recorded().last?.contentRange, "bytes 2-3/4")
        XCTAssertEqual(resuming.recorded().last?.bodyCount, 2)
        XCTAssertFalse(resuming.recorded().contains { $0.url.contains("uploadType=resumable") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: GoogleDriveUploadCheckpointStore.fileURL(directory: directory, objectKey: "paper.pdf").path))
    }

    func testStaleOrDifferentCheckpointIsDiscarded() async throws {
        let file = try writeText("pdf!")
        let digest = try GoogleDriveFileDigest.compute(file: file)
        let directory = try tempRoot()
        let clock = FixedSyncClock(instant: Date(timeIntervalSince1970: 1_700_000_000))
        try GoogleDriveUploadCheckpointStore.save(
            GoogleDriveUploadCheckpoint(
                objectKey: "paper.pdf",
                sha256: digest.sha256,
                sessionURI: "https://drive.test/old-session",
                totalBytes: digest.byteCount,
                createdAt: clock.instant.addingTimeInterval(-(6 * 24 * 60 * 60 + 5))
            ),
            directory: directory
        )
        let transport = DriveScript()
        transport.handler = { request in
            if request.url.absoluteString.contains("old-session") {
                return HTTPResponse(statusCode: 500)
            }
            if request.method == "GET" {
                return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
            }
            if request.url.absoluteString.contains("uploadType=resumable") {
                return HTTPResponse(statusCode: 200, headers: ["Location": "https://drive.test/fresh-session"])
            }
            return HTTPResponse(statusCode: 200, body: fileResource(digest: digest))
        }
        let store = try makeStore(
            transport: transport,
            transfer: try GoogleDriveTransferOptions(resumeDirectory: directory),
            clock: clock
        )
        _ = try await store.put(localURL: file, objectKey: "paper.pdf", contentType: "application/pdf", sha256: digest.sha256, onProgress: nil)
        XCTAssertTrue(transport.recorded().contains { $0.url.contains("fresh-session") })

        try GoogleDriveUploadCheckpointStore.save(
            GoogleDriveUploadCheckpoint(
                objectKey: "paper.pdf",
                sha256: String(repeating: "ab", count: 32),
                sessionURI: "https://drive.test/other-sha",
                totalBytes: digest.byteCount,
                createdAt: clock.instant
            ),
            directory: directory
        )
        let replaced = DriveScript()
        replaced.handler = transport.handler
        let again = try makeStore(
            transport: replaced,
            transfer: try GoogleDriveTransferOptions(resumeDirectory: directory),
            clock: clock
        )
        _ = try await again.put(localURL: file, objectKey: "paper.pdf", contentType: "application/pdf", sha256: digest.sha256, onProgress: nil)
        XCTAssertFalse(replaced.recorded().contains { $0.url.contains("other-sha") })
    }

    func testLargeSparseUploadSendsOnlyChunks() async throws {
        let chunk = GoogleDriveTransferOptions.defaultChunkSize
        let total = Int64(chunk * 8 + 1024)
        let file = try sparseFile(bytes: total)
        let digest = try GoogleDriveFileDigest.compute(file: file)
        let transport = DriveScript(keepBodies: false)
        transport.handler = { request in
            if request.method == "GET" {
                return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
            }
            if request.url.absoluteString.contains("uploadType=resumable") {
                return HTTPResponse(statusCode: 200, headers: ["Location": "https://drive.test/upload-session"])
            }
            guard let parsed = contentRange(request.header("Content-Range") ?? "") else {
                return HTTPResponse(statusCode: 400)
            }
            if parsed.end == parsed.total - 1 {
                return HTTPResponse(statusCode: 200, body: fileResource(digest: digest))
            }
            return HTTPResponse(statusCode: 308, headers: ["Range": "bytes=0-\(parsed.end)"])
        }
        let store = try makeStore(transport: transport)
        let uploaded = try await store.put(
            localURL: file,
            objectKey: "paper.pdf",
            contentType: "application/octet-stream",
            sha256: digest.sha256,
            onProgress: nil
        )
        XCTAssertEqual(uploaded.sizeBytes, total)
        let counts = transport.recorded().filter { $0.url.contains("upload-session") }.map(\.bodyCount)
        XCTAssertEqual(counts.count, 9)
        XCTAssertEqual(Array(counts.dropLast()), Array(repeating: chunk, count: 8))
        XCTAssertEqual(counts.last, 1024)
        XCTAssertTrue(counts.allSatisfy { $0 <= chunk && $0 < Int(total) })
    }

    func testUploadVerificationFailures() async throws {
        let file = try writeText("pdf!")
        let digest = try GoogleDriveFileDigest.compute(file: file)
        try await expectUploadFailure(file: file, digest: digest, resource: #"{"id":"file-1","name":"paper.pdf","size":"99","md5Checksum":"\#(digest.md5)","appProperties":{"quillore_sha256":"\#(digest.sha256)"}}"#) { error in
            guard case BlobStoreError.io = error else { return XCTFail("\(error)") }
        }
        try await expectUploadFailure(file: file, digest: digest, resource: #"{"id":"file-1","name":"paper.pdf","size":"4","appProperties":{"quillore_sha256":"ffff"}}"#) { error in
            guard case BlobStoreError.checksumMismatch = error else { return XCTFail("\(error)") }
        }
        try await expectUploadFailure(file: file, digest: digest, resource: #"{"id":"file-1","name":"paper.pdf","size":"4","md5Checksum":"00000000000000000000000000000000","appProperties":{"quillore_sha256":"\#(digest.sha256)"}}"#) { error in
            guard case BlobStoreError.checksumMismatch = error else { return XCTFail("\(error)") }
        }
    }

    func testPatchUpdatesExistingFile() async throws {
        let file = try writeText("pdf!")
        let digest = try GoogleDriveFileDigest.compute(file: file)
        let transport = DriveScript()
        transport.handler = { request in
            if request.method == "GET" {
                let json = #"{"files":[{"id":"file-9","name":"paper.pdf","size":"4","appProperties":{"quillore_object_key":"paper.pdf","quillore_sha256":"\#(digest.sha256)"}}]}"#
                return HTTPResponse(statusCode: 200, body: Data(json.utf8))
            }
            if request.url.absoluteString.contains("uploadType=resumable") {
                return HTTPResponse(statusCode: 200, headers: ["Location": "https://drive.test/upload-session"])
            }
            return HTTPResponse(statusCode: 200, body: fileResource(digest: digest, id: "file-9"))
        }
        let store = try makeStore(transport: transport)
        let uploaded = try await store.put(localURL: file, objectKey: "paper.pdf", contentType: "application/pdf", sha256: digest.sha256, onProgress: nil)
        XCTAssertEqual(uploaded.providerId, "file-9")
        let start = try XCTUnwrap(transport.recorded().first { $0.url.contains("uploadType=resumable") })
        XCTAssertEqual(start.method, "PATCH")
        XCTAssertTrue(start.url.contains("file-9"))
    }

    func testUnauthorizedRefreshRetriesOnce() async throws {
        let tokens = FlipToken()
        let transport = ScriptedHTTPTransport([
            .init(status: 401),
            .init(status: 200, text: #"{"id":"root-folder","name":"root"}"#),
        ])
        let store = try GoogleDriveBlobStore(
            configuration: GoogleDriveConfiguration(
                accessToken: "",
                rootFolderId: "root-folder",
                apiBaseURL: URL(string: "https://drive.test")!,
                uploadBaseURL: URL(string: "https://drive.test/upload")!
            ),
            transport: transport,
            tokenProvider: tokens
        )
        try await store.healthCheck()
        XCTAssertEqual(tokens.refreshes, 1)
        XCTAssertEqual(transport.recorded().map { $0.header("Authorization") }, ["Bearer stale", "Bearer fresh"])

        let again = ScriptedHTTPTransport([.init(status: 401), .init(status: 401)])
        let retry = try GoogleDriveBlobStore(
            configuration: GoogleDriveConfiguration(accessToken: "static", rootFolderId: "root-folder", apiBaseURL: URL(string: "https://drive.test")!, uploadBaseURL: URL(string: "https://drive.test/upload")!),
            transport: again
        )
        do {
            try await retry.healthCheck()
            XCTFail("expected unauthorized")
        } catch let error as BlobStoreError {
            XCTAssertEqual(error, .unauthorized("gdrive"))
        }
        XCTAssertEqual(again.recorded().count, 2)

        let exploding = ScriptedHTTPTransport([.init(status: 401)])
        let reauth = try GoogleDriveBlobStore(
            configuration: GoogleDriveConfiguration(accessToken: "", rootFolderId: "root-folder", apiBaseURL: URL(string: "https://drive.test")!, uploadBaseURL: URL(string: "https://drive.test/upload")!),
            transport: exploding,
            tokenProvider: ExplodingToken()
        )
        do {
            try await reauth.healthCheck()
            XCTFail("expected reauthentication")
        } catch let error as GoogleDriveAuthError {
            XCTAssertEqual(error.exitCode, 3)
        }
    }

    func testDownloadChecksumFailureDoesNotReplaceFile() async throws {
        let destination = try tempRoot().appendingPathComponent("paper.pdf")
        try Data("SAFE".utf8).write(to: destination)
        let transport = ScriptedHTTPTransport([
            .init(status: 200, headers: ["X-Goog-Hash": "md5=00000000000000000000000000000000"], text: "hello"),
        ])
        let store = try makeStore(transport: transport)
        do {
            _ = try await store.get(objectKey: "paper.pdf", providerId: "file-9", to: destination, onProgress: nil)
            XCTFail("expected checksum failure")
        } catch let error as BlobStoreError {
            guard case .checksumMismatch = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "SAFE")
        let leftovers = try FileManager.default.contentsOfDirectory(at: destination.deletingLastPathComponent(), includingPropertiesForKeys: nil)
        XCTAssertFalse(leftovers.contains { $0.lastPathComponent.contains(".partial") })

        let listed = ScriptedHTTPTransport([
            .init(status: 200, text: #"{"files":[{"id":"file-1","name":"paper.pdf","size":"5","appProperties":{"quillore_sha256":"deadbeef","quillore_object_key":"paper.pdf"}}]}"#),
            .init(status: 200, text: "hello"),
        ])
        let listedStore = try makeStore(transport: listed)
        do {
            _ = try await listedStore.get(objectKey: "paper.pdf", providerId: nil, to: destination, onProgress: nil)
            XCTFail("expected metadata checksum failure")
        } catch let error as BlobStoreError {
            guard case .checksumMismatch = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "SAFE")
    }

    func testStreamingDownloadAndRangeDownload() async throws {
        let payload = Data("hello-stream".utf8)
        let digest = streamingDigest(payload)
        let streaming = StreamingDrive(payload: payload, md5: digest.md5)
        let store = try makeStore(transport: streaming)
        let destination = try tempRoot().appendingPathComponent("out.bin")
        let fetched = try await store.get(objectKey: "paper.pdf", providerId: "file-9", to: destination, onProgress: nil)
        XCTAssertEqual(try Data(contentsOf: destination), payload)
        XCTAssertEqual(fetched.sha256, digest.sha256)
        XCTAssertGreaterThan(streaming.slices, 1)

        let bad = StreamingDrive(payload: payload, md5: String(repeating: "0", count: 32))
        let badStore = try makeStore(transport: bad)
        try Data("SAFE".utf8).write(to: destination)
        do {
            _ = try await badStore.get(objectKey: "paper.pdf", providerId: "file-9", to: destination, onProgress: nil)
            XCTFail("expected streaming checksum failure")
        } catch let error as BlobStoreError {
            guard case .checksumMismatch = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "SAFE")

        let rangedPayload = Data(repeating: 7, count: 256 * 1024 + 10)
        let rangedDigest = streamingDigest(rangedPayload)
        let ranged = DriveScript()
        ranged.handler = { request in
            if request.method == "GET", request.header("Range") == nil {
                let json = #"{"files":[{"id":"file-2","name":"blob.bin","size":"\#(rangedPayload.count)","appProperties":{"quillore_sha256":"\#(rangedDigest.sha256)","quillore_object_key":"blob.bin"}}]}"#
                return HTTPResponse(statusCode: 200, body: Data(json.utf8))
            }
            guard let header = request.header("Range") else {
                return HTTPResponse(statusCode: 400)
            }
            let bounds = header.replacingOccurrences(of: "bytes=", with: "").split(separator: "-")
            guard bounds.count == 2, let start = Int(bounds[0]), let end = Int(bounds[1]) else {
                return HTTPResponse(statusCode: 400)
            }
            return HTTPResponse(
                statusCode: 206,
                headers: ["Content-Range": "bytes \(start)-\(end)/\(rangedPayload.count)"],
                body: rangedPayload.subdata(in: start..<(end + 1))
            )
        }
        let rangedStore = try makeStore(transport: ranged, downloadChunkSize: 256 * 1024)
        let rangedDestination = try tempRoot().appendingPathComponent("ranged.bin")
        let rangedResult = try await rangedStore.get(objectKey: "blob.bin", providerId: nil, to: rangedDestination, onProgress: nil)
        XCTAssertEqual(try Data(contentsOf: rangedDestination), rangedPayload)
        XCTAssertEqual(rangedResult.sha256, rangedDigest.sha256)
        let ranges = ranged.recorded().compactMap { $0.headers["Range"] }
        XCTAssertEqual(ranges, ["bytes=0-262143", "bytes=262144-262153"])
    }

    func testStreamingUploadUsesFileOffset() async throws {
        let file = try writeText("pdf!")
        let digest = try GoogleDriveFileDigest.compute(file: file)
        let streaming = StreamingDrive(payload: Data("pdf!".utf8), md5: digest.md5)
        streaming.sha = digest.sha256
        streaming.size = digest.byteCount
        let store = try makeStore(transport: streaming)
        let uploaded = try await store.put(localURL: file, objectKey: "paper.pdf", contentType: "application/pdf", sha256: digest.sha256, onProgress: nil)
        XCTAssertEqual(uploaded.providerId, "file-1")
        XCTAssertEqual(streaming.uploadedLengths, [4])
        XCTAssertTrue(streaming.uploadedOffsets == [0])
        XCTAssertFalse(streaming.sentBodies.contains { $0.count == 4 && $0 == Data("pdf!".utf8) })
    }

    func testPutReusesCallerSha256WithoutUpfrontRehashAndPreservesMD5Check() async throws {
        let file = try writeText("drive-reuse-payload")
        let digest = try GoogleDriveFileDigest.compute(file: file)
        let transport = DriveScript()
        transport.handler = { request in
            if request.method == "GET" {
                return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
            }
            if request.url.absoluteString.contains("uploadType=resumable") {
                return HTTPResponse(statusCode: 200, headers: ["Location": "https://drive.test/upload-session"])
            }
            return HTTPResponse(statusCode: 200, body: fileResource(digest: digest))
        }
        let store = try makeStore(transport: transport)

        let recorder = FileHashRecorder()
        ContentHash.setFileHashObserver { url, bytes in
            recorder.record(url: url, bytes: bytes)
        }
        defer { ContentHash.setFileHashObserver(nil) }

        let uploaded = try await store.put(
            localURL: file,
            objectKey: "paper.pdf",
            contentType: "application/pdf",
            sha256: digest.sha256,
            expectedSizeBytes: digest.byteCount,
            onProgress: nil
        )
        XCTAssertEqual(uploaded.sha256, digest.sha256)
        XCTAssertEqual(recorder.calls, 0)

        // Direct caller without precomputed sha256 falls back to a single streaming hash pass.
        _ = try await store.put(
            localURL: file,
            objectKey: "paper.pdf",
            contentType: "application/pdf",
            sha256: "",
            onProgress: nil
        )
        XCTAssertEqual(recorder.calls, 1)

        // Mismatched expectedSizeBytes fails before any network call.
        let beforeCount = transport.recorded().count
        do {
            _ = try await store.put(
                localURL: file,
                objectKey: "paper.pdf",
                contentType: "application/pdf",
                sha256: digest.sha256,
                expectedSizeBytes: digest.byteCount + 1,
                onProgress: nil
            )
            XCTFail("expected size mismatch")
        } catch let error as BlobStoreError {
            guard case .io = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(transport.recorded().count, beforeCount)
    }

    private func expectUploadFailure(
        file: URL,
        digest: GoogleDriveFileDigest,
        resource: String,
        check: (Error) -> Void
    ) async throws {
        let transport = DriveScript()
        transport.handler = { request in
            if request.method == "GET" {
                return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
            }
            if request.url.absoluteString.contains("uploadType=resumable") {
                return HTTPResponse(statusCode: 200, headers: ["Location": "https://drive.test/upload-session"])
            }
            return HTTPResponse(statusCode: 200, body: Data(resource.utf8))
        }
        let store = try makeStore(transport: transport)
        do {
            _ = try await store.put(localURL: file, objectKey: "paper.pdf", contentType: "application/pdf", sha256: digest.sha256, onProgress: nil)
            XCTFail("expected upload verification to fail")
        } catch {
            check(error)
        }
    }

    private func makeStore(
        transport: any HTTPTransport,
        chunkSize: Int? = nil,
        downloadChunkSize: Int? = nil,
        transfer: GoogleDriveTransferOptions? = nil,
        clock: any SyncClock = SystemSyncClock(),
        sleeper: any RetrySleeper = ImmediateRetrySleeper()
    ) throws -> GoogleDriveBlobStore {
        let options: GoogleDriveTransferOptions
        if let transfer {
            options = transfer
        } else if chunkSize != nil || downloadChunkSize != nil {
            options = try GoogleDriveTransferOptions(
                chunkSize: chunkSize ?? GoogleDriveTransferOptions.defaultChunkSize,
                downloadChunkSize: downloadChunkSize ?? GoogleDriveTransferOptions.defaultChunkSize
            )
        } else {
            options = .standard
        }
        return try GoogleDriveBlobStore(
            configuration: GoogleDriveConfiguration(
                accessToken: "test-token",
                rootFolderId: "root-folder",
                apiBaseURL: URL(string: "https://drive.test")!,
                uploadBaseURL: URL(string: "https://drive.test/upload")!
            ),
            transport: transport,
            sleeper: sleeper,
            transfer: options,
            clock: clock
        )
    }

    private func tempRoot() throws -> URL {
        let root = try SyncTestDirectory.make()
        roots.append(root)
        return root
    }

    private func writeText(_ text: String) throws -> URL {
        let url = try tempRoot().appendingPathComponent("paper.pdf")
        try Data(text.utf8).write(to: url)
        return url
    }

    private func makeFile(bytes: Int) throws -> URL {
        let url = try tempRoot().appendingPathComponent("blob.bin")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()
        return url
    }

    private func sparseFile(bytes: Int64) throws -> URL {
        try makeFile(bytes: Int(bytes))
    }
}

private func fileResource(digest: GoogleDriveFileDigest, id: String = "file-1") -> Data {
    let json = #"{"id":"\#(id)","name":"paper.pdf","size":"\#(digest.byteCount)","md5Checksum":"\#(digest.md5)","appProperties":{"quillore_sha256":"\#(digest.sha256)"}}"#
    return Data(json.utf8)
}

private func contentRange(_ header: String) -> (start: Int64, end: Int64, total: Int64)? {
    let value = header.replacingOccurrences(of: "bytes ", with: "")
    let pieces = value.split(separator: "/")
    guard pieces.count == 2, let total = Int64(pieces[1]), !pieces[0].contains("*") else { return nil }
    let bounds = pieces[0].split(separator: "-")
    guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]) else { return nil }
    return (start, end, total)
}

private func streamingDigest(_ data: Data) -> (sha256: String, md5: String) {
    (
        ContentHash.sha256Hex(data: data),
        InsecureMD5.hex(data)
    )
}

private enum InsecureMD5 {
    static func hex(_ data: Data) -> String {
        // Tests compare against CryptoKit through the production digest when the file is on disk.
        // Small in-memory payloads use the same algorithm via a temporary file only when needed.
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("quillore-md5-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try? data.write(to: url)
        return (try? GoogleDriveFileDigest.compute(file: url).md5) ?? ""
    }
}

private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [BlobTransferProgress] = []

    func add(_ value: BlobTransferProgress) {
        lock.lock()
        stored.append(value)
        lock.unlock()
    }

    var values: [BlobTransferProgress] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private struct DriveCall: Sendable {
    var method: String
    var url: String
    var headers: [String: String]
    var bodyCount: Int
    var contentRange: String?
    var body: Data?
}

private final class DriveScript: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [DriveCall] = []
    private let keepBodies: Bool
    var handler: (@Sendable (HTTPRequest) async throws -> HTTPResponse)?

    init(keepBodies: Bool = true) {
        self.keepBodies = keepBodies
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let call = DriveCall(
            method: request.method,
            url: request.url.absoluteString,
            headers: request.headers,
            bodyCount: request.body?.count ?? 0,
            contentRange: request.header("Content-Range"),
            body: keepBodies ? request.body : nil
        )
        record(call)
        guard let handler else {
            throw URLError(.badServerResponse)
        }
        return try await handler(request)
    }

    func recorded() -> [DriveCall] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    private func record(_ call: DriveCall) {
        lock.lock()
        calls.append(call)
        lock.unlock()
    }
}

private final class FlipToken: GoogleDriveAccessTokenProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var current = "stale"
    private(set) var refreshes = 0

    func accessToken() async throws -> String {
        lockedCurrent()
    }

    func forceRefresh() async throws -> String {
        lockedRefresh()
    }

    private func lockedCurrent() -> String {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    private func lockedRefresh() -> String {
        lock.lock()
        refreshes += 1
        current = "fresh"
        lock.unlock()
        return "fresh"
    }
}

private struct ExplodingToken: GoogleDriveAccessTokenProviding {
    func accessToken() async throws -> String { "stale" }
    func forceRefresh() async throws -> String {
        throw GoogleDriveAuthError.reauthenticationRequired("invalid_grant")
    }
}

private final class StreamingDrive: GoogleDriveStreamingTransport, @unchecked Sendable {
    let payload: Data
    let md5: String
    var sha = ""
    var size: Int64 = 0
    private let lock = NSLock()
    private(set) var slices = 0
    private(set) var uploadedLengths: [Int] = []
    private(set) var uploadedOffsets: [UInt64] = []
    private(set) var sentBodies: [Data] = []

    init(payload: Data, md5: String) {
        self.payload = payload
        self.md5 = md5
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        noteBody(request.body ?? Data())
        if request.method == "GET" {
            return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
        }
        if request.url.absoluteString.contains("uploadType=resumable") {
            return HTTPResponse(statusCode: 200, headers: ["Location": "https://drive.test/upload-session"])
        }
        return HTTPResponse(statusCode: 404)
    }

    func uploadFileChunk(_ request: HTTPRequest, fileURL: URL, offset: UInt64, length: Int) async throws -> HTTPResponse {
        noteChunk(offset: offset, length: length)
        let json = #"{"id":"file-1","name":"paper.pdf","size":"\#(size)","md5Checksum":"\#(md5)","appProperties":{"quillore_sha256":"\#(sha)"}}"#
        return HTTPResponse(statusCode: 200, body: Data(json.utf8))
    }

    func downloadToFile(
        _ request: HTTPRequest,
        fileURL: URL,
        onBytes: @escaping @Sendable (Data) -> Void
    ) async throws -> HTTPResponse {
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: fileURL)
        for byte in payload {
            let piece = Data([byte])
            try handle.write(contentsOf: piece)
            onBytes(piece)
            noteSlice()
        }
        try handle.close()
        return HTTPResponse(statusCode: 200, headers: ["X-Goog-Hash": "md5=\(md5)"], body: Data())
    }

    private func noteBody(_ body: Data) {
        lock.lock()
        sentBodies.append(body)
        lock.unlock()
    }

    private func noteChunk(offset: UInt64, length: Int) {
        lock.lock()
        uploadedOffsets.append(offset)
        uploadedLengths.append(length)
        lock.unlock()
    }

    private func noteSlice() {
        lock.lock()
        slices += 1
        lock.unlock()
    }
}
