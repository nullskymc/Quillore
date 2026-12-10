import Foundation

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
