import Foundation
import GRDB

/// One BibTeX record. `bibtex` is a complete entry ending in a newline.
public struct BibliographyEntry: Sendable, Equatable {
    public var itemKey: String
    public var citeKey: String
    public var bibtex: String

    public init(itemKey: String, citeKey: String, bibtex: String) {
        self.itemKey = itemKey
        self.citeKey = citeKey
        self.bibtex = bibtex
    }
}

enum BibTeX {
    static func entry(
        citeKey: String,
        itemType: String,
        title: String,
        creators: [LibraryCreator],
        year: Int?,
        venue: String?,
        doi: String?,
        url: String?,
        arxivID: String?,
        primaryClass: String?,
        fields: [String: String]
    ) -> String {
        let mapped = mapping(itemType)
        var lines: [(String, String)] = []

        if let author = authorField(creators) {
            lines.append(("author", author))
        }
        lines.append(("title", "{\(escape(title))}"))
        if let year {
            lines.append(("year", String(year)))
        }
        if mapped.venueField == "journal", let venue, !venue.isEmpty {
            lines.append(("journal", escape(venue)))
        }
        if mapped.venueField == "booktitle" {
            let book = bookTitle(itemType: itemType, venue: venue, fields: fields)
            if let book, !book.isEmpty {
                lines.append(("booktitle", escape(book)))
            }
        }
        append(field: "volume", value: fields["volume"], escape: true, to: &lines)
        append(field: "number", value: number(fields), escape: true, to: &lines)
        append(field: "pages", value: fields["pages"], escape: true, to: &lines)
        append(field: "publisher", value: fields["publisher"], escape: true, to: &lines)
        append(field: "doi", value: doi, escape: false, to: &lines)
        append(field: "url", value: url, escape: false, to: &lines)
        if let arxivID, !arxivID.isEmpty {
            lines.append(("eprint", escape(arxivID)))
            lines.append(("archivePrefix", "arXiv"))
            if let primaryClass, !primaryClass.isEmpty {
                lines.append(("primaryClass", escape(primaryClass)))
            }
        }

        var text = "@\(mapped.kind){\(citeKey),\n"
        for (index, line) in lines.enumerated() {
            let comma = index == lines.count - 1 ? "" : ","
            text += "  \(line.0) = {\(line.1)}\(comma)\n"
        }
        text += "}\n"
        return text
    }

