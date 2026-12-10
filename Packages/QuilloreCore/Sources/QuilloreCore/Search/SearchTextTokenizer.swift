import Foundation
import NaturalLanguage

/// Shared text segmentation and safe FTS5 query builder for `fts_items` and `fts_chunks`.
public enum SearchTextTokenizer {
    private static let maxQueryTerms = 32

    private static let englishStopwords: Set<String> = [
        "a", "an", "the", "of", "in", "on", "at", "to", "for", "with", "by", "from", "as",
        "is", "are", "was", "were", "be", "been", "being",
        "and", "or", "not", "but", "if",
        "it", "its", "this", "that", "these", "those",
        "we", "our", "you", "your", "they", "their",
        "what", "which", "who", "how", "when", "where", "why",
        "can", "could", "would", "should",
        "do", "does", "did", "has", "have", "had",
        "into", "about", "than", "then",
    ]

    private static let cjkStopwords: Set<String> = [
        "的", "了", "在", "是", "和", "与", "中", "对", "为", "从",
        "将", "以", "及", "或", "等", "之", "其", "该", "这", "那",
        "个", "于", "而", "被", "把", "就", "也", "都",
    ]

    /// Segments CJK words with NLTokenizer(.word) while preserving ASCII words/hyphens/numbers.
    /// Used identically for indexing `fts_chunks` and `fts_items`.
    public static func tokenizeForIndex(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        guard text.unicodeScalars.contains(where: isCJKScalar) else {
            return text
        }

        var parts: [String] = []
        for run in splitRuns(text) {
            if run.isCJK {
                parts.append(contentsOf: segmentCJK(run.text))
            } else {
                let trimmed = run.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    parts.append(trimmed)
                }
            }
        }
        return parts.joined(separator: " ")
    }

    /// Extracts safe FTS5 query terms (CJK segmented via NLTokenizer + ASCII tokens, stopwords
    /// removed for short English noise if appropriate, keeping important acronyms like 2+ chars /
    /// CJK chars) and builds an OR-joined quoted FTS5 MATCH string, or returns nil if no searchable
    /// tokens exist.
    public static func ftsMatchQuery(from query: String) -> String? {
        let terms = extractQueryTerms(from: query)
        guard !terms.isEmpty else { return nil }
        let quotedTerms = terms.map { term in
            let escaped = term.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }
        return quotedTerms.joined(separator: " OR ")
    }

    /// Lowercased query keywords derived with the same segmentation and stopword filtering as
    /// `ftsMatchQuery(from:)`, used for fallback snippet selection on metadata-only matches.
    public static func queryKeywords(from query: String) -> [String] {
        extractQueryTerms(from: query).map { $0.lowercased() }
    }

    private static func extractQueryTerms(from query: String) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var rawTokens: [(text: String, isCJK: Bool)] = []
        for run in splitRuns(trimmed) {
            if run.isCJK {
                for word in segmentCJK(run.text) where !word.isEmpty {
                    rawTokens.append((word, true))
                }
            } else {
                for token in extractNonCJKTokens(run.text) {
                    rawTokens.append((token, false))
                }
            }
        }

        guard !rawTokens.isEmpty else { return [] }

        let filtered = rawTokens.filter { token in
            if token.isCJK {
                return !cjkStopwords.contains(token.text)
            }
            if token.text.count < 2 {
                return false
            }
            return !englishStopwords.contains(token.text.lowercased())
        }

        let chosen = filtered.isEmpty ? rawTokens : filtered
        var seen: Set<String> = []
        var terms: [String] = []
        terms.reserveCapacity(min(chosen.count, maxQueryTerms))

        for token in chosen {
            let dedupKey = token.isCJK ? token.text : token.text.lowercased()
            guard seen.insert(dedupKey).inserted else { continue }
            terms.append(token.text)
            if terms.count >= maxQueryTerms {
                break
            }
        }
        return terms
    }

    private struct TextRun {
        var text: String
        var isCJK: Bool
    }

    private static func splitRuns(_ text: String) -> [TextRun] {
        var runs: [TextRun] = []
        var current = ""
        var currentIsCJK: Bool?

        for scalar in text.unicodeScalars {
            let scalarIsCJK = isCJKScalar(scalar)
            if let active = currentIsCJK, active != scalarIsCJK {
                if !current.isEmpty {
                    runs.append(TextRun(text: current, isCJK: active))
                }
                current = ""
            }
            currentIsCJK = scalarIsCJK
            current.unicodeScalars.append(scalar)
        }
        if let active = currentIsCJK, !current.isEmpty {
            runs.append(TextRun(text: current, isCJK: active))
        }
        return runs
    }

    private static func segmentCJK(_ text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var words: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let token = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                words.append(token)
            }
            return true
        }
        if words.isEmpty {
            let fallback = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !fallback.isEmpty {
                words.append(fallback)
            }
        }
        return words
    }

    private static func extractNonCJKTokens(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""

        func flush() {
            guard !current.isEmpty else { return }
            let cleaned = current.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
            if !cleaned.isEmpty, cleaned.contains(where: { $0.isLetter || $0.isNumber }) {
                tokens.append(cleaned)
            }
            current = ""
        }

        for character in text {
            if character.isLetter || character.isNumber || character == "-" || character == "_" {
                current.append(character)
            } else {
                flush()
            }
        }
        flush()
        return tokens
    }

    static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0x20000...0x2EBEF, // CJK Unified Ideographs Extensions B-F
             0x2F800...0x2FA1F, // CJK Compatibility Ideographs Supplement
             0x30000...0x323AF, // CJK Unified Ideographs Extensions G-I
             0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana
             0x31F0...0x31FF, // Katakana Phonetic Extensions
             0x1100...0x11FF, // Hangul Jamo
             0x3130...0x318F, // Hangul Compatibility Jamo
             0xAC00...0xD7AF: // Hangul Syllables
            return true
        default:
            return false
        }
    }
}
