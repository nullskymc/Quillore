import ArgumentParser
import Foundation
import QuilloreCore

struct LibraryGlobalOptions: ParsableArguments {
    @Flag(name: .long, help: "Print stable JSON on stdout.")
    var json: Bool = false

    @Option(name: .long, help: "Vault root. Defaults to vaultRoot in ~/.config/quillore/config.json.")
    var vault: String?

    @Flag(name: .long, help: "Suppress progress logs.")
    var quiet: Bool = false
}

enum LibraryCLI {
    static func open(_ vault: String?) throws -> LibraryStore {
        let root = try resolveVault(explicit: vault)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path(percentEncoded: false), isDirectory: &isDirectory), isDirectory.boolValue else {
            throw LibraryError.vaultNotFound(root.path(percentEncoded: false))
        }
        let database = root
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        guard FileManager.default.fileExists(atPath: database.path(percentEncoded: false)) else {
            throw LibraryError.databaseNotFound(database.path(percentEncoded: false))
        }
        return try LibraryStore(vaultRoot: root)
    }

    static func writeJSONObject(_ object: Any) throws {
        let data = try StableJSON.data(from: object, pretty: true)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    static func fail(_ error: Error, json: Bool) -> ExitCode {
        let code: Int32
        let message: String
        switch error {
        case let library as LibraryError:
            code = library.exitCode
            message = library.description
        case let migration as ZoteroMigrationError:
            code = 1
            message = migration.description
        default:
            code = 1
            message = String(describing: error)
        }
        if json {
            let object: [String: Any] = ["error": ["code": Int(code), "message": message]]
            if let data = try? StableJSON.data(from: object, pretty: true) {
                try? FileHandle.standardOutput.write(contentsOf: data)
            }
        } else {
            try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
        }
        return ExitCode(code)
    }

    static func run(json: Bool, _ body: () throws -> Void) throws {
        do {
            try body()
        } catch let code as ExitCode {
            throw code
        } catch {
            throw fail(error, json: json)
        }
    }

    private static func resolveVault(explicit: String?) throws -> URL {
        if let explicit {
            let trimmed = explicit.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath, isDirectory: true)
            }
        }
        let config = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".config/quillore/config.json")
        guard FileManager.default.fileExists(atPath: config.path(percentEncoded: false)),
              let data = try? Data(contentsOf: config),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let root = object["vaultRoot"] as? String,
              !root.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LibraryError.vaultUnspecified
        }
        let expanded = (root as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        return config.deletingLastPathComponent().appendingPathComponent(expanded).standardizedFileURL
    }
}
