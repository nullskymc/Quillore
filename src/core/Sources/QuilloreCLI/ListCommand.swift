import ArgumentParser
import Foundation
import QuilloreCore

struct ListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List collections or items in the vault."
    )

    @Option(name: .customLong("col"), help: "Collection key, path, or unique name. Includes subcollections.")
    var col: String?

    @Flag(name: .customLong("tree"), help: "Print the collection tree instead of items.")
    var tree: Bool = false

    @Flag(name: .customLong("unfiled"), help: "Only items that belong to no collection.")
    var unfiled: Bool = false

    @Option(name: .customLong("tag"), help: "Exact tag name.")
    var tag: String?

    @Option(name: .customLong("recent"), help: "Newest N items by created time.")
    var recent: Int?

    @OptionGroup var global: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: global.json) {
            if tree && (col != nil || unfiled || tag != nil || recent != nil) {
                throw LibraryError.invalidArgument("--tree cannot be combined with --col, --unfiled, --tag, or --recent")
            }
            if global.quiet {
                // This command has no progress log.
            }
            let store = try LibraryCLI.open(global.vault)
            if tree {
                let collectionTree = try store.listTree()
                if global.json {
                    try LibraryCLI.writeJSONObject(collectionTree.jsonObject())
                } else {
                    printTree(collectionTree.collections, indent: 0)
                    print("_Unfiled\t\(collectionTree.unfiled)")
                }
            } else {
                let list = try store.listItems(collection: col, unfiled: unfiled, tag: tag, recent: recent)
                if global.json {
                    try LibraryCLI.writeJSONObject(list.jsonObject())
                } else {
                    print("count\t\(list.count)")
                    for item in list.items {
                        let year = item.year.map(String.init) ?? "-"
                        let author = item.firstAuthor ?? "-"
                        let cite = item.citeKey ?? "-"
                        print("\(item.itemKey)\t\(year)\t\(cite)\t\(author)\t\(item.title)")
                    }
                }
            }
        }
    }

    private func printTree(_ nodes: [CollectionNode], indent: Int) {
        let pad = String(repeating: "  ", count: indent)
        for node in nodes {
            print("\(pad)\(node.key)\t\(node.name)\t\(node.path)\tdirect=\(node.directCount)\ttotal=\(node.descendantCount)")
            printTree(node.children, indent: indent + 1)
        }
    }
}
