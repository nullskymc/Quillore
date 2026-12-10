import ArgumentParser
import Foundation
import QuilloreCore

struct MigrateZoteroCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "migrate-zotero",
        abstract: "Inspect a Zotero library or copy it into a new Quillore vault."
    )

    @Option(name: .customLong("from"), help: "Zotero data directory containing zotero.sqlite.")
    var from: String = "~/Zotero"

    @Option(name: .customLong("extra-pdf-dir"), help: "Directory of linked PDFs used to remap OneDrive paths.")
    var extraPDFDir: String?

    @Option(name: .customLong("vault"), help: "Destination vault. Required with --apply.")
    var vault: String?

    @Flag(name: .customLong("dry-run"), help: "Print a JSON report without writing a vault.")
    var dryRun: Bool = false

    @Flag(name: .customLong("apply"), help: "Copy the library into --vault.")
    var apply: Bool = false

    @Flag(name: .customLong("json"), help: "Print the apply report as JSON. Dry-run output is always JSON.")
    var json: Bool = false

    func run() throws {
        if dryRun && apply {
            throw LibraryCLI.fail(
                LibraryError.invalidArgument("--dry-run and --apply are mutually exclusive"),
                json: json
            )
        }
        if apply && (vault == nil || vault?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true) {
            throw LibraryCLI.fail(
                LibraryError.invalidArgument("--apply requires --vault"),
                json: json
            )
        }

        let zoteroDirectory = URL(fileURLWithPath: (from as NSString).expandingTildeInPath, isDirectory: true)
        let extraPDFDirectory = extraPDFDir.map {
            URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true)
        }

        if apply {
            do {
                let vaultURL = URL(fileURLWithPath: (vault! as NSString).expandingTildeInPath, isDirectory: true)
                let report = try ZoteroMigrator.apply(
                    zoteroDirectory: zoteroDirectory,
                    extraPDFDirectory: extraPDFDirectory,
                    vault: vaultURL
                )
                VaultWriteNotice.finish(.migrateApply, notifier: VaultChangeNotifier.shared)
                if json {
                    print(try report.jsonText(), terminator: "")
                } else {
                    print(report.textSummary())
                }
            } catch let code as ExitCode {
                throw code
            } catch {
                throw LibraryCLI.fail(error, json: json)
            }
            return
        }

        do {
            let report = try ZoteroMigrator.dryRun(
                zoteroDirectory: zoteroDirectory,
                extraPDFDirectory: extraPDFDirectory
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(report)
            guard let jsonText = String(data: data, encoding: .utf8) else {
                throw ZoteroMigrationError.sqlite("could not encode the migration report as UTF-8")
            }
            print(jsonText)
        } catch let code as ExitCode {
            throw code
        } catch {
            throw LibraryCLI.fail(error, json: true)
        }
    }
}
