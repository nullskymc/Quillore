import GRDB
import XCTest
@testable import QuilloreCore

final class SyncPullPushTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    func testFullPullProjectsMultiCollectionItemNotesAndAttachments() async throws {
        let root = try makeVault()
        let transport = ScriptedHTTPTransport(fullLibrarySteps(version: 10))
        let report = try await sync(root: root, transport: transport, push: false)
        XCTAssertEqual(report.pulled.collections, 2)
        XCTAssertEqual(report.pulled.items, 1)
        XCTAssertEqual(report.pulled.attachments, 3)
        XCTAssertEqual(report.pulled.notes, 0)
        XCTAssertEqual(report.pulled.deleted, 0)
        XCTAssertEqual(report.libraryVersion, 10)
        XCTAssertTrue(report.conflicts.isEmpty)

        let store = try LibraryStore(vaultRoot: root)
        let item = try store.database.read { db in
            try Row.fetchOne(db, sql: "SELECT title, year, folder_rel_path, cite_key FROM items WHERE zotero_key = ?", arguments: [itemKey])
        }
        let loaded = try XCTUnwrap(item)
        let title: String = loaded["title"]
        let year: Int? = loaded["year"]
        let folder: String = loaded["folder_rel_path"]
        let cite: String? = loaded["cite_key"]
        XCTAssertEqual(title, "Tent: Test-Time Training")
        XCTAssertEqual(year, 2021)
        XCTAssertEqual(folder, "library/2021_Wang_Tent Test-Time Training [\(itemKey)]")
        XCTAssertEqual(cite, "Wang2021Tent")

        let modes = try store.database.read { db in
            try Row.fetchAll(db, sql: "SELECT zotero_key, filename, rel_path, local_state, zotero_link_mode, title, url, remote_etag FROM attachments ORDER BY zotero_key")
        }
        XCTAssertEqual(modes.count, 3)
        func field(_ row: Row, _ name: String) -> String {
            row[name]
        }
        let main = try XCTUnwrap(modes.first { field($0, "zotero_key") == "PDFATTK2" })
        let mainName: String = main["filename"]
        let mainState: String = main["local_state"]
        let mainMode: String = main["zotero_link_mode"]
        let mainTitle: String? = main["title"]
        let mainPath: String = main["rel_path"]
        let mainETag: String? = main["remote_etag"]
        XCTAssertEqual(mainName, "paper.pdf")
        XCTAssertEqual(mainState, "missing")
        XCTAssertEqual(mainMode, "imported_file")
        XCTAssertEqual(mainTitle, "Main PDF")
        XCTAssertTrue(mainPath.hasSuffix("/paper.pdf"))
        XCTAssertEqual(mainETag, "abc123abc123abc123abc123abc123ab")
        let extra = try XCTUnwrap(modes.first { field($0, "zotero_key") == "PDFAPPX3" })
        let extraName: String = extra["filename"]
        let extraState: String = extra["local_state"]
        let extraPath: String = extra["rel_path"]
        XCTAssertEqual(extraName, "appendix.pdf")
        XCTAssertEqual(extraState, "missing")
        XCTAssertTrue(extraPath.hasSuffix("/appendix.pdf"))
        let link = try XCTUnwrap(modes.first { field($0, "zotero_key") == "LINKURL4" })
        let linkMode: String = link["zotero_link_mode"]
        let linkURL: String? = link["url"]
        let linkPath: String = link["rel_path"]
        XCTAssertEqual(linkMode, "linked_url")
        XCTAssertEqual(linkURL, "https://example.com/paper")
        XCTAssertEqual(linkPath, "")

