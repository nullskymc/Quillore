import Foundation

struct IngestWork {
    var typeName: String
    var title: String
    var authors: [ZoteroCreator]
    var editors: [ZoteroCreator]
    var abstract: String?
    var date: String?
    var container: String?
    var shortContainer: String?
    var volume: String?
    var issue: String?
    var pages: String?
    var publisher: String?
    var place: String?
    var doi: String?
    var url: String?
    var issn: [String]
    var isbn: [String]
    var groupTitle: String?
    var institution: String?
    var eventName: String?
    var degree: String?
    var subtype: String?
    var pdfURL: URL?
    var system: System

    enum System {
        case crossref
        case csl
    }
}

enum IngestWorkParser {
    static func crossref(data: Data) throws -> IngestWork {
        let root = try jsonObject(data)
        let status = jsonString(root["status"])?.lowercased()
        if let status, status != "ok" {
            throw IngestError.invalidResponse("Crossref status \(status)")
        }
        let message = (root["message"] as? [String: Any]) ?? root
        guard jsonString(message["DOI"]) != nil || jsonStrings(message["title"]).isEmpty == false else {
            throw IngestError.invalidResponse("Crossref response did not include a work")
        }
        return try work(from: message, system: .crossref)
    }

    static func csl(data: Data) throws -> IngestWork {
        let root = try jsonObject(data)
        guard jsonString(root["DOI"]) != nil || jsonString(root["title"]) != nil || jsonStrings(root["title"]).isEmpty == false else {
            throw IngestError.invalidResponse("DOI content negotiation did not return citation metadata")
        }
        return try work(from: root, system: .csl)
    }

    static func map(_ work: IngestWork, key: String, pdfHint: URL?) -> (item: ZoteroItemData, warnings: [String], pdf: URL?) {
        let mapped = mapType(work)
        var warnings = mapped.warnings
        var item = ZoteroItemData(key: key, itemType: mapped.itemType, title: work.title.isEmpty ? "Untitled" : work.title)
        if work.title.isEmpty {
            warnings.append("Title is empty")
        }
        item.creators = filteredCreators(authors: work.authors, editors: work.editors, itemType: mapped.itemType, warnings: &warnings)
        item.setField("abstractNote", work.abstract)
        item.setField("date", work.date)
        item.setField("DOI", work.doi)
        item.setField("url", work.url ?? work.doi.map(IngestText.doiURL))
        item.setField("publisher", work.publisher)
        item.setField("place", work.place)
        item.setField("volume", work.volume)
        item.setField("issue", work.issue)
        let pages = work.pages
        switch mapped.itemType {
        case "journalArticle":
            item.setField("publicationTitle", work.container)
            item.setField("journalAbbreviation", work.shortContainer)
            item.setField("pages", pages)
            item.setField("ISSN", IngestText.joinIdentifiers(work.issn))
        case "conferencePaper":
            item.setField("proceedingsTitle", work.container)
            item.setField("conferenceName", work.eventName)
            item.setField("pages", pages)
            item.setField("ISBN", IngestText.joinIdentifiers(work.isbn))
            item.setField("ISSN", IngestText.joinIdentifiers(work.issn))
        case "preprint":
            let repository = IngestText.nilIfEmpty(work.groupTitle) ?? IngestText.nilIfEmpty(work.publisher) ?? "Crossref"
            item.setField("repository", repository)
        case "book":
            if let container = work.container, container != item.title {
                item.setField("series", container)
            }
            item.setField("ISBN", IngestText.joinIdentifiers(work.isbn))
            item.setField("ISSN", IngestText.joinIdentifiers(work.issn))
            if let pages, pages.range(of: #"^\d+$"#, options: .regularExpression) != nil {
                item.setField("numPages", pages)
            }
        case "bookSection":
            item.setField("bookTitle", work.container)
            item.setField("pages", pages)
            item.setField("ISBN", IngestText.joinIdentifiers(work.isbn))
            item.setField("ISSN", IngestText.joinIdentifiers(work.issn))
        case "thesis":
            item.setField("university", work.institution ?? work.publisher)
            item.setField("thesisType", work.degree ?? work.subtype)
            item.setField("ISBN", IngestText.joinIdentifiers(work.isbn))
            item.setField("ISSN", IngestText.joinIdentifiers(work.issn))
        case "report":
            item.setField("institution", work.institution ?? work.publisher)
            item.setField("reportType", work.subtype)
            item.setField("pages", pages)
            item.setField("ISBN", IngestText.joinIdentifiers(work.isbn))
            item.setField("ISSN", IngestText.joinIdentifiers(work.issn))
        case "webpage":
            item.setField("websiteTitle", work.container)
        case "document":
            break
        default:
            item.setField("publicationTitle", work.container)
            item.setField("pages", pages)
            item.setField("ISSN", IngestText.joinIdentifiers(work.issn))
        }
        let pdf = work.pdfURL ?? pdfHint
        return (item, warnings, pdf)
    }

