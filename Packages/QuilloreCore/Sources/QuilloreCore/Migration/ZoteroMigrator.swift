import CryptoKit
import Darwin
import Foundation

public enum ZoteroMigrator {
    /// Read-only. Opens zotero.sqlite with SQLite mode=ro (immutable). Never writes the source db or a vault.
    public static func dryRun(zoteroDirectory: URL, extraPDFDirectory: URL?) throws -> ZoteroMigrationReport {
        let zoteroPath = try directoryPath(zoteroDirectory, missing: ZoteroMigrationError.zoteroDirectoryMissing)
        let databasePath = joining(zoteroPath, "zotero.sqlite")
        guard isRegularFile(databasePath) else {
            throw ZoteroMigrationError.databaseNotFound(databasePath)
        }

        let extraPath: String?
        if let extraPDFDirectory {
            extraPath = try directoryPath(extraPDFDirectory, missing: ZoteroMigrationError.extraPDFDirectoryMissing)
        } else {
            extraPath = nil
        }

        let snapshot = try readSnapshot(databasePath: databasePath)
        return try assemble(snapshot: snapshot, zoteroPath: zoteroPath, extraPath: extraPath)
    }
}

private struct AttachmentRow {
    var key: String
    var parentKey: String?
    var linkMode: Int
    var contentType: String?
    var path: String?
}

private struct LibrarySnapshot {
    var topLevelItemCount: Int
    var collectionCount: Int
    var attachments: [AttachmentRow]
}

extension ZoteroMigrator {
    /// Both documented OneDrive roots end in this marker. `<name>` is the remainder.
    static let oneDrivePaperMarker = "/OneDrive-个人/论文/"

    fileprivate static func readSnapshot(databasePath: String) throws -> LibrarySnapshot {
        let opened = try ZoteroDatabaseOpener.open(path: databasePath)
        defer { opened.dispose() }
        let db = opened.connection

        let tables = try db.tableNames()
        for required in ["items", "itemTypes", "itemAttachments", "collections"] where !tables.contains(required) {
            throw ZoteroMigrationError.schema("missing table \(required)")
        }

        let topLevel = try db.queryInt("""
        SELECT COUNT(*)
        FROM items i
        JOIN itemTypes t ON t.itemTypeID = i.itemTypeID
        WHERE t.typeName NOT IN ('attachment', 'note', 'annotation')
        \(libraryFilter(alias: "i", tables: tables))
        \(deletedItemFilter(alias: "i", tables: tables))
        """)

        var collectionSQL = "SELECT COUNT(*) FROM collections c WHERE 1 = 1"
        if tables.contains("libraries") {
            collectionSQL += " AND c.libraryID IN (SELECT libraryID FROM libraries WHERE type = 'user')"
        }
        if tables.contains("deletedCollections") {
            collectionSQL += " AND c.collectionID NOT IN (SELECT collectionID FROM deletedCollections)"
        }
        let collections = try db.queryInt(collectionSQL)

        let attachmentRows = try db.query("""
        SELECT i.key, p.key, a.linkMode, a.contentType, a.path
        FROM itemAttachments a
        JOIN items i ON i.itemID = a.itemID
        LEFT JOIN items p ON p.itemID = a.parentItemID
        WHERE 1 = 1
        \(libraryFilter(alias: "i", tables: tables))
        \(deletedItemFilter(alias: "i", tables: tables))
        """)

        let attachments = attachmentRows.compactMap(parseAttachment)
        return LibrarySnapshot(
            topLevelItemCount: topLevel,
            collectionCount: collections,
            attachments: attachments
        )
    }

