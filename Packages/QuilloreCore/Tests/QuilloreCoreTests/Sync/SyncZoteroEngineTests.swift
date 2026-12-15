import XCTest
@testable import QuilloreCore

final class SyncZoteroEngineTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    func testConstantsAndLinkMode() {
        XCTAssertEqual(ZoteroSyncEngine.defaultPageSize, 100)
        XCTAssertEqual(ZoteroSyncEngine.defaultPushBatchSize, 50)
        XCTAssertTrue(ZoteroLinkMode.consumesZoteroFileQuota("imported_file"))
        XCTAssertTrue(ZoteroLinkMode.consumesZoteroFileQuota("0"))
        XCTAssertFalse(ZoteroLinkMode.consumesZoteroFileQuota("linked_url"))
    }

    func testNotModifiedStopsThePull() async throws {
        let transport = ScriptedHTTPTransport([.init(status: 304)])
        let engine = makeEngine(transport: transport)
        let result = try await engine.pull(since: 4)
        XCTAssertTrue(result.notModified)
        XCTAssertEqual(result.libraryVersion, 4)
        let request = try XCTUnwrap(transport.recorded().first)
        XCTAssertEqual(transport.recorded().count, 1)
        XCTAssertTrue(request.url.absoluteString.contains("since=4"))
        XCTAssertTrue(request.url.absoluteString.contains("format=versions"))
        XCTAssertEqual(request.header(ZoteroHTTP.ifModifiedSinceVersion), "4")
        XCTAssertEqual(request.header(ZoteroHTTP.apiVersionHeader), "3")
        XCTAssertEqual(request.header(ZoteroHTTP.apiKeyHeader), "test-api-key")
    }

    func testPullPagesCollectionsThenItemsThenDeleted() async throws {
        let collection = #"[{"key":"COL12345","version":2,"data":{"key":"COL12345","name":"Domain"}}]"#
        let transport = ScriptedHTTPTransport([
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "7"], text: #"{"ABCD2345":7}"#),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "7", "Total-Results": "1"], text: collection),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "7", "Total-Results": "0"], text: "[]"),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "7"], text: #"{"collections":[],"items":["GONEKEY1"],"tags":["old"]}"#),
        ])
        let result = try await makeEngine(transport: transport).pull(since: 4)
        XCTAssertEqual(result.libraryVersion, 7)
        XCTAssertEqual(result.collections.map(\.key), ["COL12345"])
        XCTAssertTrue(result.collections[0].rawJSON.contains("Domain"))
        XCTAssertEqual(result.deletedItems, ["GONEKEY1"])
        XCTAssertEqual(result.deletedTags, ["old"])
        let requests = transport.recorded()
        XCTAssertTrue(requests[1].url.absoluteString.contains("/collections"))
        XCTAssertTrue(requests[1].url.absoluteString.contains("limit=100"))
        XCTAssertTrue(requests[2].url.absoluteString.contains("/items"))
        XCTAssertFalse(requests[2].url.absoluteString.contains("format=versions"))
        XCTAssertTrue(requests[3].url.absoluteString.contains("/deleted"))
    }

    func testPullRestartsWhenLibraryVersionChangesMidPage() async throws {
        let kept = #"[{"key":"COL12345","version":6,"data":{"name":"Kept"}}]"#
        let transport = ScriptedHTTPTransport([
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "5"], text: #"{"OLD":5}"#),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "6"], text: #"[{"key":"DISCARD1","version":1}]"#),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "6"], text: "{}"),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "6", "Total-Results": "1"], text: kept),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "6", "Total-Results": "0"], text: "[]"),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "6"], text: #"{"collections":[],"items":[],"tags":[]}"#),
        ])
        let result = try await makeEngine(transport: transport).pull(since: 1)
        XCTAssertEqual(result.libraryVersion, 6)
        XCTAssertEqual(result.collections.map(\.key), ["COL12345"])
    }

    func testPaginationAndBackoffAndRetryAfter() async throws {
        let sleeper = RecordingSleeper()
        let transport = ScriptedHTTPTransport([
            .init(status: 429, headers: ["Retry-After": "2"]),
            .init(status: 304),
        ])
        let retry = try await makeEngine(transport: transport, sleeper: sleeper).pull(since: 1)
        XCTAssertTrue(retry.notModified)
        XCTAssertEqual(sleeper.recorded(), [2])
        XCTAssertEqual(transport.recorded().count, 2)

        let backoffSleeper = RecordingSleeper()
        let backoffTransport = ScriptedHTTPTransport([
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "1", ZoteroHTTP.backoff: "3"], text: "{}"),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "1", "Total-Results": "2"], text: #"[{"key":"COL00001","version":1}]"#),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "1", "Total-Results": "2"], text: #"[{"key":"COL00002","version":1}]"#),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "1", "Total-Results": "0"], text: "[]"),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "1"], text: #"{"collections":[],"items":[],"tags":[]}"#),
        ])
        let paged = try await makeEngine(transport: backoffTransport, sleeper: backoffSleeper, pageSize: 1).pull(since: 0)
        XCTAssertEqual(paged.collections.map(\.key), ["COL00001", "COL00002"])
        XCTAssertEqual(backoffSleeper.recorded(), [3])
        XCTAssertTrue(backoffTransport.recorded().contains { $0.url.absoluteString.contains("start=0") && $0.url.absoluteString.contains("limit=1") })
        XCTAssertTrue(backoffTransport.recorded().contains { $0.url.absoluteString.contains("start=1") && $0.url.absoluteString.contains("limit=1") })
    }

    func testPushSuccessUsesWriteTokenAndBatchLimit() async throws {
        let outbox = try SyncOutbox(databaseURL: try databaseURL())
        let tokenA = String(repeating: "a", count: 32)
        let tokenB = String(repeating: "b", count: 32)
        let tokenC = String(repeating: "c", count: 32)
        for (key, token) in [("AAAAAAA2", tokenA), ("BBBBBBB3", tokenB), ("CCCCCCC4", tokenC)] {
            let body = #"{"key":"\#(key)","version":4,"title":"Tent"}"#
            let payload = try payloadJSON(version: 4, body: body, base: syncSnapshot(), local: syncSnapshot())
            _ = try outbox.enqueue(entityType: "item", entityKey: key, operation: "upsert", payloadJSON: payload, writeToken: token)
        }
        let transport = ScriptedHTTPTransport([
            .init(status: 200, text: #"{"successful":{"0":{"key":"AAAAAAA2","version":9},"1":{"key":"BBBBBBB3","version":9}},"unchanged":{},"failed":{}}"#),
            .init(status: 200, text: #"{"successful":{"0":{"key":"CCCCCCC4","version":10}},"unchanged":{},"failed":{}}"#),
        ])
        let report = try await makeEngine(transport: transport, pushBatchSize: 2).push(outbox: outbox)
        XCTAssertEqual(report.sent.map(\.version), [9, 9, 10])
        XCTAssertTrue(try outbox.pending().isEmpty)
        let requests = transport.recorded()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].header(ZoteroHTTP.writeTokenHeader), tokenA)
        XCTAssertEqual(requests[1].header(ZoteroHTTP.writeTokenHeader), tokenC)
        XCTAssertEqual(requests[0].header(ZoteroHTTP.apiVersionHeader), "3")
        let firstBody = try JSONSerialization.jsonObject(with: requests[0].body ?? Data()) as? [Any]
        let secondBody = try JSONSerialization.jsonObject(with: requests[1].body ?? Data()) as? [Any]
        XCTAssertEqual(firstBody?.count, 2)
        XCTAssertEqual(secondBody?.count, 1)
    }

    func testPush412KeepsBothTagEditsAndBothNotes() async throws {
        let outbox = try SyncOutbox(databaseURL: try databaseURL())
        let base = syncSnapshot(tags: ["cv", "ml"])
        let local = syncSnapshot(tags: ["ml"])
        let body = #"{"key":"ABCD2345","version":4,"title":"Tent","tags":[{"tag":"ml"}]}"#
        let payload = try payloadJSON(version: 4, body: body, base: base, local: local)
        _ = try outbox.enqueue(entityType: "item", entityKey: "ABCD2345", operation: "upsert", payloadJSON: payload, writeToken: String(repeating: "d", count: 32))
        let remote = #"{"key":"ABCD2345","version":8,"data":{"key":"ABCD2345","title":"Tent","tags":[{"tag":"ml"},{"tag":"cv"},{"tag":"vision"}]}}"#
        let noteBase = syncSnapshot(note: "base note")
        let noteLocal = syncSnapshot(note: "local note")
        let noteBody = #"{"key":"NOTE1234","version":2,"itemType":"note","note":"<p>local note</p>"}"#
        let notePayload = try payloadJSON(version: 2, body: noteBody, base: noteBase, local: noteLocal)
        _ = try outbox.enqueue(entityType: "note", entityKey: "NOTE1234", operation: "upsert", payloadJSON: notePayload, writeToken: String(repeating: "e", count: 32))
        let noteRemote = #"{"key":"NOTE1234","version":5,"data":{"key":"NOTE1234","itemType":"note","title":"Tent","note":"<p>remote note</p>"}}"#
        let transport = ScriptedHTTPTransport([
            .init(status: 200, text: #"{"successful":{},"unchanged":{},"failed":{"0":{"key":"ABCD2345","code":412,"message":"Precondition Failed"}}}"#),
            .init(status: 200, text: remote),
            .init(status: 200, text: #"{"successful":{},"unchanged":{},"failed":{"0":{"key":"NOTE1234","code":412,"message":"Precondition Failed"}}}"#),
            .init(status: 200, text: noteRemote),
        ])
        let report = try await makeEngine(
            transport: transport,
            clock: FixedSyncClock(instant: syncFixedDate()),
            pushBatchSize: 1
        ).push(outbox: outbox)
        XCTAssertEqual(report.conflicts.count, 2)
        XCTAssertTrue(try outbox.pending().isEmpty)
        let conflicts = try outbox.conflicts()
        XCTAssertEqual(conflicts.count, 2)
        let tagPayload = try decodeConflict(conflicts[0])
        XCTAssertEqual(Set(tagPayload.retainedTags), ["cv", "ml", "vision"])
        XCTAssertEqual(tagPayload.tagConflicts.map(\.tag), ["cv"])
        XCTAssertTrue(tagPayload.remoteRawJSON.contains("vision"))
        XCTAssertTrue(tagPayload.localBodyJSON?.contains("ml") == true)
        let notePayloadDecoded = try decodeConflict(conflicts[1])
        XCTAssertEqual(notePayloadDecoded.noteCurrentMarkdown, "local note")
        XCTAssertEqual(notePayloadDecoded.noteRemoteMarkdown, "remote note")
        XCTAssertEqual(notePayloadDecoded.noteBaseMarkdown, "base note")
        XCTAssertEqual(notePayloadDecoded.noteConflictFileName, "notes.conflict-20150830T123600Z.md")
        XCTAssertTrue(notePayloadDecoded.noteConflictFileBody?.contains("remote note") == true)
    }

    func testOrdinaryFailureStaysQueuedAndDeleteSendsVersion() async throws {
        let outbox = try SyncOutbox(databaseURL: try databaseURL())
        let payload = try payloadJSON(version: 6, body: #"{"key":"ABCD2345","version":6}"#, base: syncSnapshot(), local: syncSnapshot())
        _ = try outbox.enqueue(entityType: "item", entityKey: "ABCD2345", operation: "upsert", payloadJSON: payload, writeToken: String(repeating: "f", count: 32))
        let deletePayload = try payloadJSON(version: 6, body: nil, base: nil, local: nil)
        _ = try outbox.enqueue(entityType: "item", entityKey: "DEL12345", operation: "delete", payloadJSON: deletePayload, writeToken: String(repeating: "1", count: 32))
        let transport = ScriptedHTTPTransport([
            .init(status: 200, text: #"{"successful":{},"unchanged":{},"failed":{"0":{"code":400,"message":"bad item"}}}"#),
            .init(status: 204),
        ])
        let report = try await makeEngine(transport: transport).push(outbox: outbox)
        XCTAssertEqual(report.failures.map(\.statusCode), [400])
        XCTAssertEqual(report.sent.map(\.entityKey), ["DEL12345"])
        let pending = try XCTUnwrap(try outbox.pending().first)
        XCTAssertEqual(pending.entityKey, "ABCD2345")
        XCTAssertEqual(pending.attempts, 1)
        XCTAssertEqual(pending.lastError, "bad item")
        let delete = transport.recorded()[1]
        XCTAssertEqual(delete.method, "DELETE")
        XCTAssertEqual(delete.header(ZoteroHTTP.ifUnmodifiedSinceVersion), "6")
        XCTAssertTrue(delete.url.absoluteString.contains("/items/DEL12345"))
    }

    func testPostDoesNotSendIfUnmodifiedSinceVersionAndRotatesTokenOnPartialFailure() async throws {
        let outbox = try SyncOutbox(databaseURL: try databaseURL())
        let token0 = String(repeating: "a", count: 32)
        let body0 = #"{"key":"AAAA1111","version":5,"title":"First"}"#
        let body1 = #"{"key":"BBBB2222","version":6,"title":"Second"}"#
        _ = try outbox.enqueue(
            entityType: "item",
            entityKey: "AAAA1111",
            operation: "upsert",
            payloadJSON: try payloadJSON(version: 5, body: body0, base: syncSnapshot(), local: syncSnapshot()),
            writeToken: token0
        )
        _ = try outbox.enqueue(
            entityType: "item",
            entityKey: "BBBB2222",
            operation: "upsert",
            payloadJSON: try payloadJSON(version: 6, body: body1, base: syncSnapshot(), local: syncSnapshot()),
            writeToken: String(repeating: "b", count: 32)
        )
        let transport = ScriptedHTTPTransport([
            .init(status: 200, text: #"{"successful":{"1":{"key":"BBBB2222","version":7}},"unchanged":{},"failed":{"0":{"code":412,"message":"Precondition Failed"}}}"#),
            .init(status: 200, text: #"{"key":"AAAA1111","version":8,"data":{"key":"AAAA1111","version":8,"title":"First"}}"#),
            .init(status: 200, text: #"{"successful":{"0":{"key":"AAAA1111","version":9}},"unchanged":{},"failed":{}}"#),
        ])
        let report = try await makeEngine(transport: transport, pushBatchSize: 50).push(outbox: outbox)
        XCTAssertEqual(report.sent.count, 2)
        XCTAssertTrue(report.conflicts.isEmpty)
        XCTAssertTrue(try outbox.pending().isEmpty)
        let requests = transport.recorded()
        XCTAssertEqual(requests.count, 3)
        XCTAssertNil(requests[0].header(ZoteroHTTP.ifUnmodifiedSinceVersion))
        XCTAssertEqual(requests[0].header(ZoteroHTTP.writeTokenHeader), token0)
        XCTAssertNil(requests[2].header(ZoteroHTTP.ifUnmodifiedSinceVersion))
        let retryToken = try XCTUnwrap(requests[2].header(ZoteroHTTP.writeTokenHeader))
        XCTAssertNotEqual(retryToken, token0)
        XCTAssertTrue(ZoteroWriteToken.isValid(retryToken))
    }

    func testRelayImportedFilePutsContentHashWithoutCreatingTheVault() async throws {
        let transport = ScriptedHTTPTransport([.init(status: 200, text: "pdf-bytes")])
        let root = try SyncTestDirectory.make()
        roots.append(root)
        let blobs = try LocalBlobStore(directory: root.appendingPathComponent("blobs", isDirectory: true))
        let engine = makeEngine(transport: transport)
        let key = "library/2021_Wang_Tent [8WZPBSM7]/paper.pdf"
        let descriptor = try await engine.relayImportedFileToBlobStore(
            itemKey: "ABCD2345",
            objectKey: key,
            contentType: "application/pdf",
            blobStore: blobs,
            workingDirectory: root.appendingPathComponent("work", isDirectory: true)
        )
        let request = try XCTUnwrap(transport.recorded().first)
        XCTAssertTrue(request.url.absoluteString.contains("/users/42/items/ABCD2345/file"))
        XCTAssertEqual(request.header(ZoteroHTTP.apiVersionHeader), "3")
        XCTAssertEqual(descriptor.objectKey, key)
        XCTAssertEqual(descriptor.sha256, ContentHash.sha256Hex(data: Data("pdf-bytes".utf8)))
        let names = try FileManager.default.contentsOfDirectory(atPath: blobs.objectsDirectoryURL.path)
        XCTAssertEqual(names, [descriptor.sha256])
    }

    private func makeEngine(
        transport: any HTTPTransport,
        sleeper: any RetrySleeper = ImmediateRetrySleeper(),
        clock: any SyncClock = SystemSyncClock(),
        pageSize: Int = 100,
        pushBatchSize: Int = 50
    ) -> ZoteroSyncEngine {
        ZoteroSyncEngine(
            auth: InMemoryPersonalKeyAuthProvider(userID: "42", apiKey: "test-api-key"),
            transport: transport,
            sleeper: sleeper,
            clock: clock,
            baseURL: URL(string: "https://zotero.test")!,
            pageSize: pageSize,
            pushBatchSize: pushBatchSize
        )
    }

    private func databaseURL() throws -> URL {
        let root = try SyncTestDirectory.make()
        roots.append(root)
        return root.appendingPathComponent("sync_outbox.sqlite")
    }

    private func payloadJSON(version: Int, body: String?, base: ItemFieldSnapshot?, local: ItemFieldSnapshot?) throws -> String {
        let payload = OutboxMutationPayload(version: version, bodyJSON: body, base: base, local: local)
        return String(decoding: try SyncJSON.encoder().encode(payload), as: UTF8.self)
    }

    private func decodeConflict(_ entry: OutboxEntry) throws -> ZoteroConflictPayload {
        let text = try XCTUnwrap(entry.lastError)
        let json = String(text.dropFirst("conflict:".count))
        return try SyncJSON.decoder().decode(ZoteroConflictPayload.self, from: Data(json.utf8))
    }
}
