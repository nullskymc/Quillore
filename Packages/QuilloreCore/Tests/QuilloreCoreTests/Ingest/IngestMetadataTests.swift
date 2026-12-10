import Foundation
import Testing
@testable import QuilloreCore

private let arxivAtom = """
<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom" xmlns:arxiv="http://arxiv.org/schemas/atom">
  <title>ArXiv Query</title>
  <entry>
    <id>http://arxiv.org/abs/2006.10726v2</id>
    <updated>2020-12-16T00:00:00Z</updated>
    <published>2020-06-18T17:58:49Z</published>
    <title>
      Denoising Diffusion
      Probabilistic Models
    </title>
    <summary>We present image synthesis using diffusion models &amp; noise.</summary>
    <author><name>Jonathan Ho</name></author>
    <author><name>Ajay Jain</name></author>
    <author><name>Pieter Abbeel</name></author>
    <author><name>Guido van Rossum</name></author>
    <arxiv:primary_category term="cs.LG" scheme="http://arxiv.org/schemas/atom"/>
    <category term="stat.ML" scheme="http://arxiv.org/schemas/atom"/>
  </entry>
</feed>
"""

private let publishedAtom = """
<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom" xmlns:arxiv="http://arxiv.org/schemas/atom">
  <entry>
    <id>http://arxiv.org/abs/1706.03762v5</id>
    <published>2017-06-12T00:00:00Z</published>
    <title>Attention Is All You Need</title>
    <summary>The dominant sequence transduction models.</summary>
    <author><name>Ashish Vaswani</name></author>
    <arxiv:primary_category term="cs.CL"/>
    <arxiv:doi>10.5555/3295222.3295349</arxiv:doi>
    <arxiv:journal_ref>Advances in Neural Information Processing Systems 2017</arxiv:journal_ref>
  </entry>
</feed>
"""

private let natureCrossref = """
{
  "status": "ok",
  "message-type": "work",
  "message": {
    "DOI": "10.1038/nature14539",
    "type": "journal-article",
    "title": ["Deep learning"],
    "author": [
      {"given": "Yann", "family": "LeCun"},
      {"given": "Yoshua", "family": "Bengio"},
      {"given": "Geoffrey", "family": "Hinton"}
    ],
    "editor": [{"given": "Ed", "family": "Editor"}],
    "container-title": ["Nature"],
    "short-container-title": ["Nature"],
    "volume": 521,
    "issue": "7553",
    "page": "436-444",
    "publisher": "Springer Nature",
    "issued": {"date-parts": [[2015, 5, 27]]},
    "URL": "https://doi.org/10.1038/nature14539",
    "ISSN": ["0028-0836", "1476-4687"],
    "abstract": "<jats:p>Deep learning allows <jats:italic>computational</jats:italic> models.</jats:p>",
    "link": [
      {
        "URL": "https://example.test/locked.pdf",
        "content-type": "application/pdf",
        "intended-application": "text-mining"
      },
      {
        "URL": "https://example.test/nature14539.pdf",
        "content-type": "application/pdf",
        "intended-application": "unspecified"
      }
    ]
  }
}
"""