        let noteCount = try store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM notes WHERE parent_item_key = ?", arguments: [itemKey])
        }
        XCTAssertEqual(noteCount, 0)
        let notesURL = root.appendingPathComponent(folder).appendingPathComponent("notes.md")
        let notes = try String(contentsOf: notesURL, encoding: .utf8)
        XCTAssertEqual(notes, "")

        XCTAssertTrue(try symlinkTargets(root).isEmpty)
        let mainURL = root.appendingPathComponent(mainPath)
        try FileManager.default.createDirectory(at: mainURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("%PDF-1.4\n".utf8).write(to: mainURL)
        try store.database.write { db in
            try db.execute(sql: "UPDATE attachments SET local_state = 'present' WHERE zotero_key = 'PDFATTK2'")
        }
        _ = try VaultProjector(vaultRoot: root).project(store: store)
        let links = try symlinkTargets(root)
        XCTAssertEqual(links.count, 2)
        XCTAssertTrue(links.allSatisfy { $0.contains("paper.pdf") && $0.contains(itemKey) })
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("collections/Reading").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("collections/Reading/Methods").path))

        let fts = try store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fts_items WHERE title MATCH ?", arguments: ["Tent"])
        }
        XCTAssertEqual(fts, 1)
        let annotations = try store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM annotations WHERE zotero_key = ?", arguments: ["HLIGHT82"])
        }
        XCTAssertEqual(annotations, 1)

        let metaDate = try modificationDate(root.appendingPathComponent(folder).appendingPathComponent("meta.json"))
        let again = try VaultProjector(vaultRoot: root).project(store: store)
        XCTAssertTrue(again.isEmpty)
        XCTAssertEqual(try modificationDate(root.appendingPathComponent(folder).appendingPathComponent("meta.json")), metaDate)
        XCTAssertEqual(try symlinkTargets(root), links)
    }

    func testPullRecordsLinkedFilePathAndNamesTheFileAfterIt() async throws {
        let root = try makeVault()
        var linked = attachment(key: "LINKFIL5", filename: nil, linkMode: "linked_file", contentType: "application/pdf", title: "Linked PDF", url: nil, md5: nil, dateAdded: "2021-01-01 00:00:00")
        var data = try XCTUnwrap(linked["data"] as? [String: Any])
        data["path"] = "/Users/someone/Library/CloudStorage/OneDrive-个人/论文/tent-final.pdf"
        linked["data"] = data
        let page = try jsonText([itemData(title: "Tent: Test-Time Training", version: 4), linked])
        let transport = ScriptedHTTPTransport([
            step(version: 5, text: "{}"),
            step(version: 5, text: "[]", total: 0),
            step(version: 5, text: page, total: 2),
            step(version: 5, text: #"{"collections":[],"items":[],"tags":[]}"#),
        ])
        _ = try await sync(root: root, transport: transport, push: false)
        let row = try XCTUnwrap(try LibraryStore(vaultRoot: root).database.read { db in
            try Row.fetchOne(db, sql: "SELECT filename, linked_path, local_state FROM attachments WHERE zotero_key = 'LINKFIL5'")
        })
        XCTAssertEqual(row["linked_path"] as String?, "/Users/someone/Library/CloudStorage/OneDrive-个人/论文/tent-final.pdf")
        XCTAssertEqual(row["local_state"] as String, "missing")
        XCTAssertTrue((row["filename"] as String).hasSuffix(".pdf"))
    }

    func testIncrementalTitleChangeRenamesTheFolderAndSymlinks() async throws {
        let root = try makeVault()
        _ = try await sync(root: root, transport: ScriptedHTTPTransport(fullLibrarySteps(version: 10)), push: false)
        let firstStore = try LibraryStore(vaultRoot: root)
        let mainPath = try XCTUnwrap(try firstStore.database.read { db in
            try String.fetchOne(db, sql: "SELECT rel_path FROM attachments WHERE zotero_key = 'PDFATTK2'")
        })
        let mainURL = root.appendingPathComponent(mainPath)
        try FileManager.default.createDirectory(at: mainURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("%PDF-1.4\n".utf8).write(to: mainURL)
        try firstStore.database.write { db in
            try db.execute(sql: "UPDATE attachments SET local_state = 'present' WHERE zotero_key = 'PDFATTK2'")
        }
        _ = try VaultProjector(vaultRoot: root).project(store: firstStore)
        let renamed = itemData(title: "Other Paper", version: 12)
        let page = try jsonText([renamed])
        let transport = ScriptedHTTPTransport([
            step(version: 12, text: #"{"\#(itemKey)":12}"#),
            step(version: 12, text: "[]", total: 0),
            step(version: 12, text: page, total: 1),
            step(version: 12, text: #"{"collections":[],"items":[],"tags":[]}"#),
        ])
        _ = try await sync(root: root, transport: transport, push: false)
        let store = try LibraryStore(vaultRoot: root)
        let folder = try XCTUnwrap(try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [itemKey])
        })
        XCTAssertEqual(folder, "library/2021_Wang_Other Paper [\(itemKey)]")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("library/2021_Wang_Tent Test-Time Training [\(itemKey)]").path))
        let links = try symlinkTargets(root)
        XCTAssertEqual(links.count, 2)
        XCTAssertTrue(links.allSatisfy { $0.contains("Other Paper") && $0.contains("paper.pdf") })
        let meta = try String(contentsOf: root.appendingPathComponent(folder).appendingPathComponent("meta.json"), encoding: .utf8)
        XCTAssertTrue(meta.contains("Other Paper"))
    }

    func testDeletedItemMovesToTrash() async throws {
        let root = try makeVault()
        _ = try await sync(root: root, transport: ScriptedHTTPTransport(fullLibrarySteps(version: 10)), push: false)
        let transport = ScriptedHTTPTransport([
            step(version: 13, text: "{}"),
            step(version: 13, text: "[]", total: 0),
            step(version: 13, text: "[]", total: 0),
            step(version: 13, text: #"{"collections":[],"items":["\#(itemKey)"],"tags":[]}"#),
        ])
        let report = try await sync(root: root, transport: transport, push: false)
        XCTAssertEqual(report.pulled.deleted, 1)
        let store = try LibraryStore(vaultRoot: root)
        let remaining = try store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items")
        }
        XCTAssertEqual(remaining, 0)
        XCTAssertTrue(try symlinkTargets(root).isEmpty)
        let trash = root.appendingPathComponent(".quillore/trash")
        let names = try FileManager.default.contentsOfDirectory(atPath: trash.path)
        XCTAssertEqual(names.count, 1)
        XCTAssertTrue(names[0].contains(itemKey))
        let libraryNames = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("library").path)
        XCTAssertFalse(libraryNames.contains { $0.contains(itemKey) })
    }

    func testPushClearsOutboxForCollectionsTagsAndNotes() async throws {
        let root = try makeVault()
        _ = try await sync(root: root, transport: ScriptedHTTPTransport(fullLibrarySteps(version: 10)), push: false)
        let store = try LibraryStore(vaultRoot: root)
        let outbox = try SyncOutbox(database: store.database)
        _ = try outbox.enqueue(
            entityType: "collection",
            entityKey: "FRESHC2A",
            operation: "upsert",
            payloadJSON: #"{"key":"FRESHC2A","name":"Fresh","parentCollection":false,"version":0}"#,
            writeToken: String(repeating: "a", count: 32)
        )
        _ = try store.organize(id: itemKey, addCollections: [], removeCollections: [], addTags: ["robotics"], removeTags: [])
        _ = try store.setNote(id: itemKey, markdown: "Local margin note")
        let transport = ScriptedHTTPTransport([
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "11"], text: #"{"successful":{"0":{"key":"FRESHC2A","version":4}},"unchanged":{},"failed":{}}"#),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "12"], text: #"{"successful":{"0":{"key":"\#(itemKey)","version":6}},"unchanged":{},"failed":{}}"#),
        ])
        let report = try await sync(root: root, transport: transport, pull: false, pushBatchSize: 50)
        XCTAssertEqual(report.pushed, 2)
        XCTAssertTrue(try outbox.pending().isEmpty)
        let tag = try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT sync_state FROM items WHERE zotero_key = ?", arguments: [itemKey])
        }
        XCTAssertEqual(tag, "synced")
        let noteState = try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT sync_state FROM notes WHERE parent_item_key = ?", arguments: [itemKey])
        }
        XCTAssertEqual(noteState, "dirty")
        let requests = transport.recorded()
        XCTAssertEqual(requests.map(\.method), ["POST", "POST"])
        XCTAssertTrue(requests[0].url.absoluteString.contains("/collections"))
        XCTAssertEqual(requests[0].header(ZoteroHTTP.writeTokenHeader), String(repeating: "a", count: 32))
        XCTAssertTrue(requests[1].url.absoluteString.contains("/items"))
        XCTAssertNil(requests[1].header(ZoteroHTTP.ifUnmodifiedSinceVersion))
        let itemBody = try JSONSerialization.jsonObject(with: requests[1].body ?? Data()) as? [[String: Any]]
        XCTAssertEqual(itemBody?.count, 1)
        XCTAssertTrue(requests.contains { $0.header(ZoteroHTTP.apiKeyHeader) == "test-api-key" })
    }

    func testPushSanitizesLegacyBrokenItemAndAttachmentOutboxPayloads() async throws {
        let root = try makeVault()
        let store = try LibraryStore(vaultRoot: root)
        let itemKeyBroken = "VN6J7MEX"
        let attKeyBroken = "ATTK8899"
        let brokenItemRaw = """
        {"archiveID":"arXiv:2609.01679","collections":[],"creators":[],"extra":"Citation Key: Wang2026Test","genre":"preprint","itemType":"conferencePaper","key":"\(itemKeyBroken)","proceedingsTitle":"ICLR 2027","relations":{},"repository":"arXiv","tags":[],"title":"Legacy Broken Item","version":3}
        """
        let wrappedItemPayload = String(
            decoding: try SyncJSON.encoder().encode(OutboxMutationPayload(
                version: 3,
                bodyJSON: brokenItemRaw,
                base: syncSnapshot(title: "Legacy Broken Item"),
                local: syncSnapshot(title: "Legacy Broken Item")
            )),
            as: UTF8.self
        )
        let brokenAttachmentPayload = """
        {"collections":[],"contentType":"application/pdf","extra":"quillore_sha256: deadbeef","filename":"paper.pdf","itemType":"attachment","key":"\(attKeyBroken)","linkMode":"imported_file","parentItem":"\(itemKeyBroken)","relations":{},"tags":[],"title":"paper.pdf","version":0}
        """
        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, folder_rel_path, extra, raw_zotero_json,
                    version, sync_state, created_at, updated_at
                ) VALUES (?, 'conferencePaper', 'Legacy Broken Item', '[]', 'library/VN6J7MEX', 'Citation Key: Wang2026Test', ?, 3, 'dirty', 1, 1)
                """,
                arguments: [itemKeyBroken, brokenItemRaw]
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, sha256, local_state,
                    zotero_link_mode, version, sync_state, updated_at
                ) VALUES (?, ?, 'paper.pdf', 'application/pdf', 'library/VN6J7MEX/paper.pdf', 'deadbeef', 'present', 'imported_file', 0, 'dirty', 1)
                """,
                arguments: [attKeyBroken, itemKeyBroken]
            )
            try db.execute(
                sql: """
                INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, payload_json, attempts, last_error, created_at)
                VALUES ('item', ?, 'upsert', ?, ?, 5, '''archiveID'' is not a valid field for type ''conferencePaper''', 1)
                """,
                arguments: [itemKeyBroken, String(repeating: "a", count: 32), wrappedItemPayload]
            )
            try db.execute(
                sql: """
                INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, payload_json, attempts, last_error, created_at)
                VALUES ('attachment', ?, 'upsert', ?, ?, 139, '''extra'' is not a valid field for type ''attachment''', 1)
                """,
                arguments: [attKeyBroken, String(repeating: "b", count: 32), brokenAttachmentPayload]
            )
        }

        let transport = ScriptedHTTPTransport([
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "20"], text: #"{"successful":{"0":{"key":"\#(itemKeyBroken)","version":4}},"unchanged":{},"failed":{}}"#),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "21"], text: #"{"successful":{"0":{"key":"\#(attKeyBroken)","version":1}},"unchanged":{},"failed":{}}"#),
        ])
        let report = try await sync(root: root, transport: transport, pull: false, pushBatchSize: 50)
        XCTAssertEqual(report.pushed, 2)

        let requests = transport.recorded()
        XCTAssertEqual(requests.count, 2)
        let itemPosted = try XCTUnwrap((try JSONSerialization.jsonObject(with: requests[0].body ?? Data()) as? [[String: Any]])?.first)
        XCTAssertEqual(itemPosted["itemType"] as? String, "conferencePaper")
        XCTAssertNil(itemPosted["archiveID"])
        XCTAssertNil(itemPosted["repository"])
        XCTAssertNil(itemPosted["genre"])
        let postedExtra = try XCTUnwrap(itemPosted["extra"] as? String)
        XCTAssertTrue(postedExtra.contains("Citation Key: Wang2026Test"))
        XCTAssertTrue(postedExtra.contains("arXiv:2609.01679"))

        let attPosted = try XCTUnwrap((try JSONSerialization.jsonObject(with: requests[1].body ?? Data()) as? [[String: Any]])?.first)
        XCTAssertEqual(attPosted["itemType"] as? String, "attachment")
        XCTAssertNil(attPosted["extra"])

        let repairedRow = try XCTUnwrap(try store.database.read { db in
            try Row.fetchOne(db, sql: "SELECT extra, raw_zotero_json, last_synced_json, sync_state FROM items WHERE zotero_key = ?", arguments: [itemKeyBroken])
        })
        XCTAssertEqual(repairedRow["sync_state"] as String, "synced")
        XCTAssertTrue((repairedRow["extra"] as String? ?? "").contains("arXiv:2609.01679"))
        let storedRaw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((repairedRow["raw_zotero_json"] as String).utf8)) as? [String: Any])
        XCTAssertNil(storedRaw["archiveID"])
        XCTAssertNil(storedRaw["repository"])
    }

    func testPreconditionFailurePullsMergesAndRetries() async throws {
        let root = try makeVault()
        let outbox = try SyncOutbox(databaseURL: root.appendingPathComponent(".quillore/library.sqlite"))
        let base = syncSnapshot(title: "Tent", year: "2021")
        let local = syncSnapshot(title: "Tent", year: "2022", modifiedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let body = #"{"key":"\#(itemKey)","version":4,"itemType":"journalArticle","title":"Tent","date":"2022"}"#
        let payload = OutboxMutationPayload(version: 4, bodyJSON: body, base: base, local: local)
        let payloadJSON = String(decoding: try SyncJSON.encoder().encode(payload), as: UTF8.self)
        let token = String(repeating: "d", count: 32)
        _ = try outbox.enqueue(entityType: "item", entityKey: itemKey, operation: "upsert", payloadJSON: payloadJSON, writeToken: token)
        let remote = """
        {"key":"\(itemKey)","version":8,"data":{"key":"\(itemKey)","version":8,"itemType":"journalArticle","title":"New Tent","date":"2021","dateModified":"2024-01-01T00:00:00Z"}}
        """
        let transport = ScriptedHTTPTransport([
            .init(status: 200, text: #"{"successful":{},"unchanged":{},"failed":{"0":{"code":412,"message":"Precondition Failed"}}}"#),
            .init(status: 200, text: remote),
            .init(status: 200, text: #"{"successful":{"0":{"key":"\#(itemKey)","version":9}},"unchanged":{},"failed":{}}"#),
        ])
        let engine = ZoteroSyncEngine(
            auth: InMemoryPersonalKeyAuthProvider(userID: "42", apiKey: "test-api-key"),
            transport: transport,
            clock: FixedSyncClock(instant: syncFixedDate()),
            baseURL: URL(string: "https://zotero.test")!,
            pushBatchSize: 1
        )
        let pushed = try await engine.push(outbox: outbox)
        XCTAssertEqual(pushed.sent.map(\.version), [9])
        XCTAssertTrue(pushed.conflicts.isEmpty)
        XCTAssertTrue(try outbox.pending().isEmpty)
        let requests = transport.recorded()
        XCTAssertEqual(requests.map(\.method), ["POST", "GET", "POST"])
        XCTAssertNil(requests[2].header(ZoteroHTTP.ifUnmodifiedSinceVersion))
        let retryToken = try XCTUnwrap(requests[2].header(ZoteroHTTP.writeTokenHeader))
        XCTAssertNotEqual(retryToken, token)
        XCTAssertTrue(ZoteroWriteToken.isValid(retryToken))
        let retry = try JSONSerialization.jsonObject(with: requests[2].body ?? Data()) as? [[String: Any]]
        XCTAssertEqual(retry?.first?["title"] as? String, "New Tent")
        XCTAssertEqual(retry?.first?["date"] as? String, "2022")
        XCTAssertEqual(retry?.first?["version"] as? Int, 8)
    }

    func testReconcileDrainsNoteOutboxAndRebasesCleanItem412AndUpdatesRawVersion() async throws {
        let root = try makeVault()
        _ = try await sync(root: root, transport: ScriptedHTTPTransport(fullLibrarySteps(version: 10)), push: false)
        let store = try LibraryStore(vaultRoot: root)
        let outbox = try SyncOutbox(database: store.database)

        // Legacy stuck note conflict + pending note
        let legacyNote = try outbox.enqueue(
            entityType: "note",
            entityKey: "NOTEOLD1",
            operation: "upsert",
            payloadJSON: #"{"itemType":"note","key":"NOTEOLD1","version":0,"note":"<p>old</p>"}"#
        )
        try outbox.markConflict(id: legacyNote.id, detail: #"{"statusCode":412,"entityType":"note","entityKey":"NOTEOLD1","remoteRawJSON":"Item does not exist"}"#)

        // Clean item 412 conflict (scalarConflicts=[] and tagConflicts=[])
        _ = try store.organize(id: itemKey, addCollections: [], removeCollections: [], addTags: ["ai-read"], removeTags: [])
        let pendingItem = try XCTUnwrap(try outbox.pending().first { $0.entityKey == itemKey })
        let staleToken = pendingItem.writeToken
        let conflictDetail = try String(
            decoding: SyncJSON.encoder().encode(ZoteroConflictPayload(
                statusCode: 412,
                entityType: "item",
                entityKey: itemKey,
                remoteRawJSON: #"{"key":"\#(itemKey)","version":15,"data":{"key":"\#(itemKey)","version":15,"tags":[]}}"#,
                scalarConflicts: []
            )),
            as: UTF8.self
        )
        try outbox.markConflict(id: pendingItem.id, detail: conflictDetail)
        try store.database.write { db in
            try db.execute(sql: "UPDATE items SET sync_state = 'conflict' WHERE zotero_key = ?", arguments: [itemKey])
        }

        // Real conflict with scalarConflicts non-empty must stay untouched
        let realConflict = try outbox.enqueue(
            entityType: "item",
            entityKey: "REALCONF",
            operation: "upsert",
            payloadJSON: #"{"version":4,"bodyJSON":"{\"key\":\"REALCONF\",\"version\":4}"}"#
        )
        let realDetail = try String(
            decoding: SyncJSON.encoder().encode(ZoteroConflictPayload(
                statusCode: 412,
                entityType: "item",
                entityKey: "REALCONF",
                remoteRawJSON: #"{"key":"REALCONF","version":9}"#,
                scalarConflicts: [ScalarConflict(field: "title", base: "A", local: "B", remote: "C", kept: "B", recorded: "C")]
            )),
            as: UTF8.self
        )
        try outbox.markConflict(id: realConflict.id, detail: realDetail)

        let transport = ScriptedHTTPTransport([
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "16"], text: #"{"successful":{"0":{"key":"\#(itemKey)","version":16}},"unchanged":{},"failed":{}}"#),
        ])
        let report = try await sync(root: root, transport: transport, pull: false)
        XCTAssertEqual(report.pushed, 1)
        XCTAssertTrue(report.conflicts.isEmpty)
        XCTAssertTrue(try outbox.pending().isEmpty)
        XCTAssertEqual(try outbox.conflicts().map(\.entityKey), ["REALCONF"])

        let request = try XCTUnwrap(transport.recorded().first)
        XCTAssertNil(request.header(ZoteroHTTP.ifUnmodifiedSinceVersion))
        let sentToken = try XCTUnwrap(request.header(ZoteroHTTP.writeTokenHeader))
        XCTAssertNotEqual(sentToken, staleToken)
        let sentBody = try XCTUnwrap((try JSONSerialization.jsonObject(with: request.body ?? Data()) as? [[String: Any]])?.first)
        XCTAssertEqual(sentBody["version"] as? Int, 15)

        // Verify applyPushSuccess updated items.version AND raw_zotero_json["version"]
        let rawAfter = try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT raw_zotero_json FROM items WHERE zotero_key = ?", arguments: [itemKey]) ?? ""
        }
        let parsedAfter = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rawAfter.utf8)) as? [String: Any])
        XCTAssertEqual(parsedAfter["version"] as? Int, 16)

        // Subsequent organize must emit version 16 in outbox payload
        _ = try store.organize(id: itemKey, addCollections: [], removeCollections: [], addTags: ["second-tag"], removeTags: [])
        let nextOutbox = try XCTUnwrap(try outbox.pending().first { $0.entityKey == itemKey })
        let nextObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((nextOutbox.payloadJSON ?? "").utf8)) as? [String: Any])
        XCTAssertEqual(nextObj["version"] as? Int, 16)
    }

    func testRetryAfterDoesNotBlockTheCaller() async throws {
        let root = try makeVault()
        let sleeper = RecordingSleeper()
        let transport = ScriptedHTTPTransport([
            .init(status: 429, headers: ["Retry-After": "9"]),
            .init(status: 304),
        ])
        let report = try await sync(root: root, transport: transport, push: false, sleeper: sleeper)
        XCTAssertEqual(sleeper.recorded(), [9])
        XCTAssertEqual(report.libraryVersion, 0)
        XCTAssertEqual(report.pulled.items, 0)
        XCTAssertEqual(transport.recorded().count, 2)
    }

    func testLinkHeaderPaginatesWithoutTotalResults() async throws {
        let first = #"[{"key":"READC2L3","version":1,"data":{"key":"READC2L3","name":"Reading","version":1}}]"#
        let second = #"[{"key":"METHD4K5","version":1,"data":{"key":"METHD4K5","name":"Methods","version":1}}]"#
        let transport = ScriptedHTTPTransport([
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "3"], text: "{}"),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "3", "Link": #"<https://zotero.test/users/42/collections?start=1>; rel="next""#], text: first),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "3", "Link": #"<https://zotero.test/users/42/collections?start=0>; rel="prev""#], text: second),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "3", "Total-Results": "0"], text: "[]"),
            .init(status: 200, headers: [ZoteroHTTP.lastModifiedVersion: "3"], text: #"{"collections":[],"items":[],"tags":[]}"#),
        ])
        let engine = ZoteroSyncEngine(
            auth: InMemoryPersonalKeyAuthProvider(userID: "42", apiKey: "test-api-key"),
            transport: transport,
            baseURL: URL(string: "https://zotero.test")!,
            pageSize: 1
        )
        let pulled = try await engine.pull(since: 0)
        XCTAssertEqual(pulled.collections.map(\.key), ["READC2L3", "METHD4K5"])
        XCTAssertTrue(transport.recorded().contains { $0.url.absoluteString.contains("start=1") })
    }

    func testSameFieldConflictIsReported() async throws {
        let root = try makeVault()
        _ = try await sync(root: root, transport: ScriptedHTTPTransport(fullLibrarySteps(version: 10)), push: false)
        let store = try LibraryStore(vaultRoot: root)
        try store.database.write { db in
            try db.execute(
                sql: "UPDATE items SET title = ?, sync_state = 'dirty', updated_at = ? WHERE zotero_key = ?",
                arguments: ["Local Title", Int64(1_600_000_000), itemKey]
            )
        }
        let remote = itemData(title: "Remote Title", version: 15, modified: "2024-06-01 00:00:00")
        let page = try jsonText([remote])
        let transport = ScriptedHTTPTransport([
            step(version: 15, text: "{}"),
            step(version: 15, text: "[]", total: 0),
            step(version: 15, text: page, total: 1),
            step(version: 15, text: #"{"collections":[],"items":[],"tags":[]}"#),
        ])
        let report = try await sync(root: root, transport: transport, push: false)
        XCTAssertFalse(report.conflicts.isEmpty)
        XCTAssertTrue(report.conflicts.contains { $0.entityKey == itemKey && $0.field == "title" })
        let title = try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT title FROM items WHERE zotero_key = ?", arguments: [itemKey])
        }
        XCTAssertEqual(title, "Remote Title")
        let state = try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT sync_state FROM items WHERE zotero_key = ?", arguments: [itemKey])
        }
        XCTAssertEqual(state, "conflict")
    }

    func testDryRunDoesNotWriteOrPost() async throws {
        let root = try makeVault()
        let transport = ScriptedHTTPTransport(fullLibrarySteps(version: 10))
        let report = try await sync(root: root, transport: transport, push: true, dryRun: true)
        XCTAssertEqual(report.pulled.items, 1)
        XCTAssertEqual(report.pushed, 0)
        let store = try LibraryStore(vaultRoot: root)
        let count = try store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items")
        }
        XCTAssertEqual(count, 0)
        XCTAssertFalse(transport.recorded().contains { $0.method == "POST" || $0.method == "DELETE" })
    }

    func testMissingCredentialsExitCodeIs3() async throws {
        let root = try makeVault()
        let auth = KeychainPersonalKeyAuthProvider(keychain: InMemoryKeychain())
        do {
            _ = try await ZoteroSyncCommandSupport.run(
                vaultRoot: root,
                pull: true,
                push: false,
                dryRun: true,
                auth: auth,
                transport: ScriptedHTTPTransport([])
            )
            XCTFail("expected missing credentials")
        } catch {
            XCTAssertEqual(ZoteroSyncExit.code(for: error), 3)
            XCTAssertEqual(ZoteroSyncExit.code(for: ZoteroSyncError.unexpectedStatus(403, "forbidden")), 3)
            XCTAssertEqual(ZoteroSyncExit.code(for: URLError(.notConnectedToInternet)), 5)
            XCTAssertEqual(ZoteroSyncExit.code(for: LibraryError.vaultNotFound(root.path)), 4)
            XCTAssertEqual(ZoteroSyncExit.code(for: ZoteroSyncUsageError(message: "usage")), 2)
        }
    }

    func testSmokeVaultRenamesCopiedItem() async throws {
        let source = URL(fileURLWithPath: "/Volumes/Data/DevelopProject/Quillore/.build/m1-smoke-vault", isDirectory: true)
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw XCTSkip("m1 smoke vault is not present")
        }
        let destination = URL(fileURLWithPath: "/Volumes/Data/DevelopProject/Quillore/.build/sync-smoke-vault", isDirectory: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: source, to: destination)
        let before = try symlinkTargets(destination).count
        let store = try LibraryStore(vaultRoot: destination)
        let version = try store.zoteroLibraryVersion()
        let key = "2GFFIU6F"
        let data: [String: Any] = [
            "key": key,
            "version": version + 1,
            "data": [
                "key": key,
                "version": version + 1,
                "itemType": "preprint",
                "title": "Renamed Smoke Paper",
                "date": "2023",
                "dateModified": "2024-06-01 00:00:00",
                "creators": [["creatorType": "author", "firstName": "Song", "lastName": "Tang"]],
                "collections": ["5FNV4PA8", "7XQS6JT3"],
            ] as [String: Any],
        ]
        let page = jsonText([data])
        let transport = ScriptedHTTPTransport([
            step(version: version + 1, text: #"{"\#(key)":\#(version + 1)}"#),
            step(version: version + 1, text: "[]", total: 0),
            step(version: version + 1, text: page, total: 1),
            step(version: version + 1, text: #"{"collections":[],"items":[],"tags":[]}"#),
        ])
        _ = try await sync(root: destination, transport: transport, push: false)
        let folder = try XCTUnwrap(try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [key])
        })
        let after = try symlinkTargets(destination).count
        XCTAssertEqual(folder, "library/2023_Tang_Renamed Smoke Paper [\(key)]")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("library/2023_Tang_Source-Free Domain Adaptation with Frozen Multim [\(key)]").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent(folder).path))
        let links = try symlinkTargets(destination)
        XCTAssertTrue(links.contains { $0.contains("Renamed Smoke Paper") })
        XCTAssertGreaterThan(before, 0)
        XCTAssertGreaterThan(after, 0)
        print("SMOKE symlinks \(before) -> \(after) folder \(folder)")
    }

    private let itemKey = "8WZPBSM7"

    private func makeVault() throws -> URL {
        let root = try SyncTestDirectory.make()
        roots.append(root)
        try VaultLayout(root: root).prepare()
        return root
    }

    private func sync(
        root: URL,
        transport: ScriptedHTTPTransport,
        pull: Bool = true,
        push: Bool = true,
        dryRun: Bool = false,
        sleeper: any RetrySleeper = ImmediateRetrySleeper(),
        pushBatchSize: Int = 50
    ) async throws -> ZoteroSyncReport {
        try await ZoteroSyncCommandSupport.run(
            vaultRoot: root,
            pull: pull,
            push: push,
            dryRun: dryRun,
            auth: InMemoryPersonalKeyAuthProvider(userID: "42", apiKey: "test-api-key"),
            transport: transport,
            sleeper: sleeper,
            baseURL: URL(string: "https://zotero.test")!,
            pushBatchSize: pushBatchSize
        )
    }

    private func fullLibrarySteps(version: Int) -> [ScriptedHTTPTransport.Step] {
        let collections = [
            collection(key: "READC2L3", name: "Reading", parent: false, version: 1),
            collection(key: "METHD4K5", name: "Methods", parent: "READC2L3", version: 1),
        ]
        let objects = [
            itemData(title: "Tent: Test-Time Training", version: 4),
            attachment(key: "PDFATTK2", filename: "original.pdf", linkMode: "imported_file", contentType: "application/pdf", title: "Main PDF", url: nil, md5: "abc123abc123abc123abc123abc123ab", dateAdded: "2020-01-01 00:00:00"),
            attachment(key: "PDFAPPX3", filename: "appendix.pdf", linkMode: "imported_file", contentType: "application/pdf", title: "Appendix", url: nil, md5: nil, dateAdded: "2021-01-01 00:00:00"),
            attachment(key: "LINKURL4", filename: nil, linkMode: "linked_url", contentType: "text/html", title: "Publisher page", url: "https://example.com/paper", md5: nil, dateAdded: "2021-02-01 00:00:00"),
            note(key: "NTFIRST2", html: "<p>First <strong>note</strong></p>", added: "2021-03-01 00:00:00"),
            note(key: "NTSECND3", html: "<p>Second note</p>", added: "2021-04-01 00:00:00"),
            annotation(),
        ]
        return [
            step(version: version, text: #"{"\#(itemKey)":\#(version)}"#),
            step(version: version, text: jsonText(collections), total: collections.count),
            step(version: version, text: jsonText(objects), total: objects.count),
            step(version: version, text: #"{"collections":[],"items":[],"tags":[]}"#),
        ]
    }

    private func collection(key: String, name: String, parent: Any, version: Int) -> [String: Any] {
        [
            "key": key,
            "version": version,
            "data": [
                "key": key,
                "version": version,
                "name": name,
                "parentCollection": parent,
            ] as [String: Any],
        ]
    }

    private func itemData(title: String, version: Int, modified: String = "2021-05-01 00:00:00") -> [String: Any] {
        [
            "key": itemKey,
            "version": version,
            "data": [
                "key": itemKey,
                "version": version,
                "itemType": "journalArticle",
                "title": title,
                "date": "2021",
                "dateModified": modified,
                "DOI": "10.0000/tent",
                "abstractNote": "A short abstract",
                "creators": [["creatorType": "author", "firstName": "Ada", "lastName": "Wang"]],
                "collections": ["READC2L3", "METHD4K5"],
                "tags": [["tag": "ml", "type": 0], ["tag": "vision", "type": 1]],
            ] as [String: Any],
        ]
    }

    private func attachment(
        key: String,
        filename: String?,
        linkMode: String,
        contentType: String,
        title: String,
        url: String?,
        md5: String?,
        dateAdded: String
    ) -> [String: Any] {
        var data: [String: Any] = [
            "key": key,
            "version": 2,
            "itemType": "attachment",
            "parentItem": itemKey,
            "linkMode": linkMode,
            "contentType": contentType,
            "title": title,
            "dateAdded": dateAdded,
        ]
        if let filename { data["filename"] = filename }
        if let url { data["url"] = url }
        if let md5 { data["md5"] = md5 }
        return ["key": key, "version": 2, "data": data]
    }

    private func note(key: String, html: String, added: String) -> [String: Any] {
        [
            "key": key,
            "version": 2,
            "data": [
                "key": key,
                "version": 2,
                "itemType": "note",
                "parentItem": itemKey,
                "note": html,
                "dateAdded": added,
                "dateModified": added,
            ] as [String: Any],
        ]
    }

    private func annotation() -> [String: Any] {
        [
            "key": "HLIGHT82",
            "version": 2,
            "data": [
                "key": "HLIGHT82",
                "version": 2,
                "itemType": "annotation",
                "parentItem": "PDFATTK2",
                "annotationType": "highlight",
                "annotationText": "quoted",
                "annotationComment": "remember",
                "annotationColor": "#ffd400",
                "annotationPosition": #"{"pageIndex":1,"rects":[[1,2,3,4]]}"#,
            ] as [String: Any],
        ]
    }

    private func step(version: Int, text: String, total: Int? = nil) -> ScriptedHTTPTransport.Step {
        var headers = [ZoteroHTTP.lastModifiedVersion: String(version)]
        if let total {
            headers["Total-Results"] = String(total)
        }
        return .init(status: 200, headers: headers, text: text)
    }

    private func jsonText(_ object: Any) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object)
        return String(decoding: data, as: UTF8.self)
    }

    private func symlinkTargets(_ root: URL) throws -> [String] {
        var found: [String] = []
        func walk(_ url: URL) throws {
            let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            for child in children {
                if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: child.path) {
                    found.append(target)
                    continue
                }
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: child.path, isDirectory: &isDirectory), isDirectory.boolValue {
                    try walk(child)
                }
            }
        }
        try walk(root.appendingPathComponent("collections"))
        return found.sorted()
    }

    private func modificationDate(_ url: URL) throws -> Date {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
    }
}
