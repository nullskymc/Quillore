import Foundation
import GRDB

/// Citation keys stored on `items.cite_key`.
///
/// An explicit Better BibTeX key wins. Otherwise the key is
/// `<Author><Year><TitleWord>`, with a letter suffix when the library already
/// holds that string. Suffixes are assigned in `zotero_key` order so the
/// lexicographically smallest key keeps the unsuffixed form.
public enum CiteKey {
    public static let stopwords: Set<String> = [
        "a", "an", "the", "on", "of", "for", "in", "to", "and", "with", "via",
        "towards", "toward", "is", "are",
    ]

    /// `Citation Key:` line in Zotero `extra`, else the `citationKey` field, else generated.
    public static func preferred(
        extra: String?,
        citationKeyField: String?,
        authorLastName: String?,
        year: Int?,
        title: String
    ) -> String {
        if let explicit = explicitCitationKey(extra: extra) {
            return explicit
        }
        if let field = citationKeyField?.trimmingCharacters(in: .whitespacesAndNewlines), !field.isEmpty {
            return field
        }
        return generated(authorLastName: authorLastName, year: year, title: title)
    }

    public static func explicitCitationKey(extra: String?) -> String? {
        guard let extra else { return nil }
        let label = "citation key:"
        for rawLine in extra.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.lowercased().hasPrefix(label) else { continue }
            let value = line.dropFirst(label.count).trimmingCharacters(in: .whitespaces)
            if !value.isEmpty {
                return String(value)
            }
        }
        return nil
    }

    public static func generated(authorLastName: String?, year: Int?, title: String) -> String {
        let author = capitalizeFirst(asciiAlphanumeric(authorLastName ?? ""))
        let authorToken = author.isEmpty ? "Unknown" : author
        let yearToken = year.map(String.init) ?? ""
        let word = firstTitleWord(title)
        let titleToken = word.isEmpty ? "Untitled" : capitalizeFirst(word)
        return authorToken + yearToken + titleToken
    }

    /// Assigns a unique key per row. Input order does not matter.
    public static func assign(_ rows: [(zoteroKey: String, preferred: String)]) -> [String: String] {
        var used = Set<String>()
        var assigned: [String: String] = [:]
        for row in rows.sorted(by: { $0.zoteroKey < $1.zoteroKey }) {
            let base = row.preferred.isEmpty ? "UnknownUntitled" : row.preferred
            var candidate = base
            var suffixIndex = 0
            while used.contains(candidate) {
                candidate = base + letterSuffix(suffixIndex)
                suffixIndex += 1
            }
            used.insert(candidate)
            assigned[row.zoteroKey] = candidate
        }
        return assigned
    }

    static func asciiAlphanumeric(_ string: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in string.decomposedStringWithCanonicalMapping.unicodeScalars
        where !scalar.properties.isDiacritic && !scalar.properties.isVariationSelector {
            scalars.append(scalar)
        }
        return String(scalars).filter { character in
            character.unicodeScalars.count == 1 && character.unicodeScalars.allSatisfy { $0.isASCII && (character.isLetter || character.isNumber) }
        }
    }

    private static func capitalizeFirst(_ token: String) -> String {
        guard let first = token.first else { return token }
        return String(first).uppercased(with: Locale(identifier: "en_US_POSIX")) + token.dropFirst()
    }

    private static func firstTitleWord(_ title: String) -> String {
        var words: [String] = []
        var current = ""
        func flush() {
            let token = asciiAlphanumeric(current)
            if !token.isEmpty {
                words.append(token)
            }
            current = ""
        }
        for character in title {
            if character.isLetter || character.isNumber {
                current.append(character)
            } else {
                flush()
            }
        }
        flush()
        return words.first { !stopwords.contains($0.lowercased()) } ?? ""
    }

    /// 0 → `a`, 25 → `z`, 26 → `aa`.
    static func letterSuffix(_ index: Int) -> String {
        var value = index
        var characters: [Character] = []
        repeat {
            let digit = value % 26
            if let scalar = UnicodeScalar(97 + digit) {
                characters.append(Character(scalar))
            }
            value = value / 26 - 1
        } while value >= 0
        return String(characters.reversed())
    }
}