    fileprivate static func assemble(
        snapshot: LibrarySnapshot,
        zoteroPath: String,
        extraPath: String?
    ) throws -> ZoteroMigrationReport {
        var attachmentCount = 0
        var missing: [MissingImportedFile] = []
        var remapped: [PathRemap] = []
        var entityNames: [String] = []
        var referenced: Set<String> = []
        var pdfsToHash: Set<String> = []

        for row in snapshot.attachments {
            if isPDFAttachment(contentType: row.contentType, path: row.path) {
                attachmentCount += 1
            }

            if row.linkMode == 0 {
                let relativeFile = importedRelativePath(storedPath: row.path)
                let relativePath = relativeFile.map { "storage/\(row.key)/\($0)" } ?? "storage/\(row.key)"
                let candidate = relativeFile.map { joining(joining(joining(zoteroPath, "storage"), row.key), $0) }
                if let candidate {
                    let located = locate(candidate)
                    if located.exists {
                        let canonicalPath = canonical(located.path)
                        referenced.insert(canonicalPath)
                        if isPDFAttachment(contentType: row.contentType, path: located.path) {
                            pdfsToHash.insert(canonicalPath)
                        }
                        if let entityFilename = located.entityFilename {
                            entityNames.append(entityFilename)
                        }
                    } else {
                        missing.append(MissingImportedFile(key: row.key, parentKey: row.parentKey, relativePath: relativePath))
                    }
                } else {
                    missing.append(MissingImportedFile(key: row.key, parentKey: row.parentKey, relativePath: relativePath))
                }
            }

            if row.linkMode == 2, let storedPath = row.path, let extraPath,
               let relativeName = oneDriveRelativeName(storedPath: storedPath) {
                let candidate = joining(extraPath, relativeName)
                let located = locate(candidate)
                let reportedPath = located.exists ? canonical(located.path) : candidate
                remapped.append(PathRemap(
                    key: row.key,
                    originalPath: storedPath,
                    remappedPath: reportedPath,
                    fileExists: located.exists
                ))
                if located.exists {
                    let canonicalPath = canonical(located.path)
                    referenced.insert(canonicalPath)
                    if isPDFAttachment(contentType: row.contentType, path: located.path) {
                        pdfsToHash.insert(canonicalPath)
                    }
                    if let entityFilename = located.entityFilename {
                        entityNames.append(entityFilename)
                    }
                }
            }
        }

        var orphans: [String] = []
        if let extraPath {
            for pdf in try collectPDFs(in: extraPath) {
                let canonicalPath = canonical(pdf)
                pdfsToHash.insert(canonicalPath)
                if !referenced.contains(canonicalPath) {
                    orphans.append(canonicalPath)
                }
            }
        }

        let duplicateGroups = try duplicateGroups(of: pdfsToHash)
        missing.sort { ($0.key, $0.relativePath) < ($1.key, $1.relativePath) }
        remapped.sort { ($0.key, $0.originalPath) < ($1.key, $1.originalPath) }
        orphans.sort()

        return ZoteroMigrationReport(
            topLevelItemCount: snapshot.topLevelItemCount,
            collectionCount: snapshot.collectionCount,
            attachmentCount: attachmentCount,
            missingImportedFiles: missing,
            remappedPaths: remapped,
            duplicateGroups: duplicateGroups,
            orphanPDFs: orphans,
            htmlEntityFilenames: Array(Set(entityNames)).sorted()
        )
    }

    static func duplicateGroups(of paths: Set<String>) throws -> [DuplicateGroup] {
        var grouped: [String: [String]] = [:]
        for path in paths {
            let digest = try sha256Hex(ofFileAtPath: path)
            grouped[digest, default: []].append(path)
        }
        return grouped.compactMap { digest, files in
            guard files.count >= 2 else { return nil }
            return DuplicateGroup(sha256: digest, paths: files.sorted())
        }
        .sorted { $0.sha256 < $1.sha256 }
    }

    fileprivate static func parseAttachment(_ row: [String?]) -> AttachmentRow? {
        guard row.count >= 5, let key = row[0], !key.isEmpty else { return nil }
        return AttachmentRow(
            key: key,
            parentKey: row[1],
            linkMode: Int(row[2] ?? "") ?? -1,
            contentType: row[3],
            path: row[4]
        )
    }

