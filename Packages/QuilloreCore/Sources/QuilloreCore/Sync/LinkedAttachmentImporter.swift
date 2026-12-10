import CryptoKit
import Foundation
import GRDB

/// Attachments whose file Zotero's cloud cannot provide and that have not been copied into the vault yet.
public struct LinkedAttachmentBacklog: Codable, Equatable, Sendable {
    public var missing: Int
    /// How many of `missing` are stored files whose bytes lived on a WebDAV server as `KEY.zip`.
    public var stored: Int
    /// Most common parent directory of the paths Zotero recorded, as a hint for the folder picker.
    public var suggestedFolder: String?
    /// Up to five filenames, for display.
    public var sampleNames: [String]
}

public struct LinkedAttachmentImportReport: Codable, Equatable, Sendable {
    public var copied: Int
    public var remaining: Int
    public var unmatchedNames: [String]
}

/// Copies attachment files that Web API sync cannot download into the vault.
///
/// Linked files: Zotero's cloud stores only the original absolute path, never the bytes. Each file
/// is looked up at its recorded path first, then under `folder` by the path below
/// `/OneDrive-个人/论文/` or below `attachments:`, then by filename anywhere under `folder`.
///
/// Stored files synced through WebDAV: Zotero's cloud has only the metadata; the bytes are in
/// `KEY.zip` on the WebDAV server. A downloaded copy of that directory under `folder` is searched
/// for `KEY.zip`, and the entry matching Zotero's MD5 (or filename) is extracted.
///
/// Copies keep `sync_state` untouched: nothing changes in Zotero.
public enum LinkedAttachmentImporter {
    struct Row {
        var key: String
        var filename: String
        var relPath: String
        var linkMode: String
        var linkedPath: String?
        var md5: String?

        var isStored: Bool { linkMode != "linked_file" }
    }

    public static func backlog(vaultRoot: URL) throws -> LinkedAttachmentBacklog {
        let rows = try pendingRows(LibraryStore(vaultRoot: vaultRoot), includeStored: true)
        var parents: [String: Int] = [:]
        for row in rows {
            guard let path = row.linkedPath.map(expand), path.hasPrefix("/") else { continue }
            parents[(path as NSString).deletingLastPathComponent, default: 0] += 1
        }
        let suggested = parents.max { lhs, rhs in lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value }?.key
        return LinkedAttachmentBacklog(
            missing: rows.count,
            stored: rows.filter(\.isStored).count,
            suggestedFolder: suggested,
            sampleNames: Array(rows.map(\.filename).prefix(5))
        )
    }

    public static func importFiles(
        vaultRoot: URL,
        folder: URL?,
        progress: (@Sendable (_ completed: Int, _ total: Int) -> Void)? = nil
    ) throws -> LinkedAttachmentImportReport {
        let library = try LibraryStore(vaultRoot: vaultRoot)
        let rows = try pendingRows(library, includeStored: folder != nil)
        let files = try folder.map { try collectFiles(in: $0) } ?? (pdfs: [], zips: [])
        let index = filenameIndex(files.pdfs)
        let archives = archiveIndex(files.zips)
        var copied = 0
        var unmatched: [String] = []
        progress?(0, rows.count)
        for (offset, row) in rows.enumerated() {
            defer { progress?(offset + 1, rows.count) }
            let destination = vaultRoot.appendingPathComponent(row.relPath)
            if row.isStored {
                guard let archive = archives[row.key.uppercased()],
                      let bytes = try? extract(row, from: URL(fileURLWithPath: archive))
                else {
                    unmatched.append(row.filename)
                    continue
                }
                try writeAtomically(to: destination) { staging in try bytes.write(to: staging) }
            } else {
                guard let source = locate(row, folder: folder, index: index) else {
                    unmatched.append(row.filename)
                    continue
                }
                try writeAtomically(to: destination) { staging in
                    try FileManager.default.copyItem(at: URL(fileURLWithPath: source), to: staging)
                }
            }
            let digest = try ContentHash.sha256Hex(file: destination)
            let size = try AttachmentBytes.fileSize(destination)
            try AttachmentCatalog.markPresent(library, key: row.key, sha256: digest, size: size, now: Int64(Date().timeIntervalSince1970))
            copied += 1
        }
        if copied > 0 {
            _ = try VaultProjector(vaultRoot: vaultRoot).project(store: library)
            VaultChangeNotifier.shared.vaultDidChange()
        }
        return LinkedAttachmentImportReport(copied: copied, remaining: unmatched.count, unmatchedNames: unmatched)
    }

    static func pendingRows(_ library: LibraryStore, includeStored: Bool) throws -> [Row] {
        let modes = includeStored ? "'linked_file', 'imported_file', 'imported_url'" : "'linked_file'"
        return try library.database.read { db in
            try GRDB.Row.fetchAll(db, sql: """
            SELECT zotero_key, filename, rel_path, zotero_link_mode, linked_path, remote_etag, remote_backend FROM attachments
            WHERE zotero_link_mode IN (\(modes)) AND local_state = 'missing' AND rel_path != ''
            ORDER BY zotero_key
            """).compactMap { row in
                let mode: String = row["zotero_link_mode"]
                if mode != "linked_file", (row["remote_backend"] as String?) != nil { return nil }
                return Row(
                    key: row["zotero_key"],
                    filename: row["filename"],
                    relPath: row["rel_path"],
                    linkMode: mode,
                    linkedPath: row["linked_path"],
                    md5: md5Token(row["remote_etag"])
                )
            }
        }
    }

