import Foundation
import Testing
@testable import QuilloreCore

struct ArxivParseCase: Sendable {
    var raw: String
    var id: String
    var version: String?
}

struct DOIParseCase: Sendable {
    var raw: String
    var doi: String
}

@Test(arguments: [
    ArxivParseCase(raw: "2006.10726", id: "2006.10726", version: nil),
    ArxivParseCase(raw: "  2006.10726v2  ", id: "2006.10726", version: "v2"),
    ArxivParseCase(raw: "2006.10726V2", id: "2006.10726", version: "v2"),
    ArxivParseCase(raw: "2006.1072", id: "2006.1072", version: nil),
    ArxivParseCase(raw: "arXiv:2006.10726", id: "2006.10726", version: nil),
    ArxivParseCase(raw: "arxiv: 2006.10726v3", id: "2006.10726", version: "v3"),
    ArxivParseCase(raw: "hep-th/9901001", id: "hep-th/9901001", version: nil),
    ArxivParseCase(raw: "hep-th/9901001v1", id: "hep-th/9901001", version: "v1"),
    ArxivParseCase(raw: "cond-mat.stat-mech/9901001", id: "cond-mat.stat-mech/9901001", version: nil),
    ArxivParseCase(raw: "arXiv:math.AG/0601001", id: "math.AG/0601001", version: nil),
    ArxivParseCase(raw: "https://arxiv.org/abs/2006.10726", id: "2006.10726", version: nil),
    ArxivParseCase(raw: "https://arxiv.org/abs/2006.10726?context=cs", id: "2006.10726", version: nil),
    ArxivParseCase(raw: "https://arxiv.org/abs/2006.10726#title", id: "2006.10726", version: nil),
    ArxivParseCase(raw: "https://export.arxiv.org/pdf/2006.10726v2.pdf", id: "2006.10726", version: "v2"),
    ArxivParseCase(raw: "https://ar5iv.labs.arxiv.org/html/2006.10726v1", id: "2006.10726", version: "v1"),
    ArxivParseCase(raw: "https://arxiv.org/pdf/hep-th/9901001v1.pdf", id: "hep-th/9901001", version: "v1"),
    ArxivParseCase(raw: "https://arxiv.org/abs/hep-th/9901001", id: "hep-th/9901001", version: nil),
    ArxivParseCase(raw: "arxiv.org/abs/2006.10726", id: "2006.10726", version: nil),
    ArxivParseCase(raw: "10.48550/arXiv.2006.10726", id: "2006.10726", version: nil),
    ArxivParseCase(raw: "10.48550/arXiv.2006.10726v2", id: "2006.10726", version: "v2"),
    ArxivParseCase(raw: "https://doi.org/10.48550/arXiv.1706.03762v5", id: "1706.03762", version: "v5"),
    ArxivParseCase(raw: "https://dx.doi.org/10.48550/arxiv.hep-th/9901001", id: "hep-th/9901001", version: nil),
])
func ingestParsesArxiv(_ sample: ArxivParseCase) throws {
    let source = try IngestSource.parse(sample.raw)
    guard case .arxiv(let id, let version) = source else {
        Issue.record("expected arXiv, got \(source)")
        return
    }
    #expect(id == sample.id)
    #expect(version == sample.version)
}

@Test(arguments: [
    DOIParseCase(raw: "10.1038/nature14539", doi: "10.1038/nature14539"),
    DOIParseCase(raw: "doi:10.1038/nature14539", doi: "10.1038/nature14539"),
    DOIParseCase(raw: "DOI: 10.1000/xyz.", doi: "10.1000/xyz"),
    DOIParseCase(raw: "https://doi.org/10.1038/nature14539", doi: "10.1038/nature14539"),
    DOIParseCase(raw: "https://dx.doi.org/10.1038/nature14539", doi: "10.1038/nature14539"),
    DOIParseCase(raw: "https://www.doi.org/10.1038/nature14539", doi: "10.1038/nature14539"),
    DOIParseCase(raw: "https://doi.org/10.1038%2Fnature14539", doi: "10.1038/nature14539"),
    DOIParseCase(raw: "doi.org/10.5555/highwire", doi: "10.5555/highwire"),
])
func ingestParsesDOI(_ sample: DOIParseCase) throws {
    let source = try IngestSource.parse(sample.raw)
    guard case .doi(let doi) = source else {
        Issue.record("expected DOI, got \(source)")
        return
    }
    #expect(doi == sample.doi)
}

