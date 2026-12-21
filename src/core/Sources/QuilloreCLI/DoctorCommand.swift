import ArgumentParser
import Foundation
import QuilloreCore

struct DoctorCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Check the vault database, files, symlinks, index, sync state, and credentials."
    )

    @OptionGroup var library: LibraryGlobalOptions

    @Flag(name: .long, help: "Rebuild collection symlinks with the vault projector.")
    var fix: Bool = false

    func run() async throws {
        do {
            let root = try resolveVault(library.vault)
            if VaultGuard.isProductionVault(url: root) {
                throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
            }
            var isDirectory = ObjCBool(false)
            guard FileManager.default.fileExists(atPath: root.path(percentEncoded: false), isDirectory: &isDirectory), isDirectory.boolValue else {
                throw LibraryError.vaultNotFound(root.path(percentEncoded: false))
            }
            let report = try VaultDoctor.run(
                vaultRoot: root,
                fix: fix,
                keychain: QuilloreCredentials.production()
            )
            if library.json {
                try FileHandle.standardOutput.write(contentsOf: report.jsonData())
            } else if !library.quiet {
                print(report.textSummary())
            }
            if !report.ok {
                throw ExitCode(1)
            }
        } catch let code as ExitCode {
            throw code
        } catch {
            throw LibraryCLI.fail(error, json: library.json)
        }
    }

    private func resolveVault(_ explicit: String?) throws -> URL {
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
