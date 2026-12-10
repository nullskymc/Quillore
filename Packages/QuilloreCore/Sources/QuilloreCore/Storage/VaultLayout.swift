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

    /// Rebuilds `collections/` as relative symlinks only.
    ///
    /// The new tree is written under `.quillore/collections-staging` and swapped
    /// into place with directory renames. A failure before the swap leaves the
    /// previous projection untouched. Symlinks are not copies of attachment bytes.
    public func reprojectCollections(_ links: [CollectionProjectionLink]) throws {
        let planned = try planProjection(links)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: quilloreDirectoryURL, withIntermediateDirectories: true)

        let staging = quilloreDirectoryURL.appendingPathComponent("collections-staging", isDirectory: true)
        let previous = quilloreDirectoryURL.appendingPathComponent("collections-previous", isDirectory: true)
        if fileManager.fileExists(atPath: staging.storagePath) {
            try fileManager.removeItem(at: staging)
        }
        if fileManager.fileExists(atPath: previous.storagePath) {
            try fileManager.removeItem(at: previous)
        }

        do {
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
            for link in planned {
                var directory = staging
                for component in link.components {
                    directory = directory.appendingPathComponent(component, isDirectory: true)
                }
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                let linkPath = directory.appendingPathComponent(link.fileName).storagePath
                try fileManager.createSymbolicLink(atPath: linkPath, withDestinationPath: link.symlinkTarget)
            }
        } catch {
            if fileManager.fileExists(atPath: staging.storagePath) {
                try? fileManager.removeItem(at: staging)
            }
            throw error
        }

        var movedLiveAside = false
        do {
            if fileManager.fileExists(atPath: collectionsDirectoryURL.storagePath) {
                try fileManager.moveItem(at: collectionsDirectoryURL, to: previous)
                movedLiveAside = true
            }
            do {
                try fileManager.moveItem(at: staging, to: collectionsDirectoryURL)
            } catch {
                if movedLiveAside && !fileManager.fileExists(atPath: collectionsDirectoryURL.storagePath) {
                    try? fileManager.moveItem(at: previous, to: collectionsDirectoryURL)
                }
                throw error
            }
            if fileManager.fileExists(atPath: previous.storagePath) {
                try fileManager.removeItem(at: previous)
            }
        } catch {
            if fileManager.fileExists(atPath: staging.storagePath) {
                try? fileManager.removeItem(at: staging)
            }
            throw error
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