@Test func ingestMapsArxivAtom() async throws {
    let transport = IngestRouter([IngestRoute("export.arxiv.org", text: arxivAtom)])
    let candidate = try await ingestService(transport).fetch("2006.10726v2")
    let item = candidate.itemData
    let object = try ingestObject(item)

    #expect(candidate.zoteroKey == "8WZPBSM7")
    #expect(ZoteroKey.isValid(candidate.zoteroKey))
    #expect(item.itemType == "preprint")
    #expect(item.title == "Denoising Diffusion Probabilistic Models")
    #expect(item.abstractNote == "We present image synthesis using diffusion models & noise.")
    #expect(item.date == "2020-06-18")
    #expect(item.url == "https://arxiv.org/abs/2006.10726")
    #expect(item.repository == "arXiv")
    #expect(item.archiveID == "arXiv:2006.10726")
    #expect(item.DOI == "10.48550/arXiv.2006.10726")
    #expect(item.extra == "primaryClass: cs.LG")
    #expect(item.publicationTitle == nil)
    #expect(item.proceedingsTitle == nil)
    #expect(item.publisher == nil)
    #expect(object["publicationTitle"] == nil)
    #expect(object["proceedingsTitle"] == nil)
    #expect(object["publisher"] == nil)
    #expect((object["tags"] as? [Any])?.isEmpty == true)
    #expect((object["collections"] as? [Any])?.isEmpty == true)
    #expect(object["key"] as? String == "8WZPBSM7")

    #expect(item.creators.map(\.lastName) == ["Ho", "Jain", "Abbeel", "van Rossum"])
    #expect(item.creators.map(\.firstName) == ["Jonathan", "Ajay", "Pieter", "Guido"])
    #expect(item.creators.allSatisfy { $0.creatorType == "author" })

    guard case .remote(let pdf) = candidate.pdf else {
        Issue.record("expected a remote PDF")
        return
    }
    #expect(pdf.absoluteString == "https://arxiv.org/pdf/2006.10726v2")
    #expect(candidate.identifiers.arxivId == "2006.10726")
    #expect(candidate.identifiers.doi == "10.48550/arXiv.2006.10726")
    #expect(candidate.provenance.source == .arxiv)
    #expect(candidate.provenance.redirected == false)
    #expect(candidate.provenance.chain == ["arxiv"])
    #expect(candidate.warnings.isEmpty)
    #expect(candidate.needsReview == false)
    #expect(transport.recorded().first?.header("User-Agent") == "Quillore/\(QuilloreVersion.current)")
    #expect(transport.recorded().first?.header("Accept")?.contains("atom+xml") == true)

    let decoded = try JSONDecoder().decode(ZoteroItemData.self, from: try item.encodedJSON())
    #expect(decoded == item)
}

@Test func ingestWarnsWhenArxivWasPublished() async throws {
    let transport = IngestRouter([IngestRoute("export.arxiv.org", text: publishedAtom)])
    let candidate = try await ingestService(transport).fetch("arXiv:1706.03762")
    #expect(candidate.itemData.DOI == "10.5555/3295222.3295349")
    #expect(candidate.itemData.extra?.contains("primaryClass: cs.CL") == true)
    #expect(candidate.itemData.extra?.contains("Journal reference: Advances in Neural Information Processing Systems 2017") == true)
    #expect(candidate.warnings.contains { $0.contains("formally published") })
    guard case .remote(let pdf) = candidate.pdf else {
        Issue.record("expected a PDF")
        return
    }
    #expect(pdf.absoluteString == "https://arxiv.org/pdf/1706.03762")
}

@Test func ingestMapsCrossrefJournalArticle() async throws {
    let transport = IngestRouter([IngestRoute("api.crossref.org", text: natureCrossref)])
    let options = IngestOptions(mailto: "papers@example.com")
    let candidate = try await ingestService(transport, options: options).fetch("doi:10.1038/nature14539")
    let item = candidate.itemData
    let object = try ingestObject(item)

    #expect(item.itemType == "journalArticle")
    #expect(item.title == "Deep learning")
    #expect(item.abstractNote == "Deep learning allows computational models.")
    #expect(item.date == "2015-05-27")
    #expect(item.publicationTitle == "Nature")
    #expect(item.journalAbbreviation == "Nature")
    #expect(item.volume == "521")
    #expect(item.issue == "7553")
    #expect(item.pages == "436-444")
    #expect(item.publisher == "Springer Nature")
    #expect(item.DOI == "10.1038/nature14539")
    #expect(item.ISSN == "0028-0836, 1476-4687")
    #expect(item.proceedingsTitle == nil)
    #expect(item.repository == nil)
    #expect(item.archiveID == nil)
    #expect(item.ISBN == nil)
    #expect(object["proceedingsTitle"] == nil)
    #expect(object["repository"] == nil)
    #expect(item.creators.map(\.creatorType) == ["author", "author", "author", "editor"])
    #expect(item.creators.map(\.lastName) == ["LeCun", "Bengio", "Hinton", "Editor"])
    guard case .remote(let pdf) = candidate.pdf else {
        Issue.record("expected the accessible PDF link")
        return
    }
    #expect(pdf.absoluteString == "https://example.test/nature14539.pdf")
    #expect(candidate.provenance == IngestProvenance(source: .crossref, redirected: false, chain: ["crossref"]))
    #expect(candidate.identifiers.doi == "10.1038/nature14539")
    let request = transport.recorded()[0]
    #expect(request.header("User-Agent") == "Quillore/\(QuilloreVersion.current) (mailto:papers@example.com)")
    #expect(request.url.absoluteString.contains("mailto=papers@example.com"))
    #expect(request.url.absoluteString.contains("nature14539"))
}

