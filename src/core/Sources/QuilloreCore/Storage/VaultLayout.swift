import Darwin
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
        let components = relativePath.split(separator: "/").map(String.init)
        let canonicalRoot = canonicalRootURL
        let canonicalRootPrefix = Self.directoryPrefix(for: canonicalRoot)
        let forbidAnySymlink = components.first?.lowercased() == "library"
        var hopsRemaining = Self.maxSymlinkHops
        _ = try resolveContainedPath(
            components: components,
            canonicalRoot: canonicalRoot,
            canonicalRootPrefix: canonicalRootPrefix,
            forbidAnySymlink: forbidAnySymlink,
            originalRelativePath: relativePath,
            hopsRemaining: &hopsRemaining
        )
        return components.reduce(root) { partial, component in
            partial.appendingPathComponent(component, isDirectory: false)
        }
    }

    /// Resolves a collection symlink path under `collections/` by validating lexical safety
    /// and canonical containment of its parent directories without resolving or rejecting
    /// the leaf symlink entry itself.
    func collectionLinkURL(relativePath: String) throws -> URL {
        try VaultPath.validateVaultRelativePath(relativePath)
        let components = relativePath.split(separator: "/").map(String.init)
        guard components.count >= 2, components.first == "collections" else {
            throw VaultLayoutError.pathEscapesVault(relativePath)
        }
        let parentComponents = Array(components.dropLast())
        let canonicalRoot = canonicalRootURL
        let canonicalRootPrefix = Self.directoryPrefix(for: canonicalRoot)
        var hopsRemaining = Self.maxSymlinkHops
        _ = try resolveContainedPath(
            components: parentComponents,
            canonicalRoot: canonicalRoot,
            canonicalRootPrefix: canonicalRootPrefix,
            forbidAnySymlink: true,
            originalRelativePath: relativePath,
            hopsRemaining: &hopsRemaining
        )
        return components.reduce(root) { partial, component in
            partial.appendingPathComponent(component, isDirectory: false)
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

        var validatedDesired: [(path: String, linkURL: URL, target: String)] = []
        validatedDesired.reserveCapacity(desired.count)
        for (path, target) in desired {
            let linkURL = try collectionLinkURL(relativePath: path)
            try validateCollectionSymlinkTarget(target, forLinkRelativePath: path)
            validatedDesired.append((path: path, linkURL: linkURL, target: target))
        }

        var existing: [String: String] = [:]
        try collectSymlinks(at: collectionsDirectoryURL, relative: "collections", into: &existing)
        var added = 0
        var removed = 0
        for (path, target) in existing where desired[path] != target {
            let linkURL = try collectionLinkURL(relativePath: path)
            try fileManager.removeItem(at: linkURL)
            removed += 1
        }
        for entry in validatedDesired where existing[entry.path] != entry.target {
            try fileManager.createDirectory(at: entry.linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fileManager.destinationOfSymbolicLink(atPath: entry.linkURL.storagePath)) != nil {
                try fileManager.removeItem(at: entry.linkURL)
            }
            try fileManager.createSymbolicLink(atPath: entry.linkURL.storagePath, withDestinationPath: entry.target)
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

    private static let maxSymlinkHops = 40

    private var canonicalRootURL: URL {
        root.standardizedFileURL.resolvingSymlinksInPath()
    }

    private static func directoryPrefix(for url: URL) -> String {
        let path = url.standardizedFileURL.storagePath
        if path == "/" {
            return "/"
        }
        return path.hasSuffix("/") ? path : path + "/"
    }

    private func resolveContainedPath(
        components: [String],
        canonicalRoot: URL,
        canonicalRootPrefix: String,
        forbidAnySymlink: Bool,
        originalRelativePath: String,
        hopsRemaining: inout Int
    ) throws -> URL {
        var current = canonicalRoot
        for (index, component) in components.enumerated() {
            let next = current.appendingPathComponent(component, isDirectory: false)
            var info = stat()
            if lstat(next.storagePath, &info) != 0 {
                let err = errno
                if err == ENOENT || err == ENOTDIR {
                    var result = current
                    for remaining in components[index...] {
                        result.appendPathComponent(remaining, isDirectory: false)
                    }
                    let resultPath = result.standardizedFileURL.storagePath
                    guard resultPath.hasPrefix(canonicalRootPrefix) else {
                        throw VaultLayoutError.pathEscapesVault(originalRelativePath)
                    }
                    return result
                }
                throw VaultLayoutError.pathEscapesVault(originalRelativePath)
            }

            if (info.st_mode & S_IFMT) == S_IFLNK {
                if forbidAnySymlink {
                    throw VaultLayoutError.pathEscapesVault(originalRelativePath)
                }
                guard hopsRemaining > 0 else {
                    throw VaultLayoutError.pathEscapesVault(originalRelativePath)
                }
                hopsRemaining -= 1

                let destination: String
                do {
                    destination = try FileManager.default.destinationOfSymbolicLink(atPath: next.storagePath)
                } catch {
                    throw VaultLayoutError.pathEscapesVault(originalRelativePath)
                }
                if destination.isEmpty || destination.utf8.contains(0) {
                    throw VaultLayoutError.pathEscapesVault(originalRelativePath)
                }

                let targetURL: URL
                if destination.hasPrefix("/") {
                    targetURL = URL(fileURLWithPath: destination).standardizedFileURL
                } else {
                    let baseDirectory = URL(fileURLWithPath: current.storagePath, isDirectory: true)
                    targetURL = URL(fileURLWithPath: destination, relativeTo: baseDirectory).standardizedFileURL
                }
                let targetPath = targetURL.storagePath
                guard targetPath.hasPrefix(canonicalRootPrefix) else {
                    throw VaultLayoutError.pathEscapesVault(originalRelativePath)
                }

                let targetRelative = String(targetPath.dropFirst(canonicalRootPrefix.count))
                let targetComponents = targetRelative.split(separator: "/").map(String.init)
                guard !targetComponents.isEmpty else {
                    throw VaultLayoutError.pathEscapesVault(originalRelativePath)
                }

                let targetForbidsSymlink = targetComponents.first?.lowercased() == "library"
                let resolvedTarget = try resolveContainedPath(
                    components: targetComponents,
                    canonicalRoot: canonicalRoot,
                    canonicalRootPrefix: canonicalRootPrefix,
                    forbidAnySymlink: targetForbidsSymlink,
                    originalRelativePath: originalRelativePath,
                    hopsRemaining: &hopsRemaining
                )
                let resolvedPath = resolvedTarget.standardizedFileURL.storagePath
                guard resolvedPath.hasPrefix(canonicalRootPrefix) else {
                    throw VaultLayoutError.pathEscapesVault(originalRelativePath)
                }
                current = resolvedTarget
                continue
            }

            current = next
        }

        let finalPath = current.standardizedFileURL.storagePath
        guard finalPath.hasPrefix(canonicalRootPrefix) else {
            throw VaultLayoutError.pathEscapesVault(originalRelativePath)
        }
        return current
    }

    private func validateCollectionSymlinkTarget(
        _ target: String,
        forLinkRelativePath linkRelativePath: String
    ) throws {
        if target.isEmpty {
            throw VaultLayoutError.pathEscapesVault(target)
        }
        if target.hasPrefix("/") || target.hasPrefix("~") || target.contains("://") {
            throw VaultLayoutError.absolutePathForbidden(target)
        }
        if target.utf8.contains(0) || target.contains("\\") {
            throw VaultLayoutError.pathEscapesVault(target)
        }

        let linkComponents = linkRelativePath.split(separator: "/").map(String.init)
        guard linkComponents.count >= 2, linkComponents.first == "collections" else {
            throw VaultLayoutError.pathEscapesVault(linkRelativePath)
        }

        let canonicalRoot = canonicalRootURL
        let canonicalRootPrefix = Self.directoryPrefix(for: canonicalRoot)
        let parentCanonical = linkComponents.dropLast().reduce(canonicalRoot) { partial, component in
            partial.appendingPathComponent(component, isDirectory: true)
        }
        let baseDirectory = URL(fileURLWithPath: parentCanonical.storagePath, isDirectory: true)
        let resolvedTarget = URL(fileURLWithPath: target, relativeTo: baseDirectory).standardizedFileURL
        let resolvedTargetPath = resolvedTarget.storagePath
        guard resolvedTargetPath.hasPrefix(canonicalRootPrefix) else {
            throw VaultLayoutError.pathEscapesVault(target)
        }

        let targetRelativePath = String(resolvedTargetPath.dropFirst(canonicalRootPrefix.count))
        guard !targetRelativePath.isEmpty else {
            throw VaultLayoutError.pathEscapesVault(target)
        }
        _ = try url(relativePath: targetRelativePath)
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
