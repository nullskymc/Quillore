import XCTest
@testable import QuilloreCore

final class SyncS3BlobStoreTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    func testMissingCredentialsFailBeforeAnyRequest() throws {
        let transport = ScriptedHTTPTransport([])
        XCTAssertThrowsError(try S3BlobStore.production(keychain: InMemoryKeychain(), transport: transport)) { error in
            guard case BlobBackendConfigurationError.missingCredentials(let backend, let field) = error else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(backend, "s3")
            XCTAssertEqual(field, "endpoint")
        }
        XCTAssertTrue(transport.recorded().isEmpty)
        XCTAssertThrowsError(try S3BlobStore(configuration: S3Configuration(
            endpoint: URL(string: "https://s3.test")!,
            region: "auto",
            bucket: "",
            accessKeyID: "unit-test-access",
            secretAccessKey: "unit-test-secret"
        ), transport: transport)) { error in
            guard case BlobBackendConfigurationError.missingCredentials(_, let field) = error else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(field, "bucket")
        }
    }

    func testHeadGetPutAndDeleteUseSignedRequests() async throws {
        let sha = ContentHash.sha256Hex(data: Data("pdf-bytes".utf8))
        let transport = ScriptedHTTPTransport([
            .init(status: 200, headers: [
                "Content-Length": "9",
                "ETag": "\"abc\"",
                "x-amz-meta-sha256": sha,
                "Last-Modified": "Sun, 30 Aug 2015 12:36:00 GMT",
            ]),
            .init(status: 404),
            .init(status: 200, headers: ["ETag": "\"put-etag\""]),
            .init(status: 200, headers: [
                "ETag": "\"abc\"",
                "x-amz-meta-sha256": sha,
                "Content-Length": "9",
            ], text: "pdf-bytes"),
            .init(status: 404),
            .init(status: 204),
        ])
        let store = try makeStore(transport: transport)
        let stat = try await store.stat(objectKey: "library/paper.pdf", providerId: nil)
        XCTAssertEqual(stat?.sizeBytes, 9)
        XCTAssertEqual(stat?.etag, "abc")
        XCTAssertEqual(stat?.sha256, sha)
        XCTAssertNil(stat?.providerId)
        let missing = try await store.head(objectKey: "library/missing.pdf", providerId: nil)
        XCTAssertNil(missing)

        let file = try write("pdf-bytes")
        let put = try await store.put(localURL: file, objectKey: "library/paper.pdf", contentType: "application/pdf", sha256: sha, onProgress: nil)
        XCTAssertEqual(put.sha256, sha)
        XCTAssertEqual(put.etag, "put-etag")

        let destination = roots[0].appendingPathComponent("downloaded.pdf")
        let got = try await store.get(objectKey: "library/paper.pdf", providerId: nil, to: destination, onProgress: nil)
        XCTAssertEqual(got.sha256, sha)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "pdf-bytes")
        do {
            _ = try await store.get(objectKey: "library/missing.pdf", providerId: nil, to: destination, onProgress: nil)
            XCTFail("expected missing object")
        } catch let error as BlobStoreError {
            XCTAssertEqual(error, .objectNotFound(objectKey: "library/missing.pdf"))
        }
        try await store.delete(objectKey: "library/paper.pdf", providerId: nil)

        let requests = transport.recorded()
        XCTAssertEqual(requests.map(\.method), ["HEAD", "HEAD", "PUT", "GET", "GET", "DELETE"])
        XCTAssertTrue(requests.allSatisfy { $0.url.absoluteString.contains("/unit-bucket/library/") })
        XCTAssertTrue(requests.allSatisfy { $0.header("Authorization")?.hasPrefix("AWS4-HMAC-SHA256") == true })
        XCTAssertTrue(requests.allSatisfy { $0.header("Authorization")?.contains("/auto/s3/aws4_request") == true })
        XCTAssertEqual(requests[0].header("x-amz-content-sha256"), AWSSigV4.emptyPayloadHash)
        XCTAssertEqual(requests[2].header("x-amz-meta-sha256"), sha)
        XCTAssertEqual(requests[2].body, Data("pdf-bytes".utf8))
        XCTAssertFalse(requests.contains { $0.url.host?.contains("amazonaws.com") == true })
    }

    func testMultipartUploadAndListAndMove() async throws {
        let bytes = Data("0123456789".utf8)
        let sha = ContentHash.sha256Hex(data: bytes)
        let transport = ScriptedHTTPTransport([
            .init(status: 200, text: "<InitiateMultipartUploadResult><UploadId>upload123</UploadId></InitiateMultipartUploadResult>"),
            .init(status: 200, headers: ["ETag": "\"p1\""]),
            .init(status: 200, headers: ["ETag": "\"p2\""]),
            .init(status: 200, headers: ["ETag": "\"p3\""]),
            .init(status: 200, headers: ["ETag": "\"final\""], text: "<CompleteMultipartUploadResult><ETag>\"final\"</ETag></CompleteMultipartUploadResult>"),
            .init(status: 200, text: "<ListBucketResult><Contents><Key>library/paper.pdf</Key><Size>9</Size><ETag>&quot;abc&quot;</ETag></Contents></ListBucketResult>"),
            .init(status: 200, headers: ["Content-Length": "4", "ETag": "\"src\"", "x-amz-meta-sha256": "hash"]),
            .init(status: 200),
            .init(status: 204),
        ])
        let store = try makeStore(transport: transport, threshold: 4)
        let file = try write(String(decoding: bytes, as: UTF8.self))
        let uploaded = try await store.put(localURL: file, objectKey: "library/big.bin", contentType: "application/octet-stream", sha256: sha, onProgress: nil)
        XCTAssertEqual(uploaded.etag, "final")
        XCTAssertEqual(uploaded.sizeBytes, 10)
        let listed = try await store.list(prefix: "library/")
        XCTAssertEqual(listed.map(\.objectKey), ["library/paper.pdf"])
        XCTAssertEqual(listed.first?.etag, "abc")
        let moved = try await store.move(from: "library/a.pdf", providerId: nil, to: "library/b.pdf")
        XCTAssertEqual(moved.objectKey, "library/b.pdf")
        XCTAssertEqual(moved.sha256, "hash")

        let requests = transport.recorded()
        XCTAssertEqual(requests[0].method, "POST")
        XCTAssertTrue(requests[0].url.absoluteString.contains("uploads="))
        XCTAssertEqual(requests[0].header("x-amz-meta-sha256"), sha)
        XCTAssertTrue(requests[1].url.absoluteString.contains("partNumber=1"))
        XCTAssertTrue(requests[2].url.absoluteString.contains("partNumber=2"))
        XCTAssertTrue(requests[3].url.absoluteString.contains("partNumber=3"))
        let complete = String(decoding: requests[4].body ?? Data(), as: UTF8.self)
        XCTAssertTrue(complete.contains("<PartNumber>1</PartNumber>"))
        XCTAssertTrue(complete.contains("<PartNumber>3</PartNumber>"))
        XCTAssertTrue(complete.contains("\"p1\""))
        XCTAssertEqual(requests[5].method, "GET")
        XCTAssertTrue(requests[5].url.absoluteString.contains("list-type=2"))
        XCTAssertTrue(requests[5].url.absoluteString.contains("prefix=library"))
        XCTAssertEqual(requests[7].header("x-amz-copy-source")?.contains("library/a.pdf"), true)
        XCTAssertEqual(requests[8].method, "DELETE")
    }

    func testSinglePartStreamsFromFileReusesDigestAndRetriesCleanly() async throws {
        let payload = Data(repeating: 0x5A, count: 64 * 1024 + 19)
        let root = try SyncTestDirectory.make()
        roots.append(root)
        let file = root.appendingPathComponent("streamed.pdf")
        try payload.write(to: file)
        let sha = ContentHash.sha256Hex(data: payload)

        let transport = StreamingS3SpyTransport([
            .init(status: 503, headers: ["Retry-After": "2"]),
            .init(status: 200, headers: ["ETag": "\"stream-etag\""]),
        ])
        let sleeper = RecordingSleeper()
        let store = try S3BlobStore(
            configuration: S3Configuration(
                endpoint: URL(string: "https://s3.test")!,
                region: "auto",
                bucket: "unit-bucket",
                accessKeyID: "unit-test-access",
                secretAccessKey: "unit-test-secret"
            ),
            transport: transport,
            sleeper: sleeper,
            clock: FixedSyncClock(instant: syncFixedDate())
        )

        let recorder = FileHashRecorder()
        ContentHash.setFileHashObserver { url, bytes in
            recorder.record(url: url, bytes: bytes)
        }
        defer { ContentHash.setFileHashObserver(nil) }

        let uploaded = try await store.put(
            localURL: file,
            objectKey: "library/streamed.pdf",
            contentType: "application/pdf",
            sha256: sha,
            expectedSizeBytes: Int64(payload.count),
            onProgress: nil
        )

        XCTAssertEqual(uploaded.etag, "stream-etag")
        XCTAssertEqual(uploaded.sha256, sha)
        XCTAssertEqual(uploaded.sizeBytes, Int64(payload.count))
        XCTAssertEqual(recorder.calls, 0)
        XCTAssertEqual(sleeper.recorded(), [2])
        XCTAssertTrue(transport.bufferedRequests().isEmpty)
        let uploads = transport.fileUploads()
        XCTAssertEqual(uploads.count, 2)
        for attempt in uploads {
            XCTAssertNil(attempt.request.body)
            XCTAssertEqual(attempt.fileURL.standardizedFileURL, file.standardizedFileURL)
            XCTAssertEqual(attempt.request.header("Content-Length"), String(payload.count))
            XCTAssertEqual(attempt.request.header("x-amz-content-sha256"), sha)
            XCTAssertEqual(attempt.request.header("x-amz-meta-sha256"), sha)
        }
    }

    func testPutWithoutShaFallsBackToSingleHashAndRejectsSizeMismatch() async throws {
        let file = try write("fallback-payload")
        let expectedSha = ContentHash.sha256Hex(data: Data("fallback-payload".utf8))
        let transport = StreamingS3SpyTransport([
            .init(status: 200, headers: ["ETag": "\"fallback-etag\""]),
        ])
        let store = try S3BlobStore(
            configuration: S3Configuration(
                endpoint: URL(string: "https://s3.test")!,
                region: "auto",
                bucket: "unit-bucket",
                accessKeyID: "unit-test-access",
                secretAccessKey: "unit-test-secret"
            ),
            transport: transport,
            clock: FixedSyncClock(instant: syncFixedDate())
        )

        do {
            _ = try await store.put(
                localURL: file,
                objectKey: "library/mismatch.pdf",
                contentType: "application/pdf",
                sha256: expectedSha,
                expectedSizeBytes: 999,
                onProgress: nil
            )
            XCTFail("expected size mismatch error")
        } catch let error as BlobStoreError {
            guard case .io = error else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(transport.fileUploads().isEmpty)

        let recorder = FileHashRecorder()
        ContentHash.setFileHashObserver { url, bytes in
            recorder.record(url: url, bytes: bytes)
        }
        defer { ContentHash.setFileHashObserver(nil) }

        let uploaded = try await store.put(
            localURL: file,
            objectKey: "library/fallback.pdf",
            contentType: "application/pdf",
            sha256: "",
            onProgress: nil
        )
        XCTAssertEqual(recorder.calls, 1)
        XCTAssertEqual(uploaded.sha256, expectedSha)
        XCTAssertEqual(transport.fileUploads().first?.request.header("x-amz-content-sha256"), expectedSha)
    }

    private func makeStore(transport: ScriptedHTTPTransport, threshold: Int = 16 * 1024 * 1024) throws -> S3BlobStore {
        try S3BlobStore(
            configuration: S3Configuration(
                endpoint: URL(string: "https://s3.test")!,
                region: "auto",
                bucket: "unit-bucket",
                accessKeyID: "unit-test-access",
                secretAccessKey: "unit-test-secret",
                multipartThreshold: threshold
            ),
            transport: transport,
            clock: FixedSyncClock(instant: syncFixedDate())
        )
    }

    private func write(_ text: String) throws -> URL {
        let root = try SyncTestDirectory.make()
        roots.append(root)
        let url = root.appendingPathComponent("blob.bin")
        try Data(text.utf8).write(to: url)
        return url
    }
}

