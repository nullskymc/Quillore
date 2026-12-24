import ArgumentParser
import Foundation
import QuilloreCore

struct SyncCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sync",
        abstract: "Sync metadata, attachments, notes, and search index with your configured cloud storage.",
        subcommands: [SyncPipelineCommand.self, SyncLocalCommand.self, SyncPGConfigCommand.self, SyncPGStatusCommand.self, SyncPGMigrateCommand.self],
        defaultSubcommand: SyncPipelineCommand.self
    )
}

struct SyncPipelineCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run metadata pull, file & note transfer, metadata push, and incremental indexing. This is the default."
    )

    @Flag(name: .customLong("meta-only"), help: "Sync metadata only and skip attachment files and notes.")
    var metaOnly: Bool = false

    @Flag(name: .long, help: "Transfer attachment files and notes, skipping metadata.")
    var files: Bool = false

    @Flag(name: .long, help: "Index every local PDF, still skipping unchanged hashes.")
    var reindex: Bool = false

    @Flag(name: .customLong("dry-run"), help: "Print the plan. Do not write the library or upload files.")
    var dryRun: Bool = false

    @Option(name: .long, help: "Override PostgreSQL/PostgREST sync endpoint URL for this run.")
    var endpoint: String?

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
                transport: URLSessionHTTPTransport(),
                keychain: QuilloreCredentials.production(),
                embedderFactory: factory
            )
            let options = VaultSyncOptions(
                metaOnly: metaOnly,
                filesOnly: files,
                reindex: reindex,
                dryRun: dryRun,
                postgresSyncURL: endpoint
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

struct SyncLocalCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "local",
        abstract: "Inspect an existing local blob directory."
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

struct SyncPGConfigCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pg-config",
        abstract: "Configure or clear the PostgreSQL/PostgREST metadata sync endpoint and JWT token."
    )

    @Option(name: .long, help: "PostgreSQL/PostgREST sync endpoint URL (e.g. https://quillore-sync.nullskymc.site).")
    var url: String?

    @Option(name: .long, help: "Bearer JWT token to store in credentials.")
    var token: String?

    @Option(name: .customLong("token-file"), help: "Path to a file containing the Bearer JWT token.")
    var tokenFile: String?

    @Flag(name: .long, help: "Clear the configured PostgreSQL sync URL and JWT token.")
    var clear: Bool = false

    @Flag(name: .customLong("clear-token"), help: "Clear only the saved static JWT token (keep URL and reuse Google Drive OAuth).")
    var clearToken: Bool = false

    @OptionGroup var library: LibraryGlobalOptions

    func run() throws {
        do {
            let store = try LibraryCLI.open(library.vault)
            let keychain = QuilloreCredentials.production()
            let userConfig = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())

            if clear {
                let previousEndpoint = try userConfig.postgresSyncURL()
                try userConfig.setPostgresSyncURL(nil)
                try PostgresSyncCredentials.deleteToken(forEndpoint: previousEndpoint, from: keychain)
            } else {
                var activeEndpoint = try userConfig.resolvePostgresSyncURL(vaultRoot: store.vaultRoot)
                if let url {
                    activeEndpoint = try userConfig.setPostgresSyncURL(url)
                }

                if clearToken {
                    try PostgresSyncCredentials.deleteToken(forEndpoint: activeEndpoint, from: keychain)
                }

                if let token, let tokenFile, !token.isEmpty, !tokenFile.isEmpty {
                    throw SyncUsageError(message: "Pass only one of --token or --token-file")
                }

                if let tokenFile {
                    guard let targetEndpoint = activeEndpoint, !targetEndpoint.isEmpty else {
                        throw SyncCommandError.metadataSourceNotConfigured
                    }
                    let path = (tokenFile as NSString).expandingTildeInPath
                    let raw = try String(contentsOfFile: path, encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !raw.isEmpty else {
                        throw PostgresSyncError.missingToken
                    }
                    try PostgresSyncCredentials.saveToken(raw, forEndpoint: targetEndpoint, to: keychain)
                } else if let token {
                    guard let targetEndpoint = activeEndpoint, !targetEndpoint.isEmpty else {
                        throw SyncCommandError.metadataSourceNotConfigured
                    }
                    let raw = token.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !raw.isEmpty else {
                        throw PostgresSyncError.missingToken
                    }
                    try PostgresSyncCredentials.saveToken(raw, forEndpoint: targetEndpoint, to: keychain)
                }
            }

            let savedEndpoint = try userConfig.postgresSyncURL()
            let tokenConfigured = (try PostgresSyncCredentials.loadToken(from: keychain, forEndpoint: savedEndpoint)) != nil
            if library.json {
                let obj: [String: Any] = [
                    "endpoint": savedEndpoint ?? NSNull(),
                    "tokenConfigured": tokenConfigured,
                ]
                try FileHandle.standardOutput.write(contentsOf: StableJSON.data(from: obj, pretty: true))
            } else {
                print("endpoint: \(savedEndpoint ?? "(none)")")
                print("token_configured: \(tokenConfigured)")
            }
        } catch let code as ExitCode {
            throw code
        } catch {
            throw fail(error, json: library.json)
        }
    }
}

