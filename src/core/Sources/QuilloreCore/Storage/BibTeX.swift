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
        parseWithDiagnostics(raw).entries
    }

    static func parseWithDiagnostics(_ raw: String) -> (entries: [ParsedBibTeXEntry], errors: [String]) {
        var entries: [ParsedBibTeXEntry] = []
        var errors: [String] = []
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

            if entryType.isEmpty {
                _ = readBraced(open: closeChar == "}" ? "{" : "(", close: closeChar)
                errors.append("@: \(LibraryError.invalidArgument("缺少 BibTeX 条目类型"))")
                continue
            }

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
            guard !rawTitle.isEmpty else {
                let label = citeKey.isEmpty ? "@\(entryType)" : citeKey
                errors.append("\(label): \(LibraryError.invalidArgument("文献标题不能为空"))")
                continue
            }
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

        return (entries, errors)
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
        let (parsed, parseErrors) = BibTeXImporter.parseWithDiagnostics(content)
        guard !parsed.isEmpty else {
            return BibTeXImportSummary(importedCount: 0, duplicateCount: 0, itemKeys: [], errors: parseErrors)
        }
        try guardProductionVault()

        struct SidecarWrite: Sendable {
            let folderRelPath: String
            let metaData: Data
            let isNewItem: Bool
        }

        struct BatchResult: Sendable {
            let importedCount: Int
            let duplicateCount: Int
            let itemKeys: [String]
            let errors: [String]
            let sidecarWrites: [SidecarWrite]
            let didMutate: Bool
        }

        let cleanedTags = CRUDHelpers.uniqueTrimmedStrings(tags)
        let sortedTags = cleanedTags.sorted()
        let now = Int64(Date().timeIntervalSince1970)

        let batch = try database.write { db -> BatchResult in
            var existingByDOI: [String: String] = [:]
            var existingByArxiv: [String: String] = [:]
            var existingByCiteKey: [String: String] = [:]
            let existingRows = try Row.fetchAll(
                db,
                sql: "SELECT zotero_key, cite_key, doi, arxiv_id FROM items WHERE trashed_at IS NULL"
            )
            for row in existingRows {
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

            var usedCiteKeys = Set(
                try String.fetchAll(db, sql: "SELECT cite_key FROM items WHERE cite_key IS NOT NULL")
            )

            var resolvedCollections: [String] = []
            var seenCollections = Set<String>()
            var collectionResolutionError: Error?
            for spec in collectionKeys {
                let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                do {
                    let colKey = try Self.resolveCollectionKey(trimmed, db: db)
                    if seenCollections.insert(colKey).inserted {
                        resolvedCollections.append(colKey)
                    }
                } catch {
                    collectionResolutionError = error
                    break
                }
            }

            let resolvedCollectionPaths: [String]
            if resolvedCollections.isEmpty {
                resolvedCollectionPaths = []
            } else {
                let collections = try Self.fetchCollections(db)
                let byKey = Dictionary(uniqueKeysWithValues: collections.map { ($0.key, $0) })
                resolvedCollectionPaths = resolvedCollections
                    .map { Self.sanitizedPath(of: $0, in: byKey) }
                    .sorted()
            }

            var ensuredTagsInTable = false
            func ensureTagsExist() throws {
                guard !ensuredTagsInTable, !cleanedTags.isEmpty else { return }
                for tag in cleanedTags {
                    try db.execute(sql: "INSERT OR IGNORE INTO tags (name) VALUES (?)", arguments: [tag])
                }
                ensuredTagsInTable = true
            }

            let insertItemStatement = try db.makeStatement(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year, date_raw, venue, doi, arxiv_id, url,
                    abstract, cite_key, folder_rel_path, extra, raw_zotero_json, version, sync_state,
                    last_synced_json, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 'dirty', NULL, ?, ?)
                """
            )
            let insertCollectionItemStatement = try db.makeStatement(
                sql: "INSERT OR IGNORE INTO collection_items (collection_key, item_key) VALUES (?, ?)"
            )
            let insertItemTagStatement = try db.makeStatement(
                sql: "INSERT OR IGNORE INTO item_tags (item_key, tag_name, tag_type) VALUES (?, ?, 0)"
            )

            var importedCount = 0
            var duplicateCount = 0
            var itemKeys: [String] = []
            var errors = parseErrors
            var newlyCreatedKeys = Set<String>()
            var duplicateKeysToOrganize: [String] = []
            var seenDuplicateKeys = Set<String>()
            var dirtySearchKeys = Set<String>()
            var sidecarWrites: [SidecarWrite] = []

            for entry in parsed {
                let duplicateKey: String? =
                    entry.doi.flatMap { existingByDOI[$0.lowercased()] }
                    ?? entry.arxivID.flatMap { existingByArxiv[$0.lowercased()] }
                    ?? (!entry.citeKey.isEmpty ? existingByCiteKey[entry.citeKey.lowercased()] : nil)

                if let existingKey = duplicateKey {
                    duplicateCount += 1
                    itemKeys.append(existingKey)
                    if !newlyCreatedKeys.contains(existingKey), seenDuplicateKeys.insert(existingKey).inserted {
                        duplicateKeysToOrganize.append(existingKey)
                    }
                    continue
                }

                let entryLabel = entry.citeKey.isEmpty ? entry.title : entry.citeKey
                if let collectionResolutionError {
                    errors.append("\(entryLabel): \(collectionResolutionError)")
                    continue
                }

                do {
                    let prepared = try CRUDHelpers.prepareCreateItem(CreateItemInput(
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

                    try ensureTagsExist()
                    let itemKey = try CRUDHelpers.allocateUniqueKey(db)
                    let preferredCite = CiteKey.preferred(
                        extra: nil,
                        citationKeyField: nil,
                        authorLastName: prepared.firstAuthor,
                        year: prepared.year,
                        title: prepared.title
                    )
                    let citeKey = allocateUniqueCiteKey(preferred: preferredCite, used: &usedCiteKeys)
                    let folderRelPath = VaultPath.libraryFolderRelativePath(
                        year: prepared.year,
                        firstAuthorLastName: prepared.firstAuthor,
                        title: prepared.title,
                        zoteroKey: itemKey
                    )

                    let zoteroObject = prepared.zoteroObject(itemKey: itemKey, resolvedCollections: resolvedCollections)
                    let resolvedExtra = CRUDHelpers.trimmedNonEmpty(zoteroObject["extra"] as? String)
                    let resolvedVenue = ZoteroVenue.extract(from: zoteroObject)
                    let rawZoteroJSON = try StableJSON.string(from: zoteroObject, pretty: false)
                    let metaData = try StableJSON.data(
                        from: [
                            "attachments": [[String: Any]](),
                            "cite_key": citeKey,
                            "collections": resolvedCollectionPaths,
                            "tags": sortedTags,
                            "zotero": zoteroObject,
                        ],
                        pretty: true
                    )

                    try insertItemStatement.execute(
                        arguments: [
                            itemKey,
                            prepared.itemType,
                            prepared.title,
                            prepared.creatorsJSON,
                            prepared.year,
                            prepared.effectiveDateRaw,
                            resolvedVenue,
                            prepared.doi,
                            prepared.arxivID,
                            prepared.url,
                            prepared.abstract,
                            citeKey,
                            folderRelPath,
                            resolvedExtra,
                            rawZoteroJSON,
                            now,
                            now,
                        ]
                    )

                    for collectionKey in resolvedCollections {
                        try insertCollectionItemStatement.execute(arguments: [collectionKey, itemKey])
                    }
                    for tag in prepared.cleanedTags {
                        try insertItemTagStatement.execute(arguments: [itemKey, tag])
                    }

                    try Self.markDirty(
                        db,
                        entityType: OutboxEntityType.item.rawValue,
                        entityKey: itemKey,
                        table: "items",
                        payload: rawZoteroJSON,
                        now: now
                    )

                    importedCount += 1
                    itemKeys.append(itemKey)
                    newlyCreatedKeys.insert(itemKey)
                    dirtySearchKeys.insert(itemKey)
                    sidecarWrites.append(SidecarWrite(folderRelPath: folderRelPath, metaData: metaData, isNewItem: true))

                    if let doi = entry.doi { existingByDOI[doi.lowercased()] = itemKey }
                    if let arxiv = entry.arxivID { existingByArxiv[arxiv.lowercased()] = itemKey }
                    if !entry.citeKey.isEmpty { existingByCiteKey[entry.citeKey.lowercased()] = itemKey }
                } catch {
                    errors.append("\(entryLabel): \(error)")
                }
            }

            var modifiedDuplicateCount = 0
            if !duplicateKeysToOrganize.isEmpty,
               collectionResolutionError == nil,
               (!resolvedCollections.isEmpty || !cleanedTags.isEmpty) {
                try ensureTagsExist()

                var folderByDuplicateKey: [String: String] = [:]
                try CRUDHelpers.forEachChunk(duplicateKeysToOrganize, size: Self.sqliteInChunkSize) { chunk in
                    let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                    let rows = try Row.fetchAll(
                        db,
                        sql: "SELECT zotero_key, folder_rel_path FROM items WHERE zotero_key IN (\(placeholders))",
                        arguments: StatementArguments(chunk)
                    )
                    for row in rows {
                        let key: String = row["zotero_key"]
                        let folder: String = row["folder_rel_path"]
                        folderByDuplicateKey[key] = folder
                    }
                }

                for dupKey in duplicateKeysToOrganize {
                    guard let folderRelPath = folderByDuplicateKey[dupKey] else { continue }
                    var changed = false
                    for colKey in resolvedCollections {
                        try insertCollectionItemStatement.execute(arguments: [colKey, dupKey])
                        if db.changesCount > 0 { changed = true }
                    }
                    for tag in cleanedTags {
                        try insertItemTagStatement.execute(arguments: [dupKey, tag])
                        if db.changesCount > 0 { changed = true }
                    }
                    if changed {
                        try Self.syncItemSnapshot(db, itemKey: dupKey)
                        dirtySearchKeys.insert(dupKey)
                        let payload = try String.fetchOne(
                            db,
                            sql: "SELECT raw_zotero_json FROM items WHERE zotero_key = ?",
                            arguments: [dupKey]
                        ) ?? "{}"
                        try Self.markDirty(
                            db,
                            entityType: OutboxEntityType.item.rawValue,
                            entityKey: dupKey,
                            table: "items",
                            payload: payload,
                            now: now
                        )
                        let meta = try Self.metaObject(db, itemKey: dupKey)
                        let metaData = try StableJSON.data(from: meta, pretty: true)
                        sidecarWrites.append(SidecarWrite(folderRelPath: folderRelPath, metaData: metaData, isNewItem: false))
                        modifiedDuplicateCount += 1
                    }
                }
            }

            if !dirtySearchKeys.isEmpty {
                try Self.refreshSearchIndices(db, itemKeys: dirtySearchKeys)
            }

            return BatchResult(
                importedCount: importedCount,
                duplicateCount: duplicateCount,
                itemKeys: itemKeys,
                errors: errors,
                sidecarWrites: sidecarWrites,
                didMutate: importedCount > 0 || modifiedDuplicateCount > 0
            )
        }

        let layout = VaultLayout(root: vaultRoot)
        let fm = FileManager.default
        let emptyNotesData = Data(NoteText.notesFile(notes: []).utf8)
        let emptyAnnotationsData = Data("[]\n".utf8)

        for write in batch.sidecarWrites {
            if write.isNewItem {
                let folderURL = try layout.url(relativePath: write.folderRelPath)
                try fm.createDirectory(at: folderURL, withIntermediateDirectories: true)
                try write.metaData.write(to: folderURL.appendingPathComponent("meta.json"), options: .atomic)
                try emptyNotesData.write(to: folderURL.appendingPathComponent("notes.md"), options: .atomic)
                let annotationsURL = folderURL.appendingPathComponent("annotations.json")
                if !fm.fileExists(atPath: annotationsURL.storagePath) {
                    try emptyAnnotationsData.write(to: annotationsURL, options: .atomic)
                }
            } else if let folderURL = try? layout.url(relativePath: write.folderRelPath),
                      fm.fileExists(atPath: folderURL.storagePath) {
                try? write.metaData.write(to: folderURL.appendingPathComponent("meta.json"), options: .atomic)
            }
        }

        if batch.didMutate {
            try reproject()
            VaultChangeNotifier.shared.vaultDidChange()
        }

        return BibTeXImportSummary(
            importedCount: batch.importedCount,
            duplicateCount: batch.duplicateCount,
            itemKeys: batch.itemKeys,
            errors: batch.errors
        )
    }
}