@Test(arguments: [
    ("proceedings-article", "conferencePaper", "proceedingsTitle"),
    ("posted-content", "preprint", "repository"),
    ("book", "book", "publisher"),
    ("book-chapter", "bookSection", "bookTitle"),
    ("dissertation", "thesis", "university"),
    ("report", "report", "institution"),
    ("dataset", "journalArticle", "title"),
])
func ingestMapsCrossrefTypes(_ crossrefType: String, _ itemType: String, _ field: String) async throws {
    let body = crossrefFixture(type: crossrefType)
    let transport = IngestRouter([IngestRoute("api.crossref.org", text: body)])
    let candidate = try await ingestService(transport).fetch("10.1000/\(crossrefType)")
    #expect(candidate.itemData.itemType == itemType)
    let object = try ingestObject(candidate.itemData)
    #expect(object[field] != nil)
    if itemType == "journalArticle" {
        #expect(candidate.warnings.contains { $0.contains("dataset") && $0.contains("journalArticle") })
        #expect(object["proceedingsTitle"] == nil)
    }
    if itemType == "preprint" {
        #expect(candidate.itemData.repository == "bioRxiv")
        #expect(candidate.itemData.publisher == nil)
        #expect(candidate.itemData.abstractNote == "Hello world.")
        #expect(object["publicationTitle"] == nil)
    }
    if itemType == "conferencePaper" {
        #expect(candidate.itemData.proceedingsTitle == "Advances in Neural Information Processing Systems")
        #expect(candidate.itemData.conferenceName == "NeurIPS")
        #expect(candidate.itemData.publicationTitle == nil)
        #expect(candidate.itemData.place == "Long Beach")
    }
    if itemType == "thesis" {
        #expect(candidate.itemData.university == "Yale University")
        #expect(candidate.itemData.thesisType == "PhD")
        #expect(candidate.warnings.contains { $0.contains("editor") })
        #expect(candidate.itemData.creators.map(\.creatorType) == ["author"])
    }
    if itemType == "report" {
        #expect(candidate.itemData.institution == "World Health Organization")
        #expect(candidate.itemData.creators.first?.name == "World Health Organization")
        #expect(candidate.itemData.creators.first?.isInstitutional == true)
        let creators = object["creators"] as? [[String: Any]]
        #expect(creators?.first?["name"] as? String == "World Health Organization")
        #expect(creators?.first?["firstName"] == nil)
    }
    if itemType == "bookSection" {
        #expect(candidate.itemData.bookTitle == "The Handbook")
        #expect(candidate.itemData.pages == "10-20")
    }
}

@Test func ingestFallsBackToCitationStyleJSON() async throws {
    let csl = """
    {
      "type": "article-journal",
      "title": "Deep learning",
      "author": [{"family": "LeCun", "given": "Yann"}],
      "container-title": "Nature",
      "volume": "521",
      "issue": "7553",
      "page": "436-444",
      "issued": {"date-parts": [[2015, 5, 28]]},
      "DOI": "10.1038/nature14539",
      "ISSN": "0028-0836",
      "URL": "https://doi.org/10.1038/nature14539",
      "abstract": "<i>Deep</i> learning."
    }
    """
    let transport = IngestRouter([
        IngestRoute("api.crossref.org", status: 404, text: "{\"status\":\"error\"}"),
        IngestRoute("doi.org", text: csl),
    ])
    let candidate = try await ingestService(transport).fetch("10.1038/nature14539")
    #expect(candidate.itemData.itemType == "journalArticle")
    #expect(candidate.itemData.title == "Deep learning")
    #expect(candidate.itemData.publicationTitle == "Nature")
    #expect(candidate.itemData.abstractNote == "Deep learning.")
    #expect(candidate.itemData.date == "2015-05-28")
    #expect(candidate.itemData.ISSN == "0028-0836")
    #expect(candidate.provenance.source == .csl)
    #expect(candidate.provenance.redirected == true)
    #expect(candidate.provenance.chain == ["crossref", "csl"])
    #expect(candidate.warnings.contains { $0.contains("content negotiation") })
    #expect(candidate.pdf == nil)
    let accepts = transport.recorded().map { $0.header("Accept") ?? "" }
    #expect(accepts.contains { $0.contains("csl+json") })
}

