import Foundation

/// Numeric contract shared with `build_vector_index.py` and `ane_mcp_server.py`.
public enum EmbeddingContract {
    public static let sequenceLength = 128
    /// `<|endoftext|>`. Qwen3-Embedding left-pads with this id.
    public static let padTokenID = 151643
    /// Query instruction prefix. There is no space between the prefix and the query.
    public static let queryPrefix = "Instruct: Given a web search query, retrieve relevant passages that answer the query\nQuery:"
    public static let vectorDimension = 1024
    /// Identity recorded with each indexed attachment. Bump it when the embedding model changes.
    public static let embedderID = "qwen3-embedding-0.6b-s128-int8"

    public static let defaultModelDirectory = URL(
        fileURLWithPath: "/Volumes/Data/AcademicService/models/qwen3_ane",
        isDirectory: true
    )
    public static let defaultModelURL = defaultModelDirectory.appendingPathComponent(
        "qwen3-embedding-0.6b-s128-int8.mlmodelc",
        isDirectory: true
    )
    public static let defaultTokenizerURL = defaultModelDirectory.appendingPathComponent("tokenizer.json")

    /// Same paths the `search` command passes to ``CoreMLEmbedder/load()``.
    public static func modelLocation() -> (model: URL, tokenizer: URL) {
        (defaultModelURL, defaultTokenizerURL)
    }

    /// Collapse whitespace the way the Python indexer sanitizes passage text.
    public static func sanitizePassage(_ text: String) -> String {
        text.split { $0.isWhitespace }.joined(separator: " ")
    }
}