public enum PublicationYear {
    public static func parse(_ date: String?) -> Int? {
        guard let date, !date.isEmpty else { return nil }
        guard let regex = try? NSRegularExpression(pattern: #"(?<!\d)(\d{4})(?!\d)"#) else { return nil }
        let range = NSRange(date.startIndex..., in: date)
        guard let match = regex.firstMatch(in: date, options: [], range: range),
              let capture = Range(match.range(at: 1), in: date),
              let year = Int(date[capture]),
              (1000...2999).contains(year) else {
            return nil
        }
        return year
    }
}

public enum ArxivIdentifier {
    /// First id found in `url`, then DOI, then `extra`, then `archiveID`. The `vN` suffix is removed.
    public static func parse(url: String?, doi: String?, extra: String?, archiveID: String?) -> String? {
        for source in [url, doi, extra, archiveID] {
            if let identifier = firstIdentifier(in: source) {
                return identifier
            }
        }
        return nil
    }

    /// Drops an `arXiv:` prefix and a trailing version.
    public static func normalize(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("arxiv:") {
            text = String(text.dropFirst("arxiv:".count)).trimmingCharacters(in: .whitespaces)
        }
        if let range = text.range(of: #"v\d+$"#, options: .regularExpression) {
            text.removeSubrange(range)
        }
        return text
    }

    /// `cs.LG` style class from `primaryClass:` or a bracketed category in `extra`.
    public static func primaryClass(extra: String?, archiveLocation: String?) -> String? {
        if let extra {
            if let found = capture(#"(?i)primaryClass:\s*([A-Za-z][A-Za-z0-9.\-]*)"#, in: extra) {
                return found
            }
            if let found = capture(#"\[([A-Za-z]{2,}(?:\.[A-Za-z0-9]{2,})+)\]"#, in: extra) {
                return found
            }
        }
        if let archiveLocation,
           archiveLocation.range(of: #"^[A-Za-z]{2,}(?:\.[A-Za-z0-9]{2,})+$"#, options: .regularExpression) != nil {
            return archiveLocation
        }
        return nil
    }

    private static func firstIdentifier(in source: String?) -> String? {
        guard let source, !source.isEmpty else { return nil }
        let patterns = [
            #"(?i)arxiv(?:\.org)?(?:/(?:abs|pdf))?[:\s./]*(\d{4}\.\d{4,5})(?:v\d+)?"#,
            #"(?i)arxiv(?:\.org)?(?:/(?:abs|pdf))?[:\s./]*([a-z\-]+(?:\.[a-z]{2})?/\d{7})(?:v\d+)?"#,
            #"(?<![\d.])(\d{4}\.\d{4,5})(?:v\d+)?"#,
        ]
        for pattern in patterns {
            if let found = capture(pattern, in: source) {
                return found
            }
        }
        return nil
    }

    private static func capture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges >= 2,
              let capture = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[capture])
    }
}

enum ZoteroTime {
    /// Zotero `YYYY-MM-DD HH:MM:SS` timestamps, interpreted as UTC seconds.
    static func unixSeconds(_ text: String?) -> Int64 {
        guard let text else { return 0 }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        guard let date = formatter.date(from: trimmed) else { return 0 }
        return Int64(date.timeIntervalSince1970.rounded())
    }
}

func allocateUniqueCiteKey(preferred: String, used: inout Set<String>) -> String {
    let base = preferred.isEmpty ? "UnknownUntitled" : preferred
    var candidate = base
    var suffixIndex = 0
    while used.contains(candidate) {
        candidate = base + CiteKey.letterSuffix(suffixIndex)
        suffixIndex += 1
    }
    used.insert(candidate)
    return candidate
}

func uniqueCiteKey(_ db: Database, preferred: String, owner: String) throws -> String {
    var used = Set(
        try String.fetchAll(
            db,
            sql: "SELECT cite_key FROM items WHERE cite_key IS NOT NULL AND zotero_key != ?",
            arguments: [owner]
        )
    )
    return allocateUniqueCiteKey(preferred: preferred, used: &used)
}
