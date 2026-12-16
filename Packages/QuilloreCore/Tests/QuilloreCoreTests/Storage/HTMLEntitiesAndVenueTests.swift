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
}
