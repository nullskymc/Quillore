import Foundation

/// How to answer one `Range` header for a file of known length.
///
/// Multipart ranges (`bytes=0-1,2-3`) are not split. Callers serve the whole file
/// with status 200, which is the HTTP behaviour for an unsupported range unit.
public enum PDFByteRangeDecision: Equatable, Sendable {
    case complete
    case partial(start: Int64, end: Int64)
    case unsatisfiable
}

/// A vault-relative attachment path after symlink resolution.
public enum PDFVaultPath: Equatable, Sendable {
    case allowed(URL)
    case rejected
}

/// Downloads a missing attachment into the vault.
///
/// `materialize(attachmentKey:relativePath:localState:)` is the original lookup used by
/// `quillore://pdf`. The progress overload is optional for callers that can show transfer UI.
public protocol PDFMissingFileResolver: Sendable {
    func materialize(attachmentKey: String, relativePath: String, localState: String) async throws -> URL
    func materialize(attachmentKey: String, onProgress: (@Sendable (BlobTransferProgress) -> Void)?) async throws -> URL
}

extension PDFMissingFileResolver {
    /// Default ignores progress and uses the path already stored for the attachment.
    public func materialize(
        attachmentKey: String,
        onProgress: (@Sendable (BlobTransferProgress) -> Void)?
    ) async throws -> URL {
        _ = onProgress
        return try await materialize(attachmentKey: attachmentKey, relativePath: "", localState: "missing")
    }
}

/// Pure range parsing and vault path checks for `quillore://pdf/<key>`.
public enum PDFByteRange {
    /// Parse one `Range` header.
    ///
    /// - Missing, empty, or non-bytes headers become ``PDFByteRangeDecision/complete`` (status 200).
    /// - Multipart ranges become ``PDFByteRangeDecision/complete`` as well. The response is the whole file.
    /// - `bytes=-500` is the last 500 bytes, or the whole file when it is shorter.
    /// - `bytes=100-` runs from byte 100 through the last byte.
    /// - An end past the file is clamped. A start at or beyond the end is ``PDFByteRangeDecision/unsatisfiable`` (status 416).
    public static func parse(header: String?, fileLength: Int64) -> PDFByteRangeDecision {
        let length = max(fileLength, 0)
        guard let header else { return .complete }
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .complete }
        guard let spec = byteSpec(trimmed) else { return .complete }
        if spec.contains(",") { return .complete }
        guard let dash = spec.firstIndex(of: "-") else { return .complete }

        let startText = spec[..<dash].trimmingCharacters(in: .whitespacesAndNewlines)
        let endText = spec[spec.index(after: dash)...].trimmingCharacters(in: .whitespacesAndNewlines)
        if startText.isEmpty && endText.isEmpty { return .complete }

        if startText.isEmpty {
            guard let suffix = Int64(endText), suffix > 0 else { return .unsatisfiable }
            guard length > 0 else { return .unsatisfiable }
            let start = max(Int64(0), length - suffix)
            return .partial(start: start, end: length - 1)
        }

        guard let start = Int64(startText), start >= 0 else { return .unsatisfiable }
        guard length > 0, start < length else { return .unsatisfiable }

        if endText.isEmpty {
            return .partial(start: start, end: length - 1)
        }
        guard let end = Int64(endText), end >= start else { return .unsatisfiable }
        return .partial(start: start, end: min(end, length - 1))
    }

    /// Resolve `relativePath` under `vaultRoot` and require the real path to stay inside `<vault>/library/`.
    ///
    /// The check uses `standardizedFileURL` and `resolvingSymlinksInPath`. A symlink that leaves `library/` is rejected.
    public static func resolve(vaultRoot: URL, relativePath: String) -> PDFVaultPath {
        let relative = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if relative.isEmpty || relative.contains("\0") || relative.contains("\\") { return .rejected }
        if relative.hasPrefix("/") || relative.hasPrefix("~") { return .rejected }

        let vault = vaultRoot.standardizedFileURL
        let library = vault.appendingPathComponent("library", isDirectory: true).resolvingSymlinksInPath()
        var file = vault
        for part in relative.split(separator: "/", omittingEmptySubsequences: true) {
            file.appendPathComponent(String(part))
        }
        let resolved = file.standardizedFileURL.resolvingSymlinksInPath()
        let libraryPrefix = directoryPrefix(library)
        let filePath = resolved.storagePath
        guard filePath.hasPrefix(libraryPrefix) else { return .rejected }
        return .allowed(resolved)
    }

    /// Whether `file` still sits inside `<vault>/library/` after symlink resolution.
    public static func contains(vaultRoot: URL, file: URL) -> Bool {
        let library = vaultRoot.standardizedFileURL
            .appendingPathComponent("library", isDirectory: true)
            .resolvingSymlinksInPath()
        let resolved = file.standardizedFileURL.resolvingSymlinksInPath()
        return resolved.storagePath.hasPrefix(directoryPrefix(library))
    }

    private static func byteSpec(_ header: String) -> String? {
        let prefix = "bytes="
        guard header.lowercased().hasPrefix(prefix) else { return nil }
        let rest = header.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? nil : rest
    }

    private static func directoryPrefix(_ url: URL) -> String {
        let path = url.storagePath
        return path.hasSuffix("/") ? path : path + "/"
    }
}