    private static func mapType(_ work: IngestWork) -> (itemType: String, warnings: [String]) {
        let name = work.typeName.lowercased()
        let table: [String: String]
        switch work.system {
        case .crossref:
            table = [
                "journal-article": "journalArticle",
                "proceedings-article": "conferencePaper",
                "posted-content": "preprint",
                "book": "book",
                "book-chapter": "bookSection",
                "dissertation": "thesis",
                "report": "report",
            ]
        case .csl:
            table = [
                "article-journal": "journalArticle",
                "paper-conference": "conferencePaper",
                "book": "book",
                "chapter": "bookSection",
                "thesis": "thesis",
                "report": "report",
                "post": "webpage",
                "webpage": "webpage",
            ]
        }
        if let itemType = table[name] {
            return (itemType, [])
        }
        let label = name.isEmpty ? "unknown" : name
        let origin = work.system == .crossref ? "Crossref" : "CSL"
        return ("journalArticle", ["\(origin) type \"\(label)\" is not a mapped Zotero type; stored as journalArticle"])
    }

    private static func filteredCreators(
        authors: [ZoteroCreator],
        editors: [ZoteroCreator],
        itemType: String,
        warnings: inout [String]
    ) -> [ZoteroCreator] {
        let allowed = ZoteroItemSchema.creatorTypes(for: itemType)
        var kept: [ZoteroCreator] = []
        var dropped: [String] = []
        for creator in authors + editors {
            if allowed.contains(creator.creatorType) {
                kept.append(creator)
            } else if !dropped.contains(creator.creatorType) {
                dropped.append(creator.creatorType)
            }
        }
        if !dropped.isEmpty {
            warnings.append("Dropped \(dropped.joined(separator: ", ")) creators not allowed on \(itemType)")
        }
        return kept
    }

    private static func work(from message: [String: Any], system: IngestWork.System) throws -> IngestWork {
        let titles = jsonStrings(message["title"])
        let title = IngestText.plain(titles.first ?? "")
        let doi = IngestText.nilIfEmpty(jsonString(message["DOI"]))
        return IngestWork(
            typeName: jsonString(message["type"]) ?? "",
            title: title,
            authors: creators(message["author"], type: "author"),
            editors: creators(message["editor"], type: "editor"),
            abstract: jsonString(message["abstract"]).map(IngestText.plain),
            date: date(from: message),
            container: IngestText.nilIfEmpty(jsonStrings(message["container-title"]).first.map(IngestText.plain) ?? ""),
            shortContainer: IngestText.nilIfEmpty(jsonStrings(message["short-container-title"]).first.map(IngestText.plain) ?? ""),
            volume: jsonString(message["volume"]),
            issue: jsonString(message["issue"]),
            pages: jsonString(message["page"]) ?? jsonString(message["article-number"]),
            publisher: jsonString(message["publisher"]).map(IngestText.plain),
            place: jsonString(message["publisher-location"]) ?? jsonString(message["publisher-place"]) ?? eventLocation(message["event"]),
            doi: doi.map(IngestText.trimDOI),
            url: jsonString(message["URL"]) ?? doi.map(IngestText.doiURL),
            issn: jsonStrings(message["ISSN"]),
            isbn: jsonStrings(message["ISBN"]),
            groupTitle: jsonString(message["group-title"]).map(IngestText.plain),
            institution: institutionName(message["institution"]),
            eventName: eventName(message["event"]),
            degree: jsonString(message["degree"]),
            subtype: jsonString(message["subtype"]),
            pdfURL: accessiblePDF(message["link"]),
            system: system
        )
    }

