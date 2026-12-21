#if os(macOS)
import Foundation
import Tokenizers

/// Token ids actually fed to the Core ML model: left-padded to ``EmbeddingContract/sequenceLength``.
struct PreparedEmbeddingTokens: Equatable, Sendable {
    var preparedText: String
    /// Token ids after the tokenizer post-processor and before left padding, truncated to the sequence length.
    var contentTokenIDs: [Int]
    var inputIDs: [Int32]
    var attentionMask: [Int32]
}

/// Loads `tokenizer.json` without the Core ML model so tests can check token ids offline.
final class EmbeddingTokenizer: @unchecked Sendable {
    private let tokenizer: any Tokenizer

    static func load(
        tokenizerURL: URL = EmbeddingContract.defaultTokenizerURL
    ) async throws -> EmbeddingTokenizer {
        guard FileManager.default.fileExists(atPath: tokenizerURL.path) else {
            throw EmbedderError.tokenizerNotFound(tokenizerURL.path)
        }
        let tokenizer = try await QwenTokenizerFactory.load(from: tokenizerURL)
        return EmbeddingTokenizer(tokenizer: tokenizer)
    }

    init(tokenizer: any Tokenizer) {
        self.tokenizer = tokenizer
    }

    func prepare(text: String, purpose: EmbeddingPurpose) -> PreparedEmbeddingTokens {
        EmbeddingTokenization.prepare(tokenizer: tokenizer, text: text, purpose: purpose)
    }

    func tokenCount(for text: String) -> Int {
        EmbeddingTokenization.tokenCount(tokenizer: tokenizer, text: text)
    }
}

enum EmbeddingTokenization {
    static func preparedText(_ text: String, purpose: EmbeddingPurpose) -> String {
        switch purpose {
        case .passage:
            EmbeddingContract.sanitizePassage(text)
        case .query:
            EmbeddingContract.queryPrefix + text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    static func tokenCount(tokenizer: any Tokenizer, text: String) -> Int {
        tokenizer.encode(text: text, addSpecialTokens: false).count
    }

    static func prepare(tokenizer: any Tokenizer, text: String, purpose: EmbeddingPurpose) -> PreparedEmbeddingTokens {
        let prepared = preparedText(text, purpose: purpose)
        var tokenIDs = tokenizer.encode(text: prepared, addSpecialTokens: false)
        let maxContentTokens = EmbeddingContract.sequenceLength - 1
        if tokenIDs.count > maxContentTokens {
            tokenIDs = Array(tokenIDs.prefix(maxContentTokens))
        }
        tokenIDs.append(EmbeddingContract.eosTokenID)

        let contentLength = tokenIDs.count
        let padLength = EmbeddingContract.sequenceLength - contentLength
        var inputIDs = Array(repeating: Int32(EmbeddingContract.padTokenID), count: padLength)
        inputIDs.append(contentsOf: tokenIDs.map { Int32(truncatingIfNeeded: $0) })
        var attentionMask = Array(repeating: Int32(0), count: padLength)
        attentionMask.append(contentsOf: Array(repeating: Int32(1), count: contentLength))
        return PreparedEmbeddingTokens(
            preparedText: prepared,
            contentTokenIDs: tokenIDs,
            inputIDs: inputIDs,
            attentionMask: attentionMask
        )
    }
}

enum QwenTokenizerFactory {
    /// `tokenizer_config.json` is not shipped next to this model. Stage a minimal
    /// config beside a symlink so swift-transformers can read `tokenizer.json`.
    static func load(from tokenizerURL: URL) async throws -> any Tokenizer {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-tokenizer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("tokenizer.json"),
            withDestinationURL: tokenizerURL
        )
        let config = """
        {"tokenizer_class":"Qwen2Tokenizer","eos_token":"<|endoftext|>","pad_token":"<|endoftext|>","add_bos_token":false,"add_eos_token":false,"clean_up_tokenization_spaces":false}
        """
        try config.write(to: folder.appendingPathComponent("tokenizer_config.json"), atomically: true, encoding: .utf8)
        do {
            return try await AutoTokenizer.from(modelFolder: folder, strict: true)
        } catch {
            throw EmbedderError.tokenizerLoadFailed(error.localizedDescription)
        }
    }
}
#endif