    static func locate(_ row: Row, folder: URL?, index: [String: String]) -> String? {
        if let recorded = row.linkedPath.map(expand), recorded.hasPrefix("/") {
            let found = ZoteroMigrator.locate(recorded)
            if found.exists { return found.path }
        }
        guard let folder else { return nil }
        if let linked = row.linkedPath, let relative = relativeBelowKnownRoot(linked) {
            let found = ZoteroMigrator.locate(ZoteroMigrator.joining(folder.path, relative))
            if found.exists { return found.path }
        }
        let names = [row.linkedPath.map { ($0 as NSString).lastPathComponent }, row.filename].compactMap { $0 }
        for name in names where !name.isEmpty {
            for variant in [name] + HTMLFilenameFallback.variants(of: name) {
                if let path = index[variant.lowercased()] { return path }
            }
        }
        return nil
    }

    /// Picks the attachment file out of a Zotero WebDAV `KEY.zip`. With a known MD5 only a matching
    /// entry is accepted; otherwise the entry named like the attachment, or the archive's only file.
    static func extract(_ row: Row, from url: URL) throws -> Data? {
        let archive = try ZipArchive(url: url)
        let files = archive.entries.filter { !$0.name.hasSuffix("/") }
        if let md5 = row.md5 {
            for entry in files {
                let bytes = try archive.contents(of: entry)
                if Insecure.MD5.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == md5 { return bytes }
            }
            return nil
        }
        let wanted = row.filename.precomposedStringWithCanonicalMapping
        if let named = files.first(where: { decodedName($0.name).precomposedStringWithCanonicalMapping == wanted }) {
            return try archive.contents(of: named)
        }
        return files.count == 1 ? try archive.contents(of: files[0]) : nil
    }

    /// Zotero encodes non-ASCII entry names as `%ZB64` + base64 of the UTF-8 name.
    static func decodedName(_ name: String) -> String {
        let base = (name as NSString).lastPathComponent
        guard base.hasPrefix("%ZB64") else { return base }
        var encoded = String(base.dropFirst(5)).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while encoded.count % 4 != 0 { encoded += "=" }
        return Data(base64Encoded: encoded).flatMap { String(data: $0, encoding: .utf8) } ?? base
    }

    /// The part of a Zotero linked path that is stable across Macs.
    static func relativeBelowKnownRoot(_ linkedPath: String) -> String? {
        if linkedPath.hasPrefix("attachments:") {
            return ZoteroMigrator.safeRelative(String(linkedPath.dropFirst("attachments:".count)))
        }
        return ZoteroMigrator.oneDriveRelativeName(storedPath: linkedPath)
    }

    /// Lowercased basename → path. When two files share a name, the first path in sort order wins.
    static func filenameIndex(_ paths: [String]) -> [String: String] {
        var index: [String: String] = [:]
        for path in paths.sorted() {
            let key = (path as NSString).lastPathComponent.lowercased()
            if index[key] == nil { index[key] = path }
        }
        return index
    }

    /// Uppercased attachment key → path of `KEY.zip`.
    static func archiveIndex(_ paths: [String]) -> [String: String] {
        var index: [String: String] = [:]
        for path in paths.sorted() {
            let key = ((path as NSString).lastPathComponent as NSString).deletingPathExtension.uppercased()
            if index[key] == nil { index[key] = path }
        }
        return index
    }

    static func collectFiles(in folder: URL) throws -> (pdfs: [String], zips: [String]) {
        var pdfs: [String] = []
        var zips: [String] = []
        var visited: Set<String> = []
        func walk(_ directory: String) throws {
            guard visited.insert(ZoteroMigrator.canonical(directory)).inserted else { return }
            for name in try FileManager.default.contentsOfDirectory(atPath: directory) where !name.hasPrefix(".") {
                let path = ZoteroMigrator.joining(directory, name)
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { continue }
                if isDirectory.boolValue {
                    if !ZoteroMigrator.isSymbolicLink(path) { try walk(path) }
                } else if name.lowercased().hasSuffix(".pdf") {
                    pdfs.append(path)
                } else if name.lowercased().hasSuffix(".zip") {
                    zips.append(path)
                }
            }
        }
        try walk(folder.path)
        return (pdfs, zips)
    }

    private static func md5Token(_ etag: String?) -> String? {
        guard let etag else { return nil }
        let trimmed = etag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count == 32, trimmed.allSatisfy(\.isHexDigit) else { return nil }
        return trimmed
    }

    private static func expand(_ path: String) -> String {
        if path.hasPrefix("file:"), let url = URL(string: path), url.isFileURL { return url.path }
        return (path as NSString).expandingTildeInPath
    }

    private static func writeAtomically(to destination: URL, _ fill: (URL) throws -> Void) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).part")
        do {
            try fill(staging)
            if manager.fileExists(atPath: destination.path) {
                _ = try manager.replaceItemAt(destination, withItemAt: staging)
            } else {
                try manager.moveItem(at: staging, to: destination)
            }
        } catch {
            try? manager.removeItem(at: staging)
            throw error
        }
    }
}
