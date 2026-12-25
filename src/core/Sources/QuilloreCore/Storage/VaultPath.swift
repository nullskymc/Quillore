import Foundation

public enum VaultLayoutError: Error, Equatable, Sendable, CustomStringConvertible {
    case absolutePathForbidden(String)
    case pathEscapesVault(String)
    case emptyRelativePath
    case emptyLinkName(String)

    public var description: String {
        switch self {
        case .absolutePathForbidden(let path):
            return "Vault paths must be relative, got \(path)"
        case .pathEscapesVault(let path):
            return "Vault path escapes the root: \(path)"
        case .emptyRelativePath:
            return "Vault relative path is empty"
        case .emptyLinkName(let name):
            return "Collection link name is empty after sanitizing \(name)"
        }
    }
}

/// Deterministic vault-relative names.
///
/// Stored and projected paths use `/` and never begin with `/`. A `/` in a
/// collection name, title, or file name becomes U+00B7 MIDDLE DOT. Collection
/// names also map `:` to `-`. Item folders keep the 8-character Zotero key so
/// the directory stays put when metadata changes.
public enum VaultPath {
    public static let middleDot: Character = "\u{00B7}"
    public static let unfiledCollectionName = "_Unfiled"
    public static let maxShortTitleLength = 48
    public static let reservedSidecarFileNames: Set<String> = [
        "meta.json",
        "notes.md",
        "annotations.json",
    ]

    public static func yearToken(_ year: Int?) -> String {
        guard let year, (0...9999).contains(year) else {
            return "0000"
        }
        return String(format: "%04d", year)
    }

    /// First-author last name, or `Unknown` when missing or empty after cleaning.
    public static func authorToken(_ lastName: String?) -> String {
        guard let lastName else {
            return "Unknown"
        }
        let folded = foldingDiacritics(lastName)
        var token = ""
        for character in folded {
            if character.isWhitespace || isControl(character) || removedPathPunctuation.contains(character) || character == ":" || character == "/" {
                continue
            }
            token.append(character)
        }
        token = token.trimmingCharacters(in: CharacterSet(charactersIn: "._"))
        if token.isEmpty || !token.contains(where: { $0.isLetter || $0.isNumber }) {
            return "Unknown"
        }
        return String(token.prefix(maxShortTitleLength))
    }

