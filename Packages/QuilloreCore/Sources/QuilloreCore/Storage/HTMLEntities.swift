import Foundation

/// Decodes common HTML entities and numeric character references in Zotero metadata strings.
public enum HTMLEntities {
    public static func decode(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var output = ""
        output.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "&", let (decoded, nextIndex) = decodeEntity(in: text, from: index) {
                output.append(decoded)
                index = nextIndex
            } else {
                output.append(text[index])
                index = text.index(after: index)
            }
        }
        return output
    }

    public static func nonEmptyDecoded(_ text: String?) -> String? {
        guard let text else { return nil }
        let decoded = decode(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return decoded.isEmpty ? nil : decoded
    }

    private static func decodeEntity(in text: String, from ampIndex: String.Index) -> (String, String.Index)? {
        let afterAmp = text.index(after: ampIndex)
        var cursor = afterAmp
        var count = 0
        while cursor < text.endIndex, count < 12 {
            let ch = text[cursor]
            if ch == ";" {
                let token = String(text[afterAmp..<cursor])
                if let resolved = resolve(token) {
                    return (resolved, text.index(after: cursor))
                }
                return nil
            }
            if ch == "&" || ch.isWhitespace || ch.isNewline {
                return nil
            }
            cursor = text.index(after: cursor)
            count += 1
        }
        return nil
    }

    private static func resolve(_ token: String) -> String? {
        guard !token.isEmpty else { return nil }
        switch token.lowercased() {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return " "
        default:
            if token.hasPrefix("#x") || token.hasPrefix("#X") {
                let hex = token.dropFirst(2)
                guard !hex.isEmpty,
                      let code = UInt32(hex, radix: 16),
                      code > 0,
                      let scalar = UnicodeScalar(code) else {
                    return nil
                }
                return String(Character(scalar))
            }
            if token.hasPrefix("#") {
                let dec = token.dropFirst()
                guard !dec.isEmpty,
                      let code = UInt32(dec, radix: 10),
                      code > 0,
                      let scalar = UnicodeScalar(code) else {
                    return nil
                }
                return String(Character(scalar))
            }
            return nil
        }
    }
}
