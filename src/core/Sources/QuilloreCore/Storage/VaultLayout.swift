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
        let canonicalRoot = canonicalRootURL
        let canonicalRootPrefix = Self.directoryPrefix(for: canonicalRoot)
        return try url(
            relativePath: relativePath,
            canonicalRoot: canonicalRoot,
            canonicalRootPrefix: canonicalRootPrefix
        )
    }

    private func url(
        relativePath: String,
        canonicalRoot: URL,
        canonicalRootPrefix: String
    ) throws -> URL {
        try VaultPath.validateVaultRelativePath(relativePath)
        let components = relativePath.split(separator: "/").map(String.init)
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
        let canonicalRoot = canonicalRootURL
        let canonicalRootPrefix = Self.directoryPrefix(for: canonicalRoot)
        return try collectionLinkURL(
            relativePath: relativePath,
            canonicalRoot: canonicalRoot,
            canonicalRootPrefix: canonicalRootPrefix
        )
    }

    private func collectionLinkURL(
        relativePath: String,
        canonicalRoot: URL,
        canonicalRootPrefix: String
    ) throws -> URL {
        try VaultPath.validateVaultRelativePath(relativePath)
        let components = relativePath.split(separator: "/").map(String.init)
        guard components.count >= 2, components.first == "collections" else {
            throw VaultLayoutError.pathEscapesVault(relativePath)
        }
        let parentComponents = Array(components.dropLast())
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

    /// Computes the vault-relative link path → relative symlink target map using the exact
    /// naming, sanitization, deduplication, and disambiguation rules of `reprojectCollections`.
    func plannedSymlinkMap(_ links: [CollectionProjectionLink]) throws -> [String: String] {
        let planned = try planProjection(links)
        var desired: [String: String] = [:]
        desired.reserveCapacity(planned.count)
        for link in planned {
            let path = (["collections"] + link.components + [link.fileName]).joined(separator: "/")
            desired[path] = link.symlinkTarget
        }
        return desired
    }

    /// Reconciles `collections/` in place as relative symlinks only.
    ///
    /// All links are validated before mutating disk so invalid inputs leave the
    /// existing projection untouched. Unchanged symlinks remain intact on disk.
    /// Symlinks are not copies of attachment bytes.
    public func reprojectCollections(_ links: [CollectionProjectionLink]) throws {
        let desired = try plannedSymlinkMap(links)
        _ = try reconcileCollectionSymlinks(desired: desired)
    }

    /// Diffs existing symlinks under `collections/` against `desired` (vault-relative path -> relative target).
    /// Unchanged symlinks are left untouched; stale symlinks and newly empty directories are removed.
    @discardableResult
    func reconcileCollectionSymlinks(desired: [String: String]) throws -> SymlinkDiffResult {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: collectionsDirectoryURL, withIntermediateDirectories: true)

        let canonicalRoot = canonicalRootURL
        let canonicalRootPrefix = Self.directoryPrefix(for: canonicalRoot)

        var existing: [String: String] = [:]
        var candidateEmptyDirs: Set<URL> = []
        try collectSymlinks(
            at: collectionsDirectoryURL,
            relative: "collections",
            into: &existing,
            emptyCandidates: &candidateEmptyDirs
        )

        // Validate only added/changed desired links and links to be removed, all before mutating disk.
        var toCreate: [(path: String, linkURL: URL, target: String)] = []
        for (path, target) in desired where existing[path] != target {
            let linkURL = try collectionLinkURL(
                relativePath: path,
                canonicalRoot: canonicalRoot,
                canonicalRootPrefix: canonicalRootPrefix
            )
            try validateCollectionSymlinkTarget(
                target,
                forLinkRelativePath: path,
                canonicalRoot: canonicalRoot,
                canonicalRootPrefix: canonicalRootPrefix
            )
            toCreate.append((path: path, linkURL: linkURL, target: target))
        }

        var toRemove: [URL] = []
        for (path, target) in existing where desired[path] != target {
            let linkURL = try collectionLinkURL(
                relativePath: path,
                canonicalRoot: canonicalRoot,
                canonicalRootPrefix: canonicalRootPrefix
            )
            toRemove.append(linkURL)
        }

        var added = 0
        var removed = 0
        for linkURL in toRemove {
            try fileManager.removeItem(at: linkURL)
            candidateEmptyDirs.insert(linkURL.deletingLastPathComponent())
            removed += 1
        }
        for entry in toCreate {
            try fileManager.createDirectory(at: entry.linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fileManager.destinationOfSymbolicLink(atPath: entry.linkURL.storagePath)) != nil {
                try fileManager.removeItem(at: entry.linkURL)
            }
            try fileManager.createSymbolicLink(atPath: entry.linkURL.storagePath, withDestinationPath: entry.target)
            added += 1
        }
        try pruneEmptyCollectionDirectories(startingFrom: candidateEmptyDirs)
        return SymlinkDiffResult(added: added, removed: removed)
    }

    /// Incrementally updates only the symlinks in `removing` (before-state) and `ensuring` (after-state)
    /// without scanning unrelated directories under `collections/`.
    @discardableResult
    func reconcileIncrementalSymlinks(
        removing: [String: String],
        ensuring: [String: String]
    ) throws -> SymlinkDiffResult {
        guard !removing.isEmpty || !ensuring.isEmpty else {
            return SymlinkDiffResult(added: 0, removed: 0)
        }

        let fileManager = FileManager.default
        let canonicalRoot = canonicalRootURL
        let canonicalRootPrefix = Self.directoryPrefix(for: canonicalRoot)

        // 1. Identify stale links to remove (validate before mutating disk).
        var toRemove: [(path: String, linkURL: URL)] = []
        var scheduledRemovalPaths: Set<String> = []
        for (path, oldTarget) in removing where ensuring[path] != oldTarget {
            let baseURL = try collectionLinkURL(
                relativePath: path,
                canonicalRoot: canonicalRoot,
                canonicalRootPrefix: canonicalRootPrefix
            )
            if let existingTarget = try? fileManager.destinationOfSymbolicLink(atPath: baseURL.storagePath) {
                if existingTarget == oldTarget {
                    toRemove.append((path: path, linkURL: baseURL))
                    scheduledRemovalPaths.insert(path)
                } else if let sibling = try findDisambiguatedLink(
                    baseRelativePath: path,
                    matchingTarget: oldTarget,
                    canonicalRoot: canonicalRoot,
                    canonicalRootPrefix: canonicalRootPrefix
                ) {
                    toRemove.append(sibling)
                    scheduledRemovalPaths.insert(sibling.path)
                }
            }
        }

        // 2. Identify missing or changed links to create (validate before mutating disk).
        var toCreate: [(linkURL: URL, target: String)] = []
        var plannedCreationPaths: Set<String> = []
        for (path, target) in ensuring {
            try VaultPath.validateVaultRelativePath(path)
            let components = path.split(separator: "/").map(String.init)
            guard components.count >= 2, components.first == "collections" else {
                throw VaultLayoutError.pathEscapesVault(path)
            }

            let rawURL = components.reduce(root) { partial, component in
                partial.appendingPathComponent(component, isDirectory: false)
            }
            if !scheduledRemovalPaths.contains(path),
               !plannedCreationPaths.contains(path),
               (try? fileManager.destinationOfSymbolicLink(atPath: rawURL.storagePath)) == target {
                // Already exists on disk with exact desired target: leave untouched.
                continue
            }

            var resolvedPath = path
            if !scheduledRemovalPaths.contains(resolvedPath),
               !plannedCreationPaths.contains(resolvedPath),
               let existingTarget = try? fileManager.destinationOfSymbolicLink(atPath: rawURL.storagePath),
               existingTarget != target {
                // Another item owns this base filename: disambiguate (-2, -3, ...).
                let resolved = resolveIncrementalDisambiguatedPath(
                    baseRelativePath: path,
                    desiredTarget: target,
                    scheduledRemovalPaths: scheduledRemovalPaths,
                    plannedCreationPaths: plannedCreationPaths
                )
                if resolved.alreadyMatchesOnDisk {
                    continue
                }
                resolvedPath = resolved.path
            }

            let linkURL = try collectionLinkURL(
                relativePath: resolvedPath,
                canonicalRoot: canonicalRoot,
                canonicalRootPrefix: canonicalRootPrefix
            )
            try validateCollectionSymlinkTarget(
                target,
                forLinkRelativePath: resolvedPath,
                canonicalRoot: canonicalRoot,
                canonicalRootPrefix: canonicalRootPrefix
            )
            toCreate.append((linkURL: linkURL, target: target))
            plannedCreationPaths.insert(resolvedPath)
        }

        guard !toRemove.isEmpty || !toCreate.isEmpty else {
            return SymlinkDiffResult(added: 0, removed: 0)
        }

        if !toCreate.isEmpty {
            try fileManager.createDirectory(at: collectionsDirectoryURL, withIntermediateDirectories: true)
        }

        // 3. Apply removals and creations.
        var removedParentDirs: Set<URL> = []
        var removed = 0
        for entry in toRemove {
            try fileManager.removeItem(at: entry.linkURL)
            removedParentDirs.insert(entry.linkURL.deletingLastPathComponent())
            removed += 1
        }

        var added = 0
        for entry in toCreate {
            try fileManager.createDirectory(at: entry.linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fileManager.destinationOfSymbolicLink(atPath: entry.linkURL.storagePath)) != nil {
                try fileManager.removeItem(at: entry.linkURL)
            }
            try fileManager.createSymbolicLink(atPath: entry.linkURL.storagePath, withDestinationPath: entry.target)
            added += 1
        }

        // 4. Prune only newly empty ancestor directories of removed symlinks.
        if !removedParentDirs.isEmpty {
            try pruneEmptyCollectionDirectories(startingFrom: removedParentDirs)
        }

        return SymlinkDiffResult(added: added, removed: removed)
    }

    private func findDisambiguatedLink(
        baseRelativePath: String,
        matchingTarget: String,
        canonicalRoot: URL,
        canonicalRootPrefix: String
    ) throws -> (path: String, linkURL: URL)? {
        let fileManager = FileManager.default
        let nsPath = baseRelativePath as NSString
        let directory = nsPath.deletingLastPathComponent
        let fileName = nsPath.lastPathComponent
        let ext = (fileName as NSString).pathExtension
        let stem = (fileName as NSString).deletingPathExtension
        var n = 2
        while true {
            let candidateName = ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)"
            let candidatePath = directory + "/" + candidateName
            let candidateURL = candidatePath.split(separator: "/").map(String.init).reduce(root) { partial, component in
                partial.appendingPathComponent(component, isDirectory: false)
            }
            guard let target = try? fileManager.destinationOfSymbolicLink(atPath: candidateURL.storagePath) else {
                return nil
            }
            if target == matchingTarget {
                let validatedURL = try collectionLinkURL(
                    relativePath: candidatePath,
                    canonicalRoot: canonicalRoot,
                    canonicalRootPrefix: canonicalRootPrefix
                )
                return (path: candidatePath, linkURL: validatedURL)
            }
            n += 1
        }
    }

    private func resolveIncrementalDisambiguatedPath(
        baseRelativePath: String,
        desiredTarget: String,
        scheduledRemovalPaths: Set<String>,
        plannedCreationPaths: Set<String>
    ) -> (path: String, alreadyMatchesOnDisk: Bool) {
        let fileManager = FileManager.default
        let nsPath = baseRelativePath as NSString
        let directory = nsPath.deletingLastPathComponent
        let fileName = nsPath.lastPathComponent
        let ext = (fileName as NSString).pathExtension
        let stem = (fileName as NSString).deletingPathExtension
        var n = 2
        while true {
            let candidateName = ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)"
            let candidatePath = directory + "/" + candidateName
            if plannedCreationPaths.contains(candidatePath) {
                n += 1
                continue
            }
            if scheduledRemovalPaths.contains(candidatePath) {
                return (candidatePath, false)
            }
            let candidateURL = candidatePath.split(separator: "/").map(String.init).reduce(root) { partial, component in
                partial.appendingPathComponent(component, isDirectory: false)
            }
            guard let existingTarget = try? fileManager.destinationOfSymbolicLink(atPath: candidateURL.storagePath) else {
                return (candidatePath, false)
            }
            if existingTarget == desiredTarget {
                return (candidatePath, true)
            }
            n += 1
        }
    }

    private func collectSymlinks(
        at directory: URL,
        relative: String,
        into result: inout [String: String],
        emptyCandidates: inout Set<URL>
    ) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: directory.storagePath) else { return }
        let children = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        if children.isEmpty {
            emptyCandidates.insert(directory)
            return
        }
        var hasSubdirectory = false
        var hasSymlink = false
        for child in children {
            let rel = relative.isEmpty ? child.lastPathComponent : relative + "/" + child.lastPathComponent
            if let target = try? fileManager.destinationOfSymbolicLink(atPath: child.storagePath) {
                result[rel] = target
                hasSymlink = true
                continue
            }
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: child.storagePath, isDirectory: &isDirectory), isDirectory.boolValue {
                hasSubdirectory = true
                try collectSymlinks(at: child, relative: rel, into: &result, emptyCandidates: &emptyCandidates)
            }
        }
        if !hasSymlink && !hasSubdirectory {
            emptyCandidates.insert(directory)
        }
    }

    /// Prunes empty directories bottom-up starting only from `startingFrom`, stopping before `collections/`.
    private func pruneEmptyCollectionDirectories(startingFrom directories: Set<URL>) throws {
        let fileManager = FileManager.default
        let collectionsRootPath = collectionsDirectoryURL.standardizedFileURL.storagePath
        let collectionsPrefix = collectionsRootPath.hasSuffix("/") ? collectionsRootPath : collectionsRootPath + "/"

        let sortedDirs = directories
            .map { $0.standardizedFileURL }
            .sorted { $0.storagePath.count > $1.storagePath.count }

        for startDir in sortedDirs {
            var current = startDir
            while current.storagePath != collectionsRootPath && current.storagePath.hasPrefix(collectionsPrefix) {
                var info = stat()
                guard lstat(current.storagePath, &info) == 0,
                      (info.st_mode & S_IFMT) == S_IFDIR else {
                    break
                }
                let remaining = try fileManager.contentsOfDirectory(atPath: current.storagePath)
                guard remaining.isEmpty else {
                    break
                }
                try fileManager.removeItem(at: current)
                current = current.deletingLastPathComponent().standardizedFileURL
            }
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
        forLinkRelativePath linkRelativePath: String,
        canonicalRoot: URL,
        canonicalRootPrefix: String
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
        _ = try url(
            relativePath: targetRelativePath,
            canonicalRoot: canonicalRoot,
            canonicalRootPrefix: canonicalRootPrefix
        )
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
