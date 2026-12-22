import Foundation
import Testing
import QuilloreCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["QUILLORE_INGEST_LIVE"] == "1"))
func ingestLiveArxivAndNatureDOI() async throws {
    let transport = URLSessionHTTPTransport(timeout: 30, resourceTimeout: 60, hostValidator: .live)
    let service = IngestService(
        transport: transport,
        sleeper: TaskRetrySleeper(),
        options: IngestOptions(timeout: 30, maxAttempts: 3)
    )
    let arxiv = try await service.fetch("2006.10726")
    let nature = try await service.fetch("10.1038/nature14539")
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let arxivJSON = String(decoding: try encoder.encode(arxiv), as: UTF8.self)
    let natureJSON = String(decoding: try encoder.encode(nature), as: UTF8.self)
    print("QUILLORE_INGEST_LIVE arxiv\n\(arxivJSON)")
    print("QUILLORE_INGEST_LIVE nature\n\(natureJSON)")

    #expect(arxiv.itemData.itemType == "preprint")
    #expect(arxiv.itemData.title.localizedCaseInsensitiveContains("Entropy Minimization"))
    #expect(arxiv.itemData.archiveID == "arXiv:2006.10726")
    #expect(arxiv.identifiers.arxivId == "2006.10726")
    #expect(!arxiv.itemData.creators.isEmpty)
    guard case .remote(let pdf) = arxiv.pdf else {
        Issue.record("expected an arXiv PDF")
        return
    }
    #expect(pdf.host == "arxiv.org")

    #expect(nature.itemData.itemType == "journalArticle")
    #expect(nature.itemData.title.localizedCaseInsensitiveContains("Deep learning"))
    #expect(nature.itemData.DOI?.lowercased() == "10.1038/nature14539")
    #expect(nature.itemData.publicationTitle?.localizedCaseInsensitiveContains("Nature") == true)
    #expect(!nature.itemData.creators.isEmpty)
}
