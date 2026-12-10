import Foundation

/// Filename variants for the migration doc's HTML-entity fallback.
///
/// Papers stored with a literal `&#x3f;` (and the reverse, a decoded `?`) are tried
/// when the path recorded by Zotero is not on disk. Named entities are decoded when
/// present. Bare `&` is left alone, because real titles use that character.
enum HTMLFilenameFallback {
    static func containsEntity(_ text: String) -> Bool {
        text.contains("&#")
            || text.contains("&amp;")
            || text.contains("&lt;")
            || text.contains("&gt;")
            || text.contains("&quot;")
            || text.contains("&apos;")
    }

    /// Names to try in place of `filename`. The original name is not included.
    static func variants(of filename: String) -> [String] {
        var seen: [String] = []
        func add(_ value: String) {
            guard !value.isEmpty, value != filename, !seen.contains(value) else { return }
            seen.append(value)
        }

        let decoded = decode(filename)
        add(decoded)
        for token in ["&#x3f;", "&#x3F;", "&#63;"] {
            add(replacingQuestionMarks(in: filename, with: token))
            add(replacingQuestionMarks(in: decoded, with: token))
        }
        return seen
    }

    static func decode(_ input: String) -> String {
        var output = ""
        output.reserveCapacity(input.count)
        var index = input.startIndex
        while index < input.endIndex {
            if input[index] == "&", let (character, next) = entity(in: input, at: index) {
                output.append(character)
                index = next
            } else {
                output.append(input[index])
                index = input.index(after: index)
            }
        }
        return output
    }

    private static func replacingQuestionMarks(in text: String, with token: String) -> String {
        guard text.contains("?") else { return text }
        return text.replacingOccurrences(of: "?", with: token)
    }

    private static func entity(in text: String, at start: String.Index) -> (Character, String.Index)? {
        let named: [(String, Character)] = [
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&apos;", "'"),
            ("&nbsp;", "\u{00A0}"),
        ]
        let tail = text[start...]
        for (token, character) in named where tail.hasPrefix(token) {
            return (character, text.index(start, offsetBy: token.count))
        }

        guard tail.hasPrefix("&#") else { return nil }
        var cursor = text.index(start, offsetBy: 2)
        guard cursor < text.endIndex else { return nil }

        let hex = text[cursor] == "x" || text[cursor] == "X"
        if hex {
            cursor = text.index(after: cursor)
        }

        let digitsStart = cursor
        var digitCount = 0
        while cursor < text.endIndex, text[cursor] != ";", digitCount < 8 {
            let character = text[cursor]
            if hex {
                guard character.isHexDigit else { return nil }
            } else {
                guard character.isNumber else { return nil }
            }
            digitCount += 1
            cursor = text.index(after: cursor)
        }
        guard digitCount > 0, cursor < text.endIndex, text[cursor] == ";" else { return nil }

        let digits = String(text[digitsStart..<cursor])
        let raw = hex ? UInt32(digits, radix: 16) : UInt32(digits, radix: 10)
        guard let raw, raw != 0, let scalar = Unicode.Scalar(raw) else { return nil }
        return (Character(scalar), text.index(after: cursor))
    }
}
