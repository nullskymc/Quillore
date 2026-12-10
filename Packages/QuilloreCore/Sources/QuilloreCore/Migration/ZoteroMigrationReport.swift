import Foundation

/// Read-only inventory of a Zotero data directory. Dry-run never writes a vault.
public struct ZoteroMigrationReport: Codable, Equatable, Sendable {
    /// Bibliographic items in the user library. Attachments, notes, and annotations are excluded.
    public var topLevelItemCount: Int
    /// User-library collections, excluding deleted rows.
    public var collectionCount: Int
    /// PDF attachments (`application/pdf`, or a path ending in `.pdf`).
    public var attachmentCount: Int
    /// `linkMode = 0` attachments whose file is absent under `storage/<key>/`.
    public var missingImportedFiles: [MissingImportedFile]
    /// `linkMode = 2` OneDrive absolute paths rewritten onto the extra PDF directory.
    public var remappedPaths: [PathRemap]
    /// Distinct PDF files whose bytes share a SHA-256. Groups smaller than two are omitted.
    public var duplicateGroups: [DuplicateGroup]
    /// PDF paths in the extra PDF directory that no attachment resolves to.
    public var orphanPDFs: [String]
    /// Basenames located only after HTML-entity decode or the reverse encode.
    public var htmlEntityFilenames: [String]

    public init(
        topLevelItemCount: Int,
        collectionCount: Int,
        attachmentCount: Int,
        missingImportedFiles: [MissingImportedFile],
        remappedPaths: [PathRemap],
        duplicateGroups: [DuplicateGroup],
        orphanPDFs: [String],
        htmlEntityFilenames: [String]
    ) {
        self.topLevelItemCount = topLevelItemCount
        self.collectionCount = collectionCount
        self.attachmentCount = attachmentCount
        self.missingImportedFiles = missingImportedFiles
        self.remappedPaths = remappedPaths
        self.duplicateGroups = duplicateGroups
        self.orphanPDFs = orphanPDFs
        self.htmlEntityFilenames = htmlEntityFilenames
    }
}

public struct MissingImportedFile: Codable, Equatable, Sendable {
    /// Attachment item key.
    public var key: String
    /// Parent bibliographic item key, when the attachment has one.
    public var parentKey: String?
    /// Expected location relative to the Zotero data directory, such as `storage/<key>/<file>`.
    public var relativePath: String

    public init(key: String, parentKey: String?, relativePath: String) {
        self.key = key
        self.parentKey = parentKey
        self.relativePath = relativePath
    }
}

public struct PathRemap: Codable, Equatable, Sendable {
    /// Attachment item key.
    public var key: String
    /// Absolute path stored on the Zotero `itemAttachments.path` row.
    public var originalPath: String
    /// Absolute path under the extra PDF directory. When an HTML-entity fallback finds the file, this is that file.
    public var remappedPath: String
    /// Whether `remappedPath` exists after the filename fallback.
    public var fileExists: Bool

    public init(key: String, originalPath: String, remappedPath: String, fileExists: Bool) {
        self.key = key
        self.originalPath = originalPath
        self.remappedPath = remappedPath
        self.fileExists = fileExists
    }
}

public struct DuplicateGroup: Codable, Equatable, Sendable {
    /// Lowercase hex SHA-256 of the PDF bytes.
    public var sha256: String
    /// Absolute paths of the files in this group, sorted.
    public var paths: [String]

    public init(sha256: String, paths: [String]) {
        self.sha256 = sha256
        self.paths = paths
    }
}

public struct ZoteroMigrationProgress: Sendable, Equatable {
    public enum Phase: String, Sendable, Equatable {
        case reading
        case copying
        case catalog
        case done
    }

    public var phase: Phase
    public var completed: Int
    public var total: Int

    public init(phase: Phase, completed: Int = 0, total: Int = 0) {
        self.phase = phase
        self.completed = completed
        self.total = total
    }
}

public enum ZoteroMigrationError: Error, Equatable, Sendable, CustomStringConvertible, LocalizedError {
    case zoteroDirectoryMissing(String)
    case databaseNotFound(String)
    case extraPDFDirectoryMissing(String)
    case sqlite(String)
    case schema(String)
    case vaultAlreadyExists(String)
    case vaultNotEmpty(String)
    case applyFailed(String)

    public var description: String {
        switch self {
        case .zoteroDirectoryMissing(let path):
            "Zotero directory does not exist: \(path)"
        case .databaseNotFound(let path):
            "zotero.sqlite not found: \(path)"
        case .extraPDFDirectoryMissing(let path):
            "Extra PDF directory does not exist: \(path)"
        case .sqlite(let message):
            "SQLite error: \(message)"
        case .schema(let message):
            "Unexpected Zotero schema: \(message)"
        case .vaultAlreadyExists(let path):
            "Vault already contains a library: \(path)"
        case .vaultNotEmpty(let path):
            "Vault directory is not empty: \(path)"
        case .applyFailed(let message):
            "Migration failed: \(message)"
        }
    }

    public var errorDescription: String? { description }
}
