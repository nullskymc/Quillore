import CryptoKit
import Foundation

public struct TextChunk: Equatable, Sendable {
    public var chunkID: String
    public var attachmentKey: String
    /// 1-based page number, matching `chunks.page_num`.
    public var pageNumber: Int
    /// Window ordinal on the page, including windows that were too short to keep.
    public var chunkIndex: Int
    public var text: String
    /// Passage text sent to the embedder. Later chunks are prefixed with the cleaned title.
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

/// Sliding windows over leading PDF pages.
///
/// The design note suggests the first 20 pages and windows of about 380–450
/// characters. These defaults stay with the current Python indexer
/// (`build_vector_index.py`: `--max-pages` 12, window 400, stride 260, and only
/// the first 2400 characters of each page) so a later similarity check is meaningful.
public struct Chunker: Sendable {
    public static let defaultMaxPages = 12
    public static let defaultWindowCharacters = 400
    public static let defaultStrideCharacters = 260
    public static let defaultMaxCharactersPerPage = 2400
    public static let defaultMinimumPageCharacters = 50
    public static let defaultMinimumChunkCharacters = 40

    public var maxPages: Int
    public var windowCharacters: Int
    public var strideCharacters: Int
    public var maxCharactersPerPage: Int
    public var minimumPageCharacters: Int
    public var minimumChunkCharacters: Int
    /// Cleaned paper title. Empty means no context prefix. Nil means the caller may fill it in.
    public var title: String?

    public init(
        maxPages: Int = Chunker.defaultMaxPages,
        windowCharacters: Int = Chunker.defaultWindowCharacters,
        strideCharacters: Int = Chunker.defaultStrideCharacters,
        maxCharactersPerPage: Int = Chunker.defaultMaxCharactersPerPage,
        minimumPageCharacters: Int = Chunker.defaultMinimumPageCharacters,
        minimumChunkCharacters: Int = Chunker.defaultMinimumChunkCharacters,
        title: String? = nil
    ) {
        self.maxPages = max(0, maxPages)
        self.windowCharacters = max(1, windowCharacters)
        self.strideCharacters = max(1, strideCharacters)
        self.maxCharactersPerPage = max(0, maxCharactersPerPage)
        self.minimumPageCharacters = max(0, minimumPageCharacters)
        self.minimumChunkCharacters = max(0, minimumChunkCharacters)
        self.title = title
    }

    public func chunk(pages: [String], attachmentKey: String) -> [TextChunk] {
        var chunks: [TextChunk] = []
        let pageLimit = min(maxPages, pages.count)
        for pageIndex in 0..<pageLimit {
            let sanitized = EmbeddingContract.sanitizePassage(pages[pageIndex])
            if sanitized.count < minimumPageCharacters {
                continue
            }
            let limit = min(sanitized.count, maxCharactersPerPage)
            var start = 0
            var windowIndex = 0
            while start < limit {
                let raw = Self.slice(sanitized, start: start, length: windowCharacters)
                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.count >= minimumChunkCharacters {
                    let embedText = prefixed(text, pageIndex: pageIndex, windowIndex: windowIndex)
                    chunks.append(TextChunk(
                        chunkID: ChunkIdentifier.make(
                            attachmentKey: attachmentKey,
                            pageNumber: pageIndex + 1,
                            chunkIndex: windowIndex
                        ),
                        attachmentKey: attachmentKey,
                        pageNumber: pageIndex + 1,
                        chunkIndex: windowIndex,
                        text: text,
                        embedText: embedText
                    ))
                }
                windowIndex += 1
                start += strideCharacters
            }
        }
        return chunks
    }

    /// Python prefixes every window except the first window of page 0.
    private func prefixed(_ text: String, pageIndex: Int, windowIndex: Int) -> String {
        guard pageIndex > 0 || windowIndex > 0, let title, !title.isEmpty else {
            return text
        }
        return "\(title)\n\(text)"
    }

    private static func slice(_ text: String, start: Int, length: Int) -> String {
        guard start < text.count, length > 0 else { return "" }
        let startIndex = text.index(text.startIndex, offsetBy: start, limitedBy: text.endIndex) ?? text.endIndex
        let endIndex = text.index(startIndex, offsetBy: length, limitedBy: text.endIndex) ?? text.endIndex
        return String(text[startIndex..<endIndex])
    }
}