@Test func ingestParsesGenericURLAndRejectsUnknownText() throws {
    let source = try IngestSource.parse("https://example.com/papers/1")
    guard case .url(let url) = source else {
        Issue.record("expected URL")
        return
    }
    #expect(url.absoluteString == "https://example.com/papers/1")

    let mirror = try IngestSource.parse("https://notarxiv.org/abs/2006.10726")
    guard case .url(let mirrorURL) = mirror else {
        Issue.record("expected a plain URL")
        return
    }
    #expect(mirrorURL.host == "notarxiv.org")

    #expect(throws: IngestError.unrecognizedInput("hello")) {
        try IngestSource.parse("hello")
    }
    #expect(throws: IngestError.unrecognizedInput("   ")) {
        try IngestSource.parse("   ")
    }
    #expect(throws: IngestError.unrecognizedInput("arxiv:not-an-id")) {
        try IngestSource.parse("arxiv:not-an-id")
    }
    #expect(throws: IngestError.unrecognizedInput("doi:nope")) {
        try IngestSource.parse("doi:nope")
    }
    #expect(throws: IngestError.unrecognizedInput("10.1038")) {
        try IngestSource.parse("10.1038")
    }
    #expect(throws: IngestError.unrecognizedInput("2006.107263")) {
        try IngestSource.parse("2006.107263")
    }
    #expect(throws: IngestError.unrecognizedInput("ftp://example.com/a.pdf")) {
        try IngestSource.parse("ftp://example.com/a.pdf")
    }
    #expect(throws: IngestError.unrecognizedInput("http://")) {
        try IngestSource.parse("http://")
    }
}

@Test func ingestParsesLocalPDFAndRejectsOtherPaths() throws {
    let directory = try ingestTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let pdf = directory.appendingPathComponent("paper.pdf")
    try Data("%PDF-1.4\n".utf8).write(to: pdf)
    let parsed = try IngestSource.parse(pdf.path)
    guard case .localPDF(let url) = parsed else {
        Issue.record("expected a local PDF")
        return
    }
    #expect(url.path == pdf.standardizedFileURL.path)

    let renamed = directory.appendingPathComponent("renamed.bin")
    try Data("%PDF-1.7\n".utf8).write(to: renamed)
    let renamedSource = try IngestSource.parse(renamed.path)
    guard case .localPDF = renamedSource else {
        Issue.record("magic bytes should count as a PDF")
        return
    }

    let notes = directory.appendingPathComponent("notes.txt")
    try Data("hello".utf8).write(to: notes)
    #expect(throws: IngestError.notAPDF(notes.standardizedFileURL.path)) {
        try IngestSource.parse(notes.path)
    }

    let fake = directory.appendingPathComponent("fake.pdf")
    try Data("not a pdf".utf8).write(to: fake)
    #expect(throws: IngestError.notAPDF(fake.standardizedFileURL.path)) {
        try IngestSource.parse(fake.path)
    }

    #expect(throws: IngestError.notAPDF(directory.standardizedFileURL.path)) {
        try IngestSource.parse(directory.path)
    }

    let missing = directory.appendingPathComponent("missing.pdf")
    #expect(throws: IngestError.fileNotFound(missing.standardizedFileURL.path)) {
        try IngestSource.parse(missing.path)
    }

    let homeName = "quillore-ingest-missing-\(UUID().uuidString).pdf"
    let expanded = URL(fileURLWithPath: (NSHomeDirectory() as NSString).appendingPathComponent(homeName)).standardizedFileURL.path
    #expect(throws: IngestError.fileNotFound(expanded)) {
        try IngestSource.parse("~/\(homeName)")
    }
}

@Test func ingestEmbeddedIdentifiersSkipReferenceDOIs() {
    let pages = [
        "Title\nReferences\n10.1111/hidden.reference\n",
        "Body 10.5555/second.page remains.\n",
        "References\n10.9999/third.page\n",
    ]
    let identity = IngestPDFText.identity(pages: pages)
    #expect(identity.arxiv == nil)
    #expect(identity.doi == "10.5555/second.page")

    let arxiv = IngestPDFText.identity(pages: [
        "arXiv:1706.03762v5 [cs.CL]\nDOI 10.48550/arXiv.1706.03762\n",
        "10.9999/later.page",
    ])
    #expect(arxiv.arxiv?.id == "1706.03762")
    #expect(arxiv.arxiv?.version == "v5")
    #expect(arxiv.doi == nil)
}

@Test func ingestPDFTextExtractsAbstract() {
    let aclPage = """
    Sample Paper Title
    Alice Smith, Bob Jones
    Abstract
    [Success rate (%)]
    We propose a continual documenta-
    tion adaptation framework for tool-using agents. It balances stability and adaptation across evolving APIs.
    1 Introduction
    Large language models are widely used.
    """
    #expect(
        IngestPDFText.abstract(pages: [aclPage])
            == "We propose a continual documentation adaptation framework for tool-using agents. It balances stability and adaptation across evolving APIs."
    )

    let ieeePage = """
    Journal Paper Title
    Abstract—This paper introduces an efﬁcient source-free adaptation method for visual recognition under domain shift.
    Index Terms—Domain adaptation, test-time training.
    """
    #expect(
        IngestPDFText.abstract(pages: [ieeePage])
            == "This paper introduces an efficient source-free adaptation method for visual recognition under domain shift."
    )
}
