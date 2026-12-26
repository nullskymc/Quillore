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

    func testSyncListScopesToSyncAndOpsFoldersWithPageSize1000AndNoUnscopedScan() async throws {
        let vaultID = GoogleDriveBlobStore.vaultID(for: "root-folder")
        let snapshotJSON = #"{"id":"file-snap","name":"snapshot.json","size":"12","md5Checksum":"m1","appProperties":{"quillore_object_key":"_sync/snapshot.json","quillore_key_sha256":"h1","quillore_sha256":"s1","quillore_vault_id":"\#(vaultID)"}}"#
        let op1JSON = #"{"id":"file-op1","name":"000001.json","size":"20","md5Checksum":"m2","appProperties":{"quillore_object_key":"_sync/ops/devA/000001.json","quillore_key_sha256":"h2","quillore_sha256":"s2"}}"#
        let op2JSON = #"{"id":"file-op2","name":"000002.json","size":"25","md5Checksum":"m3","appProperties":{"quillore_object_key":"_sync/ops/devB/000002.json","quillore_key_sha256":"h3","quillore_sha256":"s3","quillore_vault_id":"\#(vaultID)"}}"#

        let transport = ScriptedHTTPTransport([
            // 0: findFolder("_sync", parent: "root-folder")
            .init(status: 200, text: #"{"files":[{"id":"fld-sync","name":"_sync"}]}"#),
            // 1: findFolder("ops", parent: "fld-sync")
            .init(status: 200, text: #"{"files":[{"id":"fld-ops","name":"ops"}]}"#),
            // 2: listChildFolders(inParentID: "fld-ops")
            .init(status: 200, text: #"{"files":[{"id":"fld-devA","name":"devA"},{"id":"fld-devB","name":"devB"}]}"#),
            // 3: listDirectFiles(inFolderIDs: ["fld-sync", "fld-ops", "fld-devA", "fld-devB"])
            .init(status: 200, text: #"{"files":[\#(snapshotJSON),\#(op1JSON),\#(op2JSON)]}"#),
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

        let listed = try await store.list(prefix: "_sync/")
        XCTAssertEqual(listed.map(\.objectKey), [
            "_sync/ops/devA/000001.json",
            "_sync/ops/devB/000002.json",
            "_sync/snapshot.json",
        ])

        let requests = transport.recorded()
        XCTAssertEqual(requests.count, 4)
        for request in requests {
            let items = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let pageSize = items.first { $0.name == "pageSize" }?.value
            let q = items.first { $0.name == "q" }?.value ?? ""
            XCTAssertEqual(pageSize, "1000")
            XCTAssertTrue(q.contains("in parents"), "Every _sync/ list query must be parent-scoped, got: \(q)")
        }

        let firstQ = URLComponents(url: requests[0].url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value ?? ""
        XCTAssertTrue(firstQ.contains("'root-folder' in parents"))
        XCTAssertTrue(firstQ.contains("name = '_sync'"))

        let secondQ = URLComponents(url: requests[1].url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value ?? ""
        XCTAssertTrue(secondQ.contains("'fld-sync' in parents"))
        XCTAssertTrue(secondQ.contains("name = 'ops'"))

        let fileQ = URLComponents(url: requests[3].url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value ?? ""
        XCTAssertTrue(fileQ.contains("'fld-sync' in parents"))
        XCTAssertTrue(fileQ.contains("'fld-ops' in parents"))
        XCTAssertTrue(fileQ.contains("'fld-devA' in parents"))
        XCTAssertTrue(fileQ.contains("'fld-devB' in parents"))
    }

    func testListNotesUsesServerSideNameFilterAndPreservesUntaggedLegacyFiles() async throws {
        let myVaultID = GoogleDriveBlobStore.vaultID(for: "root-folder")
        let otherVaultID = GoogleDriveBlobStore.vaultID(for: "other-root")
        let taggedMine = #"{"id":"n1","name":"notes.md","size":"10","md5Checksum":"m1","appProperties":{"quillore_object_key":"library/PaperA [ITEM0001]/notes.md","quillore_key_sha256":"h1","quillore_sha256":"s1","quillore_vault_id":"\#(myVaultID)"}}"#
        let untaggedLegacy = #"{"id":"n2","name":"notes.md","size":"12","md5Checksum":"m2","appProperties":{"quillore_object_key":"library/PaperB [ITEM0002]/notes.md","quillore_key_sha256":"h2","quillore_sha256":"s2"}}"#
        let foreignVault = #"{"id":"n3","name":"notes.md","size":"14","md5Checksum":"m3","appProperties":{"quillore_object_key":"library/PaperC [ITEM0003]/notes.md","quillore_key_sha256":"h3","quillore_sha256":"s3","quillore_vault_id":"\#(otherVaultID)"}}"#

        let transport = ScriptedHTTPTransport([
            .init(status: 200, text: #"{"files":[\#(taggedMine),\#(untaggedLegacy),\#(foreignVault)]}"#),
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

        let notes = try await store.listNotes()
        XCTAssertEqual(notes.map(\.objectKey), [
            "library/PaperA [ITEM0001]/notes.md",
            "library/PaperB [ITEM0002]/notes.md",
        ])
        let request = try XCTUnwrap(transport.recorded().first)
        let items = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "pageSize" }?.value, "1000")
        let q = items.first { $0.name == "q" }?.value ?? ""
        XCTAssertTrue(q.contains("name = 'notes.md'"))
    }

    func testUploadAndMoveTagFilesWithVaultIDWithinAppPropertyLimit() async throws {
        let expectedVaultID = GoogleDriveBlobStore.vaultID(for: "root-folder")
        let movedKey = "library/Renamed [ITEM0001]/notes.md"
        let movedJSON = #"{"id":"file-1","name":"notes.md","size":"4","md5Checksum":"m1","appProperties":{"quillore_object_key":"\#(movedKey)","quillore_key_sha256":"h1","quillore_sha256":"sha1","quillore_vault_id":"\#(expectedVaultID)"}}"#

        let transport = ScriptedHTTPTransport([
            // stat(oldKey, providerId: "file-1")
            .init(status: 200, text: #"{"id":"file-1","name":"notes.md","size":"4","md5Checksum":"m1","appProperties":{"quillore_sha256":"sha1"}}"#),
            // ensureParentFolder("library")
            .init(status: 200, text: #"{"files":[{"id":"fld-lib","name":"library"}]}"#),
            // ensureParentFolder("library/Renamed [ITEM0001]")
            .init(status: 200, text: #"{"files":[{"id":"fld-item","name":"Renamed [ITEM0001]"}]}"#),
            // GET parents
            .init(status: 200, text: #"{"id":"file-1","parents":["fld-old"]}"#),
            // PATCH move
            .init(status: 200, text: movedJSON),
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

        let moved = try await store.move(from: "library/Old [ITEM0001]/notes.md", providerId: "file-1", to: movedKey)
        XCTAssertEqual(moved.objectKey, movedKey)

        let patchRequest = try XCTUnwrap(transport.recorded().first { $0.method == "PATCH" })
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: patchRequest.body ?? Data()) as? [String: Any])
        let appProperties = try XCTUnwrap(payload["appProperties"] as? [String: String])
        XCTAssertEqual(appProperties["quillore_vault_id"], expectedVaultID)
        for (k, v) in appProperties {
            XCTAssertLessThanOrEqual(k.utf8.count + v.utf8.count, 124)
        }
    }

    func testConcurrentUploadsCoalesceSharedColdPrefixAndItemFolder() async throws {
        let transport = ConcurrentDriveFolderTransport(sharedStatTarget: 4)
        let store = try GoogleDriveBlobStore(
            configuration: GoogleDriveConfiguration(
                accessToken: "test-token",
                rootFolderId: "root-folder",
                apiBaseURL: URL(string: "https://drive.test")!,
                uploadBaseURL: URL(string: "https://drive.test/upload")!
            ),
            transport: transport
        )
        let file = try write("pdf!")
        let sha = try ContentHash.sha256Hex(file: file)

        try await withThrowingTaskGroup(of: BlobDescriptor.self) { group in
            for i in 1...4 {
                group.addTask {
                    try await store.put(
                        localURL: file,
                        objectKey: "library/SHARED_ITEM/file\(i).pdf",
                        contentType: "application/pdf",
                        sha256: sha,
                        onProgress: nil
                    )
                }
            }
            var count = 0
            for try await descriptor in group {
                XCTAssertNotNil(descriptor.providerId)
                count += 1
            }
            XCTAssertEqual(count, 4)
        }

        XCTAssertEqual(transport.folderSearchCount(named: "library"), 1)
        XCTAssertEqual(transport.folderCreateCount(named: "library"), 1)
        XCTAssertEqual(transport.folderSearchCount(named: "SHARED_ITEM"), 1)
        XCTAssertEqual(transport.folderCreateCount(named: "SHARED_ITEM"), 1)
        XCTAssertEqual(transport.recordedParents(), ["fld-SHARED_ITEM", "fld-SHARED_ITEM", "fld-SHARED_ITEM", "fld-SHARED_ITEM"])
    }

    func testConcurrentUploadsToDistinctFoldersCoalesceSharedPrefixAndRunLeafFoldersConcurrently() async throws {
        let transport = ConcurrentDriveFolderTransport(leafConcurrencyTarget: 4)
        let store = try GoogleDriveBlobStore(
            configuration: GoogleDriveConfiguration(
                accessToken: "test-token",
                rootFolderId: "root-folder",
                apiBaseURL: URL(string: "https://drive.test")!,
                uploadBaseURL: URL(string: "https://drive.test/upload")!
            ),
            transport: transport
        )
        let file = try write("pdf!")
        let sha = try ContentHash.sha256Hex(file: file)

        try await withThrowingTaskGroup(of: BlobDescriptor.self) { group in
            for i in 1...4 {
                group.addTask {
                    try await store.put(
                        localURL: file,
                        objectKey: "library/ITEM\(i)/paper.pdf",
                        contentType: "application/pdf",
                        sha256: sha,
                        onProgress: nil
                    )
                }
            }
            var count = 0
            for try await descriptor in group {
                XCTAssertNotNil(descriptor.providerId)
                count += 1
            }
            XCTAssertEqual(count, 4)
        }

        XCTAssertEqual(transport.folderSearchCount(named: "library"), 1)
        XCTAssertEqual(transport.folderCreateCount(named: "library"), 1)
        XCTAssertEqual(transport.maxLeafInFlight(), 4)
    }

    func testUpdateExistingRemoteFileSkipsParentFolderResolution() async throws {
        let file = try write("updated!")
        let sha = try ContentHash.sha256Hex(file: file)
        let md5 = Insecure.MD5.hash(data: Data("updated!".utf8)).map { String(format: "%02x", $0) }.joined()
        let existingJSON = #"{"files":[{"id":"existing-file-42","name":"paper.pdf","size":"8","md5Checksum":"old","appProperties":{"quillore_sha256":"old"}}]}"#
        let uploadedJSON = #"{"id":"existing-file-42","name":"paper.pdf","size":"8","md5Checksum":"\#(md5)","appProperties":{"quillore_sha256":"\#(sha)"}}"#

        let transport = ScriptedHTTPTransport([
            .init(status: 200, text: existingJSON),
            .init(status: 200, headers: ["Location": "https://drive.test/upload-session-update"], text: ""),
            .init(status: 200, text: uploadedJSON),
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

        let updated = try await store.put(
            localURL: file,
            objectKey: "library/EXISTING_ITEM/paper.pdf",
            contentType: "application/pdf",
            sha256: sha,
            onProgress: nil
        )
        XCTAssertEqual(updated.providerId, "existing-file-42")

        let requests = transport.recorded()
        XCTAssertEqual(requests.count, 3)
        let folderRequests = requests.filter { req in
            let q = URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value ?? ""
            return q.contains("application/vnd.google-apps.folder")
                || (req.method == "POST" && !req.url.absoluteString.contains("uploadType"))
        }
        XCTAssertTrue(folderRequests.isEmpty)
        XCTAssertEqual(requests[1].method, "PATCH")
        XCTAssertTrue(requests[1].url.absoluteString.contains("/drive/v3/files/existing-file-42"))
        let startBody = String(decoding: requests[1].body ?? Data(), as: UTF8.self)
        XCTAssertFalse(startBody.contains("\"parents\""))
    }

    func testInFlightFolderFailureAndCancellationAllowCleanRetryAndProtectActiveWaiters() async throws {
        let transport = FailureAndCancellationDriveTransport()
        let store = try GoogleDriveBlobStore(
            configuration: GoogleDriveConfiguration(
                accessToken: "test-token",
                rootFolderId: "root-folder",
                apiBaseURL: URL(string: "https://drive.test")!,
                uploadBaseURL: URL(string: "https://drive.test/upload")!
            ),
            transport: transport
        )
        let file = try write("pdf!")
        let sha = try ContentHash.sha256Hex(file: file)

        // 1. Failure removes in-flight entry so subsequent caller retries cleanly.
        do {
            _ = try await store.put(localURL: file, objectKey: "library/FAIL_ONCE/paper.pdf", contentType: "application/pdf", sha256: sha, onProgress: nil)
            XCTFail("Expected initial folder lookup failure")
        } catch {
            // Expected HTTP 400 failure.
        }
        let recovered = try await store.put(localURL: file, objectKey: "library/FAIL_ONCE/paper.pdf", contentType: "application/pdf", sha256: sha, onProgress: nil)
        XCTAssertNotNil(recovered.providerId)
        XCTAssertEqual(transport.folderSearchCount(named: "FAIL_ONCE"), 2)

        // 2. Canceling one waiter does not cancel shared in-flight request while another waiter is active.
        let waiter1 = Task {
            try await store.put(localURL: file, objectKey: "library/CANCEL_SHARED/a.pdf", contentType: "application/pdf", sha256: sha, onProgress: nil)
        }
        let waiter2 = Task {
            try await store.put(localURL: file, objectKey: "library/CANCEL_SHARED/b.pdf", contentType: "application/pdf", sha256: sha, onProgress: nil)
        }
        await transport.waitForSharedSearchEntered()
        try await Task.sleep(nanoseconds: 30_000_000)
        waiter1.cancel()
        do {
            _ = try await waiter1.value
            XCTFail("Expected waiter1 cancellation")
        } catch is CancellationError {
            // Expected.
        }
        await transport.releaseSharedSearch()
        let waiter2Result = try await waiter2.value
        XCTAssertNotNil(waiter2Result.providerId)
        XCTAssertEqual(transport.folderSearchCount(named: "CANCEL_SHARED"), 1)

        // 3. Canceling the sole waiter cleans up the in-flight entry so a later caller can retry cleanly.
        let soleTask = Task {
            try await store.put(localURL: file, objectKey: "library/CANCEL_SOLE/a.pdf", contentType: "application/pdf", sha256: sha, onProgress: nil)
        }
        await transport.waitForSoleSearchEntered()
        soleTask.cancel()
        do {
            _ = try await soleTask.value
            XCTFail("Expected soleTask cancellation")
        } catch is CancellationError {
            // Expected.
        }
        let afterSoleCancel = try await store.put(localURL: file, objectKey: "library/CANCEL_SOLE/b.pdf", contentType: "application/pdf", sha256: sha, onProgress: nil)
        XCTAssertNotNil(afterSoleCancel.providerId)
        XCTAssertEqual(transport.folderSearchCount(named: "CANCEL_SOLE"), 2)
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

private actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation in
            if opened {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private actor AsyncBarrier {
    private let target: Int
    private var count = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(target: Int) {
        self.target = target
    }

    func arriveAndWait() async {
        count += 1
        if count >= target {
            let pending = waiters
            waiters.removeAll()
            for waiter in pending {
                waiter.resume()
            }
            return
        }
        await withCheckedContinuation { continuation in
            if count >= target {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }
}

private func extractDriveFolderName(from query: String) -> String? {
    let marker = "name = '"
    guard let startRange = query.range(of: marker) else { return nil }
    let rest = query[startRange.upperBound...]
    guard let endIdx = rest.firstIndex(of: "'") else { return nil }
    return String(rest[..<endIdx])
}

private func makeUploadedFileResponse(body: Data) -> HTTPResponse {
    let sha = ContentHash.sha256Hex(data: body)
    let md5 = Insecure.MD5.hash(data: body).map { String(format: "%02x", $0) }.joined()
    let json = #"{"id":"file-\#(UUID().uuidString.prefix(8))","name":"paper.pdf","size":"\#(body.count)","md5Checksum":"\#(md5)","appProperties":{"quillore_sha256":"\#(sha)"}}"#
    return HTTPResponse(statusCode: 200, body: Data(json.utf8))
}

private final class ConcurrentDriveFolderTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let sharedStatBarrier: AsyncBarrier?
    private let leafBarrier: AsyncBarrier?
    private var searchCounts: [String: Int] = [:]
    private var createCounts: [String: Int] = [:]
    private var parents: [String] = []
    private var currentLeafInFlight = 0
    private var peakLeafInFlight = 0

    init(sharedStatTarget: Int? = nil, leafConcurrencyTarget: Int? = nil) {
        self.sharedStatBarrier = sharedStatTarget.map(AsyncBarrier.init(target:))
        self.leafBarrier = leafConcurrencyTarget.map(AsyncBarrier.init(target:))
    }

    func folderSearchCount(named name: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return searchCounts[name, default: 0]
    }

    func folderCreateCount(named name: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return createCounts[name, default: 0]
    }

    func recordedParents() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return parents
    }

    func maxLeafInFlight() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return peakLeafInFlight
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let url = request.url.absoluteString
        if url.contains("uploadType=resumable") {
            if let data = request.body,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let parentList = obj["parents"] as? [String],
               let firstParent = parentList.first {
                recordParent(firstParent)
            }
            return HTTPResponse(statusCode: 200, headers: ["Location": "https://drive.test/upload-session/\(UUID().uuidString)"], body: Data())
        }
        if url.contains("/upload-session/") {
            return makeUploadedFileResponse(body: request.body ?? Data())
        }
        if request.method == "POST" {
            let name = extractCreatedFolderName(request.body) ?? "unknown"
            recordCreate(name)
            try await Task.sleep(nanoseconds: 15_000_000)
            return HTTPResponse(statusCode: 200, body: Data("{\"id\":\"fld-\(name)\",\"name\":\"\(name)\"}".utf8))
        }

        let q = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value ?? ""
        if q.contains("application/vnd.google-apps.folder") {
            let name = extractDriveFolderName(from: q) ?? "unknown"
            recordSearch(name)
            if name == "library" || name == "SHARED_ITEM" {
                try await Task.sleep(nanoseconds: 25_000_000)
            } else if name.hasPrefix("ITEM"), let leafBarrier {
                enterLeaf()
                defer { exitLeaf() }
                await leafBarrier.arriveAndWait()
            }
            return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
        }

        if let sharedStatBarrier {
            await sharedStatBarrier.arriveAndWait()
        }
        return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
    }

    private func extractCreatedFolderName(_ body: Data?) -> String? {
        guard let body,
              let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let name = obj["name"] as? String else {
            return nil
        }
        return name
    }

    private func recordSearch(_ name: String) {
        lock.lock()
        searchCounts[name, default: 0] += 1
        lock.unlock()
    }

    private func recordCreate(_ name: String) {
        lock.lock()
        createCounts[name, default: 0] += 1
        lock.unlock()
    }

    private func recordParent(_ parent: String) {
        lock.lock()
        parents.append(parent)
        lock.unlock()
    }

    private func enterLeaf() {
        lock.lock()
        currentLeafInFlight += 1
        if currentLeafInFlight > peakLeafInFlight {
            peakLeafInFlight = currentLeafInFlight
        }
        lock.unlock()
    }

    private func exitLeaf() {
        lock.lock()
        currentLeafInFlight -= 1
        lock.unlock()
    }
}

private final class FailureAndCancellationDriveTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var searchCounts: [String: Int] = [:]
    private let sharedStatBarrier = AsyncBarrier(target: 2)
    private let sharedSearchEnteredGate = AsyncGate()
    private let releaseSharedSearchGate = AsyncGate()
    private let soleSearchEnteredGate = AsyncGate()

    func folderSearchCount(named name: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return searchCounts[name, default: 0]
    }

    func waitForSharedSearchEntered() async {
        await sharedSearchEnteredGate.wait()
    }

    func releaseSharedSearch() async {
        await releaseSharedSearchGate.open()
    }

    func waitForSoleSearchEntered() async {
        await soleSearchEnteredGate.wait()
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let url = request.url.absoluteString
        if url.contains("uploadType=resumable") {
            return HTTPResponse(statusCode: 200, headers: ["Location": "https://drive.test/upload-session/\(UUID().uuidString)"], body: Data())
        }
        if url.contains("/upload-session/") {
            return makeUploadedFileResponse(body: request.body ?? Data())
        }

        let q = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value ?? ""
        if q.contains("application/vnd.google-apps.folder") {
            let name = extractDriveFolderName(from: q) ?? "unknown"
            let attempt = incrementSearch(name)
            if name == "library" {
                return HTTPResponse(statusCode: 200, body: Data(#"{"files":[{"id":"fld-library","name":"library"}]}"#.utf8))
            }
            if name == "FAIL_ONCE" {
                if attempt == 1 {
                    return HTTPResponse(statusCode: 400, body: Data(#"{"error":"transient_test_failure"}"#.utf8))
                }
                return HTTPResponse(statusCode: 200, body: Data(#"{"files":[{"id":"fld-fail-recovered","name":"FAIL_ONCE"}]}"#.utf8))
            }
            if name == "CANCEL_SHARED" {
                await sharedSearchEnteredGate.open()
                await releaseSharedSearchGate.wait()
                return HTTPResponse(statusCode: 200, body: Data(#"{"files":[{"id":"fld-cancel-shared","name":"CANCEL_SHARED"}]}"#.utf8))
            }
            if name == "CANCEL_SOLE" {
                if attempt == 1 {
                    await soleSearchEnteredGate.open()
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                }
                return HTTPResponse(statusCode: 200, body: Data(#"{"files":[{"id":"fld-cancel-sole-recovered","name":"CANCEL_SOLE"}]}"#.utf8))
            }
        } else if q.contains("CANCEL_SHARED") {
            await sharedStatBarrier.arriveAndWait()
        }

        return HTTPResponse(statusCode: 200, body: Data(#"{"files":[]}"#.utf8))
    }

    private func incrementSearch(_ name: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let next = searchCounts[name, default: 0] + 1
        searchCounts[name] = next
        return next
    }
}
