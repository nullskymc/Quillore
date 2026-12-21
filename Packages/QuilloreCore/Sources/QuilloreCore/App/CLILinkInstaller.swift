#if os(macOS)
import Darwin
import Foundation

public enum CLILinkInstalled: String, Codable, Sendable, Equatable {
    case none
    case linked
    case otherLink
    case file
}

public struct CLILinkStatus: Codable, Equatable, Sendable {
    public var bundled: Bool
    public var bundledPath: String
    public var linkPath: String
    public var installed: CLILinkInstalled
    public var target: String?
    public var pathContainsBin: Bool

    public init(
        bundled: Bool,
        bundledPath: String,
        linkPath: String,
        installed: CLILinkInstalled,
        target: String?,
        pathContainsBin: Bool
    ) {
        self.bundled = bundled
        self.bundledPath = bundledPath
        self.linkPath = linkPath
        self.installed = installed
        self.target = target
        self.pathContainsBin = pathContainsBin
    }
}

public enum CLILinkError: Error, Equatable, Sendable {
    case bundledCLIMissing
    case needsConfirmation(CLILinkInstalled)
    case notOurLink
    case io(String)
}

/// Installs a symlink at `<home>/.local/bin/quillore` pointing at the CLI inside the app bundle.
///
/// `home` and `bundledCLI` are injected so tests can use a temporary directory.
/// This type never reads the real home directory or `~/.local/bin`.
public enum CLILinkInstaller {
    public static let displayLinkPath = "~/.local/bin/quillore"

    public static func linkURL(home: URL) -> URL {
        home.appendingPathComponent(".local/bin/quillore", isDirectory: false)
    }

    public static func status(home: URL, bundledCLI: URL, pathEnvironment: String?) -> CLILinkStatus {
        let kind = nodeKind(linkURL(home: home))
        let installed = installedState(kind, link: linkURL(home: home), bundledCLI: bundledCLI)
        return CLILinkStatus(
            bundled: FileManager.default.fileExists(atPath: bundledCLI.path),
            bundledPath: bundledCLI.standardizedFileURL.path,
            linkPath: displayLinkPath,
            installed: installed,
            target: linkTarget(kind, link: linkURL(home: home)),
            pathContainsBin: pathContainsBin(pathEnvironment: pathEnvironment, home: home)
        )
    }

    /// Creates `<home>/.local/bin` when needed and points `quillore` at `bundledCLI`.
    /// A regular file or a symlink to somewhere else is left in place unless `force` is true.
    public static func install(home: URL, bundledCLI: URL, force: Bool) throws {
        guard FileManager.default.fileExists(atPath: bundledCLI.path) else {
            throw CLILinkError.bundledCLIMissing
        }
        let link = linkURL(home: home)
        switch nodeKind(link) {
        case .absent:
            break
        case .symlink:
            if isOurLink(link, bundledCLI: bundledCLI) { return }
            guard force else { throw CLILinkError.needsConfirmation(.otherLink) }
            try removeLink(link)
        case .file:
            guard force else { throw CLILinkError.needsConfirmation(.file) }
            try removeLink(link)
        }
        do {
            try FileManager.default.createDirectory(
                at: link.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.createSymbolicLink(
                at: link,
                withDestinationURL: bundledCLI.standardizedFileURL
            )
        } catch let error as CLILinkError {
            throw error
        } catch {
            throw CLILinkError.io("无法安装命令行工具")
        }
    }

    /// Removes the symlink only when it points at `bundledCLI`.
    public static func uninstall(home: URL, bundledCLI: URL) throws {
        let link = linkURL(home: home)
        switch nodeKind(link) {
        case .absent:
            return
        case .symlink:
            guard isOurLink(link, bundledCLI: bundledCLI) else {
                throw CLILinkError.notOurLink
            }
            try removeLink(link)
        case .file:
            throw CLILinkError.notOurLink
        }
    }

    public static func pathContainsBin(pathEnvironment: String?, home: URL) -> Bool {
        guard let pathEnvironment else { return false }
        let bin = canonical(linkURL(home: home).deletingLastPathComponent())
        for raw in pathEnvironment.split(separator: ":", omittingEmptySubsequences: false) {
            let component = String(raw)
            if component.isEmpty { continue }
            let expanded = expand(component, home: home)
            if canonical(URL(fileURLWithPath: expanded, isDirectory: true)) == bin {
                return true
            }
        }
        return false
    }

    private enum NodeKind {
        case absent
        case symlink
        case file
    }

    private static func nodeKind(_ url: URL) -> NodeKind {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return .absent }
        let mode = info.st_mode & S_IFMT
        if mode == S_IFLNK { return .symlink }
        return .file
    }

    private static func installedState(_ kind: NodeKind, link: URL, bundledCLI: URL) -> CLILinkInstalled {
        switch kind {
        case .absent:
            return .none
        case .symlink:
            return isOurLink(link, bundledCLI: bundledCLI) ? .linked : .otherLink
        case .file:
            return .file
        }
    }

    private static func linkTarget(_ kind: NodeKind, link: URL) -> String? {
        guard kind == .symlink, let destination = symlinkDestination(link) else { return nil }
        return canonical(destination)
    }

    private static func isOurLink(_ link: URL, bundledCLI: URL) -> Bool {
        guard let destination = symlinkDestination(link) else { return false }
        return canonical(destination) == canonical(bundledCLI)
    }

    private static func symlinkDestination(_ link: URL) -> URL? {
        guard let raw = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) else { return nil }
        if raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw)
        }
        return link.deletingLastPathComponent().appendingPathComponent(raw)
    }

    private static func removeLink(_ link: URL) throws {
        do {
            try FileManager.default.removeItem(at: link)
        } catch {
            throw CLILinkError.io("无法安装命令行工具")
        }
    }

    /// Expands a PATH entry against the injected home. Does not call `expandingTildeInPath`,
    /// which would use the process home instead of `home`.
    private static func expand(_ component: String, home: URL) -> String {
        let homePath = canonical(home)
        if component == "~" || component == "$HOME" { return homePath }
        if component.hasPrefix("~/") {
            return homePath + String(component.dropFirst())
        }
        if component.hasPrefix("$HOME/") {
            return homePath + String(component.dropFirst("$HOME".count))
        }
        return component
    }

    private static func canonical(_ url: URL) -> String {
        var path = url.standardizedFileURL.path
        while path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }
}
#endif
