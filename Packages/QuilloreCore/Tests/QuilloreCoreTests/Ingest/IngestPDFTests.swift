import AppKit
import Foundation
import PDFKit
import Testing
@testable import QuilloreCore

@Test func ingestPDFFindsArxivAndIgnoresLaterReferences() async throws {
    let url = try ingestMakePDF(pages: [
        "Attention Is All You Need\narXiv:1706.03762v5 [cs.CL]\n",
        "The model uses attention throughout.\n",
        "References\n10.9999/should.not.win\n",
    ])
    defer { try? FileManager.default.removeItem(at: url) }
    let atom = """
    <?xml version="1.0" encoding="UTF-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom" xmlns:arxiv="http://arxiv.org/schemas/atom">
      <entry>
        <id>http://arxiv.org/abs/1706.03762v5</id>
        <published>2017-06-12T00:00:00Z</published>
        <title>Attention Is All You Need</title>
        <summary>Transformers.</summary>
        <author><name>Ashish Vaswani</name></author>
        <arxiv:primary_category term="cs.CL"/>
      </entry>
    </feed>
    """
    let transport = IngestRouter([IngestRoute("export.arxiv.org", text: atom)])
    let candidate = try await ingestService(transport).fetch(url.path)
    #expect(candidate.itemData.itemType == "preprint")
    #expect(candidate.itemData.title == "Attention Is All You Need")
    #expect(candidate.identifiers.arxivId == "1706.03762")
    #expect(candidate.identifiers.doi == "10.48550/arXiv.1706.03762")
    #expect(candidate.provenance.chain == ["pdf", "arxiv"])
    #expect(candidate.provenance.redirected == true)
    guard case .local(let pdf) = candidate.pdf else {
        Issue.record("local PDF should stay the file source")
        return
    }
    #expect(pdf.path == url.standardizedFileURL.path)
    #expect(!transport.recorded().contains { $0.url.absoluteString.contains("crossref") })
}

@Test func ingestPDFUsesPageTwoDOIAndSkipsReferenceDOIs() async throws {
    let url = try ingestMakePDF(pages: [
        "A Short Technical Note\nReferences\n10.1111/hidden.reference\n",
        "Supplementary identifier 10.5555/second.page is the paper.\n",
        "References\n10.9999/third.page\n",
    ])
    defer { try? FileManager.default.removeItem(at: url) }
    let crossref = """
    {"status":"ok","message":{"DOI":"10.5555/second.page","type":"journal-article","title":["From The Second Page"],"author":[{"given":"Ada","family":"Lovelace"}],"container-title":["Notes"],"issued":{"date-parts":[[2020]]}}}
    """
    let transport = IngestRouter([IngestRoute("api.crossref.org", text: crossref)])
    let candidate = try await ingestService(transport).fetch(url.path)
    #expect(candidate.itemData.title == "From The Second Page")
    #expect(candidate.identifiers.doi == "10.5555/second.page")
    #expect(candidate.provenance.chain == ["pdf", "crossref"])
    #expect(candidate.provenance.redirected == true)
    guard case .local = candidate.pdf else {
        Issue.record("expected the local PDF")
        return
    }
    let requested = transport.recorded().map(\.url.absoluteString).joined(separator: " ")
    #expect(!requested.contains("10.1111"))
    #expect(!requested.contains("10.9999"))
    #expect(requested.contains("10.5555"))
}

