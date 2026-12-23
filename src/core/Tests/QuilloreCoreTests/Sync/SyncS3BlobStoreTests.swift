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

    func testEndpointValidationRejectsInsecureOrUserinfoURLs() {
        let transport = ScriptedHTTPTransport([])
        let invalidEndpoints = [
            URL(string: "http://s3.example.invalid")!,
            URL(string: "http://127.0.0.1.evil.invalid")!,
            URL(string: "http://localhost.evil.invalid")!,
            URL(string: "ftp://s3.example.invalid")!,
            URL(string: "file:///tmp/blobs")!,
            URL(string: "https://user:pass@s3.example.invalid")!,
            URL(string: "https://user@s3.example.invalid")!,
            URL(string: "http://user:pass@localhost:9000")!,
        ]

        for endpoint in invalidEndpoints {
            XCTAssertThrowsError(try S3BlobStore(
                configuration: S3Configuration(
                    endpoint: endpoint,
                    region: "auto",
                    bucket: "unit-bucket",
                    accessKeyID: "unit-test-access",
                    secretAccessKey: "unit-test-secret"
                ),
                transport: transport
            )) { error in
                guard case BlobBackendConfigurationError.invalidEndpoint(let backend, let reason) = error else {
                    return XCTFail("Expected invalidEndpoint for \(endpoint), got \(error)")
                }
                XCTAssertEqual(backend, "s3")
                XCTAssertFalse(reason.contains("user:pass"))
            }
        }
        XCTAssertTrue(transport.recorded().isEmpty)
    }

    func testEndpointValidationAllowsHttpsAndLoopbackHttp() throws {
        let transport = ScriptedHTTPTransport([])
        let validEndpoints = [
            URL(string: "https://s3.example.invalid")!,
            URL(string: "http://localhost:9000")!,
            URL(string: "http://127.0.0.1:9000")!,
            URL(string: "http://[::1]:9000")!,
        ]

        for endpoint in validEndpoints {
            _ = try S3BlobStore(
                configuration: S3Configuration(
                    endpoint: endpoint,
                    region: "auto",
                    bucket: "unit-bucket",
                    accessKeyID: "unit-test-access",
                    secretAccessKey: "unit-test-secret"
                ),
                transport: transport
            )
        }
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