    static func escape(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "\\": output += "\\textbackslash{}"
            case "&": output += "\\&"
            case "%": output += "\\%"
            case "$": output += "\\$"
            case "#": output += "\\#"
            case "_": output += "\\_"
            case "{": output += "\\{"
            case "}": output += "\\}"
            case "~": output += "\\textasciitilde{}"
            case "^": output += "\\textasciicircum{}"
            default: output.append(character)
            }
        }
        return output
    }

    private static func mapping(_ itemType: String) -> (kind: String, venueField: String?) {
        switch itemType {
        case "journalArticle":
            return ("article", "journal")
        case "conferencePaper":
            return ("inproceedings", "booktitle")
        case "preprint":
            return ("misc", nil)
        case "book":
            return ("book", nil)
        case "bookSection":
            return ("incollection", "booktitle")
        case "thesis":
            return ("phdthesis", nil)
        case "report":
            return ("techreport", nil)
        default:
            return ("misc", nil)
        }
    }

    private static func bookTitle(itemType: String, venue: String?, fields: [String: String]) -> String? {
        if itemType == "bookSection" {
            if let book = nonEmpty(fields["bookTitle"]) { return book }
        }
        return nonEmpty(venue)
    }

    private static func number(_ fields: [String: String]) -> String? {
        nonEmpty(fields["issue"]) ?? nonEmpty(fields["number"]) ?? nonEmpty(fields["reportNumber"])
    }

    private static func append(field: String, value: String?, escape shouldEscape: Bool, to lines: inout [(String, String)]) {
        guard let value = nonEmpty(value) else { return }
        lines.append((field, shouldEscape ? escape(value) : value))
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func normalizeDOI(_ raw: String) -> String {
        var s = IngestText.trimDOI(raw)
        for prefix in ["https://doi.org/", "http://doi.org/", "https://dx.doi.org/", "http://dx.doi.org/", "doi:"] {
            if s.lowercased().hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        return IngestText.trimDOI(s)
    }

    private static func authorField(_ creators: [LibraryCreator]) -> String? {
        let authors = creators.filter { $0.creatorType == "author" }
        let chosen = authors.isEmpty ? creators : authors
        guard !chosen.isEmpty else { return nil }
        return chosen.map(formatCreator).joined(separator: " and ")
    }

    private static func formatCreator(_ creator: LibraryCreator) -> String {
        if !creator.name.isEmpty {
            return "{\(escape(creator.name))}"
        }
        let last = escape(creator.lastName)
        let first = escape(creator.firstName)
        if first.isEmpty { return last }
        if last.isEmpty { return first }
        return "\(last), \(first)"
    }
}

public struct ParsedBibTeXEntry: Codable, Equatable, Sendable {
    public var entryType: String
    public var citeKey: String
    public var itemType: String
    public var title: String
    public var authors: [String]
    public var year: Int?
    public var venue: String?
    public var publisher: String?
    public var volume: String?
    public var number: String?
    public var pages: String?
    public var doi: String?
    public var arxivID: String?
    public var url: String?
    public var abstract: String?

    public init(
        entryType: String,
        citeKey: String,
        itemType: String,
        title: String,
        authors: [String] = [],
        year: Int? = nil,
        venue: String? = nil,
        publisher: String? = nil,
        volume: String? = nil,
        number: String? = nil,
        pages: String? = nil,
        doi: String? = nil,
        arxivID: String? = nil,
        url: String? = nil,
        abstract: String? = nil
    ) {
        self.entryType = entryType
        self.citeKey = citeKey
        self.itemType = itemType
        self.title = title
        self.authors = authors
        self.year = year
        self.venue = venue
        self.publisher = publisher
        self.volume = volume
        self.number = number
        self.pages = pages
        self.doi = doi
        self.arxivID = arxivID
        self.url = url
        self.abstract = abstract
    }
}

public struct BibTeXImportSummary: Codable, Equatable, Sendable {
    public var importedCount: Int
    public var duplicateCount: Int
    public var itemKeys: [String]
    public var errors: [String]

    public init(importedCount: Int, duplicateCount: Int, itemKeys: [String], errors: [String] = []) {
        self.importedCount = importedCount
        self.duplicateCount = duplicateCount
        self.itemKeys = itemKeys
        self.errors = errors
    }
}

public enum BibTeXImporter {
    public static func parse(_ raw: String) -> [ParsedBibTeXEntry] {
        var entries: [ParsedBibTeXEntry] = []
        let chars = Array(raw.unicodeScalars)
        var i = 0
        let count = chars.count

        func skipWS() {
            while i < count, CharacterSet.whitespacesAndNewlines.contains(chars[i]) {
                i += 1
            }
        }

        func readIdentifier() -> String {
            var out = ""
            while i < count {
                let s = chars[i]
                if CharacterSet.alphanumerics.contains(s) || s == "_" || s == "-" || s == ":" || s == "." || s == "/" || s == "+" {
                    out.append(Character(s))
                    i += 1
                } else {
                    break
                }
            }
            return out
        }

        func readBraced(open: UnicodeScalar, close: UnicodeScalar) -> String {
            i += 1
            var depth = 1
            var out = ""
            while i < count, depth > 0 {
                let s = chars[i]
                if s == "\\", i + 1 < count {
                    out.append(Character(s))
                    i += 1
                    out.append(Character(chars[i]))
                    i += 1
                    continue
                }
                if s == open {
                    depth += 1
                } else if s == close {
                    depth -= 1
                    if depth == 0 {
                        i += 1
                        break
                    }
                }
                out.append(Character(s))
                i += 1
            }
            return out
        }

        func readQuoted() -> String {
            i += 1
            var depth = 0
            var out = ""
            while i < count {
                let s = chars[i]
                if s == "\\", i + 1 < count {
                    out.append(Character(s))
                    i += 1
                    out.append(Character(chars[i]))
                    i += 1
                    continue
                }
                if s == "{" { depth += 1 }
                else if s == "}" && depth > 0 { depth -= 1 }
                else if s == "\"" && depth == 0 {
                    i += 1
                    break
                }
                out.append(Character(s))
                i += 1
            }
            return out
        }

        func readValue() -> String {
            var parts: [String] = []
            while i < count {
                skipWS()
                guard i < count else { break }
                let s = chars[i]
                if s == "{" {
                    parts.append(readBraced(open: "{", close: "}"))
                } else if s == "\"" {
                    parts.append(readQuoted())
                } else {
                    let word = readIdentifier()
                    if !word.isEmpty {
                        parts.append(word)
                    } else {
                        break
                    }
                }
                skipWS()
                if i < count, chars[i] == "#" {
                    i += 1
                    continue
                }
                break
            }
            return parts.joined()
        }

        while i < count {
            if chars[i] != "@" {
                i += 1
                continue
            }
            i += 1
            skipWS()
            let entryType = readIdentifier().lowercased()
            skipWS()
            guard i < count, (chars[i] == "{" || chars[i] == "(") else { continue }
            let closeChar: UnicodeScalar = chars[i] == "{" ? "}" : ")"
            i += 1

            if entryType == "comment" || entryType == "preamble" || entryType == "string" {
                _ = readBraced(open: closeChar == "}" ? "{" : "(", close: closeChar)
                continue
            }

            skipWS()
            let citeKey = readIdentifier()
            skipWS()
            if i < count, chars[i] == "," {
                i += 1
            }

            var fields: [String: String] = [:]
            while i < count {
                skipWS()
                guard i < count else { break }
                if chars[i] == closeChar {
                    i += 1
                    break
                }
                if chars[i] == "," {
                    i += 1
                    continue
                }
                let fieldName = readIdentifier().lowercased()
                skipWS()
                guard !fieldName.isEmpty else {
                    i += 1
                    continue
                }
                if i < count, chars[i] == "=" {
                    i += 1
                    let rawValue = readValue()
                    fields[fieldName] = unescapeBibTeX(rawValue)
                }
                skipWS()
                if i < count, chars[i] == "," {
                    i += 1
                }
            }

            let rawTitle = (fields["title"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawTitle.isEmpty else { continue }
            let year = fields["year"].flatMap { PublicationYear.parse($0) }
            let venue = nonEmpty(fields["journal"])
                ?? nonEmpty(fields["booktitle"])
                ?? nonEmpty(fields["conference"])
            let authors = splitAuthors(fields["author"])
            let doi = nonEmpty(fields["doi"]).map(normalizeDOI)
            let arxiv = extractArxivID(fields: fields)
            let url = nonEmpty(fields["url"])
            let itemType = mapItemType(entryType: entryType, hasArxiv: arxiv != nil && venue == nil)

            entries.append(ParsedBibTeXEntry(
                entryType: entryType,
                citeKey: citeKey,
                itemType: itemType,
                title: rawTitle,
                authors: authors,
                year: year,
                venue: venue,
                publisher: nonEmpty(fields["publisher"]) ?? nonEmpty(fields["organization"]),
                volume: nonEmpty(fields["volume"]),
                number: nonEmpty(fields["number"]) ?? nonEmpty(fields["issue"]),
                pages: nonEmpty(fields["pages"])?.replacingOccurrences(of: "--", with: "-"),
                doi: doi,
                arxivID: arxiv,
                url: url,
                abstract: nonEmpty(fields["abstract"])
            ))
        }

        return entries
    }

    private static func mapItemType(entryType: String, hasArxiv: Bool) -> String {
        switch entryType {
        case "article":
            return hasArxiv ? "preprint" : "journalArticle"
        case "inproceedings", "proceedings", "conference":
            return "conferencePaper"
        case "book":
            return "book"
        case "incollection", "inbook":
            return "bookSection"
        case "phdthesis", "mastersthesis":
            return "thesis"
        case "techreport":
            return "report"
        case "misc", "unpublished":
            return hasArxiv ? "preprint" : "journalArticle"
        default:
            return hasArxiv ? "preprint" : "journalArticle"
        }
    }

    private static func extractArxivID(fields: [String: String]) -> String? {
        if let eprint = nonEmpty(fields["eprint"]) {
            if let canonical = IngestSource.canonicalArxivID(in: eprint) {
                return canonical.id
            }
            let prefix = (fields["archiveprefix"] ?? "").lowercased()
            if prefix == "arxiv" {
                return eprint
            }
        }
        if let url = nonEmpty(fields["url"]), let canonical = IngestSource.canonicalArxivID(in: url) {
            return canonical.id
        }
        return nil
    }

    private static func splitAuthors(_ raw: String?) -> [String] {
        guard let raw = nonEmpty(raw) else { return [] }
        guard let regex = try? NSRegularExpression(pattern: #"\s+and\s+"#, options: [.caseInsensitive]) else {
            return [raw]
        }
        let range = NSRange(raw.startIndex..., in: raw)
        var last = raw.startIndex
        var parts: [String] = []
        for match in regex.matches(in: raw, options: [], range: range) {
            if let r = Range(match.range, in: raw) {
                parts.append(String(raw[last..<r.lowerBound]))
                last = r.upperBound
            }
        }
        parts.append(String(raw[last...]))
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func normalizeDOI(_ raw: String) -> String {
        var s = IngestText.trimDOI(raw)
        for prefix in ["https://doi.org/", "http://doi.org/", "https://dx.doi.org/", "http://dx.doi.org/", "doi:"] {
            if s.lowercased().hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        return IngestText.trimDOI(s)
    }

    private static func unescapeBibTeX(_ raw: String) -> String {
        var s = raw
        let replacements: [(String, String)] = [
            ("\\textbackslash{}", "\\"),
            ("\\textasciitilde{}", "~"),
            ("\\textasciicircum{}", "^"),
            ("\\&", "&"),
            ("\\_", "_"),
            ("\\%", "%"),
            ("\\$", "$"),
            ("\\#", "#"),
            ("\\{", "{"),
            ("\\}", "}"),
        ]
        for (target, replacement) in replacements {
            s = s.replacingOccurrences(of: target, with: replacement)
        }
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("{"), s.hasSuffix("}"), s.count >= 2 {
            let inner = String(s.dropFirst().dropLast())
            var depth = 0
            var balanced = true
            for ch in inner {
                if ch == "{" { depth += 1 }
                else if ch == "}" {
                    depth -= 1
                    if depth < 0 { balanced = false; break }
                }
            }
            if balanced && depth == 0 {
                s = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                break
            }
        }
        return s.replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "")
    }
}

public enum BibTeXExporter {
    /// Atomically exports BibTeX for the target collection (or entire library if nil/"all") to `outputURL`.
    @discardableResult
    public static func exportAtomic(
        store: LibraryStore,
        collectionKey: String?,
        to outputURL: URL
    ) throws -> Int {
        let normalizedCollection: String?
        if let raw = collectionKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           raw != "all" {
            normalizedCollection = raw
        } else {
            normalizedCollection = nil
        }

        let entries = try store.bibliography(collection: normalizedCollection, ids: nil)
        let body = entries.map(\.bibtex).joined(separator: "\n")
        let data = Data(body.utf8)

        let fm = FileManager.default
        let dir = outputURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let temp = dir.appendingPathComponent(".\(outputURL.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: temp)
            if fm.fileExists(atPath: outputURL.path) {
                _ = try fm.replaceItemAt(outputURL, withItemAt: temp)
            } else {
                try fm.moveItem(at: temp, to: outputURL)
            }
        } catch {
            if fm.fileExists(atPath: temp.path) {
                try? fm.removeItem(at: temp)
            }
            throw error
        }
        return entries.count
    }
}

extension LibraryStore {
    public func importBibTeX(
        from url: URL,
        collectionKeys: [String] = [],
        tags: [String] = []
    ) throws -> BibTeXImportSummary {
        let content = try String(contentsOf: url, encoding: .utf8)
        return try importBibTeX(content: content, collectionKeys: collectionKeys, tags: tags)
    }

    public func importBibTeX(
        content: String,
        collectionKeys: [String] = [],
        tags: [String] = []
    ) throws -> BibTeXImportSummary {
        let parsed = BibTeXImporter.parse(content)
        guard !parsed.isEmpty else {
            return BibTeXImportSummary(importedCount: 0, duplicateCount: 0, itemKeys: [], errors: [])
        }

        var existingByDOI: [String: String] = [:]
        var existingByArxiv: [String: String] = [:]
        var existingByCiteKey: [String: String] = [:]
        try database.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT zotero_key, cite_key, doi, arxiv_id FROM items WHERE trashed_at IS NULL"
            )
            for row in rows {
                let itemKey: String = row["zotero_key"]
                if let cite: String = row["cite_key"], !cite.isEmpty {
                    existingByCiteKey[cite.lowercased()] = itemKey
                }
                if let doi: String = row["doi"], !doi.isEmpty {
                    existingByDOI[IngestText.trimDOI(doi).lowercased()] = itemKey
                }
                if let arxiv: String = row["arxiv_id"], !arxiv.isEmpty {
                    existingByArxiv[arxiv.lowercased()] = itemKey
                }
            }
        }

        var importedCount = 0
        var duplicateCount = 0
        var itemKeys: [String] = []
        var errors: [String] = []

        for entry in parsed {
            let duplicateKey: String? =
                entry.doi.flatMap { existingByDOI[$0.lowercased()] }
                ?? entry.arxivID.flatMap { existingByArxiv[$0.lowercased()] }
                ?? (!entry.citeKey.isEmpty ? existingByCiteKey[entry.citeKey.lowercased()] : nil)

            if let existingKey = duplicateKey {
                duplicateCount += 1
                itemKeys.append(existingKey)
                if !collectionKeys.isEmpty || !tags.isEmpty {
                    try? batchOrganize(
                        itemKeys: [existingKey],
                        addCollections: collectionKeys,
                        removeCollections: [],
                        addTags: tags,
                        removeTags: []
                    )
                }
                continue
            }

            do {
                let createdKey = try createItem(CreateItemInput(
                    itemType: entry.itemType,
                    title: entry.title,
                    authors: entry.authors,
                    year: entry.year,
                    dateRaw: entry.year.map(String.init),
                    venue: entry.venue,
                    publisher: entry.publisher,
                    pages: entry.pages,
                    volume: entry.volume,
                    issue: entry.number,
                    place: nil,
                    doi: entry.doi,
                    arxivID: entry.arxivID,
                    url: entry.url,
                    abstract: entry.abstract,
                    collectionKeys: collectionKeys,
                    tags: tags
                ))
                importedCount += 1
                itemKeys.append(createdKey)
                if let doi = entry.doi { existingByDOI[doi.lowercased()] = createdKey }
                if let arxiv = entry.arxivID { existingByArxiv[arxiv.lowercased()] = createdKey }
                if !entry.citeKey.isEmpty { existingByCiteKey[entry.citeKey.lowercased()] = createdKey }
            } catch {
                errors.append("\(entry.citeKey.isEmpty ? entry.title : entry.citeKey): \(error)")
            }
        }

        return BibTeXImportSummary(
            importedCount: importedCount,
            duplicateCount: duplicateCount,
            itemKeys: itemKeys,
            errors: errors
        )
    }
}