@Test func ingestHTMLDOIRedirectsToCrossref() async throws {
    let html = """
    <!DOCTYPE html>
    <html><head>
      <title>Ignored When DOI Present &amp; More</title>
      <meta name="citation_title" content="Paper From Highwire">
      <meta content="Ho, Jonathan" name="citation_author">
      <meta name="citation_author" content="Jain, Ajay">
      <meta name="citation_publication_date" content="2020/06/18">
      <meta name="citation_doi" content="10.5555/highwire">
      <meta name="citation_journal_title" content="Journal of Tests">
      <meta name="citation_pdf_url" content="https://publisher.example/highwire.pdf">
      <meta name="citation_abstract" content="An abstract with &amp; symbols.">
      <meta property="og:title" content="OG Should Not Win">
    </head></html>
    """
    let crossref = """
    {
      "status": "ok",
      "message": {
        "DOI": "10.5555/highwire",
        "type": "journal-article",
        "title": ["Resolved From Crossref"],
        "author": [{"given": "Jonathan", "family": "Ho"}],
        "container-title": ["Journal of Tests"],
        "issued": {"date-parts": [[2020, 6, 18]]}
      }
    }
    """
    let transport = IngestRouter([
        IngestRoute("publisher.example", text: html),
        IngestRoute("api.crossref.org", text: crossref),
    ])
    let candidate = try await ingestService(transport).fetch("https://publisher.example/paper")
    #expect(candidate.itemData.title == "Resolved From Crossref")
    #expect(candidate.itemData.publicationTitle == "Journal of Tests")
    #expect(candidate.itemData.creators.first?.lastName == "Ho")
    #expect(candidate.provenance.redirected == true)
    #expect(candidate.provenance.chain == ["html", "crossref"])
    #expect(candidate.provenance.source == .crossref)
    guard case .remote(let pdf) = candidate.pdf else {
        Issue.record("expected the Highwire PDF URL")
        return
    }
    #expect(pdf.absoluteString == "https://publisher.example/highwire.pdf")
}

@Test func ingestHTMLArxivWinsOverDOI() async throws {
    let html = """
    <html><head>
      <meta name="citation_arxiv_id" content="arXiv:2006.10726v2">
      <meta name="citation_doi" content="10.5555/should-not-fetch">
      <title>Landing page</title>
    </head></html>
    """
    let transport = IngestRouter([
        IngestRoute("publisher.example", text: html),
        IngestRoute("export.arxiv.org", text: arxivAtom),
    ])
    let candidate = try await ingestService(transport).fetch("https://publisher.example/landing")
    #expect(candidate.itemData.itemType == "preprint")
    #expect(candidate.itemData.archiveID == "arXiv:2006.10726")
    #expect(candidate.itemData.DOI == "10.5555/should-not-fetch")
    #expect(candidate.warnings.contains { $0.contains("formally published") })
    #expect(candidate.provenance.chain == ["html", "arxiv"])
    #expect(candidate.provenance.redirected == true)
    #expect(transport.recorded().contains { $0.url.host == "export.arxiv.org" })
    #expect(!transport.recorded().contains { $0.url.host == "api.crossref.org" })
}

@Test func ingestHTMLFallsBackToThePage() async throws {
    let tagged = """
    <html><head>
      <title>  Tom &amp; Jerry  </title>
      <meta property="og:title" content="OG">
      <meta name="citation_author" content="Ho, Jonathan">
      <meta name="citation_abstract" content="A &amp; B">
      <meta name="DC.Date" content="2015/5/28">
    </head></html>
    """
    let openGraph = """
    <html><head><meta property="og:title" content="Just Open Graph"></head></html>
    """
    let dublin = """
    <html><head>
      <meta name="DC.Title" content="Dublin Title">
      <meta name="dc.creator" content="Ada Lovelace">
      <meta name="dc.identifier" content="https://publisher.example/item">
    </head></html>
    """
    let empty = "<html><head></head><body>Hi</body></html>"
    let transport = IngestRouter([
        IngestRoute("/tagged", text: tagged),
        IngestRoute("/og", text: openGraph),
        IngestRoute("/dc", text: dublin),
        IngestRoute("/empty", text: empty),
    ])
    let service = ingestService(transport)

    let page = try await service.fetch("https://publisher.example/tagged")
    #expect(page.itemData.itemType == "webpage")
    #expect(page.itemData.title == "Tom & Jerry")
    #expect(page.itemData.abstractNote == "A & B")
    #expect(page.itemData.date == "2015-05-28")
    #expect(page.itemData.accessDate == "2015-08-30")
    #expect(page.itemData.creators.first?.firstName == "Jonathan")
    #expect(page.itemData.creators.first?.lastName == "Ho")
    #expect(page.provenance.source == .webpage)
    #expect(page.provenance.redirected == false)
    #expect(page.needsReview == false)

    let graph = try await service.fetch("https://publisher.example/og")
    #expect(graph.itemData.title == "Just Open Graph")
    #expect(graph.itemData.creators.isEmpty)

    let dc = try await service.fetch("https://publisher.example/dc")
    #expect(dc.itemData.title == "Dublin Title")
    #expect(dc.itemData.creators.first?.lastName == "Lovelace")
    #expect(dc.provenance.redirected == false)

    let blank = try await service.fetch("https://publisher.example/empty")
    #expect(blank.needsReview == true)
    #expect(blank.itemData.title == "https://publisher.example/empty")
    #expect(blank.warnings.contains { $0.contains("title") })
}

