import Foundation
import GRDB
import Testing
@testable import QuilloreCore

@Suite("HTML entities and venue fallback")
struct HTMLEntitiesAndVenueTests {
    @Test func htmlEntitiesDecodeNamedDecimalHexAndEdgeCases() {
        #expect(
            HTMLEntities.decode("DUET: Uncertainty-aware Exploration &amp; Exploitation")
                == "DUET: Uncertainty-aware Exploration & Exploitation"
        )
        #expect(
            HTMLEntities.decode("&lt;a&gt; &quot;b&quot; &apos;c&apos; &#39;d&#39; e&nbsp;f")
                == "<a> \"b\" 'c' 'd' e f"
        )
        #expect(HTMLEntities.decode("A &#8211; B &#x2014; C &#x3f; &#X3F;") == "A – B — C ? ?")
        #expect(HTMLEntities.decode("A & B &amp; C") == "A & B & C")
        #expect(HTMLEntities.decode("Keep &unknown; and &#0; and &#xD800;") == "Keep &unknown; and &#0; and &#xD800;")
        #expect(HTMLEntities.nonEmptyDecoded("  &nbsp;  ") == nil)
        #expect(HTMLEntities.nonEmptyDecoded("  ACL &amp; EMNLP  ") == "ACL & EMNLP")
    }

    @Test func venueFallbackOrderSkipsBlankAndDecodesEntities() {
        #expect(
            ZoteroVenue.extract(from: [
                "publicationTitle": "   ",
                "proceedingsTitle": "&nbsp;",
                "conferenceName": "",
                "repository": "",
                "bookTitle": "",
                "websiteTitle": "",
                "publisher": "Association for Computational Linguistics &amp; Friends",
                "institution": "Ignored Institution",
                "university": "Ignored University",
            ]) == "Association for Computational Linguistics & Friends"
        )

        let orderedKeys = [
            "publicationTitle",
            "proceedingsTitle",
            "conferenceName",
            "repository",
            "bookTitle",
            "websiteTitle",
            "publisher",
            "institution",
            "university",
        ]
        for (index, key) in orderedKeys.enumerated() {
            var fields: [String: String] = [:]
            for remaining in orderedKeys[index...] {
                fields[remaining] = "value-\(remaining)"
            }
            #expect(ZoteroVenue.extract(from: fields) == "value-\(key)")
        }
    }

    @Test func pullAppliesHTMLEntityDecodingAndPublisherVenueFallback() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-pull-fidelity-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(vaultRoot: root)
        let raw = """
        {
          "key": "ACLITEM1",
          "version": 1,
          "data": {
            "key": "ACLITEM1",
            "version": 1,
            "itemType": "conferencePaper",
            "title": "DUET: Uncertainty-aware Exploration &amp; Exploitation",
            "creators": [{"creatorType": "author", "firstName": "Ada", "lastName": "Lovelace"}],
            "date": "2024",
            "proceedingsTitle": "   ",
            "publisher": "Association for Computational Linguistics",
            "abstractNote": "Theory &amp; Practice &#39;24"
          }
        }
        """
        let pull = ZoteroPullResult(
            libraryVersion: 1,
            notModified: false,
            collections: [],
            items: [ZoteroFetchedObject(key: "ACLITEM1", version: 1, rawJSON: raw)],
            deletedCollections: [],
            deletedItems: [],
            deletedTags: []
        )
        let outcome = try store.applyZoteroPull(pull, now: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(outcome.items == 1)

        let row = try #require(try store.database.read { db in
            try Row.fetchOne(db, sql: "SELECT title, venue, abstract FROM items WHERE zotero_key = 'ACLITEM1'")
        })
        #expect(row["title"] as String == "DUET: Uncertainty-aware Exploration & Exploitation")
        #expect(row["venue"] as String? == "Association for Computational Linguistics")
        #expect(row["abstract"] as String? == "Theory & Practice '24")
    }

    @Test func ingestArchiverDecodesTitleAndFallsBackToBookTitleOrPublisher() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-ingest-fidelity-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try LibraryStore(vaultRoot: root)

        let item = ZoteroItemData(
            key: "",
            itemType: "bookSection",
            title: "Analysis &amp; Synthesis &#39;25",
            creators: [ZoteroCreator(creatorType: "author", firstName: "Grace", lastName: "Hopper")],
            fields: [
                "date": "2025",
                "bookTitle": "Advances in Compilers &amp; Systems",
                "publisher": "ACM",
                "abstractNote": "Less &lt; More",
            ]
        )
        let candidate = IngestCandidate(
            zoteroKey: "INGEST01",
            itemData: item,
            pdf: nil,
            identifiers: .init(),
            provenance: IngestProvenance(source: .crossref, redirected: false, chain: ["crossref"])
        )
        let archiver = IngestArchiver(vaultRoot: root)
        let result = try archiver.archive(candidate, localPDF: nil, collections: [], tags: [], options: .init())
        #expect(result.title == "Analysis & Synthesis '25")

        let row = try #require(try LibraryStore(vaultRoot: root).database.read { db in
            try Row.fetchOne(db, sql: "SELECT title, venue, abstract FROM items WHERE zotero_key = ?", arguments: [result.key])
        })
        #expect(row["title"] as String == "Analysis & Synthesis '25")
        #expect(row["venue"] as String? == "Advances in Compilers & Systems")
        #expect(row["abstract"] as String? == "Less < More")
    }

    @Test func zoteroSyncEngineOverlayDecodesEntitiesAndUsesPublisherVenueFallback() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-engine-overlay-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let outbox = try SyncOutbox(databaseURL: root.appendingPathComponent("sync.sqlite"))
        let base = ItemFieldSnapshot(
            title: "DUET: Exploration & Exploitation",
            year: "2024",
            doi: nil,
            venue: "Association for Computational Linguistics",
            tags: ["rl"],
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let local = ItemFieldSnapshot(
            title: "DUET: Exploration & Exploitation",
            year: "2024",
            doi: nil,
            venue: "Association for Computational Linguistics",
            tags: ["rl", "local-tag"],
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_100)
        )
        let body = #"{"key":"DUET1234","version":1,"itemType":"conferencePaper","title":"DUET: Exploration & Exploitation","tags":[{"tag":"rl","type":0},{"tag":"local-tag","type":0}]}"#
        let payload = OutboxMutationPayload(version: 1, bodyJSON: body, base: base, local: local)
        let payloadJSON = String(decoding: try SyncJSON.encoder().encode(payload), as: UTF8.self)
        _ = try outbox.enqueue(
            entityType: "item",
            entityKey: "DUET1234",
            operation: "upsert",
            payloadJSON: payloadJSON,
            writeToken: String(repeating: "a", count: 32)
        )

        let remoteGet = """
        {
          "key": "DUET1234",
          "version": 2,
          "data": {
            "key": "DUET1234",
            "version": 2,
            "itemType": "conferencePaper",
            "title": "DUET: Exploration &amp; Exploitation",
            "date": "2024",
            "proceedingsTitle": "",
            "publisher": "Association for Computational Linguistics",
            "tags": [{"tag": "rl", "type": 0}, {"tag": "remote-tag", "type": 0}],
            "dateModified": "2024-01-01T00:00:00Z"
          }
        }
        """
        let transport = ScriptedHTTPTransport([
            .init(status: 412, text: ""),
            .init(status: 200, text: remoteGet),
            .init(status: 200, text: #"{"successful":{"0":{"key":"DUET1234","version":3}},"unchanged":{},"failed":{}}"#),
        ])
        let engine = ZoteroSyncEngine(
            auth: InMemoryPersonalKeyAuthProvider(userID: "42", apiKey: "test-key"),
            transport: transport,
            sleeper: ImmediateRetrySleeper(),
            clock: FixedSyncClock(instant: Date(timeIntervalSince1970: 1_700_000_200)),
            baseURL: URL(string: "https://zotero.test")!
        )
        let report = try await engine.push(outbox: outbox)
        #expect(report.sent.count == 1)
        #expect(report.conflicts.isEmpty)
        let retryBody = try #require(transport.recorded().last?.body)
        let retryArray = try #require(try JSONSerialization.jsonObject(with: retryBody) as? [[String: Any]])
        let first = try #require(retryArray.first)
        #expect(first["title"] as? String == "DUET: Exploration & Exploitation")
    }
}
