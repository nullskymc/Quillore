import ArgumentParser
import Foundation
import QuilloreCore

struct BibCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bib",
        abstract: "Export BibTeX for the library, a collection, or an explicit set of items."
    )

    @Option(name: .customLong("col"), help: "Collection key, path, or unique name. Includes subcollections.")
    var col: String?

    @Option(name: .customLong("keys"), help: "Comma-separated item ids.")
    var keys: String?

    @Option(name: .shortAndLong, help: "Write BibTeX to this file.")
    var output: String?

    @Flag(name: .customLong("stdout"), help: "Write BibTeX to stdout.")
    var stdout: Bool = false

    @OptionGroup var global: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: global.json) {
            if output != nil && stdout {
                throw LibraryError.invalidArgument("pass only one of -o and --stdout")
            }
            let ids: [String]?
            if let keys {
                ids = keys.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            } else {
                ids = nil
            }
            let store = try LibraryCLI.open(global.vault)
            let entries = try store.bibliography(collection: col, ids: ids)
            let bibtex = entries.map(\.bibtex).joined()
            let destination: String?
            if let output {
                let url = URL(fileURLWithPath: (output as NSString).expandingTildeInPath)
                try Data(bibtex.utf8).write(to: url, options: .atomic)
                destination = url.standardizedFileURL.path
            } else {
                destination = nil
                if !global.json {
                    print(bibtex, terminator: "")
                }
            }
            if global.json {
                let payload: [String: Any] = [
                    "count": entries.count,
                    "entries": entries.map { entry -> [String: Any] in
                        [
                            "bibtex": entry.bibtex,
                            "cite_key": entry.citeKey,
                            "item_key": entry.itemKey,
                        ]
                    },
                    "path": StableJSON.value(destination),
                ]
                try LibraryCLI.writeJSONObject(payload)
            } else if let destination, !global.quiet {
                FileHandle.standardError.write(Data("wrote \(entries.count) entries to \(destination)\n".utf8))
            }
        }
    }
}
