import Foundation
import Testing
@testable import QuilloreCore

@Suite("QuilloreDeepLink")
struct QuilloreDeepLinkTests {
    @Test("Open link round-trips with full options")
    func openRoundTrip() {
        let link = QuilloreDeepLink.open(
            itemKey: "RQ9PIQ55",
            page: 12,
            tab: .read,
            noteKey: "NOTE1234",
            annotationKey: "ANN56789",
            newWindow: true
        )
        #expect(
            link.urlString
                == "quillore://open?item=RQ9PIQ55&page=12&tab=read&note=NOTE1234&annotation=ANN56789&window=new"
        )
        #expect(QuilloreDeepLink(url: link.url) == link)
    }

    @Test("Open link accepts minimal item parameter and ignores invalid page")
    func openMinimalAndEdgeCases() {
        let minimal = QuilloreDeepLink(string: "quillore://open?item=ABC12345")
        #expect(minimal == .open(itemKey: "ABC12345"))

        let invalidPage = QuilloreDeepLink(string: "quillore://open?item=ABC12345&page=0&tab=notes")
        #expect(invalidPage == .open(itemKey: "ABC12345", page: nil, tab: .notes))

        let pathShorthand = QuilloreDeepLink(string: "quillore://open/ABC12345?page=3")
        #expect(pathShorthand == .open(itemKey: "ABC12345", page: 3))
    }

    @Test("Search link round-trips with Unicode query and filters")
    func searchRoundTrip() {
        let link = QuilloreDeepLink.search(
            query: "多轮工具调用 calibration",
            mode: .hybrid,
            collection: "COL001",
            tag: "ai-read"
        )
        let parsed = QuilloreDeepLink(url: link.url)
        #expect(parsed == link)
    }

    @Test("Rejects non-quillore schemes, app assets, and missing required params")
    func rejectsInvalidURLs() {
        #expect(QuilloreDeepLink(string: "https://example.com/open?item=ABC") == nil)
        #expect(QuilloreDeepLink(string: "quillore://app/index.html") == nil)
        #expect(QuilloreDeepLink(string: "quillore://open") == nil)
        #expect(QuilloreDeepLink(string: "quillore://search?mode=hybrid") == nil)
    }

    @Test("Bridge payload encodes open and search routes")
    func bridgePayloadEncoding() {
        let openPayload = QuilloreDeepLink.open(itemKey: "K1", page: 5, tab: .read, newWindow: true).bridgePayload()
        #expect(openPayload["action"] as? String == "open")
        #expect(openPayload["itemKey"] as? String == "K1")
        #expect(openPayload["page"] as? Int == 5)
        #expect(openPayload["tab"] as? String == "read")
        #expect(openPayload["newWindow"] as? Bool == true)

        let searchPayload = QuilloreDeepLink.search(query: "test", mode: .semantic).bridgePayload()
        #expect(searchPayload["action"] as? String == "search")
        #expect(searchPayload["query"] as? String == "test")
        #expect(searchPayload["mode"] as? String == "semantic")

        let ingestLink = QuilloreDeepLink(string: "quillore://ingest?source=2501.02497&col=COL01&tags=ai,agent")
        #expect(ingestLink == .ingest(source: "2501.02497", collection: "COL01", tags: ["ai", "agent"]))
        let ingestRoundTrip = QuilloreDeepLink(url: ingestLink!.url)
        #expect(ingestRoundTrip == ingestLink)
        let ingestPayload = ingestLink!.bridgePayload()
        #expect(ingestPayload["action"] as? String == "ingest")
        #expect(ingestPayload["source"] as? String == "2501.02497")
        #expect(ingestPayload["collection"] as? String == "COL01")
        #expect(ingestPayload["tags"] as? [String] == ["ai", "agent"])
    }
}
