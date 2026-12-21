import CryptoKit
import XCTest
@testable import QuilloreCore

final class SyncGoogleDriveBlobStoreTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    func testMissingCredentialsFailBeforeAnyRequest() throws {
        let transport = DriveUploadFixture()
        XCTAssertThrowsError(try GoogleDriveBlobStore.production(keychain: InMemoryKeychain(), transport: transport)) { error in
            guard case BlobBackendConfigurationError.missingCredentials(let backend, let field) = error else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(backend, "gdrive")
            XCTAssertEqual(field, "accessToken")
        }
        XCTAssertTrue(transport.recorded().isEmpty)
        XCTAssertThrowsError(try GoogleDriveBlobStore(configuration: GoogleDriveConfiguration(accessToken: "", rootFolderId: "root"), transport: transport))
        XCTAssertFalse(transport.recorded().contains { $0.url.host == "www.googleapis.com" })
    }

    func testResumableUploadCachesFoldersAndRetries429() async throws {
        let transport = DriveUploadFixture()
        let sleeper = RecordingSleeper()
        let store = try GoogleDriveBlobStore(
            configuration: GoogleDriveConfiguration(
                accessToken: "test-token",
                rootFolderId: "root-folder",
                apiBaseURL: URL(string: "https://drive.test")!,
                uploadBaseURL: URL(string: "https://drive.test/upload")!
            ),
            transport: transport,
            sleeper: sleeper
        )
        let file = try write("pdf!")
        let sha = try ContentHash.sha256Hex(file: file)
        let key = "library/2021_Wang_Tent [8WZPBSM7]/paper.pdf"
        let first = try await store.put(localURL: file, objectKey: key, contentType: "application/pdf", sha256: sha, onProgress: nil)
        let second = try await store.put(localURL: file, objectKey: key, contentType: "application/pdf", sha256: sha, onProgress: nil)
        XCTAssertEqual(first.providerId, "file-1")
        XCTAssertEqual(second.sha256, sha)
        XCTAssertEqual(transport.folderCreates, 2)
        let requests = transport.recorded()
        XCTAssertEqual(requests.filter { $0.url.absoluteString.contains("uploadType=resumable") }.count, 2)
        XCTAssertTrue(requests.allSatisfy { $0.url.host == "drive.test" })
        XCTAssertTrue(requests.allSatisfy { $0.header("Authorization") == "Bearer test-token" })
        let metadata = try XCTUnwrap(requests.first { $0.url.absoluteString.contains("uploadType=resumable") })
        let metadataText = String(decoding: metadata.body ?? Data(), as: UTF8.self)
        XCTAssertTrue(metadataText.contains(sha))
        XCTAssertTrue(metadataText.contains("quillore_object_key"))
        XCTAssertTrue(metadataText.contains("8WZPBSM7"))
        XCTAssertTrue(metadataText.contains("root-folder") == false)
        let creates = requests.filter { $0.method == "POST" && !$0.url.absoluteString.contains("uploadType") }
        XCTAssertEqual(creates.count, 2)
        XCTAssertTrue(String(decoding: creates[0].body ?? Data(), as: UTF8.self).contains("root-folder"))
        XCTAssertTrue(String(decoding: creates[1].body ?? Data(), as: UTF8.self).contains("fld-library"))
        let session = requests.first { $0.url.absoluteString.contains("upload-session") }
        XCTAssertEqual(session?.body, Data("pdf!".utf8))

        try await store.healthCheck()
        XCTAssertEqual(sleeper.recorded(), [4])
    }

    func testHeadGetDeleteAndMissingObject() async throws {
        let transport = ScriptedHTTPTransport([
            .init(status: 200, text: #"{"id":"file-9","name":"paper.pdf","size":"5","md5Checksum":"abc","appProperties":{"quillore_sha256":"deadbeef"}}"#),
            .init(status: 200, text: "hello"),
            .init(status: 404),
            .init(status: 404),
            .init(status: 204),
        ])
        let store = try GoogleDriveBlobStore(
            configuration: GoogleDriveConfiguration(
                accessToken: "test-token",
                rootFolderId: "root-folder",
                apiBaseURL: URL(string: "https://drive.test")!,
                uploadBaseURL: URL(string: "https://drive.test/upload")!
            ),
            transport: transport
        )
        let head = try await store.head(objectKey: "library/paper.pdf", providerId: "file-9")
        XCTAssertEqual(head?.providerId, "file-9")
        XCTAssertEqual(head?.etag, "abc")
        XCTAssertEqual(head?.sha256, "deadbeef")
        XCTAssertEqual(head?.sizeBytes, 5)
        let destination = try tempFile("out.txt")
        let fetched = try await store.get(objectKey: "library/paper.pdf", providerId: "file-9", to: destination, onProgress: nil)
        XCTAssertEqual(fetched.providerId, "file-9")
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "hello")
        let missing = try await store.stat(objectKey: "library/missing.pdf", providerId: "gone")
        XCTAssertNil(missing)
        do {
            _ = try await store.get(objectKey: "library/missing.pdf", providerId: "gone", to: destination, onProgress: nil)
            XCTFail("expected missing object")
        } catch let error as BlobStoreError {
            XCTAssertEqual(error, .objectNotFound(objectKey: "library/missing.pdf"))
        }
        try await store.delete(objectKey: "library/paper.pdf", providerId: "file-9")
        let requests = transport.recorded()
        XCTAssertTrue(requests[0].url.absoluteString.contains("file-9"))
        XCTAssertTrue(requests[1].url.absoluteString.contains("alt=media"))
        XCTAssertEqual(requests[4].method, "DELETE")
        XCTAssertTrue(requests[4].url.absoluteString.contains("file-9"))
    }

    func testLongObjectKeyAvoidsAppPropertyByteLimit() async throws {
        let longKey = "library/2025_Lee_DUET Dual-Perspective Pseudo Labeling and Uncert [HTCSGNID]/Lee et al. - 2025 - DUET - Dual-Perspective Pseudo Labeling and Uncertainty-aware Exploration & Exploitation Training for Source-Free Domain Adaptation [NeurIPS 2025].pdf"
        let expectedKeyHash = ContentHash.sha256Hex(data: Data(longKey.utf8))
        let file = try write("pdf!")
        let sha = try ContentHash.sha256Hex(file: file)
        let md5 = Insecure.MD5.hash(data: Data("pdf!".utf8)).map { String(format: "%02x", $0) }.joined()
        let uploadedFileJSON = #"{"id":"file-long","name":"duet.pdf","size":"4","md5Checksum":"\#(md5)","appProperties":{"quillore_sha256":"\#(sha)","quillore_key_sha256":"\#(expectedKeyHash)"},"description":"\#(longKey)"}"#

        let transport = ScriptedHTTPTransport([
            .init(status: 200, text: #"{"files":[]}"#),
            .init(status: 200, text: #"{"files":[]}"#),
            .init(status: 200, text: #"{"id":"fld-library","name":"library"}"#),
            .init(status: 200, text: #"{"files":[]}"#),
            .init(status: 200, text: #"{"id":"fld-item","name":"item"}"#),
            .init(status: 200, headers: ["Location": "https://drive.test/upload-session"], text: ""),
            .init(status: 200, text: uploadedFileJSON),
            .init(status: 200, text: #"{"files":[\#(uploadedFileJSON)]}"#),
            .init(status: 200, text: #"{"files":[\#(uploadedFileJSON)]}"#),
        ])
        let store = try GoogleDriveBlobStore(
            configuration: GoogleDriveConfiguration(
                accessToken: "test-token",
                rootFolderId: "root-folder",
                apiBaseURL: URL(string: "https://drive.test")!,
                uploadBaseURL: URL(string: "https://drive.test/upload")!
            ),
            transport: transport
        )

        let uploaded = try await store.put(localURL: file, objectKey: longKey, contentType: "application/pdf", sha256: sha, onProgress: nil)
        XCTAssertEqual(uploaded.providerId, "file-long")
        XCTAssertEqual(uploaded.objectKey, longKey)

        let requests = transport.recorded()
        let statQuery = requests[0].url.query ?? ""
        XCTAssertTrue(statQuery.contains("quillore_key_sha256"))
        XCTAssertTrue(statQuery.contains(expectedKeyHash))
        XCTAssertFalse(statQuery.contains("quillore_object_key"))

        let startRequest = try XCTUnwrap(requests.first { $0.url.absoluteString.contains("uploadType=resumable") })
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: startRequest.body ?? Data()) as? [String: Any])
        XCTAssertEqual(payload["description"] as? String, longKey)
        let appProperties = try XCTUnwrap(payload["appProperties"] as? [String: String])
        XCTAssertNil(appProperties["quillore_object_key"])
        XCTAssertEqual(appProperties["quillore_key_sha256"], expectedKeyHash)
        for (k, v) in appProperties {
            XCTAssertLessThanOrEqual(k.utf8.count + v.utf8.count, 124)
        }

        let found = try await store.stat(objectKey: longKey, providerId: nil)
        XCTAssertEqual(found?.providerId, "file-long")
        XCTAssertEqual(found?.objectKey, longKey)

        let listed = try await store.list(prefix: "library/")
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed[0].objectKey, longKey)
        XCTAssertEqual(listed[0].providerId, "file-long")
        let listQuery = try XCTUnwrap(transport.recorded().last?.url.query)
        XCTAssertTrue(listQuery.contains("mimeType"))
        XCTAssertFalse(listQuery.contains("appProperties%20has") || listQuery.contains("appProperties has"))
    }

    private func write(_ text: String) throws -> URL {
        let root = try SyncTestDirectory.make()
        roots.append(root)
        let url = root.appendingPathComponent("paper.pdf")
        try Data(text.utf8).write(to: url)
        return url
    }

    private func tempFile(_ name: String) throws -> URL {
        if roots.isEmpty {
            roots.append(try SyncTestDirectory.make())
        }
        return roots[0].appendingPathComponent(name)
    }
}

private final class DriveUploadFixture: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [HTTPRequest] = []
    private var creates = 0
    private var healthHits = 0

    var folderCreates: Int {
        lock.lock()
        defer { lock.unlock() }
        return creates
    }

    func recorded() -> [HTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        note(request)
        let url = request.url.absoluteString
        if url.contains("/files/root-folder") {
            let hit = nextHealthHit()
            if hit == 1 {
                return HTTPResponse(statusCode: 429, headers: ["Retry-After": "4"])
            }
            return HTTPResponse(statusCode: 200, body: Data(#"{"id":"root-folder","name":"root"}"#.utf8))
        }
        if url.contains("uploadType=resumable") {
            return HTTPResponse(statusCode: 200, headers: ["Location": "https://drive.test/upload-session"], body: Data())
        }
        if url.contains("upload-session") {
            let body = request.body ?? Data()
            let sha = ContentHash.sha256Hex(data: body)
            let md5 = Insecure.MD5.hash(data: body).map { String(format: "%02x", $0) }.joined()
            let json = #"{"id":"file-1","name":"paper.pdf","size":"\#(body.count)","md5Checksum":"\#(md5)","appProperties":{"quillore_sha256":"\#(sha)"}}"#
            return HTTPResponse(statusCode: 200, body: Data(json.utf8))
        }
        if request.method == "POST" {
            let created = nextCreate()
            let id = created == 1 ? "fld-library" : "fld-paper"
            return HTTPResponse(statusCode: 200, body: Data("{\"id\":\"\(id)\",\"name\":\"folder\"}".utf8))
        }
        return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
    }

    private func note(_ request: HTTPRequest) {
        lock.lock()
        requests.append(request)
        lock.unlock()
    }

    private func nextHealthHit() -> Int {
        lock.lock()
        defer { lock.unlock() }
        healthHits += 1
        return healthHits
    }

    private func nextCreate() -> Int {
        lock.lock()
        defer { lock.unlock() }
        creates += 1
        return creates
    }
}
