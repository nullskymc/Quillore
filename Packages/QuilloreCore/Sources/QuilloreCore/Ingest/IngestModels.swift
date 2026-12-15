import Foundation

public enum IngestError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    case unrecognizedInput(String)
    case fileNotFound(String)
    case notAPDF(String)
    case httpStatus(code: Int, url: String, detail: String)
    case invalidResponse(String)
    case payloadTooLarge(limit: Int, actual: Int)
    case notPDFContent(String)
    case timedOut(String)
    case refusedPath(String)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .unrecognizedInput(let raw):
            return "Unrecognized ingest source: \(raw)"
        case .fileNotFound(let path):
            return "File not found: \(path)"
        case .notAPDF(let path):
            return "Not a PDF: \(path)"
        case .httpStatus(let code, let url, let detail):
            if detail.isEmpty { return "HTTP \(code) from \(url)" }
            return "HTTP \(code) from \(url): \(detail)"
        case .invalidResponse(let detail):
            return detail
        case .payloadTooLarge(let limit, let actual):
            return "Response is \(actual) bytes, over the \(limit) byte limit"
        case .notPDFContent(let detail):
            return detail.isEmpty ? "Downloaded file is not a PDF" : "Downloaded file is not a PDF: \(detail)"
        case .timedOut(let url):
            return "Timed out requesting \(url)"
        case .refusedPath(let path):
            return "Refusing to write \(path)"
        }
    }
}

public struct IngestOptions: Equatable, Sendable {
    public var mailto: String?
    public var userAgent: String?
    /// Per-attempt timeout. Retries get a fresh budget.
    public var timeout: TimeInterval
    public var maxAttempts: Int
    /// HTML and other non-PDF metadata responses.
    public var maxHTMLBytes: Int
    /// PDF download and remote-PDF sniffing.
    public var maxPDFBytes: Int
    public var retryStatuses: Set<Int>
    /// Skip Crossref, arXiv, and other network metadata lookups. Local PDFs still yield identifiers found in the file.
    public var offline: Bool

    public init(
        mailto: String? = nil,
        userAgent: String? = nil,
        timeout: TimeInterval = 30,
        maxAttempts: Int = 4,
        maxHTMLBytes: Int = 5 * 1024 * 1024,
        maxPDFBytes: Int = 300 * 1024 * 1024,
        retryStatuses: Set<Int> = [429, 500, 502, 503, 504],
        offline: Bool = false
    ) {
        self.mailto = mailto
        self.userAgent = userAgent
        self.timeout = timeout
        self.maxAttempts = max(1, maxAttempts)
        self.maxHTMLBytes = maxHTMLBytes
        self.maxPDFBytes = maxPDFBytes
        self.retryStatuses = retryStatuses
        self.offline = offline
    }

    public static let defaultMaxHTMLBytes = 5 * 1024 * 1024
    public static let defaultMaxPDFBytes = 300 * 1024 * 1024

    /// `Quillore/<version>` plus an optional `(mailto:…)` comment.
    public func resolvedUserAgent() -> String {
        let base = userAgent?.trimmingCharacters(in: .whitespacesAndNewlines)
        let product = (base?.isEmpty == false ? base! : "Quillore/\(QuilloreVersion.current)")
        guard let mailto = mailto?.trimmingCharacters(in: .whitespacesAndNewlines), !mailto.isEmpty else {
            return product
        }
        return "\(product) (mailto:\(mailto))"
    }
}

public struct TaskRetrySleeper: RetrySleeper {
    public init() {}

    public func sleep(seconds: Int) async throws {
        guard seconds > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
    }
}

public protocol IngestKeyGenerator: Sendable {
    func nextKey() -> String
}

public struct ZoteroKeyGenerator: IngestKeyGenerator {
    public init() {}

    public func nextKey() -> String {
        var generator = SystemRandomNumberGenerator()
        return ZoteroKey.generate(using: &generator)
    }
}

