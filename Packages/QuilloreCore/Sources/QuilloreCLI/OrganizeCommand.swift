import ArgumentParser
import Foundation
import QuilloreCore

struct OrganizeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "organize",
        abstract: "Add or remove collections and tags, then rebuild collection links."
    )

    @Argument(help: "Zotero key, citation key, or arXiv id.")
    var id: String

    @Option(name: .customLong("add-col"), help: "Collection to add. Repeatable.")
    var addCol: [String] = []

    @Option(name: .customLong("rm-col"), help: "Collection to remove. Repeatable.")
    var rmCol: [String] = []

    @Option(name: .customLong("add-tag"), help: "Tag to add. Repeatable.")
    var addTag: [String] = []

    @Option(name: .customLong("rm-tag"), help: "Tag to remove. Repeatable.")
    var rmTag: [String] = []

    @OptionGroup var global: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: global.json) {
            if global.quiet {
                // This command has no progress log.
            }
            let store = try LibraryCLI.open(global.vault)
            let result = try store.organize(
                id: id,
                addCollections: addCol,
                removeCollections: rmCol,
                addTags: addTag,
                removeTags: rmTag
            )
            VaultWriteNotice.finish(.organize, notifier: VaultChangeNotifier.shared)
            if global.json {
                try LibraryCLI.writeJSONObject(result.jsonObject())
            } else {
                print("changed: \(result.changed)")
                print("collections: \(result.collections.joined(separator: "; "))")
                print("tags: \(result.tags.joined(separator: ", "))")
            }
        }
    }
}
