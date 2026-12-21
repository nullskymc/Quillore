import Foundation

/// HTML notes from Zotero and the Markdown written back into `notes.html_raw`.
enum NoteText {
    static func markdown(from html: String) -> String {
        let prepared = preprocess(html)
        let converted = NoteMarkup.htmlToMarkdown(prepared)
        return decodeNumericEntities(converted)
    }

    static func html(from markdown: String) -> String {
        NoteMarkup.markdownToHTML(markdown)
    }

    /// First non-empty line of Markdown, without a leading heading or list marker.
    static func title(from markdown: String) -> String? {
        for raw in markdown.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("<!--") { continue }
            while line.hasPrefix("#") {
                line.removeFirst()
            }
            if line.hasPrefix("- ") || line.hasPrefix("* ") {
                line = String(line.dropFirst(2))
            }
            line = line.trimmingCharacters(in: .whitespaces)
            if !line.isEmpty {
                return line
            }
        }
        return nil
    }

    /// `notes.md` body. Empty when there are no notes.
    static func notesFile(notes: [(key: String, markdown: String)]) -> String {
        guard !notes.isEmpty else { return "" }
        let blocks = notes.map { note in
            "<!-- quillore-note: \(note.key) -->\n\(note.markdown)"
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    /// Parses a `notes.md` file produced by `notesFile(notes:)` back into `(key, markdown)` blocks.
    /// Round-trips losslessly for non-empty keys and arbitrary Markdown bodies.
    static func parseNotesFile(_ text: String) -> [(key: String, markdown: String)] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var markers: [(lineIndex: Int, key: String)] = []
        for (index, line) in lines.enumerated() {
            if let key = markerKey(in: line) {
                markers.append((index, key))
            }
        }
        if markers.isEmpty {
            guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return []
            }
            let body = normalized.hasSuffix("\n") ? String(normalized.dropLast()) : normalized
            return [("", body)]
        }
        var result: [(key: String, markdown: String)] = []
        result.reserveCapacity(markers.count)
        for (idx, marker) in markers.enumerated() {
            let startLine = marker.lineIndex + 1
            let endLine = (idx + 1 < markers.count) ? markers[idx + 1].lineIndex : lines.count
            var bodyLines = startLine <= endLine ? Array(lines[startLine..<endLine]) : []
            if bodyLines.last == "" {
                bodyLines.removeLast()
            }
            result.append((marker.key, bodyLines.joined(separator: "\n")))
        }
        return result
    }

    private static let markerRegex = try? NSRegularExpression(
        pattern: #"^\s*<!--\s*quillore-note:\s*([A-Za-z0-9]+)\s*-->\s*$"#
    )

    private static func markerKey(in line: String) -> String? {
        guard let regex = markerRegex else { return nil }
        let range = NSRange(line.startIndex..., in: line)
        guard let match = regex.firstMatch(in: line, options: [], range: range),
              let keyRange = Range(match.range(at: 1), in: line) else {
            return nil
        }
        return String(line[keyRange])
    }

    private static func preprocess(_ html: String) -> String {
        var text = replaceAnchors(html)
        // Zotero wraps list text on its own line. Keep the marker and the text together.
        text = text.replacingOccurrences(of: "(?i)<li[^>]*>\\s+", with: "<li>", options: .regularExpression)
        text = text.replacingOccurrences(of: "\\s+</li>", with: "</li>", options: .regularExpression)
        let pairs = [
            ("(?i)<strong[^>]*>", "**"),
            ("(?i)</strong>", "**"),
            ("(?i)<b[^>]*>", "**"),
            ("(?i)</b>", "**"),
            ("(?i)<em[^>]*>", "*"),
            ("(?i)</em>", "*"),
            ("(?i)<i[^>]*>", "*"),
            ("(?i)</i>", "*"),
            ("(?i)<h4[^>]*>", "#### "),
            ("(?i)</h4>", "\n\n"),
            ("(?i)<h5[^>]*>", "##### "),
            ("(?i)</h5>", "\n\n"),
            ("(?i)<h6[^>]*>", "###### "),
            ("(?i)</h6>", "\n\n"),
        ]
        for (pattern, replacement) in pairs {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return text
    }

    private static func replaceAnchors(_ html: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?i)<a\s+[^>]*href\s*=\s*["']([^"']+)["'][^>]*>(.*?)</a>"#,
            options: [.dotMatchesLineSeparators]
        ) else {
            return html
        }
        let range = NSRange(html.startIndex..., in: html)
        let matches = regex.matches(in: html, options: [], range: range)
        var result = html
        for match in matches.reversed() {
            guard let whole = Range(match.range, in: result),
                  let hrefRange = Range(match.range(at: 1), in: result),
                  let textRange = Range(match.range(at: 2), in: result) else {
                continue
            }
            let href = String(result[hrefRange])
            let label = String(result[textRange])
            result.replaceSubrange(whole, with: "[\(label)](\(href))")
        }
        return result
    }

    private static func decodeNumericEntities(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"&#(x[0-9A-Fa-f]+|\d+);"#) else {
            return text
        }
        let range = NSRange(text.startIndex..., in: text)
        let matches = regex.matches(in: text, options: [], range: range)
        var result = text
        for match in matches.reversed() {
            guard let whole = Range(match.range, in: result),
                  let bodyRange = Range(match.range(at: 1), in: result) else {
                continue
            }
            let body = String(result[bodyRange])
            let scalar: UInt32?
            if body.lowercased().hasPrefix("x") {
                scalar = UInt32(body.dropFirst(), radix: 16)
            } else {
                scalar = UInt32(body)
            }
            guard let scalar, let unicode = UnicodeScalar(scalar) else { continue }
            result.replaceSubrange(whole, with: String(Character(unicode)))
        }
        return result
    }
}