/// Where the bytes of the paper live. Metadata resolution does not archive them.
public enum IngestPDFSource: Equatable, Sendable {
    case remote(URL)
    case local(URL)
}

extension IngestPDFSource: Codable {
    private enum Kind: String, Codable {
        case remote
        case local
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case url
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .remote(let url):
            try container.encode(Kind.remote, forKey: .kind)
            try container.encode(url.absoluteString, forKey: .url)
        case .local(let url):
            try container.encode(Kind.local, forKey: .kind)
            try container.encode(url.path, forKey: .url)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        let raw = try container.decode(String.self, forKey: .url)
        switch kind {
        case .remote:
            guard let url = URL(string: raw) else {
                throw DecodingError.dataCorruptedError(forKey: .url, in: container, debugDescription: raw)
            }
            self = .remote(url)
        case .local:
            self = .local(URL(fileURLWithPath: raw))
        }
    }
}

public struct IngestIdentifiers: Codable, Equatable, Sendable {
    public var doi: String?
    public var arxivId: String?
    public var url: String?

    public init(doi: String? = nil, arxivId: String? = nil, url: String? = nil) {
        self.doi = doi
        self.arxivId = arxivId
        self.url = url
    }
}

public enum IngestMetadataSource: String, Codable, Equatable, Sendable {
    case arxiv
    case crossref
    case csl
    case html
    case pdf
    case webpage
}

public struct IngestProvenance: Codable, Equatable, Sendable {
    /// Authority that supplied the item fields.
    public var source: IngestMetadataSource
    /// True when the input was handed off to a different metadata authority, including Crossref → CSL.
    public var redirected: Bool
    /// Sources consulted, in order. Example: `["html", "crossref"]`.
    public var chain: [String]

    public init(source: IngestMetadataSource, redirected: Bool, chain: [String]) {
        self.source = source
        self.redirected = redirected
        self.chain = chain
    }
}

public struct IngestPDFFile: Codable, Equatable, Sendable {
    public var url: URL
    public var byteCount: Int64
    public var sha256: String

    public init(url: URL, byteCount: Int64, sha256: String) {
        self.url = url
        self.byteCount = byteCount
        self.sha256 = sha256
    }
}

/// Result of resolving one ingest input. Archiving, indexing, and the outbox are separate steps.
public struct IngestCandidate: Codable, Equatable, Sendable {
    public var zoteroKey: String
    public var itemData: ZoteroItemData
    public var pdf: IngestPDFSource?
    public var identifiers: IngestIdentifiers
    public var provenance: IngestProvenance
    public var warnings: [String]
    public var needsReview: Bool

    public init(
        zoteroKey: String,
        itemData: ZoteroItemData,
        pdf: IngestPDFSource?,
        identifiers: IngestIdentifiers,
        provenance: IngestProvenance,
        warnings: [String] = [],
        needsReview: Bool = false
    ) {
        self.zoteroKey = zoteroKey
        self.itemData = itemData
        self.pdf = pdf
        self.identifiers = identifiers
        self.provenance = provenance
        self.warnings = warnings
        self.needsReview = needsReview
    }
}

public struct ZoteroCreator: Equatable, Sendable {
    public var creatorType: String
    public var firstName: String
    public var lastName: String
    public var name: String?

    public init(creatorType: String, firstName: String, lastName: String, name: String? = nil) {
        self.creatorType = creatorType
        self.firstName = firstName
        self.lastName = lastName
        self.name = name
    }

    public var isInstitutional: Bool {
        let institutional = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !institutional.isEmpty && firstName.isEmpty && lastName.isEmpty
    }
}

