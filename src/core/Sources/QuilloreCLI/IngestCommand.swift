import ArgumentParser
import Foundation
import QuilloreCore

struct IngestCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ingest",
        abstract: "Fetch metadata, archive a PDF into the vault, index it, and queue a Zotero sync."
    )

    @Argument(help: "arXiv id, DOI, URL, or PDF path.")
    var source: String

    @Option(name: .long, help: "Collection name, path, or key. Repeatable. Missing collections are an error.")
    var col: [String] = []

    @Option(name: .long, help: "Tag to add. Repeatable. Merged with tags from the metadata.")
    var tag: [String] = []

    @Flag(name: .customLong("no-sync"), help: "Leave the new item in the outbox. Do not run quillore sync.")
    var noSync: Bool = false

    @Flag(name: .customLong("no-index"), help: "Do not embed the archived PDF.")
    var noIndex: Bool = false

    @Flag(name: .customLong("dry-run"), help: "Resolve metadata and print the item that would be created. Do not download or write.")
    var dryRun: Bool = false

    @Flag(name: .long, help: "Read a local PDF only. Do not contact Crossref, arXiv, or the web.")
    var offline: Bool = false

    @OptionGroup var global: LibraryGlobalOptions

    func run() async throws {
        do {
            try await execute()
        } catch let code as ExitCode {
            throw code
        } catch {
            throw Self.fail(error, json: global.json)
        }
    }

    private func execute() async throws {
        let store = try LibraryCLI.open(global.vault)
        let service = IngestService(
            transport: URLSessionHTTPTransport(hostValidator: .live),
            options: IngestOptions(offline: offline)
        )
        let candidate = try await service.fetch(source)
        let archiver = IngestArchiver(vaultRoot: store.vaultRoot)
        if dryRun {
            let result = try archiver.archive(
                candidate,
                localPDF: nil,
                collections: col,
                tags: tag,
                options: IngestArchiveOptions(dryRun: true)
            )
            try emit(result, indexedChunks: 0, sync: nil)
            return
        }

        let downloaded = try await downloadIfNeeded(candidate, service: service, vaultRoot: store.vaultRoot)
        defer {
            if let downloaded {
                try? FileManager.default.removeItem(at: downloaded)
            }
        }
        let localPDF = downloaded ?? localFile(candidate)
        let result = try archiver.archive(
            candidate,
            localPDF: localPDF,
            collections: col,
            tags: tag,
            options: IngestArchiveOptions()
        )

        var warnings = result.warnings
        var indexedChunks = 0
        if !noIndex, let attachmentKey = result.attachmentKey, result.pdf != nil {
            let indexed = await indexNewPDF(store: store, attachmentKey: attachmentKey)
            indexedChunks = indexed.chunks
            warnings.append(contentsOf: indexed.warnings)
        }

        var sync: [String: Any]?
        if !noSync {
            if blobSyncConfigured(vaultRoot: store.vaultRoot) {
                do {
                    let report = try await runSync(vaultRoot: store.vaultRoot)
                    sync = syncObject(ran: true, pushed: report.metadata?.pushed, message: nil, warnings: report.warnings)
                    warnings.append(contentsOf: report.warnings)
                } catch {
                    let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                    sync = syncObject(ran: false, pushed: nil, message: message, warnings: [])
                    var failed = result
                    failed.warnings = warnings
                    try emit(failed, indexedChunks: indexedChunks, sync: sync)
                    throw ExitCode(Self.exitCode(for: error))
                }
            } else {
                sync = syncObject(
                    ran: false,
                    pushed: nil,
                    message: "已入 outbox，配置云存储后运行 quillore sync",
                    warnings: []
                )
            }
        }

        if !result.duplicate || result.attachedToExisting {
            VaultChangeNotifier.shared.vaultDidChange()
        }
        var reported = result
        reported.warnings = warnings
        try emit(reported, indexedChunks: indexedChunks, sync: sync)
    }

    private func downloadIfNeeded(_ candidate: IngestCandidate, service: IngestService, vaultRoot: URL) async throws -> URL? {
        guard case .remote(let remote) = candidate.pdf else { return nil }
        let directory = vaultRoot
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent("\(UUID().uuidString).pdf")
        let file = try await service.downloadPDF(from: remote, to: destination)
        return file.url
    }

    private func localFile(_ candidate: IngestCandidate) -> URL? {
        if case .local(let url) = candidate.pdf {
            return url
        }
        return nil
    }

    private func indexNewPDF(store: LibraryStore, attachmentKey: String) async -> (chunks: Int, warnings: [String]) {
        if RemoteSearchConfiguration.load()?.isEnabled == true {
            return (0, [])
        }
        let embedder: CoreMLEmbedder
        do {
            embedder = try await CoreMLEmbedder.load()
        } catch {
            let message = (error as? CustomStringConvertible)?.description ?? String(describing: error)
            return (0, ["跳过索引：\(message)"])
        }
        defer { embedder.release() }
        do {
            let report = try await LibraryIndex(store: store).run(
                attachmentKeys: [attachmentKey],
                embedder: embedder,
                notifier: nil
            )
            let failures = report.failed.map { "索引 \($0.attachmentKey) 失败：\($0.error)" }
            return (report.chunksWritten, failures)
        } catch {
            let message = (error as? CustomStringConvertible)?.description ?? String(describing: error)
            return (0, ["跳过索引：\(message)"])
        }
    }

    private func blobSyncConfigured(vaultRoot: URL) -> Bool {
        guard let config = try? VaultBlobConfig.load(vaultRoot: vaultRoot),
              let backend = config.activeBlobBackend,
              !backend.isEmpty else {
            return false
        }
        return true
    }

    private func runSync(vaultRoot: URL) async throws -> VaultSyncReport {
        let dependencies = VaultSyncDependencies(
            transport: URLSessionHTTPTransport(),
            keychain: QuilloreCredentials.production(),
            embedderFactory: { try await CoreMLEmbedder.load() }
        )
        return try await VaultSync.run(
            vaultRoot: vaultRoot,
            options: VaultSyncOptions(),
            dependencies: dependencies,
            progress: nil
        )
    }

    private func syncObject(ran: Bool, pushed: Int?, message: String?, warnings: [String]) -> [String: Any] {
        var object: [String: Any] = [
            "ran": ran,
            "warnings": warnings,
        ]
        if let pushed {
            object["pushed"] = pushed
        }
        if let message {
            object["message"] = message
        }
        return object
    }

    private func emit(_ result: IngestArchiveResult, indexedChunks: Int, sync: [String: Any]?) throws {
        if global.json {
            try LibraryCLI.writeJSONObject(jsonObject(result, indexedChunks: indexedChunks, sync: sync))
            return
        }
        let state = result.duplicate ? "duplicate \(result.citeKey)" : result.citeKey
        print("\(state)  \(result.title)")
        var detail = "\(result.folderPath)  \(result.key)"
        if result.attachedToExisting {
            detail += "  attached"
        }
        if result.needsReview {
            detail += "  needs review"
        }
        if indexedChunks > 0 {
            detail += "  chunks \(indexedChunks)"
        }
        print(detail)
        if !global.quiet {
            for warning in result.warnings {
                try? FileHandle.standardError.write(contentsOf: Data((warning + "\n").utf8))
            }
            if let message = sync?["message"] as? String {
                try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
            }
        }
    }

    private func jsonObject(_ result: IngestArchiveResult, indexedChunks: Int, sync: [String: Any]?) -> [String: Any] {
        var pdf: Any = NSNull()
        if let file = result.pdf {
            var object: [String: Any] = [
                "sha256": file.sha256,
                "size_bytes": file.sizeBytes,
            ]
            if let pageCount = file.pageCount {
                object["page_count"] = pageCount
            } else {
                object["page_count"] = NSNull()
            }
            pdf = object
        }
        return [
            "attached_to_existing": result.attachedToExisting,
            "attachment_key": result.attachmentKey ?? NSNull(),
            "cite_key": result.citeKey,
            "duplicate": result.duplicate,
            "folder_path": result.folderPath,
            "indexed_chunks": indexedChunks,
            "key": result.key,
            "needs_review": result.needsReview,
            "pdf": pdf,
            "sync": sync ?? NSNull(),
            "title": result.title,
            "warnings": result.warnings,
        ]
    }

    private static func fail(_ error: Error, json: Bool) -> ExitCode {
        let code = exitCode(for: error)
        let message = (error as? LocalizedError)?.errorDescription
            ?? (error as? CustomStringConvertible)?.description
            ?? String(describing: error)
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

    private static func exitCode(for error: Error) -> Int32 {
        switch error {
        case LibraryError.vaultNotFound, LibraryError.databaseNotFound, LibraryError.itemNotFound:
            return 4
        case LibraryError.collectionNotFound, LibraryError.ambiguousCollection, LibraryError.invalidArgument, LibraryError.vaultUnspecified:
            return 2
        case IngestError.unrecognizedInput, IngestError.notAPDF:
            return 2
        case IngestError.fileNotFound:
            return 4
        case is IngestError:
            return 5
        default:
            return SyncExitCode.code(for: error)
        }
    }
}
