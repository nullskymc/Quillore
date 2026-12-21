import Foundation

/// Where the shell loads its page from.
enum WebLoadTarget: Equatable {
    /// `QUILLORE_WEB_URL`, typically the Vite dev server.
    case remote(URL)
    /// `WebApp/dist/index.html` on disk.
    case dist(URL)
    /// Bundled placeholder page.
    case fallback(URL)
}

struct QuilloreLocalResource: Sendable {
    var data: Data
    var mimeType: String
}

/// Resolves the page and the bytes served for `quillore://local/` (and `quillore://app/`, the same files).
enum WebContentLocator {
    static func resolve() -> WebLoadTarget {
        if let remote = remoteURL() {
            return .remote(remote)
        }
        if let index = distIndexURL() {
            return .dist(index)
        }
        if let fallback = fallbackFileURL() {
            return .fallback(fallback)
        }
        return .fallback(URL(fileURLWithPath: "/"))
    }

    /// `http`/`https` value of `QUILLORE_WEB_URL`, when it is set to a real URL.
    static func remoteURL() -> URL? {
        guard let raw = ProcessInfo.processInfo.environment["QUILLORE_WEB_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty,
            let url = URL(string: raw),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https"
        else { return nil }
        return url
    }

    /// Directory the custom scheme is allowed to read: the Vite `dist` folder when it exists.
    static func distDirectoryURL() -> URL? {
        distIndexURL()?.deletingLastPathComponent().standardizedFileURL
    }

    static func resource(forLocalURL url: URL) -> QuilloreLocalResource? {
        guard let relative = relativePath(forLocalURL: url) else { return nil }
        if let directory = distDirectoryURL() {
            return fileResource(relative: relative, in: directory)
        }
        guard relative == "index.html", let data = fallbackData() else { return nil }
        return QuilloreLocalResource(data: data, mimeType: "text/html; charset=utf-8")
    }

    static func mimeType(for pathExtension: String) -> String {
        switch pathExtension.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json", "map": return "application/json"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "ico": return "image/x-icon"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "txt": return "text/plain; charset=utf-8"
        case "wasm": return "application/wasm"
        case "pdf": return "application/pdf"
        default: return "application/octet-stream"
        }
    }

    // MARK: - Paths

    /// Prefer the copy inside the app (`Contents/Resources/WebApp`). Finder does not
    /// start with the repo as the working directory, so a source-tree path is only a fallback.
    static func distIndexURL() -> URL? {
        if let bundled = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "WebApp") {
            return bundled
        }
        let seeds = [
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
            Bundle.main.bundleURL,
            URL(fileURLWithPath: #filePath),
        ]
        for seed in seeds {
            if let index = distIndex(startingAt: seed) {
                return index
            }
        }
        return nil
    }

    static func fallbackFileURL() -> URL? {
        Bundle.main.url(forResource: "Fallback", withExtension: "html")
    }

    private static func fallbackData() -> Data? {
        guard let url = fallbackFileURL() else { return nil }
        return try? Data(contentsOf: url)
    }

    private static func distIndex(startingAt seed: URL) -> URL? {
        var url = seed.standardizedFileURL
        while true {
            let index = url.appendingPathComponent("src/web/dist/index.html", isDirectory: false)
            let marker = url.appendingPathComponent("src/macos/Quillore.xcodeproj", isDirectory: true)
            if FileManager.default.fileExists(atPath: index.path), FileManager.default.fileExists(atPath: marker.path) {
                return index
            }
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { return nil }
            url = parent
        }
    }

    /// `quillore://local/...` and `quillore://app/...` are the same tree. Other hosts are refused.
    private static func relativePath(forLocalURL url: URL) -> String? {
        let host = url.host?.lowercased()
        var path = url.path
        if host == "local" || host == "app" {
            // path is already the file path
        } else if host == nil || host?.isEmpty == true {
            if path == "/local" || path.hasPrefix("/local/") {
                path = String(path.dropFirst("/local".count))
            } else if path == "/app" || path.hasPrefix("/app/") {
                path = String(path.dropFirst("/app".count))
            } else {
                return nil
            }
        } else {
            return nil
        }
        if path.isEmpty || path == "/" { return "index.html" }
        if path.hasPrefix("/") { path.removeFirst() }
        if path.hasSuffix("/") { path += "index.html" }
        if path.isEmpty { return "index.html" }
        if path.contains("\\") || path.hasPrefix("/") { return nil }
        return path
    }

    private static func fileResource(relative: String, in directory: URL) -> QuilloreLocalResource? {
        let root = directory.standardizedFileURL
        let file = root.appendingPathComponent(relative).standardizedFileURL
        let rootPath = root.path
        guard file.path == rootPath || file.path.hasPrefix(rootPath + "/") else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              let data = try? Data(contentsOf: file)
        else { return nil }
        return QuilloreLocalResource(data: data, mimeType: mimeType(for: file.pathExtension))
    }
}