private final class StreamingS3SpyTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [ScriptedHTTPTransport.Step]
    private var sends: [HTTPRequest] = []
    private var uploads: [(request: HTTPRequest, fileURL: URL)] = []

    init(_ steps: [ScriptedHTTPTransport.Step]) {
        self.steps = steps
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try recordSend(request)
    }

    func upload(_ request: HTTPRequest, fromFile fileURL: URL) async throws -> HTTPResponse {
        try recordUpload(request, fromFile: fileURL)
    }

    func bufferedRequests() -> [HTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return sends
    }

    func fileUploads() -> [(request: HTTPRequest, fileURL: URL)] {
        lock.lock()
        defer { lock.unlock() }
        return uploads
    }

    private func recordSend(_ request: HTTPRequest) throws -> HTTPResponse {
        lock.lock()
        defer { lock.unlock() }
        sends.append(request)
        return try popStep(for: request)
    }

    private func recordUpload(_ request: HTTPRequest, fromFile fileURL: URL) throws -> HTTPResponse {
        lock.lock()
        defer { lock.unlock() }
        uploads.append((request, fileURL))
        return try popStep(for: request)
    }

    private func popStep(for request: HTTPRequest) throws -> HTTPResponse {
        guard !steps.isEmpty else {
            throw ScriptedTransportError(message: "unexpected \(request.method) \(request.url.absoluteString)")
        }
        let step = steps.removeFirst()
        return HTTPResponse(statusCode: step.status, headers: step.headers, body: step.body)
    }
}
