import ArgumentParser
import Foundation
import QuilloreCore

struct ModelCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "model",
        abstract: "Inspect, download, or remove the optional ANE embedding model.",
        subcommands: [
            ModelStatusCommand.self,
            ModelInstallCommand.self,
            ModelUninstallCommand.self,
        ],
        defaultSubcommand: ModelStatusCommand.self
    )
}

struct ModelStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show ANE embedding model availability and paths."
    )

    @OptionGroup var global: LibraryGlobalOptions

    func run() async throws {
        do {
            let status = ModelInstaller.status()
            if global.json {
                try writeModelJSON(status)
            } else if !global.quiet {
                printModelSummary(status)
            }
        } catch let code as ExitCode {
            throw code
        } catch {
            throw LibraryCLI.fail(error, json: global.json)
        }
    }
}

struct ModelInstallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install",
        abstract: "Download and verify the optional ANE embedding model."
    )

    @Option(name: .long, help: "Override archive URL or local .tar.gz path.")
    var url: String?

    @Option(name: .long, help: "Expected SHA-256 hex digest.")
    var sha256: String?

    @Flag(name: .customLong("skip-verify"), help: "Skip SHA-256 verification.")
    var skipVerify: Bool = false

    @OptionGroup var global: LibraryGlobalOptions

    func run() async throws {
        do {
            let sourceURL = try resolveSourceURL(url)
            let expectedHash: String? = skipVerify ? nil : (sha256 ?? EmbeddingContract.defaultArchiveSHA256)
            let quiet = global.quiet
            let status = try await ModelInstaller.install(
                from: sourceURL,
                expectedSHA256: expectedHash
            ) { event in
                guard !quiet else { return }
                let message: String
                switch event.phase {
                case "downloading":
                    if event.totalBytes > 0 {
                        let pct = Int((Double(event.bytesCompleted) / Double(event.totalBytes) * 100).rounded())
                        let mbDone = String(format: "%.1f", Double(event.bytesCompleted) / 1_048_576)
                        let mbTotal = String(format: "%.1f", Double(event.totalBytes) / 1_048_576)
                        message = "downloading \(pct)% (\(mbDone)/\(mbTotal) MiB)\n"
                    } else {
                        message = "downloading \(event.bytesCompleted) bytes\n"
                    }
                case "verifying":
                    message = "verifying sha256...\n"
                case "extracting":
                    message = "extracting archive...\n"
                case "done":
                    message = "done\n"
                default:
                    message = "\(event.phase)\n"
                }
                try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
            }
            if global.json {
                try writeModelJSON(status)
            } else if !global.quiet {
                printModelSummary(status)
            }
        } catch let code as ExitCode {
            throw code
        } catch {
            throw LibraryCLI.fail(error, json: global.json)
        }
    }

    private func resolveSourceURL(_ raw: String?) throws -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://"), let parsed = URL(string: trimmed) {
            return parsed
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded)
    }
}

struct ModelUninstallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "uninstall",
        abstract: "Remove the managed ANE embedding model install."
    )

    @OptionGroup var global: LibraryGlobalOptions

    func run() async throws {
        do {
            let status = try ModelInstaller.uninstall()
            if global.json {
                try writeModelJSON(status)
            } else if !global.quiet {
                printModelSummary(status)
            }
        } catch let code as ExitCode {
            throw code
        } catch {
            throw LibraryCLI.fail(error, json: global.json)
        }
    }
}

private func writeModelJSON(_ status: ModelStatus) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(status)
    data.append(0x0A)
    try FileHandle.standardOutput.write(contentsOf: data)
}

private func printModelSummary(_ status: ModelStatus) {
    let state = status.installed ? (status.isManagedInstall ? "installed (managed)" : "installed (external)") : "not installed"
    print("status: \(state)")
    print("embedder: \(status.embedderID)")
    print("neural_engine: \(status.neuralEngineAvailable ? "available" : "unavailable")")
    print("path: \(status.path)")
    if status.installed {
        let mb = String(format: "%.1f", Double(status.diskBytes) / 1_048_576)
        print("disk_size: \(mb) MiB")
    } else {
        print("download_url: \(status.downloadURL)")
    }
}
