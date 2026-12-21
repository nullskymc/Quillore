import ArgumentParser
import Foundation
import QuilloreCore

struct ShowCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Show one item's metadata, files, collections, and notes."
    )

    @Argument(help: "Zotero key, citation key, or arXiv id.")
    var id: String

    @OptionGroup var global: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: global.json) {
            if global.quiet {
                // This command has no progress log.
            }
            let store = try LibraryCLI.open(global.vault)
            let item = try store.show(id: id)
            if global.json {
                try LibraryCLI.writeJSONObject(item.jsonObject())
            } else {
                print(item.itemKey + (item.citeKey.map { "  \($0)" } ?? ""))
                print(item.title)
                print("\(item.itemType)  \(item.year.map(String.init) ?? "-")  \(item.syncState)")
                if !item.creators.isEmpty {
                    print(item.creators.map(\.displayName).joined(separator: "; "))
                }
                if let venue = item.venue { print(venue) }
                if let doi = item.doi { print("doi: \(doi)") }
                if let arxiv = item.arxivID { print("arxiv: \(arxiv)") }
                if let url = item.url { print(url) }
                print(item.folderPath)
                print("pdf: \(item.pdfPath ?? "-")")
                if !item.collections.isEmpty {
                    print("collections: \(item.collections.joined(separator: "; "))")
                }
                if !item.tags.isEmpty {
                    print("tags: \(item.tags.joined(separator: ", "))")
                }
                print("notes: \(item.noteCount)  annotations: \(item.annotationCount)  attachments: \(item.attachments.count)")
            }
        }
    }
}