    static func isPDFAttachment(contentType: String?, path: String?) -> Bool {
        if let contentType {
            let value = contentType.lowercased()
            if value == "application/pdf" || value.hasPrefix("application/pdf;") {
                return true
            }
        }
        if let path, path.lowercased().hasSuffix(".pdf") {
            return true
        }
        return false
    }

    static func libraryFilter(alias: String, tables: Set<String>) -> String {
        guard tables.contains("libraries") else { return "" }
        return "AND \(alias).libraryID IN (SELECT libraryID FROM libraries WHERE type = 'user')"
    }

    static func deletedItemFilter(alias: String, tables: Set<String>) -> String {
        guard tables.contains("deletedItems") else { return "" }
        return "AND \(alias).itemID NOT IN (SELECT itemID FROM deletedItems)"
    }

    /// `<name>` after `/OneDrive-个人/论文/`, keeping subpath pieces and rejecting `..`.
    static func oneDriveRelativeName(storedPath: String) -> String? {
        var path = storedPath
        if path.hasPrefix("file:"), let url = URL(string: path), url.isFileURL {
            path = url.path
        }
        if path.hasPrefix("~") {
            path = (path as NSString).expandingTildeInPath
        }
        guard let range = path.range(of: oneDrivePaperMarker) else { return nil }
        return safeRelative(String(path[range.upperBound...]))
    }

    static func importedRelativePath(storedPath: String?) -> String? {
        guard let storedPath, !storedPath.isEmpty else { return nil }
        let raw: String
        if storedPath.hasPrefix("storage:") {
            raw = String(storedPath.dropFirst("storage:".count))
        } else {
            raw = (storedPath as NSString).lastPathComponent
        }
        return safeRelative(raw)
    }

    static func safeRelative(_ raw: String) -> String? {
        let parts = raw.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("\0") }) else {
            return nil
        }
        return parts.joined(separator: "/")
    }

    static func locate(_ candidate: String) -> LocatedFile {
        if isRegularFile(candidate) {
            return LocatedFile(path: candidate, exists: true, entityFilename: nil)
        }
        let originalName = (candidate as NSString).lastPathComponent
        let parent = (candidate as NSString).deletingLastPathComponent
        for variant in HTMLFilenameFallback.variants(of: originalName) {
            let alternative = joining(parent, variant)
            if isRegularFile(alternative) {
                let entityFilename = [variant, originalName].first(where: HTMLFilenameFallback.containsEntity) ?? variant
                return LocatedFile(path: alternative, exists: true, entityFilename: entityFilename)
            }
        }
        return LocatedFile(path: candidate, exists: false, entityFilename: nil)
    }

    static func collectPDFs(in directory: String) throws -> [String] {
        var found: [String] = []
        var visited: Set<String> = []
        try walkPDFs(directory, visited: &visited, found: &found)
        return found
    }

    static func walkPDFs(_ directory: String, visited: inout Set<String>, found: inout [String]) throws {
        let canon = canonical(directory)
        guard visited.insert(canon).inserted else { return }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory)
        for name in names where !name.hasPrefix(".") {
            let path = joining(directory, name)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                if !isSymbolicLink(path) {
                    try walkPDFs(path, visited: &visited, found: &found)
                }
            } else if name.lowercased().hasSuffix(".pdf") {
                found.append(path)
            }
        }
    }

    static func sha256Hex(ofFileAtPath path: String) throws -> String {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func directoryPath(
        _ url: URL,
        missing: (String) -> ZoteroMigrationError
    ) throws -> String {
        let expanded = (url.path as NSString).expandingTildeInPath
        var path = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
        if path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw missing(path)
        }
        return path
    }

    static func joining(_ directory: String, _ name: String) -> String {
        if directory == "/" { return "/" + name }
        return directory + "/" + name
    }

    static func isRegularFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    static func isSymbolicLink(_ path: String) -> Bool {
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isSymbolicLinkKey])
        return values?.isSymbolicLink == true
    }

    static func canonical(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else {
            return URL(fileURLWithPath: path).standardizedFileURL.path
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

struct LocatedFile {
    var path: String
    var exists: Bool
    var entityFilename: String?
}