@Test func ingestPDFWithoutIdentifiersNeedsReview() async throws {
    let attributed = try ingestMakePDF(
        pages: ["Running header for the paper\nAttention Is All You Need\n"],
        sizes: [9, 28],
        title: "Untitled",
        author: "Ada Lovelace; Grace Hopper"
    )
    defer { try? FileManager.default.removeItem(at: attributed) }
    let transport = IngestRouter([])
    let candidate = try await ingestService(transport).fetch(attributed.path)
    #expect(candidate.itemData.itemType == "document")
    #expect(candidate.needsReview == true)
    #expect(candidate.provenance.source == .pdf)
    #expect(candidate.provenance.redirected == false)
    #expect(candidate.itemData.title == "Attention Is All You Need")
    #expect(candidate.warnings.contains { $0.contains("largest text line") })
    #expect(candidate.itemData.creators.map(\.lastName) == ["Lovelace", "Hopper"])
    #expect(transport.recorded().isEmpty)

    let titled = try ingestMakePDF(
        pages: ["This Drawn Line Should Lose\n"],
        sizes: [36],
        title: "Attribute Title",
        author: "Ada Lovelace"
    )
    defer { try? FileManager.default.removeItem(at: titled) }
    let fromAttribute = try await ingestService(IngestRouter([])).fetch(titled.path)
    #expect(fromAttribute.itemData.title == "Attribute Title")
    #expect(fromAttribute.itemData.creators.map(\.lastName) == ["Lovelace"])
    #expect(!fromAttribute.warnings.contains { $0.contains("largest text line") })
}

@Test func ingestRemotePDFRedirectsWhenItContainsAnArxivID() async throws {
    let url = try ingestMakePDF(pages: ["Denoising Diffusion Probabilistic Models\narXiv:2006.10726v2 [cs.LG]\n"])
    defer { try? FileManager.default.removeItem(at: url) }
    let bytes = try Data(contentsOf: url)
    let atom = """
    <?xml version="1.0" encoding="UTF-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom"><entry>
      <id>http://arxiv.org/abs/2006.10726v2</id>
      <published>2020-06-18T00:00:00Z</published>
      <title>Denoising Diffusion Probabilistic Models</title>
      <summary>Diffusion.</summary>
      <author><name>Jonathan Ho</name></author>
    </entry></feed>
    """
    let transport = IngestRouter([
        IngestRoute("files.example", status: 200, headers: ["Content-Type": "application/pdf"], body: bytes),
        IngestRoute("export.arxiv.org", text: atom),
    ])
    let candidate = try await ingestService(transport).fetch("https://files.example/paper.pdf")
    #expect(candidate.provenance.chain == ["pdf", "arxiv"])
    #expect(candidate.itemData.archiveID == "arXiv:2006.10726")
    guard case .remote(let pdf) = candidate.pdf else {
        Issue.record("remote PDF should switch to the arXiv PDF")
        return
    }
    #expect(pdf.absoluteString == "https://arxiv.org/pdf/2006.10726v2")
}

private func ingestMakePDF(
    pages: [String],
    sizes: [CGFloat]? = nil,
    title: String? = nil,
    author: String? = nil
) throws -> URL {
    let document = PDFDocument()
    for (index, pageText) in pages.enumerated() {
        let attributed = NSMutableAttributedString()
        let lines = pageText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for (lineIndex, line) in lines.enumerated() {
            let size = sizes?[min(lineIndex, (sizes?.count ?? 1) - 1)] ?? 12
            let suffix = lineIndex == lines.count - 1 ? "" : "\n"
            attributed.append(NSAttributedString(
                string: line + suffix,
                attributes: [.font: NSFont.systemFont(ofSize: size)]
            ))
        }
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            throw IngestRouterError("could not create a PDF context")
        }
        context.beginPDFPage(nil)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        attributed.draw(in: CGRect(x: 72, y: 280, width: 468, height: 460))
        NSGraphicsContext.restoreGraphicsState()
        context.endPDFPage()
        context.closePDF()
        guard let pageDocument = PDFDocument(data: data as Data), let page = pageDocument.page(at: 0) else {
            throw IngestRouterError("could not read the rendered page")
        }
        document.insert(page, at: index)
    }
    if title != nil || author != nil {
        var attributes: [AnyHashable: Any] = [:]
        if let title { attributes[PDFDocumentAttribute.titleAttribute] = title }
        if let author { attributes[PDFDocumentAttribute.authorAttribute] = author }
        document.documentAttributes = attributes
    }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("quillore-ingest-\(UUID().uuidString).pdf")
    guard document.write(to: url) else {
        throw IngestRouterError("could not write the PDF")
    }
    return url
}
