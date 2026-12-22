import Foundation

/// A user-supplied ingest input after recognition.
///
/// arXiv `id` never includes the `vN` suffix. `version` is `v2` when the input named one,
/// and is used only for the PDF URL.
public enum IngestSource: Equatable, Sendable {
    case arxiv(id: String, version: String?)
    case doi(String)
    case localPDF(URL)
    case url(URL)

    public static func parse(_ raw: String, allowLocalFiles: Bool = true) throws -> IngestSource {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw IngestError.unrecognizedInput(raw)
        }
        if let prefixed = stripSchemeLabel(trimmed, label: "arxiv") {
            guard let parsed = parseArxivToken(prefixed) else {
                throw IngestError.unrecognizedInput(trimmed)
            }
            return .arxiv(id: parsed.id, version: parsed.version)
        }
        if let prefixed = stripSchemeLabel(trimmed, label: "doi") {
            guard let source = classifyDOI(prefixed) else {
                throw IngestError.unrecognizedInput(trimmed)
            }
            return source
        }
        if let parsed = parseArxivToken(trimmed) {
            return .arxiv(id: parsed.id, version: parsed.version)
        }
        if let source = classifyDOI(trimmed) {
            return source
        }
        if looksLikeBareHost(trimmed) {
            return try parse("https://\(trimmed)", allowLocalFiles: allowLocalFiles)
        }
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() {
            switch scheme {
            case "http", "https":
                guard let host = url.host, !host.isEmpty else { throw IngestError.unrecognizedInput(trimmed) }
                if let specific = classifyHTTP(url) { return specific }
                return .url(url)
            case "file":
                guard allowLocalFiles else { throw IngestError.unrecognizedInput(trimmed) }
                let path = url.path.isEmpty ? trimmed : url.path
                return try classifyFile(path, display: trimmed)
            default:
                throw IngestError.unrecognizedInput(trimmed)
            }
        }
        guard allowLocalFiles else {
            throw IngestError.unrecognizedInput(trimmed)
        }
        return try classifyFile(trimmed, display: trimmed)
    }

    static func parseArxivToken(_ token: String) -> (id: String, version: String?)? {
        var text = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasSuffix(".pdf") {
            text = String(text.dropLast(4))
        }
        let patterns = [
            #"^(\d{4}\.\d{4,5})([vV]\d+)?$"#,
            #"^([A-Za-z][A-Za-z0-9-]*(?:\.[A-Za-z][A-Za-z0-9-]*)?/\d{7})([vV]\d+)?$"#,
        ]
        for pattern in patterns {
            guard let groups = IngestText.firstMatch(pattern, in: text) else { continue }
            let version = groups.count > 2 && !groups[2].isEmpty ? groups[2].lowercased() : nil
            return (groups[1], version)
        }
        return nil
    }

    /// First arXiv id in free text, including watermarks like `arXiv:2006.10726v3 [cs.LG]`.
    static func embeddedArxiv(in text: String) -> (id: String, version: String?)? {
        let patterns = [
            #"(?i)arxiv:\s*(\d{4}\.\d{4,5}(?:v\d+)?)"#,
            #"(?i)arxiv:\s*([A-Za-z][A-Za-z0-9-]*(?:\.[A-Za-z][A-Za-z0-9-]*)?/\d{7}(?:v\d+)?)"#,
            #"(?i)arxiv\.org/(?:abs|pdf|html)/(\d{4}\.\d{4,5}(?:v\d+)?)"#,
            #"(?i)arxiv\.org/(?:abs|pdf|html)/([A-Za-z][A-Za-z0-9-]*(?:\.[A-Za-z][A-Za-z0-9-]*)?/\d{7}(?:v\d+)?)"#,
            #"(?i)10\.48550/arxiv\.(\d{4}\.\d{4,5}(?:v\d+)?)"#,
            #"(?i)10\.48550/arxiv\.([A-Za-z][A-Za-z0-9-]*(?:\.[A-Za-z][A-Za-z0-9-]*)?/\d{7}(?:v\d+)?)"#,
        ]
        for pattern in patterns {
            guard let groups = IngestText.firstMatch(pattern, in: text), groups.count > 1 else { continue }
            if let parsed = parseArxivToken(groups[1]) { return parsed }
        }
        return nil
    }

    /// First DOI in free text. DataCite arXiv DOIs are left for `embeddedArxiv`.
    static func embeddedDOI(in text: String) -> String? {
        let pattern = #"(?i)(?<![A-Za-z0-9./])(10\.\d{4,9}/[-._;()/:A-Za-z0-9]+)"#
        guard let groups = IngestText.firstMatch(pattern, in: text), groups.count > 1 else { return nil }
        let doi = IngestText.trimDOI(groups[1])
        guard isDOI(doi), !IngestText.isDataCiteArxivDOI(doi) else { return nil }
        return doi
    }

    static func canonicalArxivID(in text: String) -> (id: String, version: String?)? {
        if let parsed = parseArxivToken(text) { return parsed }
        if let stripped = stripSchemeLabel(text, label: "arxiv"), let parsed = parseArxivToken(stripped) {
            return parsed
        }
        return embeddedArxiv(in: text)
    }

    private static func classifyDOI(_ text: String) -> IngestSource? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let arxiv = dataCiteArxiv(trimmed) {
            return .arxiv(id: arxiv.id, version: arxiv.version)
        }
        let doi = IngestText.trimDOI(trimmed)
        guard isDOI(doi) else { return nil }
        return .doi(doi)
    }

    private static func dataCiteArxiv(_ text: String) -> (id: String, version: String?)? {
        guard let groups = IngestText.firstMatch(#"^(?i)10\.48550/arxiv\.(.+)$"#, in: text), groups.count > 1 else {
            return nil
        }
        return parseArxivToken(groups[1])
    }

    private static func isDOI(_ text: String) -> Bool {
        text.range(of: #"^10\.\d{4,9}/\S+$"#, options: .regularExpression) != nil
    }

    private static func classifyHTTP(_ url: URL) -> IngestSource? {
        guard let host = url.host?.lowercased() else { return nil }
        if host == "arxiv.org" || host.hasSuffix(".arxiv.org") {
            if let arxiv = arxivID(fromArxivURL: url) {
                return .arxiv(id: arxiv.id, version: arxiv.version)
            }
            return nil
        }
        if host == "doi.org" || host == "www.doi.org" || host == "dx.doi.org" {
            var path = url.path
            if let decoded = path.removingPercentEncoding { path = decoded }
            path = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if path.lowercased().hasPrefix("doi/") {
                path = String(path.dropFirst(4))
            }
            return classifyDOI(path)
        }
        return nil
    }

    private static func arxivID(fromArxivURL url: URL) -> (id: String, version: String?)? {
        let parts = url.path.split(separator: "/").map(String.init)
        guard let marker = parts.firstIndex(where: { ["abs", "pdf", "html"].contains($0.lowercased()) }),
              marker + 1 < parts.count else {
            return nil
        }
        var rest = parts[(marker + 1)...].joined(separator: "/")
        if rest.lowercased().hasPrefix("arxiv:") {
            rest = String(rest.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        }
        return parseArxivToken(rest)
    }

    private static func looksLikeBareHost(_ text: String) -> Bool {
        let lower = text.lowercased()
        let prefixes = [
            "arxiv.org/", "www.arxiv.org/", "export.arxiv.org/",
            "doi.org/", "www.doi.org/", "dx.doi.org/",
        ]
        return prefixes.contains { lower.hasPrefix($0) }
    }

    private static func stripSchemeLabel(_ text: String, label: String) -> String? {
        let prefix = label + ":"
        guard text.lowercased().hasPrefix(prefix) else { return nil }
        return String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
    }

    private static func classifyFile(_ raw: String, display: String) throws -> IngestSource {
        let expanded = (raw as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        var isDirectory = ObjCBool(false)
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            if isDirectory.boolValue || !isPDF(url) {
                throw IngestError.notAPDF(url.path)
            }
            return .localPDF(url)
        }
        if looksLikePath(display) || looksLikePath(raw) {
            throw IngestError.fileNotFound(url.path)
        }
        throw IngestError.unrecognizedInput(display)
    }

    private static func looksLikePath(_ text: String) -> Bool {
        if text.hasPrefix("/") || text.hasPrefix("~") || text.hasPrefix("./") || text.hasPrefix("../") {
            return true
        }
        if text.lowercased().hasSuffix(".pdf") || text.contains("/") {
            return true
        }
        return false
    }

    private static func isPDF(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 5)) == Data("%PDF-".utf8)
    }
}
