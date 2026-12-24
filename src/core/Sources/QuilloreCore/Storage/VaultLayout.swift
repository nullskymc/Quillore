import Foundation

/// One relative symlink to materialize under `collections/`.
///
/// `collectionNames` are raw Zotero names (root to leaf). An empty list is the
/// `_Unfiled` bucket. `targetRelativePath` is vault-relative, for example
/// `library/2021_Wang_Tent [8WZPBSM7]/paper.pdf`.
public struct CollectionProjectionLink: Sendable, Equatable {
    public var collectionNames: [String]
    public var linkFileName: String
    public var targetRelativePath: String

    public init(collectionNames: [String], linkFileName: String, targetRelativePath: String) {
        self.collectionNames = collectionNames
        self.linkFileName = linkFileName
        self.targetRelativePath = targetRelativePath
    }
}

/// On-disk vault: entity files in `library/`, relative symlinks in `collections/`.
public struct VaultLayout: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public var quilloreDirectoryURL: URL {
        root.appendingPathComponent(".quillore", isDirectory: true)
    }

    public var libraryDirectoryURL: URL {
        root.appendingPathComponent("library", isDirectory: true)
    }

    public var collectionsDirectoryURL: URL {
        root.appendingPathComponent("collections", isDirectory: true)
    }

    public var databaseURL: URL {
        quilloreDirectoryURL.appendingPathComponent("library.sqlite")
    }

    public var cacheThumbsDirectoryURL: URL {
        quilloreDirectoryURL
            .appendingPathComponent("cache", isDirectory: true)
            .appendingPathComponent("thumbs", isDirectory: true)
    }

    public var configURL: URL {
        quilloreDirectoryURL.appendingPathComponent("config.json")
    }

    /// Creates `.quillore/`, `library/`, `collections/`, cache thumbs, config, and the SQLite schema.
    /// Safe to call again. Does not delete entity files or an existing collection projection.
    public func prepare() throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: cacheThumbsDirectoryURL, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: libraryDirectoryURL, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: collectionsDirectoryURL, withIntermediateDirectories: true)
        if !fileManager.fileExists(atPath: configURL.storagePath) {
            let body = """
            {
              "vaultRoot": ".",
              "cachePolicy": "full"
            }
            """
            try Data(body.utf8).write(to: configURL, options: .withoutOverwriting)
        }
        let store = try DatabaseStore(path: databaseURL)
        try store.applySchema()
    }

    /// Creates `library/<Year>_<Author>_<Title> [<key>]/` and returns that vault-relative path.
    @discardableResult
    public func createItemFolder(
        year: Int?,
        firstAuthorLastName: String?,
        title: String,
        zoteroKey: String
    ) throws -> String {
        let relative = VaultPath.libraryFolderRelativePath(
            year: year,
            firstAuthorLastName: firstAuthorLastName,
            title: title,
            zoteroKey: zoteroKey
        )
        try VaultPath.validateVaultRelativePath(relative)
        try FileManager.default.createDirectory(at: url(relativePath: relative), withIntermediateDirectories: true)
        return relative
    }

    public func url(relativePath: String) throws -> URL {
        try VaultPath.validateVaultRelativePath(relativePath)
        return relativePath.split(separator: "/").reduce(root) { partial, component in
            partial.appendingPathComponent(String(component), isDirectory: false)
        }
    }

    struct SymlinkDiffResult: Equatable, Sendable {
        var added: Int
        var removed: Int
    }

    /// Reconciles `collections/` in place as relative symlinks only.
    ///
    /// All links are validated before mutating disk so invalid inputs leave the
    /// existing projection untouched. Unchanged symlinks remain intact on disk.
    /// Symlinks are not copies of attachment bytes.
    public func reprojectCollections(_ links: [CollectionProjectionLink]) throws {
        let planned = try planProjection(links)
        var desired: [String: String] = [:]
        desired.reserveCapacity(planned.count)
        for link in planned {
            let path = (["collections"] + link.components + [link.fileName]).joined(separator: "/")
            desired[path] = link.symlinkTarget
        }
        _ = try reconcileCollectionSymlinks(desired: desired)
    }

    /// Diffs existing symlinks under `collections/` against `desired` (vault-relative path -> relative target).
    /// Unchanged symlinks are left untouched; stale symlinks and newly empty directories are removed.
    @discardableResult
    func reconcileCollectionSymlinks(desired: [String: String]) throws -> SymlinkDiffResult {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: collectionsDirectoryURL, withIntermediateDirectories: true)
        var existing: [String: String] = [:]
        try collectSymlinks(at: collectionsDirectoryURL, relative: "collections", into: &existing)
        var added = 0
        var removed = 0
        for (path, target) in existing where desired[path] != target {
            let linkURL = try url(relativePath: path)
            try fileManager.removeItem(at: linkURL)
            removed += 1
        }
        for (path, target) in desired where existing[path] != target {
            let linkURL = try url(relativePath: path)
            try fileManager.createDirectory(at: linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fileManager.destinationOfSymbolicLink(atPath: linkURL.storagePath)) != nil {
                try fileManager.removeItem(at: linkURL)
            }
            try fileManager.createSymbolicLink(atPath: linkURL.storagePath, withDestinationPath: target)
            added += 1
        }
        try removeEmptyCollectionDirectories()
        return SymlinkDiffResult(added: added, removed: removed)
    }

    private func collectSymlinks(at directory: URL, relative: String, into result: inout [String: String]) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: directory.storagePath) else { return }
        let children = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        for child in children {
            let rel = relative.isEmpty ? child.lastPathComponent : relative + "/" + child.lastPathComponent
            if let target = try? fileManager.destinationOfSymbolicLink(atPath: child.storagePath) {
                result[rel] = target
                continue
            }
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: child.storagePath, isDirectory: &isDirectory), isDirectory.boolValue {
                try collectSymlinks(at: child, relative: rel, into: &result)
            }
        }
    }

    private func removeEmptyCollectionDirectories() throws {
        let root = collectionsDirectoryURL
        guard FileManager.default.fileExists(atPath: root.storagePath) else { return }
        try removeEmpty(root, preserving: root)
    }

    private func removeEmpty(_ directory: URL, preserving root: URL) throws {
        let fileManager = FileManager.default
        let children = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        for child in children {
            if (try? fileManager.destinationOfSymbolicLink(atPath: child.storagePath)) != nil {
                continue
            }
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: child.storagePath, isDirectory: &isDirectory), isDirectory.boolValue {
                try removeEmpty(child, preserving: root)
            }
        }
        if directory.standardizedFileURL.storagePath == root.standardizedFileURL.storagePath {
            return
        }
        let remaining = try fileManager.contentsOfDirectory(atPath: directory.storagePath)
        if remaining.isEmpty {
            try fileManager.removeItem(at: directory)
        }
    }

    private struct PlannedLink {
        var components: [String]
        var fileName: String
        var symlinkTarget: String
    }

    private func planProjection(_ links: [CollectionProjectionLink]) throws -> [PlannedLink] {
        var planned: [PlannedLink] = []
        var seenExact = Set<String>()
        var usedNames: [String: Set<String>] = [:]

        for link in links {
            try VaultPath.validateVaultRelativePath(link.targetRelativePath)
            let rawNames = link.collectionNames.isEmpty ? [VaultPath.unfiledCollectionName] : link.collectionNames
            let components = rawNames.map { VaultPath.sanitizeCollectionName($0) }
            var fileName = VaultPath.sanitizeFileName(link.linkFileName)
            if fileName.isEmpty {
                throw VaultLayoutError.emptyLinkName(link.linkFileName)
            }

            let directoryKey = components.joined(separator: "/").lowercased()
            let exact = directoryKey + "\u{0}" + fileName.lowercased() + "\u{0}" + link.targetRelativePath
            if seenExact.contains(exact) {
                continue
            }
            seenExact.insert(exact)

            var used = usedNames[directoryKey] ?? []
            if used.contains(fileName.lowercased()) {
                fileName = disambiguatedLinkName(fileName, used: used)
            }
            used.insert(fileName.lowercased())
            usedNames[directoryKey] = used

            let directory = (["collections"] + components).joined(separator: "/")
            let target = VaultPath.relativeSymlinkTarget(
                fromDirectoryRelativeToVault: directory,
                toEntityRelativePath: link.targetRelativePath
            )
            planned.append(PlannedLink(components: components, fileName: fileName, symlinkTarget: target))
        }
        return planned
    }

    private func disambiguatedLinkName(_ name: String, used: Set<String>) -> String {
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)"
            if !used.contains(candidate.lowercased()) {
                return candidate
            }
            n += 1
        }
    }
}
