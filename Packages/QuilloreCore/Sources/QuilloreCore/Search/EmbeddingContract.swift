import Foundation

/// Numeric contract shared with `build_vector_index.py` and `ane_mcp_server.py`.
public enum EmbeddingContract {
    public static let sequenceLength = 128
    /// `<|endoftext|>`. Qwen3-Embedding left-pads with this id.
    public static let padTokenID = 151643
    /// `<|endoftext|>`. Qwen3-Embedding uses last-token pooling over EOS at the final position.
    public static let eosTokenID = 151643
    /// Default web search query instruction prefix from Qwen3-Embedding.
    public static let defaultQueryPrefix = "Instruct: Given a web search query, retrieve relevant passages that answer the query\nQuery:"
    /// Academic research query instruction prefix. There is no space between the prefix and the query.
    public static let academicQueryPrefix = "Instruct: Given an academic research query, retrieve relevant passages from scientific papers that answer the query\nQuery:"
    /// Active query instruction prefix. There is no space between the prefix and the query.
    public static let queryPrefix = academicQueryPrefix
    public static let vectorDimension = 1024
    /// Identity recorded with each indexed attachment. Bump it when the embedding model or chunking changes.
    public static let embedderID = "qwen3-embedding-0.6b-s128-int8-v3"

    public static let modelFileName = "qwen3-embedding-0.6b-s128-int8.mlmodelc"
    public static let tokenizerFileName = "tokenizer.json"
    public static let archiveFileName = "qwen3-embedding-0.6b-s128-int8.tar.gz"
    public static let modelScopeRepo = "nullskymc/quillore-qwen3-embedding-0.6b-ane"
    public static let huggingFaceRepo = "nullskymc/quillore-qwen3-embedding-0.6b-ane"
    public static let defaultArchiveSHA256 = "a57adf0217e0e47137afe017c01c3fb687600c19861cdc32aa97a4de4484c350"
    public static let defaultArchiveBytes: Int64 = 537_152_077
    public static let legacyModelDirectory = URL(
        fileURLWithPath: "/Volumes/Data/AcademicService/models/qwen3_ane",
        isDirectory: true
    )

    public static var defaultModelDirectory: URL {
        resolvedModelDirectory()
    }

    public static var defaultModelURL: URL {
        defaultModelDirectory.appendingPathComponent(modelFileName, isDirectory: true)
    }

    public static var defaultTokenizerURL: URL {
        defaultModelDirectory.appendingPathComponent(tokenizerFileName)
    }

    public static func defaultInstallDirectory(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("Quillore", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("qwen3_ane", isDirectory: true)
    }

    public static func defaultDownloadURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["QUILLORE_MODEL_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty,
           let url = URL(string: override),
           let scheme = url.scheme?.lowercased(),
           ["https", "http", "file"].contains(scheme) {
            return url
        }
        if let rawEndpoint = environment["HF_ENDPOINT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawEndpoint.isEmpty {
            let base = rawEndpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return URL(string: "\(base)/\(huggingFaceRepo)/resolve/main/\(archiveFileName)")!
        }
        return URL(string: "https://modelscope.cn/models/\(modelScopeRepo)/resolve/master/\(archiveFileName)")!
    }

    public static func isModelDirectoryReady(
        _ directory: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let model = directory.appendingPathComponent(modelFileName, isDirectory: true)
        let tokenizer = directory.appendingPathComponent(tokenizerFileName)
        return fileManager.fileExists(atPath: model.path) && fileManager.fileExists(atPath: tokenizer.path)
    }

    /// Returns `true` when `url` lives on a local filesystem (e.g. APFS/HFS+/local USB)
    /// and `false` for network mounts (SMB/NFS/AFP/WebDAV) where CoreML `mmap` can fail
    /// with `SIGBUS` across sleep/DarkWake or transient disconnects.
    public static func isOnLocalVolume(_ url: URL) -> Bool {
        let resolved = url.resolvingSymlinksInPath()
        let values = try? resolved.resourceValues(forKeys: [.volumeIsLocalKey])
        return values?.volumeIsLocal ?? false
    }

    public static func resolvedModelDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default,
        isLocalVolume: (URL) -> Bool = isOnLocalVolume
    ) -> URL {
        if let rawOverride = environment["QUILLORE_MODEL_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawOverride.isEmpty {
            let expanded = (rawOverride as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        let candidates = [
            defaultInstallDirectory(home: home),
            home
                .appendingPathComponent(".local", isDirectory: true)
                .appendingPathComponent("share", isDirectory: true)
                .appendingPathComponent("quillore", isDirectory: true)
                .appendingPathComponent("models", isDirectory: true)
                .appendingPathComponent("qwen3_ane", isDirectory: true),
            legacyModelDirectory,
        ]
        for candidate in candidates where isModelDirectoryReady(candidate, fileManager: fileManager) && isLocalVolume(candidate) {
            return candidate
        }
        return defaultInstallDirectory(home: home)
    }

    /// Same paths the `search` command passes to ``CoreMLEmbedder/load()``.
    public static func modelLocation() -> (model: URL, tokenizer: URL) {
        (defaultModelURL, defaultTokenizerURL)
    }

    /// Strips non-whitespace control characters (such as NUL bytes from broken PDF font CMaps)
    /// and collapses whitespace the way the indexer sanitizes passage text.
    public static func sanitizePassage(_ text: String) -> String {
        stripControlCharacters(text).split { $0.isWhitespace }.joined(separator: " ")
    }

    /// Removes ASCII/Unicode control characters (keeping `\t`, `\n`, `\r`) and replacement chars (`U+FFFD`).
    public static func stripControlCharacters(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isControlNoiseScalar) else {
            return text
        }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars where !isControlNoiseScalar(scalar) {
            out.append(scalar)
        }
        return String(out)
    }

    /// Returns `true` when a line is dominated by NUL/control/replacement bytes from broken PDF font mappings.
    public static func isGarbledControlText(_ text: String) -> Bool {
        var total = 0
        var noise = 0
        for scalar in text.unicodeScalars {
            total += 1
            if isControlNoiseScalar(scalar) {
                noise += 1
            }
        }
        guard total > 0, noise > 0 else { return false }
        return noise >= 3 || Double(noise) / Double(total) > 0.15
    }

    private static func isControlNoiseScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v == 0xFFFD || v == 0x7F {
            return true
        }
        if v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D {
            return true
        }
        return false
    }
}