    /// Cleaned short title, at most 48 characters. Empty results become `Untitled`.
    public static func shortTitle(_ title: String) -> String {
        var text = removingHTMLEntities(title)
        text = replaceSlashes(text)
        text = String(text.filter { character in
            !removedPathPunctuation.contains(character) && character != ":" && character != "\\" && !isControl(character)
        })
        text = collapseWhitespace(text).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > maxShortTitleLength {
            text = String(text.prefix(maxShortTitleLength)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if text.isEmpty || text == "." || text == ".." {
            return "Untitled"
        }
        return text
    }

    public static func itemFolderName(
        year: Int?,
        firstAuthorLastName: String?,
        title: String,
        zoteroKey: String
    ) -> String {
        let key = filesystemToken(zoteroKey)
        return "\(yearToken(year))_\(authorToken(firstAuthorLastName))_\(shortTitle(title)) [\(key)]"
    }

    public static func libraryFolderRelativePath(
        year: Int?,
        firstAuthorLastName: String?,
        title: String,
        zoteroKey: String
    ) -> String {
        "library/\(itemFolderName(year: year, firstAuthorLastName: firstAuthorLastName, title: title, zoteroKey: zoteroKey))"
    }

    /// One collection path component. Slashes never remain, so a name cannot introduce extra directories.
    public static func sanitizeCollectionName(_ name: String) -> String {
        var text = name.precomposedStringWithCanonicalMapping
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = replaceSlashes(text)
        text = text.replacingOccurrences(of: ":", with: "-")
        text = String(text.filter { character in
            !removedPathPunctuation.contains(character) && character != "\\" && !isControl(character)
        })
        text = collapseWhitespace(text).trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(".") {
            text.removeLast()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if text.count > 255 {
            text = String(text.prefix(255))
            while text.hasSuffix(".") {
                text.removeLast()
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if text.isEmpty || text == "." || text == ".." {
            return "_"
        }
        return text
    }

    /// A single file name. `/` becomes a middle dot instead of a directory boundary.
    public static func sanitizeFileName(_ name: String) -> String {
        var text = name.precomposedStringWithCanonicalMapping
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = replaceSlashes(text)
        text = text.replacingOccurrences(of: ":", with: "-")
        text = String(text.filter { character in
            !removedPathPunctuation.contains(character) && character != "\\" && !isControl(character)
        })
        text = collapseWhitespace(text).trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasPrefix(".") {
            text.removeFirst()
        }
        while text.hasSuffix(".") || text.hasSuffix(" ") {
            text.removeLast()
        }
        text = capFileName(text, limit: 255)
        if text.isEmpty || text == "." || text == ".." {
            return ""
        }
        return text
    }

    public struct AttachmentFileRequest: Sendable, Equatable {
        public var key: String
        public var filename: String

        public init(key: String, filename: String) {
            self.key = key
            self.filename = filename
        }
    }

    public struct AttachmentLocation: Sendable, Equatable {
        public var key: String
        public var fileName: String
        public var relativePath: String

        public init(key: String, fileName: String, relativePath: String) {
            self.key = key
            self.fileName = fileName
            self.relativePath = relativePath
        }
    }

    /// Assigns distinct file names inside one item folder.
    ///
    /// The lexicographically smallest attachment key keeps the sanitized name.
    /// Later collisions become `<stem>-<key>.<ext>`. Sidecar names (`meta.json`,
    /// `notes.md`, `annotations.json`) are never reused. Input order does not
    /// change the result.
    public static func attachmentLocations(
        itemFolderRelativePath: String,
        attachments: [AttachmentFileRequest]
    ) -> [AttachmentLocation] {
        let folder = itemFolderRelativePath
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
            .joined(separator: "/")

        let ordered = attachments.enumerated().sorted { lhs, rhs in
            if lhs.element.key != rhs.element.key {
                return lhs.element.key < rhs.element.key
            }
            return lhs.offset < rhs.offset
        }

        var ownedLowercased: [String: String] = [:]
        var fileNameByIndex: [Int: String] = [:]

        for (index, request) in ordered {
            let sanitized = sanitizeFileName(request.filename)
            let base = sanitized.isEmpty ? "\(filesystemToken(request.key)).bin" : sanitized
            let fileName = uniqueFileName(base: base, key: request.key, ownedLowercased: &ownedLowercased)
            fileNameByIndex[index] = fileName
        }

        return attachments.enumerated().map { index, request in
            let fileName = fileNameByIndex[index] ?? "\(filesystemToken(request.key)).bin"
            let relativePath = folder.isEmpty ? fileName : "\(folder)/\(fileName)"
            return AttachmentLocation(key: request.key, fileName: fileName, relativePath: relativePath)
        }
    }

    public enum CollectionLinkRole: Sendable {
        case primary
        case additional
    }

    /// Projection file name. The primary attachment uses `<item folder>.<ext>`.
    public static func collectionLinkFileName(
        itemFolderName: String,
        attachmentFileName: String,
        role: CollectionLinkRole
    ) -> String {
        let file = sanitizeFileName(attachmentFileName)
        let ext = (file as NSString).pathExtension
        let stem = (file as NSString).deletingPathExtension
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        let raw: String
        switch role {
        case .primary:
            raw = itemFolderName + suffix
        case .additional:
            let label = stem.isEmpty ? "file" : stem
            raw = "\(itemFolderName) \(label)\(suffix)"
        }
        let sanitized = sanitizeFileName(raw)
        return sanitized.isEmpty ? sanitizeFileName(itemFolderName) : sanitized
    }

    /// Symlink target stored in the link, relative to `directory` (itself vault-relative).
    public static func relativeSymlinkTarget(
        fromDirectoryRelativeToVault directory: String,
        toEntityRelativePath target: String
    ) -> String {
        let depth = directory.split(separator: "/").filter { !$0.isEmpty && $0 != "." }.count
        let cleanedTarget = target.split(separator: "/").filter { !$0.isEmpty }.joined(separator: "/")
        guard depth > 0 else {
            return cleanedTarget
        }
        let ups = Array(repeating: "..", count: depth).joined(separator: "/")
        return "\(ups)/\(cleanedTarget)"
    }

    public static func validateVaultRelativePath(_ path: String) throws {
        if path.isEmpty {
            throw VaultLayoutError.emptyRelativePath
        }
        if path.utf8.contains(0) {
            throw VaultLayoutError.pathEscapesVault(path)
        }
        if path.hasPrefix("/") || path.hasPrefix("~") || path.contains("://") {
            throw VaultLayoutError.absolutePathForbidden(path)
        }
        if path.contains("\\") {
            throw VaultLayoutError.pathEscapesVault(path)
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) {
            throw VaultLayoutError.pathEscapesVault(path)
        }
    }

    private static let removedPathPunctuation: Set<Character> = ["*", "?", "\"", "<", ">", "|"]

    private static func replaceSlashes(_ raw: String) -> String {
        var text = raw
        let spaced = " / "
        let spacedDot = " \u{00B7} "
        while let range = text.range(of: spaced) {
            text.replaceSubrange(range, with: spacedDot)
        }
        return text.replacingOccurrences(of: "/", with: String(middleDot))
    }

    private static func removingHTMLEntities(_ input: String) -> String {
        var result = ""
        var index = input.startIndex
        while index < input.endIndex {
            if input[index] == "&",
               let semicolon = input[index...].firstIndex(of: ";"),
               input.distance(from: index, to: semicolon) <= 32 {
                let body = input[input.index(after: index)..<semicolon]
                if isHTMLEntityBody(body) {
                    index = input.index(after: semicolon)
                    continue
                }
            }
            result.append(input[index])
            index = input.index(after: index)
        }
        return result
    }

    private static func isHTMLEntityBody(_ body: Substring) -> Bool {
        if body.hasPrefix("#x") || body.hasPrefix("#X") {
            let hex = body.dropFirst(2)
            return !hex.isEmpty && hex.allSatisfy(\.isHexDigit)
        }
        if body.hasPrefix("#") {
            let digits = body.dropFirst()
            return !digits.isEmpty && digits.allSatisfy(\.isNumber)
        }
        guard let first = body.first, first.isLetter else {
            return false
        }
        return body.allSatisfy { $0.isLetter || $0.isNumber }
    }

    private static func collapseWhitespace(_ text: String) -> String {
        var result = ""
        var pendingSpace = false
        for character in text {
            if character.isWhitespace {
                pendingSpace = true
                continue
            }
            if pendingSpace && !result.isEmpty {
                result.append(" ")
            }
            pendingSpace = false
            result.append(character)
        }
        return result
    }

    private static func foldingDiacritics(_ string: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in string.decomposedStringWithCanonicalMapping.unicodeScalars
        where !scalar.properties.isDiacritic && !scalar.properties.isVariationSelector {
            scalars.append(scalar)
        }
        return String(scalars)
    }

    private static func isControl(_ character: Character) -> Bool {
        character.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    private static func filesystemToken(_ key: String) -> String {
        if ZoteroKey.isValid(key) {
            return key
        }
        let cleaned = key.filter { character in
            character != "/" && character != "\\" && !removedPathPunctuation.contains(character)
                && character != ":" && !character.isWhitespace && !isControl(character)
        }
        return cleaned.isEmpty ? "UNKNOWN" : String(cleaned.prefix(64))
    }

    private static func capFileName(_ name: String, limit: Int) -> String {
        guard name.count > limit else {
            return name
        }
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty else {
            return String(name.prefix(limit))
        }
        let suffix = "." + ext
        guard suffix.count < limit else {
            return String(name.prefix(limit))
        }
        let stem = (name as NSString).deletingPathExtension
        return String(stem.prefix(limit - suffix.count)) + suffix
    }

    private static func uniqueFileName(
        base: String,
        key: String,
        ownedLowercased: inout [String: String]
    ) -> String {
        if !isBlocked(base, ownedLowercased: ownedLowercased) {
            ownedLowercased[base.lowercased()] = key
            return base
        }
        var extra: Int? = nil
        var candidate = fileName(base, key: key, extra: nil)
        while isBlocked(candidate, ownedLowercased: ownedLowercased) {
            let next = (extra ?? 1) + 1
            extra = next
            candidate = fileName(base, key: key, extra: next)
        }
        ownedLowercased[candidate.lowercased()] = key
        return candidate
    }

    private static func isBlocked(_ name: String, ownedLowercased: [String: String]) -> Bool {
        reservedSidecarFileNames.contains(name.lowercased()) || ownedLowercased[name.lowercased()] != nil
    }

    private static func fileName(_ base: String, key: String, extra: Int?) -> String {
        let ns = base as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        let token = filesystemToken(key)
        let marker = extra.map { "\(token)-\($0)" } ?? token
        let stemPart = stem.isEmpty ? "file" : stem
        if ext.isEmpty {
            return capFileName("\(stemPart)-\(marker)", limit: 255)
        }
        return capFileName("\(stemPart)-\(marker).\(ext)", limit: 255)
    }
}
