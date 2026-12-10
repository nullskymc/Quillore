import ArgumentParser
import Foundation
import QuilloreCore

struct SyncCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sync",
        abstract: "Pull Zotero metadata, transfer attachment files, and index changed PDFs.",
        subcommands: [SyncPipelineCommand.self, SyncZoteroCommand.self, SyncLocalCommand.self],
        defaultSubcommand: SyncPipelineCommand.self
    )
}

struct SyncPipelineCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run pull, file transfer, push, and incremental indexing. This is the default."
    )

    @Flag(name: .customLong("meta-only"), help: "Sync Zotero metadata and skip attachment files.")
    var metaOnly: Bool = false

    @Flag(name: .long, help: "Transfer attachment files and skip Zotero.")
    var files: Bool = false

    @Flag(name: .long, help: "Index every local PDF, still skipping unchanged hashes.")
    var reindex: Bool = false

    @Flag(name: .customLong("dry-run"), help: "Print the plan. Do not write the library or upload files.")
    var dryRun: Bool = false

    @OptionGroup var library: LibraryGlobalOptions

    func run() async throws {
        let quiet = library.quiet
        let json = library.json
        do {
            let store = try LibraryCLI.open(library.vault)
            let factory: @Sendable () async throws -> any TextEmbedder = {
                try await CoreMLEmbedder.load()
            }
            let dependencies = VaultSyncDependencies(
                zoteroAuth: KeychainPersonalKeyAuthProvider.production(),
                transport: URLSessionHTTPTransport(),
                keychain: QuilloreCredentials.production(),
                embedderFactory: factory
            )
            let options = VaultSyncOptions(
                metaOnly: metaOnly,
                filesOnly: files,
                reindex: reindex,
                dryRun: dryRun
            )
            let report = try await VaultSync.run(
                vaultRoot: store.vaultRoot,
                options: options,
                dependencies: dependencies,
                progress: Self.progressLogger(quiet: quiet || json)
            )
            if report.didWrite {
                VaultChangeNotifier.shared.vaultDidChange()
            }
            if json {
                try FileHandle.standardOutput.write(contentsOf: report.jsonData())
            } else if !quiet {
                print(report.textSummary())
            }
        } catch let code as ExitCode {
            throw code
        } catch {
            throw fail(error, json: json)
        }
    }

    private static func progressLogger(quiet: Bool) -> (@Sendable (VaultSyncProgress) -> Void)? {
        guard !quiet else { return nil }
        return { event in
            let line = "\(event.phase.rawValue) \(event.completed)/\(event.total) \(event.message)\n"
            try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
        }
    }
}

struct SyncZoteroCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "zotero",
        abstract: "Pull Zotero metadata into the vault and push the local outbox."
    )

    @OptionGroup var library: LibraryGlobalOptions

    @Flag(name: .long, help: "Download remote changes and skip the outbox.")
    var pullOnly: Bool = false

    @Flag(name: .long, help: "Upload the outbox and skip the download.")
    var pushOnly: Bool = false

    @Flag(name: .long, help: "Print the plan. Do not write the library or send write requests.")
    var dryRun: Bool = false

    func run() async throws {
        if pullOnly && pushOnly {
            throw fail(ZoteroSyncUsageError(message: "Pass only one of --pull-only and --push-only"), json: library.json)
        }
        do {
            let store = try LibraryCLI.open(library.vault)
            let report = try await ZoteroSyncCommandSupport.run(
                vaultRoot: store.vaultRoot,
                pull: !pushOnly,
                push: !pullOnly,
                dryRun: dryRun,
                auth: KeychainPersonalKeyAuthProvider.production(),
                transport: URLSessionHTTPTransport()
            )
            if !dryRun && (report.pushed > 0 || report.pulled.collections + report.pulled.items + report.pulled.attachments + report.pulled.notes + report.pulled.deleted > 0) {
                VaultChangeNotifier.shared.vaultDidChange()
            }
            if library.json {
                try FileHandle.standardOutput.write(contentsOf: report.jsonData())
            } else if !library.quiet {
                print(report.textSummary())
            }
        } catch let code as ExitCode {
            throw code
        } catch {
            throw fail(error, json: library.json)
        }
    }
}

struct SyncLocalCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "local",
        abstract: "Inspect an existing local blob directory. Does not contact Zotero."
    )

    @Argument(help: "Existing directory used as the local blob store.")
    var path: String

    func run() throws {
        let report = try SyncLocalOperations.sync(path: path)
        print("backend: \(report.backend)")
        print("objects: \(report.objectCount)")
        print("path: \(report.path)")
    }
}

private func fail(_ error: Error, json: Bool) -> ExitCode {
    let code = ZoteroSyncExit.code(for: error)
    let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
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