extension ZoteroCreator: Codable {
    private enum CodingKeys: String, CodingKey {
        case creatorType
        case firstName
        case lastName
        case name
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(creatorType, forKey: .creatorType)
        if isInstitutional, let name {
            try container.encode(name, forKey: .name)
        } else {
            try container.encode(firstName, forKey: .firstName)
            try container.encode(lastName, forKey: .lastName)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        creatorType = try container.decodeIfPresent(String.self, forKey: .creatorType) ?? "author"
        firstName = try container.decodeIfPresent(String.self, forKey: .firstName) ?? ""
        lastName = try container.decodeIfPresent(String.self, forKey: .lastName) ?? ""
        name = try container.decodeIfPresent(String.self, forKey: .name)
    }
}

public struct ZoteroTag: Codable, Equatable, Sendable {
    public var tag: String
    public var type: Int

    public init(tag: String, type: Int = 0) {
        self.tag = tag
        self.type = type
    }
}

/// Zotero Web API v3 item `data` object.
///
/// `fields` uses official Zotero field names. `encodedJSON()` writes only fields the
/// item type allows, plus `itemType`, `title`, `creators`, `tags`, and `collections`.
public struct ZoteroItemData: Equatable, Sendable {
    public var key: String
    public var itemType: String
    public var title: String
    public var creators: [ZoteroCreator]
    public var fields: [String: String]
    public var tags: [ZoteroTag]
    public var collections: [String]

    public init(
        key: String,
        itemType: String,
        title: String,
        creators: [ZoteroCreator] = [],
        fields: [String: String] = [:],
        tags: [ZoteroTag] = [],
        collections: [String] = []
    ) {
        self.key = key
        self.itemType = itemType
        self.title = title
        self.creators = creators
        self.fields = fields
        self.tags = tags
        self.collections = collections
    }

    public var abstractNote: String? { fields["abstractNote"] }
    public var date: String? { fields["date"] }
    public var url: String? { fields["url"] }
    public var DOI: String? { fields["DOI"] }
    public var extra: String? { fields["extra"] }
    public var accessDate: String? { fields["accessDate"] }
    public var repository: String? { fields["repository"] }
    public var archiveID: String? { fields["archiveID"] }
    public var publicationTitle: String? { fields["publicationTitle"] }
    public var journalAbbreviation: String? { fields["journalAbbreviation"] }
    public var volume: String? { fields["volume"] }
    public var issue: String? { fields["issue"] }
    public var pages: String? { fields["pages"] }
    public var publisher: String? { fields["publisher"] }
    public var place: String? { fields["place"] }
    public var ISSN: String? { fields["ISSN"] }
    public var ISBN: String? { fields["ISBN"] }
    public var proceedingsTitle: String? { fields["proceedingsTitle"] }
    public var conferenceName: String? { fields["conferenceName"] }
    public var bookTitle: String? { fields["bookTitle"] }
    public var series: String? { fields["series"] }
    public var university: String? { fields["university"] }
    public var thesisType: String? { fields["thesisType"] }
    public var institution: String? { fields["institution"] }
    public var reportType: String? { fields["reportType"] }
    public var reportNumber: String? { fields["reportNumber"] }
    public var numPages: String? { fields["numPages"] }
    public var websiteTitle: String? { fields["websiteTitle"] }

    /// Stores `value` when the item type allows `name`. Empty values clear the field.
    public mutating func setField(_ name: String, _ value: String?) {
        let cleaned = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !cleaned.isEmpty else {
            fields.removeValue(forKey: name)
            return
        }
        guard ZoteroItemSchema.allows(field: name, itemType: itemType) else { return }
        fields[name] = cleaned
    }

