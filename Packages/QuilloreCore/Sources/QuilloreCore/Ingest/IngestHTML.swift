import Foundation

struct IngestHTMLPage {
    var title: String?
    var citationTitle: String?
    var authors: [String] = []
    var publicationDate: String?
    var date: String?
    var doi: String?
    var arxiv: String?
    var pdfURL: String?
    var journalTitle: String?
    var conferenceTitle: String?
    var abstract: String?
    var dcTitle: String?
    var dcCreators: [String] = []
    var dcDate: String?
    var dcIdentifier: String?
    var dcDescription: String?
    var ogTitle: String?

    var resolvedTitle: String? {
        IngestText.nilIfEmpty(title)
            ?? IngestText.nilIfEmpty(citationTitle)
            ?? IngestText.nilIfEmpty(dcTitle)
            ?? IngestText.nilIfEmpty(ogTitle)
    }

    var resolvedAuthors: [String] {
        authors.isEmpty ? dcCreators : authors
    }

    var resolvedDate: String? {
        let raw = publicationDate ?? date ?? dcDate
        return raw.map(IngestText.normalizeDate)
    }

    var resolvedAbstract: String? {
        IngestText.nilIfEmpty(abstract) ?? IngestText.nilIfEmpty(dcDescription)
    }
}

enum IngestHTML {
    static func parse(_ html: String) -> IngestHTMLPage {
        var page = IngestHTMLPage()
        page.title = titleText(in: html)
        scanMeta(in: html, into: &page)
        return page
    }

    static func webpageItem(page: IngestHTMLPage, pageURL: URL, key: String, accessed: Date) -> (item: ZoteroItemData, needsReview: Bool, warnings: [String]) {
        var warnings: [String] = []
        let title = page.resolvedTitle ?? pageURL.absoluteString
        if page.resolvedTitle == nil {
            warnings.append("Page did not include a title")
        }
        var item = ZoteroItemData(key: key, itemType: "webpage", title: title)
        item.creators = page.resolvedAuthors.compactMap { IngestNames.person($0) }
        item.setField("abstractNote", page.resolvedAbstract)
        item.setField("date", page.resolvedDate)
        item.setField("url", pageURL.absoluteString)
        item.setField("accessDate", IngestText.accessDate(accessed))
        item.setField("websiteTitle", page.journalTitle ?? page.conferenceTitle)
        return (item, page.resolvedTitle == nil, warnings)
    }

    private static func titleText(in html: String) -> String? {
        guard let open = html.range(of: "<title", options: .caseInsensitive),
              let start = html[open.upperBound...].firstIndex(of: ">"),
              let close = html.range(of: "</title>", options: .caseInsensitive, range: html.index(after: start)..<html.endIndex) else {
            return nil
        }
        return IngestText.plain(String(html[html.index(after: start)..<close.lowerBound]))
    }

    private static func scanMeta(in html: String, into page: inout IngestHTMLPage) {
        var index = html.startIndex
        while let open = html.range(of: "<meta", options: .caseInsensitive, range: index..<html.endIndex) {
            guard let end = tagEnd(in: html, from: open.upperBound) else { break }
            let tag = String(html[open.lowerBound...end])
            consume(tag, into: &page)
            index = html.index(after: end)
        }
    }

    private static func tagEnd(in html: String, from start: String.Index) -> String.Index? {
        var quote: Character?
        var index = start
        while index < html.endIndex {
            let character = html[index]
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == ">" {
                return index
            }
            index = html.index(after: index)
        }
        return nil
    }

    private static func consume(_ tag: String, into page: inout IngestHTMLPage) {
        let attributes = tagAttributes(tag)
        let key = (attributes["name"] ?? attributes["property"] ?? attributes["itemprop"] ?? "").lowercased()
        guard !key.isEmpty, let content = attributes["content"] else { return }
        let value = IngestText.plain(content)
        guard !value.isEmpty else { return }
        switch key {
        case "citation_title":
            if page.citationTitle == nil { page.citationTitle = value }
        case "citation_author", "citation_authors":
            page.authors.append(value)
        case "citation_publication_date":
            if page.publicationDate == nil { page.publicationDate = value }
        case "citation_date":
            if page.date == nil { page.date = value }
        case "citation_doi":
            if page.doi == nil { page.doi = value }
        case "citation_arxiv_id":
            if page.arxiv == nil { page.arxiv = value }
        case "citation_pdf_url":
            if page.pdfURL == nil { page.pdfURL = content.trimmingCharacters(in: .whitespacesAndNewlines) }
        case "citation_journal_title":
            if page.journalTitle == nil { page.journalTitle = value }
        case "citation_conference_title":
            if page.conferenceTitle == nil { page.conferenceTitle = value }
        case "citation_abstract":
            if page.abstract == nil { page.abstract = value }
        case "dc.title", "dcterms.title":
            if page.dcTitle == nil { page.dcTitle = value }
        case "dc.creator", "dcterms.creator":
            page.dcCreators.append(value)
        case "dc.date", "dcterms.date", "dc.date.issued":
            if page.dcDate == nil { page.dcDate = value }
        case "dc.identifier", "dcterms.identifier":
            if page.dcIdentifier == nil { page.dcIdentifier = value }
        case "dc.description", "dcterms.description", "dcterms.abstract":
            if page.dcDescription == nil { page.dcDescription = value }
        case "og:title":
            if page.ogTitle == nil { page.ogTitle = value }
        default:
            break
        }
    }

    private static func tagAttributes(_ tag: String) -> [String: String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?i)([:\w.-]+)\s*=\s*(?:\"([^\"]*)\"|'([^']*)'|([^\s\"'=<>`]+))"#
        ) else { return [:] }
        let range = NSRange(tag.startIndex..., in: tag)
        var attributes: [String: String] = [:]
        regex.enumerateMatches(in: tag, range: range) { match, _, _ in
            guard let match, match.numberOfRanges >= 5,
                  let keyRange = Range(match.range(at: 1), in: tag) else { return }
            let key = String(tag[keyRange]).lowercased()
            let valueRange = (2...4).compactMap { index -> Range<String.Index>? in
                let piece = match.range(at: index)
                return piece.location == NSNotFound ? nil : Range(piece, in: tag)
            }.first
            guard let valueRange else { return }
            attributes[key] = String(tag[valueRange])
        }
        return attributes
    }
}

enum IngestHTMLIdentifiers {
    static func arxiv(in page: IngestHTMLPage) -> (id: String, version: String?)? {
        if let raw = page.arxiv, let parsed = IngestSource.canonicalArxivID(in: raw) { return parsed }
        if let raw = page.doi, let parsed = IngestSource.canonicalArxivID(in: raw) { return parsed }
        if let raw = page.dcIdentifier, let parsed = IngestSource.canonicalArxivID(in: raw) { return parsed }
        return nil
    }

    static func doi(in page: IngestHTMLPage) -> String? {
        for raw in [page.doi, page.dcIdentifier] {
            guard let raw else { continue }
            if let embedded = IngestSource.embeddedDOI(in: raw) { return embedded }
            if let groups = IngestText.firstMatch(#"^(?i)(?:doi:)?\s*(10\.\d{4,9}/\S+)$"#, in: IngestText.collapseWhitespace(raw)),
               groups.count > 1 {
                let doi = IngestText.trimDOI(groups[1])
                if !IngestText.isDataCiteArxivDOI(doi) { return doi }
            }
        }
        return nil
    }
}
