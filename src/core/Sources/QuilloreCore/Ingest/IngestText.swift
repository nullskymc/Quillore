import Foundation

enum IngestText {
    static func collapseWhitespace(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var pendingSpace = false
        for character in text {
            if character.isWhitespace || character.isNewline {
                pendingSpace = true
            } else {
                if pendingSpace, !result.isEmpty {
                    result.append(" ")
                }
                pendingSpace = false
                result.append(character)
            }
        }
        return result
    }

    static func plain(_ raw: String) -> String {
        let decoded = decodeEntities(decodeEntities(raw))
        let stripped = stripTags(decoded)
        return tidyPunctuation(collapseWhitespace(stripped))
    }

    static func nilIfEmpty(_ text: String?) -> String? {
        guard let text else { return nil }
        let collapsed = collapseWhitespace(text)
        return collapsed.isEmpty ? nil : collapsed
    }

    static func accessDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// Normalizes `YYYY-MM-DD`, `YYYY/MM/DD`, and year-month forms. Other text is returned collapsed.
    static func normalizeDate(_ raw: String) -> String {
        let text = collapseWhitespace(raw)
        guard let match = firstMatch(#"^(\d{4})[./-](\d{1,2})(?:[./-](\d{1,2}))?$"#, in: text) else {
            return text
        }
        let year = match[1]
        let month = Int(match[2]) ?? 0
        guard (1...12).contains(month) else { return year }
        let monthText = String(format: "%02d", month)
        if match[3].isEmpty { return "\(year)-\(monthText)" }
        let day = Int(match[3]) ?? 0
        guard (1...31).contains(day) else { return "\(year)-\(monthText)" }
        return "\(year)-\(monthText)-\(String(format: "%02d", day))"
    }

    static func formatDateParts(_ parts: [Int]) -> String? {
        guard let year = parts.first, (1000...2999).contains(year) else { return nil }
        if parts.count == 1 { return String(format: "%04d", year) }
        let month = parts[1]
        guard (1...12).contains(month) else { return String(format: "%04d", year) }
        if parts.count == 2 { return String(format: "%04d-%02d", year, month) }
        let day = parts[2]
        guard (1...31).contains(day) else { return String(format: "%04d-%02d", year, month) }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    static func atomDate(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 10 else { return nil }
        let prefix = String(text.prefix(10))
        guard prefix.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return nil }
        return prefix
    }

    static func decodeEntities(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "&",
               let end = text[index...].firstIndex(of: ";"),
               text.distance(from: index, to: end) <= 32 {
                let token = String(text[text.index(after: index)..<end])
                if let decoded = namedEntity(token) {
                    output.append(decoded)
                    index = text.index(after: end)
                    continue
                }
            }
            output.append(text[index])
            index = text.index(after: index)
        }
        return output
    }

    static func stripTags(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"(?s)<[^>]+>"#) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
    }

    static func tidyPunctuation(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"\s+([.,;:!?])"#) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1")
    }

    static func firstMatch(_ pattern: String, in text: String, caseInsensitive: Bool = false) -> [String]? {
        var options: NSRegularExpression.Options = []
        if caseInsensitive { options.insert(.caseInsensitive) }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        var groups: [String] = []
        for index in 0..<match.numberOfRanges {
            guard let capture = Range(match.range(at: index), in: text) else {
                groups.append("")
                continue
            }
            groups.append(String(text[capture]))
        }
        return groups
    }

    static func trimDOI(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let trailing = CharacterSet(charactersIn: ".,;:]}>\"'")
        while let last = text.unicodeScalars.last, trailing.contains(last) {
            text.removeLast()
        }
        if text.last == ")", !text.contains("(") {
            text.removeLast()
        }
        return text
    }

    static func isDataCiteArxivDOI(_ doi: String) -> Bool {
        doi.range(of: #"^(?i)10\.48550/arxiv\."#, options: .regularExpression) != nil
    }

    static func doiURL(_ doi: String) -> String {
        "https://doi.org/\(doi)"
    }

    static func joinIdentifiers(_ values: [String]) -> String? {
        var seen: [String] = []
        for value in values {
            let cleaned = collapseWhitespace(value)
            guard !cleaned.isEmpty, !seen.contains(cleaned) else { continue }
            seen.append(cleaned)
        }
        return seen.isEmpty ? nil : seen.joined(separator: ", ")
    }

    private static func namedEntity(_ token: String) -> String? {
        switch token {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return " "
        case "ndash", "mdash": return "-"
        case "lsquo", "rsquo": return "'"
        case "ldquo", "rdquo": return "\""
        case "hellip": return "..."
        default:
            if token.hasPrefix("#x") || token.hasPrefix("#X") {
                let hex = token.dropFirst(2)
                guard let value = UInt32(hex, radix: 16), let scalar = UnicodeScalar(value) else { return nil }
                return String(Character(scalar))
            }
            if token.hasPrefix("#") {
                let digits = token.dropFirst()
                guard let value = UInt32(digits), let scalar = UnicodeScalar(value) else { return nil }
                return String(Character(scalar))
            }
            return nil
        }
    }
}