    public func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

extension ZoteroItemData: Codable {
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: IngestJSONKey.self)
        try container.encode(key, forKey: IngestJSONKey("key"))
        try container.encode(itemType, forKey: IngestJSONKey("itemType"))
        try container.encode(title, forKey: IngestJSONKey("title"))
        try container.encode(creators, forKey: IngestJSONKey("creators"))
        let allowed = ZoteroItemSchema.fields(for: itemType)
        for (name, value) in fields where allowed.contains(name) && !value.isEmpty {
            try container.encode(value, forKey: IngestJSONKey(name))
        }
        try container.encode(tags, forKey: IngestJSONKey("tags"))
        try container.encode(collections, forKey: IngestJSONKey("collections"))
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: IngestJSONKey.self)
        key = try container.decodeIfPresent(String.self, forKey: IngestJSONKey("key")) ?? ""
        itemType = try container.decode(String.self, forKey: IngestJSONKey("itemType"))
        title = try container.decodeIfPresent(String.self, forKey: IngestJSONKey("title")) ?? ""
        creators = try container.decodeIfPresent([ZoteroCreator].self, forKey: IngestJSONKey("creators")) ?? []
        tags = try container.decodeIfPresent([ZoteroTag].self, forKey: IngestJSONKey("tags")) ?? []
        collections = try container.decodeIfPresent([String].self, forKey: IngestJSONKey("collections")) ?? []
        let structural: Set<String> = ["key", "itemType", "title", "creators", "tags", "collections"]
        var decoded: [String: String] = [:]
        for key in container.allKeys where !structural.contains(key.stringValue) {
            if let value = try? container.decode(String.self, forKey: key) {
                let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { decoded[key.stringValue] = cleaned }
            }
        }
        fields = decoded
    }
}

struct IngestJSONKey: CodingKey, Hashable {
    var stringValue: String
    var intValue: Int?

    init(_ string: String) {
        stringValue = string
        intValue = nil
    }

    init?(stringValue: String) {
        self.stringValue = stringValue
        intValue = nil
    }

    init?(intValue: Int) {
        return nil
    }
}

/// Official Zotero item fields (schema served by `https://api.zotero.org/schema`).
/// Title is stored on `ZoteroItemData.title`, not in `fields`.
public enum ZoteroItemSchema {
    public static let structuralKeys: Set<String> = [
        "key",
        "version",
        "itemType",
        "title",
        "creators",
        "tags",
        "collections",
        "relations",
        "dateAdded",
        "dateModified",
    ]

    public static func hasSchema(for itemType: String) -> Bool {
        fieldTable[itemType] != nil
    }

    public static func allows(field: String, itemType: String) -> Bool {
        fields(for: itemType).contains(field)
    }

    public static func allows(creatorType: String, itemType: String) -> Bool {
        creatorTypes(for: itemType).contains(creatorType)
    }

    public static func fields(for itemType: String) -> Set<String> {
        fieldTable[itemType] ?? []
    }

    public static func creatorTypes(for itemType: String) -> Set<String> {
        creatorTable[itemType] ?? ["author", "contributor"]
    }

    public static func venueFieldKey(for itemType: String) -> String {
        switch itemType {
        case "conferencePaper":
            return "proceedingsTitle"
        case "preprint":
            return "repository"
        case "bookSection":
            return "bookTitle"
        case "webpage":
            return "websiteTitle"
        case "report":
            return "institution"
        case "thesis":
            return "university"
        case "book", "document":
            return "publisher"
        default:
            return "publicationTitle"
        }
    }

    /// Strips invalid fields from a Zotero attachment payload (`attachment` has no `extra` field).
    public static func sanitizeAttachmentObject(_ object: [String: Any]) -> [String: Any] {
        var result = object
        result.removeValue(forKey: "extra")
        return result
    }

