import CryptoKit
import Foundation
import NaturalLanguage

public struct TextChunk: Equatable, Sendable {
    public var chunkID: String
    public var attachmentKey: String
    /// 1-based page number, matching `chunks.page_num`.
    public var pageNumber: Int
    /// Zero-based chunk ordinal on the page.
    public var chunkIndex: Int
    public var text: String
    /// Passage text sent to the embedder, prefixed with the truncated paper title.
    public var embedText: String
}

/// SHA-256 of `attachmentKey|pageNumber|chunkIndex` (UTF-8, lowercase hex).
public enum ChunkIdentifier {
    public static func make(attachmentKey: String, pageNumber: Int, chunkIndex: Int) -> String {
        let payload = Data("\(attachmentKey)|\(pageNumber)|\(chunkIndex)".utf8)
        let digest = SHA256.hash(data: payload)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Sentence-aware, token-budgeted chunker across all PDF pages.
///
/// - Indexes every page without page-count or per-page character caps.
/// - Skips reference/bibliography sections in the second half of the paper and resumes
///   automatically upon reaching an appendix/supplementary section.
/// - Truncates the paper title once per document to `maxTitleTokens` (default 24) and packs
///   sentences up to `targetBodyTokens` (default 96) with `overlapTokens` (default 16) overlap.
/// - Hard-splits any oversized sentence/table/equation so no chunk's `embedText` ever exceeds
///   127 content tokens (+1 EOS = 128).
public struct Chunker: Sendable {
    public static let defaultMaxTitleTokens = 24
    public static let defaultTargetBodyTokens = 96
    public static let defaultOverlapTokens = 16
    public static let defaultMinimumPageCharacters = 50
    public static let defaultMinimumChunkCharacters = 40

    private static let maxEmbedContentTokens = EmbeddingContract.sequenceLength - 1

    public var maxTitleTokens: Int
    public var targetBodyTokens: Int
    public var overlapTokens: Int
    public var minimumPageCharacters: Int
    public var minimumChunkCharacters: Int
    /// Cleaned paper title. Empty means no context prefix. Nil means the caller may fill it in.
    public var title: String?
    /// Optional exact token counter (without special tokens). When `nil`, uses ``estimateTokenCount(_:)``.
    public var tokenCounter: (@Sendable (String) -> Int)?

    public init(
        maxTitleTokens: Int = Chunker.defaultMaxTitleTokens,
        targetBodyTokens: Int = Chunker.defaultTargetBodyTokens,
        overlapTokens: Int = Chunker.defaultOverlapTokens,
        minimumPageCharacters: Int = Chunker.defaultMinimumPageCharacters,
        minimumChunkCharacters: Int = Chunker.defaultMinimumChunkCharacters,
        title: String? = nil,
        tokenCounter: (@Sendable (String) -> Int)? = nil
    ) {
        self.maxTitleTokens = max(0, maxTitleTokens)
        self.targetBodyTokens = max(1, targetBodyTokens)
        self.overlapTokens = max(0, min(overlapTokens, max(0, self.targetBodyTokens - 1)))
        self.minimumPageCharacters = max(0, minimumPageCharacters)
        self.minimumChunkCharacters = max(0, minimumChunkCharacters)
        self.title = title
        self.tokenCounter = tokenCounter
    }

    /// Conservative offline token estimator (~1 token per 3.5 ASCII letters/spaces,
    /// ~1 token per CJK scalar or digit) so unit tests stay fast and never overflow 128.
    public static func estimateTokenCount(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var estimate = 0.0
        for scalar in text.unicodeScalars {
            if SearchTextTokenizer.isCJKScalar(scalar) {
                estimate += 1.0
            } else if scalar.isASCII {
                let value = scalar.value
                if value >= 48 && value <= 57 { // digits 0-9
                    estimate += 1.0
                } else if (value >= 65 && value <= 90)
                    || (value >= 97 && value <= 122)
                    || value == 32
                    || value == 9
                    || value == 10
                    || value == 13
                {
                    estimate += 1.0 / 3.5
                } else {
                    estimate += 0.6
                }
            } else {
                estimate += 1.5
            }
        }
        return max(1, Int(ceil(estimate)))
    }

    public func chunk(pages: [String], attachmentKey: String) -> [TextChunk] {
        guard !pages.isEmpty else { return [] }

        let truncatedTitle = prepareTruncatedTitle()
        let referenceStartPageIndex = min(4, max(1, Int(Double(pages.count) * 0.25)))
        var inReferences = false
        var chunks: [TextChunk] = []

        for pageIndex in 0..<pages.count {
            let filteredPage = filterReferences(
                rawPage: pages[pageIndex],
                allowReferencesStart: pageIndex >= referenceStartPageIndex,
                inReferences: &inReferences
            )
            let sanitized = EmbeddingContract.sanitizePassage(filteredPage)
            if sanitized.isEmpty {
                continue
            }
            if sanitized.count < minimumPageCharacters && countTokens(sanitized) < 16 {
                continue
            }

            let bodyPieces = buildPageBodyChunks(sanitized)
            var chunkIndex = 0
            for rawPiece in bodyPieces {
                let text = rawPiece.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                if text.count < minimumChunkCharacters && countTokens(text) < 16 && bodyPieces.count > 1 {
                    continue
                }
                if text.count < minimumChunkCharacters && countTokens(text) < 16 && sanitized.count < minimumPageCharacters {
                    continue
                }

                let embedText = buildEmbedText(
                    body: text,
                    truncatedTitle: truncatedTitle,
                    pageIndex: pageIndex,
                    chunkIndex: chunkIndex
                )
                chunks.append(TextChunk(
                    chunkID: ChunkIdentifier.make(
                        attachmentKey: attachmentKey,
                        pageNumber: pageIndex + 1,
                        chunkIndex: chunkIndex
                    ),
                    attachmentKey: attachmentKey,
                    pageNumber: pageIndex + 1,
                    chunkIndex: chunkIndex,
                    text: text,
                    embedText: embedText
                ))
                chunkIndex += 1
            }
        }
        return chunks
    }

    private func countTokens(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        if let tokenCounter {
            return tokenCounter(text)
        }
        return Self.estimateTokenCount(text)
    }

    private func prepareTruncatedTitle() -> String? {
        guard maxTitleTokens > 0, let rawTitle = title else { return nil }
        let sanitized = EmbeddingContract.sanitizePassage(rawTitle)
        guard !sanitized.isEmpty else { return nil }
        let truncated = truncateToTokenBudget(sanitized, maxTokens: maxTitleTokens)
        return truncated.isEmpty ? nil : truncated
    }

    private func buildEmbedText(
        body: String,
        truncatedTitle: String?,
        pageIndex: Int,
        chunkIndex: Int
    ) -> String {
        let shouldPrefix: Bool
        if let truncatedTitle, !truncatedTitle.isEmpty {
            if pageIndex == 0 && chunkIndex == 0 && body.localizedCaseInsensitiveContains(truncatedTitle) {
                shouldPrefix = false
            } else {
                shouldPrefix = true
            }
        } else {
            shouldPrefix = false
        }

        let candidate: String
        if shouldPrefix, let truncatedTitle {
            candidate = "\(truncatedTitle)\n\(body)"
        } else {
            candidate = body
        }

        if countTokens(EmbeddingContract.sanitizePassage(candidate)) <= Self.maxEmbedContentTokens {
            return candidate
        }

        if shouldPrefix, let truncatedTitle {
            let prefixTokens = countTokens(truncatedTitle) + 1
            let remaining = max(1, Self.maxEmbedContentTokens - prefixTokens)
            let trimmedBody = truncateToTokenBudget(body, maxTokens: remaining)
            let bounded = "\(truncatedTitle)\n\(trimmedBody)"
            if countTokens(EmbeddingContract.sanitizePassage(bounded)) <= Self.maxEmbedContentTokens {
                return bounded
            }
        }
        return truncateToTokenBudget(candidate, maxTokens: Self.maxEmbedContentTokens)
    }

    private func buildPageBodyChunks(_ sanitizedPage: String) -> [String] {
        let sentences = Self.splitSentences(sanitizedPage)
        guard !sentences.isEmpty else { return [] }

        var emitted: [String] = []
        var currentSentences: [(text: String, tokens: Int)] = []
        var currentTokens = 0

        func flushCurrent() -> String? {
            guard !currentSentences.isEmpty else { return nil }
            let joined = currentSentences.map(\.text).joined(separator: " ")
            emitted.append(joined)
            return joined
        }

        for sentence in sentences {
            let sentenceTokens = countTokens(sentence)
            if sentenceTokens > targetBodyTokens {
                var oversizedInput = sentence
                if !currentSentences.isEmpty {
                    let bufferedText = currentSentences.map(\.text).joined(separator: " ")
                    if bufferedText.count < minimumChunkCharacters && currentTokens < 16 {
                        oversizedInput = bufferedText + " " + sentence
                    } else {
                        _ = flushCurrent()
                    }
                    currentSentences.removeAll(keepingCapacity: true)
                    currentTokens = 0
                }

                let splitPieces = hardSplit(
                    oversizedInput,
                    maxTokens: targetBodyTokens,
                    overlapTokens: overlapTokens
                )
                guard !splitPieces.isEmpty else { continue }
                for index in 0..<(splitPieces.count - 1) {
                    emitted.append(splitPieces[index])
                }
                if let lastPiece = splitPieces.last {
                    let lastTokens = countTokens(lastPiece)
                    if lastTokens < targetBodyTokens / 2 {
                        currentSentences = [(lastPiece, lastTokens)]
                        currentTokens = lastTokens
                    } else {
                        emitted.append(lastPiece)
                    }
                }
                continue
            }

            if !currentSentences.isEmpty && currentTokens + sentenceTokens > targetBodyTokens {
                let previousChunk = flushCurrent() ?? ""
                let overlapText = extractOverlapTail(from: currentSentences, fullText: previousChunk)
                currentSentences.removeAll(keepingCapacity: true)
                currentTokens = 0

                if !overlapText.isEmpty {
                    let overlapCount = countTokens(overlapText)
                    if overlapCount + sentenceTokens <= targetBodyTokens {
                        currentSentences.append((overlapText, overlapCount))
                        currentTokens = overlapCount
                    } else if targetBodyTokens - sentenceTokens > 0 {
                        let shrunk = tailToTokenBudget(overlapText, maxTokens: targetBodyTokens - sentenceTokens)
                        if !shrunk.isEmpty {
                            let shrunkTokens = countTokens(shrunk)
                            if shrunkTokens + sentenceTokens <= targetBodyTokens {
                                currentSentences.append((shrunk, shrunkTokens))
                                currentTokens = shrunkTokens
                            }
                        }
                    }
                }
            }

            currentSentences.append((sentence, sentenceTokens))
            currentTokens += sentenceTokens
        }

        if !currentSentences.isEmpty {
            _ = flushCurrent()
        }

        return emitted.map { chunk in
            if countTokens(chunk) <= targetBodyTokens {
                return chunk
            }
            return truncateToTokenBudget(chunk, maxTokens: targetBodyTokens)
        }
    }

    private func extractOverlapTail(
        from sentences: [(text: String, tokens: Int)],
        fullText: String
    ) -> String {
        guard overlapTokens > 0 else { return "" }
        var picked: [String] = []
        var total = 0
        for item in sentences.reversed() {
            if total + item.tokens <= overlapTokens {
                picked.append(item.text)
                total += item.tokens
            } else {
                break
            }
        }
        if !picked.isEmpty {
            return picked.reversed().joined(separator: " ")
        }
        return tailToTokenBudget(fullText, maxTokens: overlapTokens)
    }

    private func hardSplit(_ text: String, maxTokens: Int, overlapTokens: Int) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if countTokens(trimmed) <= maxTokens {
            return [trimmed]
        }

        let characters = Array(trimmed)
        let totalCount = characters.count
        var pieces: [String] = []
        var start = 0

        while start < totalCount {
            while start < totalCount && characters[start].isWhitespace {
                start += 1
            }
            guard start < totalCount else { break }

            // Binary search largest end in (start+1)...totalCount with countTokens <= maxTokens.
            var low = start + 1
            var high = totalCount
            var bestEnd = low

            while low <= high {
                let mid = low + (high - low) / 2
                let slice = String(characters[start..<mid])
                if countTokens(slice) <= maxTokens {
                    bestEnd = mid
                    low = mid + 1
                } else {
                    high = mid - 1
                }
            }

            var end = bestEnd
            if end < totalCount {
                let span = end - start
                let searchFloor = start + max(1, (span * 3) / 4)
                if let spaceIndex = (searchFloor..<end).reversed().first(where: { characters[$0].isWhitespace }),
                   spaceIndex > start
                {
                    end = spaceIndex
                }
            }

            let piece = String(characters[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty {
                pieces.append(piece)
            }

            if end >= totalCount {
                break
            }

            if overlapTokens > 0 && end - start > 1 {
                // Find earliest nextStart in (start+1)..<end such that characters[nextStart..<end] <= overlapTokens.
                var overlapLow = start + 1
                var overlapHigh = end
                var bestNextStart = end

                while overlapLow <= overlapHigh {
                    let mid = overlapLow + (overlapHigh - overlapLow) / 2
                    let tail = String(characters[mid..<end])
                    if countTokens(tail) <= overlapTokens {
                        bestNextStart = mid
                        overlapHigh = mid - 1
                    } else {
                        overlapLow = mid + 1
                    }
                }

                var nextStart = bestNextStart
                if nextStart < end && nextStart > start && !characters[nextStart - 1].isWhitespace {
                    let maxSnap = min(end, nextStart + max(1, (end - nextStart) / 3))
                    if let ws = (nextStart..<maxSnap).first(where: { characters[$0].isWhitespace }) {
                        let afterSpace = ws + 1
                        if afterSpace < end {
                            nextStart = afterSpace
                        }
                    }
                }
                start = max(start + 1, min(nextStart, end))
            } else {
                start = max(start + 1, end)
            }
        }

        return pieces
    }

    private func truncateToTokenBudget(_ text: String, maxTokens: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxTokens > 0 else { return "" }
        if countTokens(trimmed) <= maxTokens {
            return trimmed
        }

        let characters = Array(trimmed)
        var low = 1
        var high = characters.count
        var best = 0

        while low <= high {
            let mid = low + (high - low) / 2
            let slice = String(characters[0..<mid])
            if countTokens(slice) <= maxTokens {
                best = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        guard best > 0 else { return "" }

        var end = best
        if end < characters.count {
            let floor = max(1, (end * 3) / 4)
            if let spaceIndex = (floor..<end).reversed().first(where: { characters[$0].isWhitespace }),
               spaceIndex > 0
            {
                end = spaceIndex
            }
        }
        return String(characters[0..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func tailToTokenBudget(_ text: String, maxTokens: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxTokens > 0 else { return "" }
        if countTokens(trimmed) <= maxTokens {
            return trimmed
        }

        let characters = Array(trimmed)
        var low = 0
        var high = characters.count - 1
        var best = characters.count

        while low <= high {
            let mid = low + (high - low) / 2
            let slice = String(characters[mid..<characters.count])
            if countTokens(slice) <= maxTokens {
                best = mid
                high = mid - 1
            } else {
                low = mid + 1
            }
        }
        guard best < characters.count else { return "" }

        var start = best
        if start > 0 && !characters[start - 1].isWhitespace {
            let maxSnap = min(characters.count, start + max(1, (characters.count - start) / 3))
            if let ws = (start..<maxSnap).first(where: { characters[$0].isWhitespace }),
               ws + 1 < characters.count
            {
                start = ws + 1
            }
        }
        return String(characters[start..<characters.count]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func splitSentences(_ text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var sentences: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let sentence = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty {
                sentences.append(sentence)
            }
            return true
        }
        if sentences.isEmpty {
            let fallback = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !fallback.isEmpty {
                sentences.append(fallback)
            }
        }
        return sentences
    }

    private func filterReferences(
        rawPage: String,
        allowReferencesStart: Bool,
        inReferences: inout Bool
    ) -> String {
        let lines = rawPage.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var kept: [Substring] = []
        kept.reserveCapacity(lines.count)

        for line in lines {
            let rawLine = String(line)
            if EmbeddingContract.isGarbledControlText(rawLine) {
                continue
            }
            let trimmed = EmbeddingContract.stripControlCharacters(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            if !inReferences {
                if allowReferencesStart && Self.isReferencesHeading(trimmed) {
                    inReferences = true
                    continue
                }
                kept.append(line)
            } else {
                if Self.isAppendixHeading(trimmed) {
                    inReferences = false
                    kept.append(line)
                }
            }
        }
        return kept.joined(separator: "\n")
    }

    static func isReferencesHeading(_ line: String) -> Bool {
        guard !line.isEmpty, line.count <= 60 else { return false }
        let pattern = #"^(?:(?:\d+(?:\.\d+)*\.?|[IVXLCDM]+\.?)\s+)?(?:references|bibliography|works\s+cited|参考文献)\s*:?$"#
        return line.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func isAppendixHeading(_ line: String) -> Bool {
        guard !line.isEmpty, line.count <= 100 else { return false }

        let lower = line.lowercased()
        if lower.contains("http://") || lower.contains("https://") || lower.contains("available at") {
            return false
        }

        // Keyword appendix/supplementary headings (case-insensitive)
        let appendixPattern = #"^(?:(?:[A-Z]|\d+)(?:\.\d+)*\.?\s+)?(?:appendix|appendices|附录)(?:[\s:.\-–—].{0,80})?$"#
        if line.range(of: appendixPattern, options: [.regularExpression, .caseInsensitive]) != nil {
            // Avoid matching bibliography titles ending with sentence periods like "Appendix of something, 2020."
            if !line.hasSuffix(".") || line.count <= 16 {
                return true
            }
        }

        let supplementaryPattern = #"^(?:(?:[A-Z]|\d+)(?:\.\d+)*\.?\s+)?(?:supplementary|supplemental)(?:\s+(?:material|materials|information|appendix|results|experiments|details))?(?:[\s:.\-–—].{0,60})?$"#
        if line.range(of: supplementaryPattern, options: [.regularExpression, .caseInsensitive]) != nil,
           !line.hasSuffix(".")
        {
            return true
        }

        // Lettered appendix section heading (e.g., "A. Additional Experiments", "A Implementation Details", "A.1 Setup")
        // Case-sensitive and guarded against bibliography author-initial lines like "A. Smith, B. Jones, ..., 2023."
        if line.count <= 80,
           !line.hasSuffix("."),
           !line.hasSuffix(","),
           !line.contains(", "),
           !lower.contains(" et al"),
           line.range(of: #"\b(?:19|20)\d{2}\b"#, options: .regularExpression) == nil,
           line.range(of: #"^A(?:\.\d+)?\.?\s+[A-Z]"#, options: .regularExpression) != nil
        {
            return true
        }

        return false
    }
}
