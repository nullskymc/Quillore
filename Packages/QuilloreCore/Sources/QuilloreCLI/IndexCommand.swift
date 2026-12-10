import ArgumentParser
import Foundation
import QuilloreCore

struct IndexCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "index",
        abstract: "Chunk PDFs and store embeddings in the vault library."
    )

    @Option(name: .long, help: "Item key, citation key, or arXiv id. Repeatable.")
    var item: [String] = []

    @Flag(name: .long, help: "Reindex selected PDFs. Chunks that cannot be reread are kept.")
    var rebuild: Bool = false

    @Flag(name: .customLong("local-only"), help: "Index PDFs already on disk and do not download remote files.")
    var localOnly: Bool = false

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
        try VaultWriteGuard.refuse(store.vaultRoot)
        let log: (@Sendable (String) -> Void)?
        if global.quiet {
            log = nil
        } else {
            log = { line in
                try? FileHandle.standardError.write(contentsOf: Data((line + "\n").utf8))
                return
            }
        }
        log?("loading embedding model")
        let embedder = try await CoreMLEmbedder.load()
        defer { embedder.release() }
        let requested = item.isEmpty ? nil : item
        let remote = await remoteSource(vaultRoot: store.vaultRoot)
        let materializer = remote.blob.map { blob in
            AttachmentMaterializer(
                vaultRoot: store.vaultRoot,
                store: blob,
                zoteroAuth: nil,
                transport: URLSessionHTTPTransport()
            )
        }
        let report = try await LibraryIndex(store: store).run(
            itemKeys: requested,
            rebuild: rebuild,
            localOnly: localOnly,
            embedder: embedder,
            blobStore: remote.blob,
            remoteSkipReason: remote.reason,
            materializer: materializer,
            notifier: VaultChangeNotifier.shared,
            log: log
        )
        if global.json {
            let data = try StableJSON.data(from: report.jsonObject(), pretty: true)
            try FileHandle.standardOutput.write(contentsOf: data)
        } else {
            print("indexed_attachments: \(report.indexedAttachments)")
            print("skipped_unchanged: \(report.skippedUnchanged)")
            print("skipped_missing: \(report.skippedMissing)")
            print("chunks_written: \(report.chunksWritten)")
            print("failed: \(report.failed.count)")
            print("local_indexed: \(report.localIndexed)")
            print("local_skipped: \(report.localSkipped)")
            print("local_failed: \(report.localFailed)")
            print("remote_indexed: \(report.remoteIndexed)")
            print("remote_skipped: \(report.remoteSkipped)")
            print("remote_failed: \(report.remoteFailed)")
            if let reason = report.remoteSkipReason {
                print("remote_skip_reason: \(reason)")
            }
            for failure in report.failed {
                print("\(failure.attachmentKey)\t\(failure.phase)\t\(failure.error)")
            }
        }
    }

    private func remoteSource(vaultRoot: URL) async -> (blob: (any BlobStore)?, reason: String?) {
        if localOnly {
            return (nil, "local-only")
        }
        do {
            let config = try VaultBlobConfig.load(vaultRoot: vaultRoot)
            let blob = try await BlobStoreFactory.make(
                vaultRoot: vaultRoot,
                config: config,
                transport: URLSessionHTTPTransport(),
                keychain: QuilloreCredentials.production()
            )
            if blob == nil {
                return (nil, "未配置 BlobStore")
            }
            return (blob, nil)
        } catch let error as BlobStoreFactoryError {
            return (nil, error.description)
        } catch let error as BlobBackendConfigurationError {
            return (nil, error.description)
        } catch {
            return (nil, "远端索引不可用")
        }
    }

    private static func fail(_ error: Error, json: Bool) -> ExitCode {
        let code: Int32
        let message: String
        switch error {
        case let library as LibraryError:
            switch library {
            case .vaultNotFound, .databaseNotFound, .itemNotFound:
                code = 4
            default:
                code = library.exitCode
            }
            message = library.description
        case let embedder as EmbedderError:
            code = 1
            message = embedder.description
        case let search as SearchError:
            message = search.description
            switch search {
            case .invalidYearRange, .emptyQuery, .invalidPageRange:
                code = 2
            case .fileNotFound, .annotationNotFound:
                code = 4
            default:
                code = 1
            }
        default:
            code = 1
            message = (error as? CustomStringConvertible)?.description ?? String(describing: error)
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
}