    /// Filters a Zotero item `data` dictionary against the target `itemType` whitelist and
    /// migrates non-empty `archiveID` into `extra` when the target type does not allow `archiveID`.
    public static func sanitizeItemObject(
        _ object: [String: Any],
        itemType overrideType: String? = nil,
        explicitArxivID: String? = nil
    ) -> [String: Any] {
        var result = object
        let resolvedType = (overrideType ?? (result["itemType"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !resolvedType.isEmpty {
            result["itemType"] = resolvedType
        }
        if resolvedType == "attachment" {
            return sanitizeAttachmentObject(result)
        }
        if resolvedType == "note" || resolvedType == "annotation" || resolvedType.isEmpty {
            return result
        }

        let explicitArxiv = explicitArxivID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedExplicit = explicitArxiv.flatMap { $0.isEmpty ? nil : ArxivIdentifier.normalize($0) }

        if allows(field: "archiveID", itemType: resolvedType) {
            if let normalizedExplicit {
                result["archiveID"] = "arXiv:\(normalizedExplicit)"
            }
        } else if hasSchema(for: resolvedType) || normalizedExplicit != nil || result["archiveID"] != nil {
            let existingArchive = (result["archiveID"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let candidateArchive = normalizedExplicit.map { "arXiv:\($0)" }
                ?? (existingArchive?.isEmpty == false ? existingArchive : nil)

            if let candidateArchive,
               !hasSchema(for: resolvedType) || allows(field: "extra", itemType: resolvedType) {
                result["extra"] = mergingArchiveID(candidateArchive, intoExtra: result["extra"] as? String)
            }
            result.removeValue(forKey: "archiveID")
        }

        if hasSchema(for: resolvedType) {
            let allowed = fields(for: resolvedType)
            for key in Array(result.keys) where !structuralKeys.contains(key) && !allowed.contains(key) {
                result.removeValue(forKey: key)
            }
        }
        return result
    }

    /// Sanitizes any outbox Zotero JSON object (item, attachment, or note).
    public static func sanitizeOutboxObject(_ object: [String: Any], entityType: String) -> [String: Any] {
        if entityType == "attachment" || (object["itemType"] as? String) == "attachment" {
            return sanitizeAttachmentObject(object)
        }
        if entityType == "note" || (object["itemType"] as? String) == "note" {
            var result = object
            result.removeValue(forKey: "title")
            if let parent = result["parentItem"] as? String, !parent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result.removeValue(forKey: "collections")
            }
            return result
        }
        if entityType == "item" {
            return sanitizeItemObject(object)
        }
        return object
    }

    private static func mergingArchiveID(_ archiveValue: String, intoExtra existingExtra: String?) -> String {
        let trimmedExtra = existingExtra?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedArchive = archiveValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedArchive.isEmpty else { return trimmedExtra }

        let lineToAppend: String
        if let parsedArchive = ArxivIdentifier.parse(url: nil, doi: nil, extra: nil, archiveID: trimmedArchive) {
            if !trimmedExtra.isEmpty,
               let existingParsed = ArxivIdentifier.parse(url: nil, doi: nil, extra: trimmedExtra, archiveID: nil),
               existingParsed == parsedArchive {
                return trimmedExtra
            }
            lineToAppend = "arXiv:\(parsedArchive)"
        } else {
            let existingLines = trimmedExtra
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if existingLines.contains(where: { $0.caseInsensitiveCompare(trimmedArchive) == .orderedSame }) {
                return trimmedExtra
            }
            lineToAppend = trimmedArchive
        }

        if trimmedExtra.isEmpty {
            return lineToAppend
        }
        return trimmedExtra + "\n" + lineToAppend
    }

    private static let fieldTable: [String: Set<String>] = [
        "book": set("abstractNote", "series", "seriesNumber", "volume", "numberOfVolumes", "edition", "date", "publisher", "place", "originalDate", "originalPublisher", "originalPlace", "format", "numPages", "ISBN", "DOI", "citationKey", "url", "accessDate", "ISSN", "archive", "archiveLocation", "shortTitle", "language", "libraryCatalog", "callNumber", "rights", "extra"),
        "bookSection": set("abstractNote", "bookTitle", "series", "seriesNumber", "volume", "numberOfVolumes", "edition", "date", "publisher", "place", "originalDate", "originalPublisher", "originalPlace", "format", "pages", "ISBN", "DOI", "citationKey", "url", "accessDate", "ISSN", "archive", "archiveLocation", "shortTitle", "language", "libraryCatalog", "callNumber", "rights", "extra"),
        "conferencePaper": set("abstractNote", "proceedingsTitle", "conferenceName", "publisher", "place", "date", "eventPlace", "volume", "issue", "numberOfVolumes", "pages", "series", "seriesNumber", "DOI", "ISBN", "citationKey", "url", "accessDate", "ISSN", "archive", "archiveLocation", "shortTitle", "language", "libraryCatalog", "callNumber", "rights", "extra"),
        "document": set("abstractNote", "type", "date", "publisher", "place", "DOI", "citationKey", "url", "accessDate", "archive", "archiveLocation", "shortTitle", "language", "libraryCatalog", "callNumber", "rights", "extra"),
        "journalArticle": set("abstractNote", "publicationTitle", "publisher", "place", "date", "volume", "issue", "section", "partNumber", "partTitle", "pages", "series", "seriesTitle", "seriesText", "journalAbbreviation", "DOI", "citationKey", "url", "accessDate", "PMID", "PMCID", "ISSN", "archive", "archiveLocation", "shortTitle", "language", "libraryCatalog", "callNumber", "rights", "extra"),
        "preprint": set("abstractNote", "genre", "repository", "archiveID", "place", "date", "series", "seriesNumber", "DOI", "citationKey", "url", "accessDate", "archive", "archiveLocation", "shortTitle", "language", "libraryCatalog", "callNumber", "rights", "extra"),
        "report": set("abstractNote", "reportNumber", "reportType", "institution", "place", "date", "seriesTitle", "seriesNumber", "pages", "DOI", "ISBN", "citationKey", "url", "accessDate", "ISSN", "archive", "archiveLocation", "shortTitle", "language", "libraryCatalog", "callNumber", "rights", "extra"),
        "thesis": set("abstractNote", "thesisType", "university", "place", "date", "series", "seriesNumber", "numPages", "DOI", "ISBN", "citationKey", "url", "accessDate", "ISSN", "archive", "archiveLocation", "shortTitle", "language", "libraryCatalog", "callNumber", "rights", "extra"),
        "webpage": set("abstractNote", "websiteTitle", "websiteType", "date", "publisher", "place", "DOI", "citationKey", "url", "accessDate", "shortTitle", "language", "rights", "extra"),
    ]

    private static let creatorTable: [String: Set<String>] = [
        "book": set("author", "contributor", "editor", "translator", "seriesEditor"),
        "bookSection": set("author", "contributor", "editor", "bookAuthor", "translator", "seriesEditor"),
        "conferencePaper": set("author", "contributor", "editor", "translator", "seriesEditor"),
        "document": set("author", "contributor", "editor", "translator", "reviewedAuthor"),
        "journalArticle": set("author", "contributor", "editor", "translator", "reviewedAuthor"),
        "preprint": set("author", "contributor", "editor", "translator", "reviewedAuthor"),
        "report": set("author", "editor", "contributor", "translator", "seriesEditor"),
        "thesis": set("author", "contributor"),
        "webpage": set("author", "contributor", "translator"),
    ]

    private static func set(_ names: String...) -> Set<String> {
        Set(names)
    }
}

/// Minimal streaming download. `HTTPTransport` only returns `Data`, so a production
/// transport can adopt this to write a PDF without holding the whole file in memory.
/// `downloadPDF` uses it when the injected transport conforms; otherwise it buffers `send`.
public protocol IngestFileDownloading: HTTPTransport {
    func downloadFile(
        _ request: HTTPRequest,
        to destination: URL,
        maximumBytes: Int
    ) async throws -> IngestFileDownload
}

public struct IngestFileDownload: Sendable, Equatable {
    public var statusCode: Int
    public var headers: [String: String]
    public var byteCount: Int64

    public init(statusCode: Int, headers: [String: String], byteCount: Int64) {
        self.statusCode = statusCode
        self.headers = headers
        self.byteCount = byteCount
    }
}
