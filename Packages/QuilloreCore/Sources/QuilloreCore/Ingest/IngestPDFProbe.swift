import AppKit
import Foundation
import PDFKit

struct IngestPDFIdentity: Equatable {
    var arxiv: (id: String, version: String?)?
    var doi: String?

    static func == (lhs: IngestPDFIdentity, rhs: IngestPDFIdentity) -> Bool {
        lhs.arxiv?.id == rhs.arxiv?.id && lhs.arxiv?.version == rhs.arxiv?.version && lhs.doi == rhs.doi
    }
}

struct IngestPDFProbe: Equatable {
    var titleAttribute: String?
    var authors: [ZoteroCreator]
    var identity: IngestPDFIdentity
    var largestLine: String?
    var fileName: String
}

enum IngestPDFText {
    /// Page 1 first, then page 2. Text after a references heading on that page is ignored.
    static func identity(pages: [String]) -> IngestPDFIdentity {
        for page in pages.prefix(2) {
            let body = stripReferences(page)
            if let arxiv = IngestSource.embeddedArxiv(in: body) {
                let doi = IngestSource.embeddedDOI(in: body)
                return IngestPDFIdentity(arxiv: arxiv, doi: doi)
            }
            if let doi = IngestSource.embeddedDOI(in: body) {
                return IngestPDFIdentity(arxiv: nil, doi: doi)
            }
        }
        return IngestPDFIdentity(arxiv: nil, doi: nil)
    }

    static func stripReferences(_ page: String) -> String {
        let headings: Set<String> = [
            "references", "bibliography", "works cited", "literature cited", "参考文献",
        ]
        var kept: [String] = []
        for line in page.split(whereSeparator: \.isNewline) {
            let normalized = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if headings.contains(normalized) { break }
            kept.append(String(line))
        }
        return kept.joined(separator: "\n")
    }
}

enum IngestPDFProbeReader {
    static func read(url: URL) throws -> IngestPDFProbe {
        guard let document = PDFDocument(url: url) else {
            throw IngestError.invalidResponse("Could not read PDF: \(url.path)")
        }
        return probe(document: document, fileName: url.deletingPathExtension().lastPathComponent)
    }

    static func read(data: Data, fileName: String) throws -> IngestPDFProbe {
        guard let document = PDFDocument(data: data) else {
            throw IngestError.invalidResponse("Could not read PDF")
        }
        return probe(document: document, fileName: fileName)
    }

    private static func probe(document: PDFDocument, fileName: String) -> IngestPDFProbe {
        var pages: [String] = []
        let limit = min(document.pageCount, 2)
        var largest: String?
        for index in 0..<limit {
            guard let page = document.page(at: index) else { continue }
            pages.append(page.string ?? "")
            if index == 0 {
                largest = largestTextLine(on: page)
            }
        }
        return IngestPDFProbe(
            titleAttribute: usableTitle(attribute(document, PDFDocumentAttribute.titleAttribute)),
            authors: IngestNames.people(from: attribute(document, PDFDocumentAttribute.authorAttribute) ?? ""),
            identity: IngestPDFText.identity(pages: pages),
            largestLine: usableTitle(largest),
            fileName: fileName
        )
    }

    static func documentItem(probe: IngestPDFProbe, key: String, extraWarnings: [String] = []) -> (item: ZoteroItemData, warnings: [String]) {
        var warnings = extraWarnings
        let title: String
        if let attribute = probe.titleAttribute {
            title = attribute
        } else if let line = probe.largestLine {
            title = line
            warnings.append("Title estimated from the largest text line on the first page")
        } else if !probe.fileName.isEmpty {
            title = probe.fileName
            warnings.append("Title taken from the file name")
        } else {
            title = "Untitled"
            warnings.append("Title is empty")
        }
        var item = ZoteroItemData(key: key, itemType: "document", title: title, creators: probe.authors)
        if let doi = probe.identity.doi {
            item.setField("DOI", doi)
        }
        return (item, warnings)
    }

    private static func attribute(_ document: PDFDocument, _ key: PDFDocumentAttribute) -> String? {
        guard let value = document.documentAttributes?[key] else { return nil }
        if let text = value as? String { return text }
        if let text = value as? NSString { return text as String }
        return nil
    }

    private static func usableTitle(_ raw: String?) -> String? {
        guard let collapsed = IngestText.nilIfEmpty(raw) else { return nil }
        let lower = collapsed.lowercased()
        if ["untitled", "untitled document", "document"].contains(lower) { return nil }
        if lower.hasPrefix("microsoft word") { return nil }
        return collapsed
    }

    private static func largestTextLine(on page: PDFPage) -> String? {
        guard let raw = page.string, !raw.isEmpty else { return nil }
        let ns = raw as NSString
        var bestScore: CGFloat = -1
        var best: String?
        var location = 0
        while location < ns.length {
            let range = ns.lineRange(for: NSRange(location: location, length: 0))
            let line = IngestText.collapseWhitespace(ns.substring(with: range))
            if isTitleCandidate(line) {
                let score = lineScore(page: page, utf16Range: range)
                if score > bestScore {
                    bestScore = score
                    best = line
                }
            }
            let next = range.location + range.length
            if next <= location { break }
            location = next
        }
        return best
    }

    private static func isTitleCandidate(_ line: String) -> Bool {
        guard line.count >= 8 else { return false }
        let lower = line.lowercased()
        if ["references", "bibliography", "abstract", "introduction", "acknowledgements", "acknowledgments"].contains(lower) {
            return false
        }
        if lower.hasPrefix("arxiv:") { return false }
        if IngestSource.embeddedArxiv(in: line) != nil { return false }
        if IngestSource.embeddedDOI(in: line) != nil { return false }
        return true
    }

    private static func lineScore(page: PDFPage, utf16Range: NSRange) -> CGFloat {
        var score: CGFloat = 0
        let attributed = page.attributedString
        if let attributed, utf16Range.location < attributed.length {
            let length = min(utf16Range.length, attributed.length - utf16Range.location)
            if length > 0 {
                attributed.enumerateAttribute(.font, in: NSRange(location: utf16Range.location, length: length)) { value, _, _ in
                    score = max(score, fontSize(value))
                }
            }
        }
        let stringCount = (page.string as NSString?)?.length ?? 0
        let end = min(utf16Range.location + utf16Range.length, stringCount)
        var index = utf16Range.location
        var samples = 0
        while index < end, samples < 32 {
            let height = page.characterBounds(at: index).height
            score = max(score, height)
            index += 1
            samples += 1
        }
        return score
    }

    private static func fontSize(_ value: Any?) -> CGFloat {
        (value as? NSFont)?.pointSize ?? 0
    }
}
