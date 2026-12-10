import Foundation

public enum SearchError: Error, Equatable, Sendable, CustomStringConvertible {
    case fileNotFound(String)
    case unreadableDocument(String)
    case vaultWriteRefused(String)
    case invalidPageRange(String)
    case invalidYearRange(String)
    case emptyQuery
    case dimensionMismatch(expected: Int, actual: Int)
    case annotationNotFound(String)

    public var description: String {
        switch self {
        case .fileNotFound(let path):
            return "File not found: \(path)"
        case .unreadableDocument(let path):
            return "Could not read document: \(path)"
        case .vaultWriteRefused(let path):
            return "Refusing to write \(path). /Volumes/Data/QuilloreVault is not a write target."
        case .invalidPageRange(let spec):
            return "Invalid page range: \(spec)"
        case .invalidYearRange(let spec):
            return "Invalid year range: \(spec)"
        case .emptyQuery:
            return "Query must not be empty."
        case .dimensionMismatch(let expected, let actual):
            return "Embedding dimension \(actual) does not match \(expected)."
        case .annotationNotFound(let key):
            return "Annotation not found: \(key)"
        }
    }
}

public enum EmbedderError: Error, Equatable, Sendable, CustomStringConvertible {
    case modelNotFound(String)
    case tokenizerNotFound(String)
    case neuralEngineUnavailable(String)
    case modelLoadFailed(String)
    case tokenizerLoadFailed(String)
    case predictionFailed(String)
    case released

    public var description: String {
        switch self {
        case .modelNotFound(let path):
            return "Core ML model not found: \(path)"
        case .tokenizerNotFound(let path):
            return "Tokenizer not found: \(path)"
        case .neuralEngineUnavailable(let detail):
            return "Neural Engine unavailable: \(detail)"
        case .modelLoadFailed(let detail):
            return "Core ML model failed to load: \(detail)"
        case .tokenizerLoadFailed(let detail):
            return "Tokenizer failed to load: \(detail)"
        case .predictionFailed(let detail):
            return "Embedding prediction failed: \(detail)"
        case .released:
            return "Embedder was released."
        }
    }
}

/// Writes must not default to, or create, `/Volumes/Data/QuilloreVault`.
public enum VaultWriteGuard {
    public static let forbiddenRoot = "/Volumes/Data/QuilloreVault"

    public static func isForbidden(_ url: URL) -> Bool {
        guard VaultGuard.isEnabled else { return false }
        let paths = [
            url.standardizedFileURL.path,
            url.resolvingSymlinksInPath().path,
        ]
        return paths.contains(where: isForbiddenPath)
    }

    public static func refuse(_ url: URL) throws {
        if isForbidden(url) {
            throw SearchError.vaultWriteRefused(url.standardizedFileURL.path)
        }
    }

    private static func isForbiddenPath(_ path: String) -> Bool {
        path == forbiddenRoot || path.hasPrefix(forbiddenRoot + "/")
    }
}
