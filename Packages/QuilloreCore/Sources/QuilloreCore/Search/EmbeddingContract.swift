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

    public static var defaultHomeURL: URL {
        #if os(macOS)
        FileManager.default.homeDirectoryForCurrentUser
        #else
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        #endif
    }

    public static func defaultInstallDirectory(
        home: URL = defaultHomeURL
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
        home: URL = defaultHomeURL,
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

    /// Strips PDF noise (such as `<latexit>` tags and base64 payloads), control characters,
    /// and collapses whitespace the way the indexer sanitizes passage text.
    public static func sanitizePassage(_ text: String) -> String {
        stripPDFNoise(text).split { $0.isWhitespace }.joined(separator: " ")
    }

    private static let latexitFullRegex = try! NSRegularExpression(
        pattern: #"<latexit\b[^>]*>[\s\S]*?</latexit>"#,
        options: [.caseInsensitive]
    )
    private static let latexitTagRegex = try! NSRegularExpression(
        pattern: #"</?latexit\b[^>]*>"#,
        options: [.caseInsensitive]
    )
    private static let base64BlobRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9+/=:/._-])([A-Za-z0-9+/]{40,}={0,2})(?![A-Za-z0-9+/=])"#
    )
    private static let horizontalSpaceRegex = try! NSRegularExpression(
        pattern: #"[ \t]{2,}"#
    )

    /// Removes control characters, `<latexit>` metadata tags/payloads, and long stray base64 blobs
    /// embedded in PDF text layers while preserving line structure.
    public static func stripPDFNoise(_ text: String) -> String {
        var cleaned = stripControlCharacters(text)
        guard !cleaned.isEmpty else { return cleaned }

        let lower = cleaned.lowercased()
        if lower.contains("<latexit") || lower.contains("</latexit") {
            let fullRange = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            cleaned = latexitFullRegex.stringByReplacingMatches(in: cleaned, range: fullRange, withTemplate: " ")
            let tagRange = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            cleaned = latexitTagRegex.stringByReplacingMatches(in: cleaned, range: tagRange, withTemplate: " ")
        }

        if cleaned.count >= 40 {
            let ns = cleaned as NSString
            let matches = base64BlobRegex.matches(in: cleaned, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                var result = cleaned
                for match in matches.reversed() {
                    guard let range = Range(match.range(at: 1), in: result) else { continue }
                    let token = String(result[range])
                    if isLikelyBase64Noise(token) {
                        result.replaceSubrange(range, with: " ")
                    }
                }
                cleaned = result
            }
        }

        let spaceRange = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
        cleaned = horizontalSpaceRegex.stringByReplacingMatches(in: cleaned, range: spaceRange, withTemplate: " ")
        return cleaned
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " ")) }
            .joined(separator: "\n")
    }

    /// Returns `true` when `text` contains `<latexit>` tags or long base64 payloads.
    public static func containsPDFNoise(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("<latexit") || lower.contains("</latexit") || lower.contains("sha1_base64") {
            return true
        }
        guard text.count >= 40 else { return false }
        let ns = text as NSString
        let matches = base64BlobRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for match in matches {
            if let range = Range(match.range(at: 1), in: text), isLikelyBase64Noise(String(text[range])) {
                return true
            }
        }
        return false
    }

    private static func isLikelyBase64Noise(_ token: String) -> Bool {
        guard token.count >= 40 else { return false }
        var hasUpper = false
        var hasLower = false
        var hasDigit = false
        var hasBase64Punct = false
        for scalar in token.unicodeScalars {
            let v = scalar.value
            if v >= 65 && v <= 90 { hasUpper = true }
            else if v >= 97 && v <= 122 { hasLower = true }
            else if v >= 48 && v <= 57 { hasDigit = true }
            else if v == 43 || v == 47 || v == 61 { hasBase64Punct = true }
        }
        return hasUpper && hasLower && (hasDigit || hasBase64Punct)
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