    private static func creators(_ value: Any?, type: String) -> [ZoteroCreator] {
        let rows: [Any]
        if let array = value as? [Any] {
            rows = array
        } else if let one = value as? [String: Any] {
            rows = [one]
        } else {
            return []
        }
        return rows.compactMap { row in
            guard let object = row as? [String: Any] else { return nil }
            if let family = jsonString(object["family"]) {
                let given = jsonString(object["given"]) ?? ""
                var last = family
                if let suffix = jsonString(object["suffix"]), !suffix.isEmpty {
                    last += " \(suffix)"
                }
                return ZoteroCreator(
                    creatorType: type,
                    firstName: IngestText.collapseWhitespace(given),
                    lastName: IngestText.collapseWhitespace(last)
                )
            }
            if let name = jsonString(object["name"]) ?? jsonString(object["literal"]) {
                let cleaned = IngestText.plain(name)
                guard !cleaned.isEmpty else { return nil }
                return ZoteroCreator(creatorType: type, firstName: "", lastName: "", name: cleaned)
            }
            return nil
        }
    }

    private static func date(from message: [String: Any]) -> String? {
        let keys = ["issued", "published-print", "published-online", "published", "created", "posted"]
        for key in keys {
            guard let object = message[key] as? [String: Any] else { continue }
            if let parts = object["date-parts"] as? [Any], let first = parts.first as? [Any] {
                let numbers = first.compactMap(jsonInt)
                if let formatted = IngestText.formatDateParts(numbers) { return formatted }
            }
            if let raw = jsonString(object["raw"]) ?? jsonString(object["date-time"]) {
                let normalized = IngestText.normalizeDate(raw)
                if !normalized.isEmpty { return normalized }
            }
        }
        return nil
    }

    private static func institutionName(_ value: Any?) -> String? {
        if let text = jsonString(value) { return IngestText.plain(text) }
        let rows: [Any]
        if let array = value as? [Any] {
            rows = array
        } else if let one = value as? [String: Any] {
            rows = [one]
        } else {
            return nil
        }
        for row in rows {
            if let text = jsonString(row) { return IngestText.plain(text) }
            if let object = row as? [String: Any], let name = jsonString(object["name"]) {
                return IngestText.plain(name)
            }
        }
        return nil
    }

    private static func eventName(_ value: Any?) -> String? {
        guard let object = value as? [String: Any] else { return nil }
        return jsonString(object["name"]).map(IngestText.plain)
    }

    private static func eventLocation(_ value: Any?) -> String? {
        guard let object = value as? [String: Any] else { return nil }
        return jsonString(object["location"]).map(IngestText.plain)
    }

    /// PDF links whose content type is `application/pdf` and that are marked as readable.
    /// Text-mining links are skipped unless they also carry an open-access marker.
    private static func accessiblePDF(_ value: Any?) -> URL? {
        guard let links = value as? [Any] else { return nil }
        for row in links {
            guard let link = row as? [String: Any],
                  let raw = jsonString(link["URL"]),
                  let url = URL(string: raw) else { continue }
            let type = (jsonString(link["content-type"]) ?? "")
                .split(separator: ";")
                .first
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
            guard type == "application/pdf" else { continue }
            if isAccessible(link) { return url }
        }
        return nil
    }

    private static func isAccessible(_ link: [String: Any]) -> Bool {
        if let access = jsonString(link["access"])?.lowercased(), ["open", "accessible", "yes", "free"].contains(access) {
            return true
        }
        if let flag = link["accessible"] as? Bool, flag { return true }
        if let flag = jsonString(link["accessible"])?.lowercased(), ["true", "yes", "open", "1"].contains(flag) {
            return true
        }
        let intended = (jsonString(link["intended-application"]) ?? "").lowercased()
        return intended.isEmpty || intended == "unspecified" || intended == "similarity-checking"
    }

    private static func jsonObject(_ data: Data) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: data)
        guard let dictionary = object as? [String: Any] else {
            throw IngestError.invalidResponse("Metadata response was not a JSON object")
        }
        return dictionary
    }
}

func jsonString(_ value: Any?) -> String? {
    switch value {
    case let text as String:
        let collapsed = IngestText.collapseWhitespace(text)
        return collapsed.isEmpty ? nil : collapsed
    case let number as NSNumber:
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        return number.stringValue
    default:
        return nil
    }
}

func jsonInt(_ value: Any?) -> Int? {
    switch value {
    case let number as NSNumber:
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        return number.intValue
    case let text as String:
        return Int(text)
    default:
        return nil
    }
}

func jsonStrings(_ value: Any?) -> [String] {
    switch value {
    case let text as String:
        return jsonString(text).map { [$0] } ?? []
    case let array as [Any]:
        return array.compactMap { jsonString($0) }
    default:
        return []
    }
}
