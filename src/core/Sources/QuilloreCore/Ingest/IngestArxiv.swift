import Foundation

struct IngestArxivRecord {
    var id: String
    var title: String
    var abstract: String
    var published: String?
    var authors: [String]
    var primaryCategory: String?
    var doi: String?
    var journalRef: String?
}

enum IngestArxiv {
    static func parse(data: Data, requestedID: String) throws -> IngestArxivRecord {
        let parser = ArxivFeedParser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        guard xml.parse() else {
            let message = xml.parserError?.localizedDescription ?? "Invalid arXiv Atom XML"
            throw IngestError.invalidResponse(message)
        }
        guard let entry = parser.entries.first(where: { record in
            record.id.caseInsensitiveCompare(requestedID) == .orderedSame
        }) ?? parser.entries.first else {
            throw IngestError.invalidResponse("arXiv returned no entries for \(requestedID)")
        }
        if entry.title.compare("Error", options: .caseInsensitive) == .orderedSame,
           IngestSource.canonicalArxivID(in: entry.rawID) == nil {
            let detail = entry.abstract.isEmpty ? "arXiv rejected \(requestedID)" : entry.abstract
            throw IngestError.invalidResponse(detail)
        }
        let canonical = IngestSource.canonicalArxivID(in: entry.rawID)?.id ?? requestedID
        return IngestArxivRecord(
            id: canonical,
            title: entry.title,
            abstract: entry.abstract,
            published: entry.published,
            authors: entry.authors,
            primaryCategory: entry.primaryCategory,
            doi: entry.doi,
            journalRef: entry.journalRef
        )
    }

    static func item(
        record: IngestArxivRecord,
        key: String,
        version: String?,
        alternateDOI: String?
    ) -> (item: ZoteroItemData, warnings: [String], pdf: URL?) {
        var warnings: [String] = []
        let title = record.title.isEmpty ? "Untitled" : record.title
        if record.title.isEmpty { warnings.append("Title is empty") }
        var item = ZoteroItemData(key: key, itemType: "preprint", title: title)
        item.creators = record.authors.compactMap { IngestNames.person($0) }
        item.setField("abstractNote", record.abstract)
        item.setField("date", record.published)
        item.setField("url", IngestEndpoints.arxivAbs(id: record.id))
        item.setField("repository", "arXiv")
        item.setField("archiveID", "arXiv:\(record.id)")

        let atomDOI = record.doi.map(IngestText.trimDOI)
        let hinted = alternateDOI.map(IngestText.trimDOI)
        let publishedDOI: String?
        if let atomDOI, !IngestText.isDataCiteArxivDOI(atomDOI) {
            publishedDOI = atomDOI
        } else if let hinted, !IngestText.isDataCiteArxivDOI(hinted) {
            publishedDOI = hinted
        } else {
            publishedDOI = nil
        }
        item.setField("DOI", publishedDOI ?? IngestEndpoints.dataCiteDOI(id: record.id))

        var extra: [String] = []
        if let category = record.primaryCategory, !category.isEmpty {
            extra.append("primaryClass: \(category)")
        }
        if let journal = record.journalRef, !journal.isEmpty {
            extra.append("Journal reference: \(journal)")
            warnings.append("Preprint may already be formally published: \(journal)")
        } else if let publishedDOI {
            warnings.append("Preprint may already be formally published (DOI \(publishedDOI))")
        }
        if !extra.isEmpty {
            item.setField("extra", extra.joined(separator: "\n"))
        }
        return (item, warnings, IngestEndpoints.arxivPDF(id: record.id, version: version))
    }
}

private final class ArxivFeedParser: NSObject, XMLParserDelegate {
    struct Entry {
        var rawID = ""
        var id = ""
        var title = ""
        var abstract = ""
        var published = ""
        var authors: [String] = []
        var primaryCategory: String?
        var doi: String?
        var journalRef: String?
    }

    var entries: [Entry] = []
    private var stack: [String] = []
    private var text = ""
    private var inEntry = false
    private var current = Entry()

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = localName(elementName, qName)
        stack.append(name)
        text = ""
        guard inEntry || name == "entry" else { return }
        if name == "entry" {
            inEntry = true
            current = Entry()
            return
        }
        let term = attributeDict["term"] ?? attributeDict.first { $0.key.lowercased() == "term" }?.value
        if name == "primary_category", let term, !term.isEmpty {
            current.primaryCategory = term
        } else if name == "category", current.primaryCategory == nil, let term, !term.isEmpty {
            current.primaryCategory = term
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = localName(elementName, qName)
        if inEntry {
            let value = IngestText.collapseWhitespace(text)
            switch name {
            case "title" where current.title.isEmpty:
                current.title = value
            case "summary" where current.abstract.isEmpty:
                current.abstract = value
            case "published" where current.published.isEmpty:
                current.published = IngestText.atomDate(text) ?? ""
            case "id" where current.rawID.isEmpty:
                current.rawID = value
                current.id = IngestSource.canonicalArxivID(in: value)?.id ?? ""
            case "name" where stack.contains("author"):
                if !value.isEmpty { current.authors.append(value) }
            case "doi" where current.doi == nil:
                current.doi = value.isEmpty ? nil : value
            case "journal_ref" where current.journalRef == nil:
                current.journalRef = value.isEmpty ? nil : value
            case "entry":
                entries.append(current)
                inEntry = false
            default:
                break
            }
        }
        if stack.last == name { stack.removeLast() }
        text = ""
    }

    private func localName(_ elementName: String, _ qName: String?) -> String {
        let raw = elementName.isEmpty ? (qName ?? "") : elementName
        let local = raw.split(separator: ":").last.map(String.init) ?? raw
        return local.lowercased()
    }
}
