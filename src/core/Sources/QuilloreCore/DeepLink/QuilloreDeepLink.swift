import Foundation

public enum QuilloreDeepLinkTab: String, Codable, Hashable, Sendable, CaseIterable {
    case read
    case overview
    case notes
    case cite
}

/// Typed representation of `quillore://` deep links shared across the macOS app,
/// CLI (`quillore open` / `search` / `show` / `read`), and external agent workflows.
///
/// Supported routes:
/// - `quillore://open?item=<KEY>[&page=<N>][&tab=<read|overview|notes|cite>][&note=<NOTE_KEY>][&annotation=<ANN_KEY>][&window=new]`
/// - `quillore://search?q=<QUERY>[&mode=<hybrid|semantic|lexical>][&collection=<KEY>][&tag=<TAG>]`
/// - `quillore://ingest?source=<URL|DOI|arXiv>[&col=<COL>][&tags=a,b]`
public enum QuilloreDeepLink: Equatable, Hashable, Sendable, Codable {
    case open(
        itemKey: String,
        page: Int? = nil,
        tab: QuilloreDeepLinkTab? = nil,
        noteKey: String? = nil,
        annotationKey: String? = nil,
        newWindow: Bool = false
    )
    case search(
        query: String,
        mode: SearchMode? = nil,
        collection: String? = nil,
        tag: String? = nil
    )
    case ingest(
        source: String,
        collection: String? = nil,
        tags: [String] = []
    )

    public static let scheme = "quillore"

    public init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == Self.scheme
        else {
            return nil
        }
        let host = components.host?.lowercased() ?? ""
        let queryItems = components.queryItems ?? []

        func value(_ name: String) -> String? {
            guard let raw = queryItems.first(where: { $0.name.lowercased() == name })?.value else {
                return nil
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        switch host {
        case "open":
            guard let itemKey = value("item") ?? Self.pathItemKey(components.path) else {
                return nil
            }
            let page: Int?
            if let rawPage = value("page"), let parsed = Int(rawPage), parsed >= 1 {
                page = parsed
            } else {
                page = nil
            }
            let tab = value("tab").flatMap { QuilloreDeepLinkTab(rawValue: $0.lowercased()) }
            let noteKey = value("note")
            let annotationKey = value("annotation")
            let windowParam = value("window")?.lowercased()
            let newWindow = windowParam == "new" || windowParam == "detached"
            self = .open(
                itemKey: itemKey,
                page: page,
                tab: tab,
                noteKey: noteKey,
                annotationKey: annotationKey,
                newWindow: newWindow
            )

        case "search":
            guard let query = value("q") ?? value("query") else {
                return nil
            }
            let mode = value("mode").flatMap { SearchMode(rawValue: $0.lowercased()) }
            let collection = value("collection") ?? value("col")
            let tag = value("tag")
            self = .search(query: query, mode: mode, collection: collection, tag: tag)

        case "ingest":
            guard let source = value("source") ?? value("url"),
                  Self.isAllowedIngestSource(source) else {
                return nil
            }
            let collection = value("col") ?? value("collection")
            let tags = value("tags")?
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty } ?? []
            self = .ingest(source: source, collection: collection, tags: tags)

        default:
            return nil
        }
    }

    public init?(string: String) {
        guard let url = URL(string: string) else { return nil }
        self.init(url: url)
    }

    public var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        switch self {
        case let .open(itemKey, page, tab, noteKey, annotationKey, newWindow):
            components.host = "open"
            var items: [URLQueryItem] = [URLQueryItem(name: "item", value: itemKey)]
            if let page, page >= 1 {
                items.append(URLQueryItem(name: "page", value: String(page)))
            }
            if let tab {
                items.append(URLQueryItem(name: "tab", value: tab.rawValue))
            }
            if let noteKey, !noteKey.isEmpty {
                items.append(URLQueryItem(name: "note", value: noteKey))
            }
            if let annotationKey, !annotationKey.isEmpty {
                items.append(URLQueryItem(name: "annotation", value: annotationKey))
            }
            if newWindow {
                items.append(URLQueryItem(name: "window", value: "new"))
            }
            components.queryItems = items

        case let .search(query, mode, collection, tag):
            components.host = "search"
            var items: [URLQueryItem] = [URLQueryItem(name: "q", value: query)]
            if let mode {
                items.append(URLQueryItem(name: "mode", value: mode.rawValue))
            }
            if let collection, !collection.isEmpty {
                items.append(URLQueryItem(name: "collection", value: collection))
            }
            if let tag, !tag.isEmpty {
                items.append(URLQueryItem(name: "tag", value: tag))
            }
            components.queryItems = items

        case let .ingest(source, collection, tags):
            components.host = "ingest"
            var items: [URLQueryItem] = [URLQueryItem(name: "source", value: source)]
            if let collection, !collection.isEmpty {
                items.append(URLQueryItem(name: "col", value: collection))
            }
            let cleanedTags = tags
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !cleanedTags.isEmpty {
                items.append(URLQueryItem(name: "tags", value: cleanedTags.joined(separator: ",")))
            }
            components.queryItems = items
        }
        return components.url!
    }

    public var urlString: String {
        url.absoluteString
    }

    public func bridgePayload() -> [String: Any] {
        switch self {
        case let .open(itemKey, page, tab, noteKey, annotationKey, newWindow):
            var payload: [String: Any] = [
                "action": "open",
                "itemKey": itemKey,
                "newWindow": newWindow,
            ]
            if let page { payload["page"] = page }
            if let tab { payload["tab"] = tab.rawValue }
            if let noteKey { payload["noteKey"] = noteKey }
            if let annotationKey { payload["annotationKey"] = annotationKey }
            return payload

        case let .search(query, mode, collection, tag):
            var payload: [String: Any] = [
                "action": "search",
                "query": query,
            ]
            if let mode { payload["mode"] = mode.rawValue }
            if let collection { payload["collection"] = collection }
            if let tag { payload["tag"] = tag }
            return payload

        case let .ingest(source, collection, tags):
            var payload: [String: Any] = [
                "action": "ingest",
                "source": source,
                "tags": tags,
            ]
            if let collection { payload["collection"] = collection }
            return payload
        }
    }

    /// Returns `true` only for remote/identifier ingest sources (`http`, `https`, DOI, or arXiv).
    /// Rejects `file://` URLs, `.bib` paths, and raw filesystem paths.
    public static func isAllowedIngestSource(_ raw: String) -> Bool {
        guard let parsed = try? IngestSource.parse(raw, allowLocalFiles: false) else {
            return false
        }
        switch parsed {
        case .arxiv, .doi, .url:
            return true
        case .localPDF:
            return false
        }
    }

    private static func pathItemKey(_ path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        return trimmed.isEmpty ? nil : trimmed
    }
}