@Test func ingestDublinCoreDOIRedirects() async throws {
    let html = """
    <html><head>
      <meta name="dc.title" content="From Dublin">
      <meta name="dc.identifier" content="doi:10.5555/dublin">
    </head></html>
    """
    let crossref = """
    {"status":"ok","message":{"DOI":"10.5555/dublin","type":"journal-article","title":["From Crossref"],"issued":{"date-parts":[[2021]]}}}
    """
    let transport = IngestRouter([
        IngestRoute("publisher.example", text: html),
        IngestRoute("api.crossref.org", text: crossref),
    ])
    let candidate = try await ingestService(transport).fetch("https://publisher.example/dc-doi")
    #expect(candidate.itemData.title == "From Crossref")
    #expect(candidate.itemData.date == "2021")
    #expect(candidate.provenance.chain == ["html", "crossref"])
}

private func crossrefFixture(type: String) -> String {
    switch type {
    case "proceedings-article":
        return """
        {"status":"ok","message":{"DOI":"10.1000/proceedings-article","type":"proceedings-article","title":["Attention"],"author":[{"given":"Ashish","family":"Vaswani"}],"container-title":["Advances in Neural Information Processing Systems"],"event":{"name":"NeurIPS","location":"Long Beach"},"publisher":"Curran","volume":"30","page":"1-10","ISBN":["9781510860964"],"issued":{"date-parts":[[2017]]}}}
        """
    case "posted-content":
        return """
        {"status":"ok","message":{"DOI":"10.1000/posted-content","type":"posted-content","title":["A Preprint"],"author":[{"given":"Ada","family":"Lovelace"}],"group-title":"bioRxiv","publisher":"Cold Spring Harbor Laboratory","issued":{"date-parts":[[2024,1,2]]},"abstract":"<jats:p>Hello <jats:italic>world</jats:italic>.</jats:p>"}}
        """
    case "book":
        return """
        {"status":"ok","message":{"DOI":"10.1000/book","type":"book","title":["The Art of Computer Programming"],"author":[{"given":"Donald","family":"Knuth"}],"publisher":"Addison-Wesley","ISBN":["9780201896831"],"issued":{"date-parts":[[1997]]}}}
        """
    case "book-chapter":
        return """
        {"status":"ok","message":{"DOI":"10.1000/book-chapter","type":"book-chapter","title":["A Chapter"],"author":[{"given":"Grace","family":"Hopper"}],"container-title":["The Handbook"],"page":"10-20","publisher":"MIT Press","issued":{"date-parts":[[1980]]}}}
        """
    case "dissertation":
        return """
        {"status":"ok","message":{"DOI":"10.1000/dissertation","type":"dissertation","title":["A Thesis"],"author":[{"given":"Grace","family":"Hopper"}],"editor":[{"given":"Ed","family":"Advisor"}],"institution":[{"name":"Yale University"}],"degree":"PhD","issued":{"date-parts":[[1934]]}}}
        """
    case "report":
        return """
        {"status":"ok","message":{"DOI":"10.1000/report","type":"report","title":["A Report"],"author":[{"name":"World Health Organization"}],"institution":[{"name":"World Health Organization"}],"issued":{"date-parts":[[2020,3]]}}}
        """
    default:
        return """
        {"status":"ok","message":{"DOI":"10.1000/dataset","type":"dataset","title":["A Dataset"],"issued":{"date-parts":[[2022]]}}}
        """
    }
}
