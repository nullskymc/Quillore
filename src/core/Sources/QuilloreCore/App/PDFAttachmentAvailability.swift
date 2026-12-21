import Foundation
import GRDB

public struct PDFAttachmentFacts: Sendable, Equatable {
    public var localState: String
    public var remoteBackend: String
    public var linkMode: String

    public init(localState: String, remoteBackend: String, linkMode: String) {
        self.localState = localState
        self.remoteBackend = remoteBackend
        self.linkMode = linkMode
    }
}

/// Whether `quillore://pdf` may offer an on-demand download for one missing attachment.
///
/// A row that already has `remote_backend` needs the vault's attachment backend. A Zotero
/// `imported_file` / `imported_url` only needs stored Zotero credentials.
public enum PDFAttachmentAvailability {
    public static func backendConfigured(_ config: VaultBlobConfig) -> Bool {
        guard let backend = config.activeBlobBackend?.trimmingCharacters(in: .whitespacesAndNewlines), !backend.isEmpty else {
            return false
        }
        return true
    }

    public static func isDownloadable(
        backendConfigured: Bool,
        remoteBackend: String?,
        linkMode: String,
        zoteroConfigured: Bool
    ) -> Bool {
        let remote = remoteBackend?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if remote { return backendConfigured }
        let imported = linkMode == "imported_file" || linkMode == "imported_url"
        return imported && zoteroConfigured
    }

    /// Read-only. Returns nil when the database or the attachment row is absent.
    public static func facts(vaultRoot: URL, key: String) throws -> PDFAttachmentFacts? {
        let root = URL(fileURLWithPath: vaultRoot.standardizedFileURL.path, isDirectory: true)
        let databaseURL = root
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        guard FileManager.default.fileExists(atPath: databaseURL.path(percentEncoded: false)) else { return nil }
        var configuration = Configuration()
        configuration.readonly = true
        configuration.foreignKeysEnabled = true
        configuration.busyMode = .timeout(5)
        let queue = try DatabaseQueue(path: databaseURL.path(percentEncoded: false), configuration: configuration)
        return try queue.read { database in
            guard let row = try Row.fetchOne(
                database,
                sql: "SELECT local_state, remote_backend, zotero_link_mode FROM attachments WHERE zotero_key = ?",
                arguments: [key]
            ) else { return nil }
            let state: String = row["local_state"]
            let remote: String? = row["remote_backend"]
            let link: String = row["zotero_link_mode"]
            return PDFAttachmentFacts(
                localState: state,
                remoteBackend: remote?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                linkMode: link
            )
        }
    }
}
