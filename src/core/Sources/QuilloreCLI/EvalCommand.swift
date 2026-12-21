import ArgumentParser
import Foundation
import GRDB
import QuilloreCore

struct EvalCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "eval",
        abstract: "Evaluate search quality against a labeled query JSONL.",
        shouldDisplay: false
    )

    @Option(name: .long, help: "Path to labeled query JSONL.")
    var queries: String

    @Option(name: .long, help: "Comma-separated modes: hybrid,semantic,lexical.")
    var modes: String = "hybrid,semantic,lexical"

    @Option(name: .long, help: "Maximum hits per query.")
    var top: Int = 10

    @Option(name: .long, help: "Optional path to write JSON evaluation report.")
    var out: String?

    @Option(name: .long, help: "Vault root. Defaults to vaultRoot in ~/.config/quillore/config.json.")
    var vault: String?

    @Flag(name: .long, help: "Print stable JSON.")
    var json: Bool = false

    @Flag(name: .long, help: "Suppress progress logs.")
    var quiet: Bool = false

    func run() async throws {
        do {
            if top < 1 {
                throw LibraryError.invalidArgument("--top must be >= 1")
            }
            let parsedModes = try SearchEval.parseModes(modes)
            let queriesURL = Self.expand(queries)
            let evalQueries = try SearchEval.loadQueries(from: queriesURL)
            let store = try LibraryCLI.open(vault)
            let silent = quiet || json

            let chunkCount = try store.database.read { database in
                try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM chunks") ?? 0
            }
            let needsEmbedder = parsedModes.contains { $0 == .hybrid || $0 == .semantic } && chunkCount > 0

            let embedder: CoreMLEmbedder?
            if needsEmbedder {
                if !silent {
                    try? FileHandle.standardError.write(contentsOf: Data("loading embedding model\n".utf8))
                }
                embedder = try await CoreMLEmbedder.load()
            } else {
                embedder = nil
            }
            defer { embedder?.release() }

            if !silent {
                let modeList = parsedModes.map(\.rawValue).joined(separator: ",")
                try? FileHandle.standardError.write(
                    contentsOf: Data("evaluating \(evalQueries.count) queries across [\(modeList)]\n".utf8)
                )
            }

            let report = try SearchEval.evaluate(
                queries: evalQueries,
                in: store,
                embedder: embedder,
                modes: parsedModes,
                top: top,
                warmup: true,
                queriesPath: queriesURL.path(percentEncoded: false)
            )

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            var encoded = try encoder.encode(report)
            encoded.append(0x0A)

            if let out {
                let outURL = Self.expand(out)
                try VaultWriteGuard.refuse(outURL)
                try FileManager.default.createDirectory(
                    at: outURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try encoded.write(to: outURL, options: .atomic)
            }

            if json {
                try FileHandle.standardOutput.write(contentsOf: encoded)
            } else {
                Self.printSummary(report, orderedModes: parsedModes)
            }
        } catch let code as ExitCode {
            throw code
        } catch {
            throw Self.fail(error, json: json)
        }
    }

    private static func expand(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    private static func printSummary(_ report: EvalReport, orderedModes: [SearchMode]) {
        print("Vault: \(report.vaultPath)  Queries: \(report.queryCount)  Top: \(report.top)")
        print("mode      |  R@5   |  R@10  | MRR@10 | nDCG@10 | p50(ms) | p95(ms) | mean(ms)")
        print("----------|--------|--------|--------|---------|---------|---------|---------")
        for mode in orderedModes {
            guard let modeReport = report.modes[mode.rawValue] else { continue }
            let o = modeReport.overall
            print(String(
                format: "%-9@ | %.4f | %.4f | %.4f | %.4f  | %7.2f | %7.2f | %7.2f",
                mode.rawValue,
                o.recallAt5,
                o.recallAt10,
                o.mrrAt10,
                o.ndcgAt10,
                o.latencyP50Ms,
                o.latencyP95Ms,
                o.meanLatencyMs
            ))
        }
    }

    private static func fail(_ error: Error, json: Bool) -> ExitCode {
        let message: String
        let code: Int32
        switch error {
        case let evalError as SearchEvalError:
            switch evalError {
            case .fileNotFound:
                code = 4
            case .emptyQueries, .invalidJSONL, .invalidModes:
                code = 2
            case .missingEmbedder:
                code = 1
            }
            message = evalError.description
        case let searchError as SearchError:
            switch searchError {
            case .fileNotFound, .annotationNotFound:
                code = 4
            case .invalidPageRange, .invalidYearRange, .emptyQuery:
                code = 2
            default:
                code = 1
            }
            message = searchError.description
        case let library as LibraryError:
            switch library {
            case .vaultNotFound, .databaseNotFound, .itemNotFound, .collectionNotFound:
                code = 4
            default:
                code = library.exitCode
            }
            message = library.description
        case let embedder as EmbedderError:
            code = 1
            message = embedder.description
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
}