enum IngestNames {
    private static let particles: Set<String> = [
        "van", "von", "de", "del", "della", "der", "den", "di", "da", "la", "le", "du",
        "st", "st.", "ter", "ten", "bin", "al", "da", "dos", "das", "mac", "mc",
    ]

    static func person(_ raw: String, creatorType: String = "author") -> ZoteroCreator? {
        let name = IngestText.collapseWhitespace(IngestText.decodeEntities(raw))
        guard !name.isEmpty else { return nil }
        if name.contains(",") {
            let pieces = name.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: true)
                .map { IngestText.collapseWhitespace(String($0)) }
            let last = pieces.first ?? ""
            let first = pieces.count > 1 ? pieces[1] : ""
            guard !last.isEmpty else { return nil }
            return ZoteroCreator(creatorType: creatorType, firstName: first, lastName: last)
        }
        let tokens = name.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let lastToken = tokens.last else { return nil }
        if tokens.count == 1 {
            return ZoteroCreator(creatorType: creatorType, firstName: "", lastName: lastToken)
        }
        var boundary = tokens.count - 1
        while boundary > 1, particles.contains(tokens[boundary - 1].lowercased()) {
            boundary -= 1
        }
        if boundary > 0, particles.contains(tokens[boundary - 1].lowercased()) {
            boundary -= 1
        }
        let first = tokens[..<boundary].joined(separator: " ")
        let last = tokens[boundary...].joined(separator: " ")
        return ZoteroCreator(creatorType: creatorType, firstName: first, lastName: last)
    }

    /// Splits a PDF info Author string into people.
    static func people(from raw: String, creatorType: String = "author") -> [ZoteroCreator] {
        let text = IngestText.collapseWhitespace(raw)
        guard !text.isEmpty else { return [] }
        let primary: [String]
        if text.contains(";") || text.contains("\n") {
            primary = text.split(whereSeparator: { $0 == ";" || $0.isNewline }).map { String($0) }
        } else if text.range(of: #"\band\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            primary = text.components(separatedBy: " and ")
        } else {
            primary = [text]
        }
        var people: [String] = []
        for part in primary {
            let piece = IngestText.collapseWhitespace(part)
            guard !piece.isEmpty else { continue }
            if shouldSplitCommas(piece) {
                people.append(contentsOf: piece.split(separator: ",").map { String($0) })
            } else {
                people.append(piece)
            }
        }
        return people.compactMap { person($0, creatorType: creatorType) }
    }

    /// One comma is "Last, First" when the left side is a surname (optionally with a particle).
    /// "First Last, First Last" is two authors.
    private static func shouldSplitCommas(_ text: String) -> Bool {
        let pieces = text.split(separator: ",").map { IngestText.collapseWhitespace(String($0)) }.filter { !$0.isEmpty }
        guard pieces.count >= 2 else { return false }
        if pieces.count == 2, looksLikeSurname(pieces[0]), looksLikeGiven(pieces[1]) {
            return false
        }
        return true
    }

    private static func looksLikeSurname(_ text: String) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        if words.count == 1 { return true }
        let leading = words.dropLast()
        return !leading.isEmpty && leading.allSatisfy { particles.contains($0.lowercased()) }
    }

    private static func looksLikeGiven(_ text: String) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace)
        return (1...3).contains(words.count)
    }
}
