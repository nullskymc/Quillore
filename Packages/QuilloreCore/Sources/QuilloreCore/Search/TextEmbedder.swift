import Foundation

public enum EmbeddingPurpose: Sendable {
    /// Passage text. Whitespace is collapsed before tokenization. No instruction prefix.
    case passage
    /// Natural-language query. The Qwen3 instruction prefix is applied. Ends are trimmed only.
    case query
}

public protocol TextEmbedder: Sendable {
    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float]
    /// Stable model id stored in `attachment_index`. A change forces those passages to be embedded again.
    var embedderID: String { get }
    /// Exact token count for `text` (without special tokens), or `nil` when unavailable.
    func tokenCount(for text: String) -> Int?
}

extension TextEmbedder {
    public var embedderID: String {
        String(reflecting: Self.self)
    }

    public func tokenCount(for text: String) -> Int? {
        nil
    }
}