struct SyncPGStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pg-status",
        abstract: "Check status of the configured PostgreSQL/PostgREST metadata sync server."
    )

    @Option(name: .long, help: "Explicit PostgreSQL/PostgREST sync endpoint URL.")
    var endpoint: String?

    @OptionGroup var library: LibraryGlobalOptions

    func run() async throws {
        do {
            let store = try LibraryCLI.open(library.vault)
            let userConfig = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
            let explicit = self.endpoint?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedEndpoint: String?
            if let explicit, !explicit.isEmpty {
                resolvedEndpoint = explicit
            } else {
                resolvedEndpoint = try userConfig.resolvePostgresSyncURL(vaultRoot: store.vaultRoot)
            }
            guard let endpoint = resolvedEndpoint, !endpoint.isEmpty else {
                throw SyncCommandError.metadataSourceNotConfigured
            }
            let keychain = QuilloreCredentials.production()
            guard let client = try await PostgresSyncClient.resolve(
                endpoint: endpoint,
                keychain: keychain,
                transport: URLSessionHTTPTransport()
            ) else {
                throw PostgresSyncError.missingToken
            }
            let status = try await client.status()
            let localSeq = try PostgresMetadataSync.loadLastSeq(store: store)
            if library.json {
                let obj: [String: Any] = [
                    "endpoint": endpoint,
                    "authMode": client.authMode,
                    "userId": status.userId ?? NSNull(),
                    "schemaVersion": status.schemaVersion,
                    "serverLatestSeq": status.latestSeq,
                    "localSeq": localSeq,
                    "serverTimeMs": status.serverTimeMs,
                ]
                try FileHandle.standardOutput.write(contentsOf: StableJSON.data(from: obj, pretty: true))
            } else {
                print("endpoint: \(endpoint)")
                print("auth_mode: \(client.authMode)")
                if let uid = status.userId { print("user_id: \(uid)") }
                print("schema_version: \(status.schemaVersion)")
                print("server_latest_seq: \(status.latestSeq)")
                print("local_seq: \(localSeq)")
            }
        } catch let code as ExitCode {
            throw code
        } catch {
            throw fail(error, json: library.json)
        }
    }
}

struct SyncPGMigrateCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pg-migrate",
        abstract: "Push all local vault metadata rows to PostgreSQL/PostgREST."
    )

    @Flag(name: .customLong("dry-run"), help: "Print the plan without pushing rows.")
    var dryRun: Bool = false

    @Option(name: .long, help: "Explicit PostgreSQL/PostgREST sync endpoint URL.")
    var endpoint: String?

    @OptionGroup var library: LibraryGlobalOptions

    func run() async throws {
        do {
            let store = try LibraryCLI.open(library.vault)
            let userConfig = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
            let explicit = self.endpoint?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedEndpoint: String?
            if let explicit, !explicit.isEmpty {
                resolvedEndpoint = explicit
            } else {
                resolvedEndpoint = try userConfig.resolvePostgresSyncURL(vaultRoot: store.vaultRoot)
            }
            guard let endpoint = resolvedEndpoint, !endpoint.isEmpty else {
                throw SyncCommandError.metadataSourceNotConfigured
            }
            let keychain = QuilloreCredentials.production()
            guard let client = try await PostgresSyncClient.resolve(
                endpoint: endpoint,
                keychain: keychain,
                transport: URLSessionHTTPTransport()
            ) else {
                throw PostgresSyncError.missingToken
            }
            let report = try await PostgresMetadataSync.push(
                vaultRoot: store.vaultRoot,
                client: client,
                dryRun: dryRun,
                forceAll: true
            )
            if library.json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                var data = try encoder.encode(report)
                data.append(0x0A)
                try FileHandle.standardOutput.write(contentsOf: data)
            } else {
                print(report.textSummary())
            }
        } catch let code as ExitCode {
            throw code
        } catch {
            throw fail(error, json: library.json)
        }
    }
}

private func fail(_ error: Error, json: Bool) -> ExitCode {
    let code = SyncExitCode.code(for: error)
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