public enum NoteMarkup {
    public static func markdownToHTML(_ markdown: String) -> String {
        var html: [String] = []
        var inCode = false
        for line in markdown.components(separatedBy: "\n") {
            if line.hasPrefix("```") {
                inCode.toggle()
                html.append(inCode ? "<pre><code>" : "</code></pre>")
                continue
            }
            if inCode {
                html.append(escape(line))
                continue
            }
            if line.hasPrefix("### ") {
                html.append("<h3>\(escape(String(line.dropFirst(4))))</h3>")
            } else if line.hasPrefix("## ") {
                html.append("<h2>\(escape(String(line.dropFirst(3))))</h2>")
            } else if line.hasPrefix("# ") {
                html.append("<h1>\(escape(String(line.dropFirst(2))))</h1>")
            } else if line.hasPrefix("- ") {
                html.append("<ul><li>\(inline(String(line.dropFirst(2))))</li></ul>")
            } else if line.isEmpty {
                continue
            } else {
                html.append("<p>\(inline(line))</p>")
            }
        }
        return html.joined()
    }

    public static func htmlToMarkdown(_ html: String) -> String {
        var text = html
        let replacements = [
            ("(?i)<br\\s*/?>", "\n"),
            ("(?i)</p>", "\n\n"),
            ("(?i)<p[^>]*>", ""),
            ("(?i)<h1[^>]*>", "# "),
            ("(?i)</h1>", "\n\n"),
            ("(?i)<h2[^>]*>", "## "),
            ("(?i)</h2>", "\n\n"),
            ("(?i)<h3[^>]*>", "### "),
            ("(?i)</h3>", "\n\n"),
            ("(?i)<li[^>]*>", "- "),
            ("(?i)</li>", "\n"),
            ("(?i)</ul>", "\n"),
            ("(?i)</ol>", "\n"),
            ("(?i)<code[^>]*>", "`"),
            ("(?i)</code>", "`"),
            ("(?i)</pre>", "\n"),
        ]
        for (pattern, template) in replacements {
            text = text.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        text = decode(text)
        while text.contains("\n\n\n") {
            text = text.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func inline(_ text: String) -> String {
        escape(text)
    }

    private static func escape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func decode(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}
