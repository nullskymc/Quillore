import ArgumentParser
import Foundation
import QuilloreCore

// MARK: - Vault Init

struct InitCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "init",
        abstract: "Initialize a new empty Quillore vault directory."
    )

    @Argument(help: "Path for the new vault (must not exist or must be an empty directory).")
    var path: String

    @Flag(name: .long, help: "Print stable JSON on stdout.")
    var json: Bool = false

    @Flag(name: .long, help: "Suppress output.")
    var quiet: Bool = false

    func run() throws {
        try LibraryCLI.run(json: json) {
            let expanded = (path as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            try EmptyLibrary.create(at: url)
            if json {
                try LibraryCLI.writeJSONObject(["vault_root": url.path(percentEncoded: false)])
            } else if !quiet {
                print(url.path(percentEncoded: false))
            }
        }
    }
}

// MARK: - Collection CRUD

struct CollectionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "collection",
        abstract: "Create, rename, or delete Zotero-synced collections.",
        subcommands: [
            CollectionCreateCommand.self,
            CollectionRenameCommand.self,
            CollectionDeleteCommand.self,
        ]
    )
}

struct CollectionCreateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "create",
        abstract: "Create a new top-level or nested collection."
    )

    @Argument(help: "Name of the new collection.")
    var name: String

    @Option(name: .long, help: "Optional parent collection key, name, or slash-separated path.")
    var parent: String?

    @OptionGroup var library: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: library.json) {
            let store = try LibraryCLI.open(library.vault)
            let parentKey = try parent.map { try CollectionLookup.resolveKey($0, store: store) }
            let created = try store.createCollection(name: name, parentKey: parentKey)
            if library.json {
                let object: [String: Any] = [
                    "key": created.key,
                    "name": created.name,
                    "parent_key": StableJSON.value(created.parentKey),
                ]
                try LibraryCLI.writeJSONObject(object)
            } else if !library.quiet {
                print("\(created.key)\t\(created.name)")
            }
        }
    }
}

struct CollectionRenameCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rename",
        abstract: "Rename an existing collection."
    )

    @Argument(help: "Collection key, unique name, or slash-separated path.")
    var collection: String

    @Argument(help: "New name for the collection.")
    var newName: String

    @OptionGroup var library: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: library.json) {
            let store = try LibraryCLI.open(library.vault)
            let key = try CollectionLookup.resolveKey(collection, store: store)
            try store.renameCollection(key: key, name: newName)
            if library.json {
                try LibraryCLI.writeJSONObject(["key": key, "name": newName])
            } else if !library.quiet {
                print("renamed \(key) -> \(newName)")
            }
        }
    }
}

struct CollectionDeleteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "delete",
        abstract: "Delete a collection and its subcollections (items stay in the library)."
    )

    @Argument(help: "Collection key, unique name, or slash-separated path.")
    var collection: String

    @OptionGroup var library: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: library.json) {
            let store = try LibraryCLI.open(library.vault)
            let key = try CollectionLookup.resolveKey(collection, store: store)
            try store.deleteCollection(key: key)
            if library.json {
                try LibraryCLI.writeJSONObject(["deleted": key])
            } else if !library.quiet {
                print("deleted \(key)")
            }
        }
    }
}

// MARK: - Item CRUD

struct ItemCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "item",
        abstract: "Create, update metadata, or delete library items.",
        subcommands: [
            ItemCreateCommand.self,
            ItemUpdateCommand.self,
            ItemDeleteCommand.self,
        ]
    )
}

struct ItemCreateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "create",
        abstract: "Create a manual bibliography item."
    )

    @Option(name: .long, help: "Item title (required).")
    var title: String

    @Option(name: .long, help: "Zotero itemType (default: journalArticle, e.g. conferencePaper, preprint, book).")
    var type: String = "journalArticle"

    @Option(name: .long, help: "Author name (repeatable, e.g. --author 'Jonggeun Lee' --author 'Woojung Song').")
    var author: [String] = []

    @Option(name: .long, help: "Publication year.")
    var year: Int?

    @Option(name: .long, help: "Raw publication date string.")
    var date: String?

    @Option(name: .long, help: "Journal, conference, proceedings, or repository.")
    var venue: String?

    @Option(name: .long, help: "Publisher.")
    var publisher: String?

    @Option(name: .long, help: "Page range.")
    var pages: String?

    @Option(name: .long, help: "Volume.")
    var volume: String?

    @Option(name: .long, help: "Issue.")
    var issue: String?

    @Option(name: .long, help: "Place / location.")
    var place: String?

    @Option(name: .long, help: "DOI.")
    var doi: String?

    @Option(name: .long, help: "arXiv identifier.")
    var arxiv: String?

    @Option(name: .long, help: "URL.")
    var url: String?

    @Option(name: .long, help: "Abstract text.")
    var abstract: String?

    @Option(name: .long, help: "Collection key, name, or path (repeatable).")
    var col: [String] = []

    @Option(name: .long, help: "Tag name (repeatable).")
    var tag: [String] = []

    @OptionGroup var library: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: library.json) {
            let store = try LibraryCLI.open(library.vault)
            let input = CreateItemInput(
                itemType: type,
                title: title,
                authors: author,
                year: year,
                dateRaw: date,
                venue: venue,
                publisher: publisher,
                pages: pages,
                volume: volume,
                issue: issue,
                place: place,
                doi: doi,
                arxivID: arxiv,
                url: url,
                abstract: abstract,
                collectionKeys: col,
                tags: tag
            )
            let key = try store.createItem(input)
            if library.json {
                let detail = try store.show(id: key)
                try LibraryCLI.writeJSONObject(detail.jsonObject())
            } else if !library.quiet {
                print(key)
            }
        }
    }
}

struct ItemUpdateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "update",
        abstract: "Update metadata fields on an existing item."
    )

    @Argument(help: "Zotero key, citation key, or arXiv id.")
    var id: String

    @Option(name: .long, help: "New title.")
    var title: String?

    @Option(name: .long, help: "New Zotero itemType.")
    var type: String?

    @Option(name: .long, help: "Replace authors (repeatable).")
    var author: [String] = []

    @Option(name: .long, help: "Publication year.")
    var year: Int?

    @Option(name: .long, help: "Raw publication date string (empty string clears).")
    var date: String?

    @Option(name: .long, help: "Venue (journal / conference / repository; empty string clears).")
    var venue: String?

    @Option(name: .long, help: "Publisher (empty string clears).")
    var publisher: String?

    @Option(name: .long, help: "Page range (empty string clears).")
    var pages: String?

    @Option(name: .long, help: "Volume (empty string clears).")
    var volume: String?

    @Option(name: .long, help: "Issue (empty string clears).")
    var issue: String?

    @Option(name: .long, help: "Place (empty string clears).")
    var place: String?

    @Option(name: .long, help: "DOI (empty string clears).")
    var doi: String?

    @Option(name: .long, help: "arXiv identifier (empty string clears).")
    var arxiv: String?

    @Option(name: .long, help: "URL (empty string clears).")
    var url: String?

    @Option(name: .long, help: "Abstract (empty string clears).")
    var abstract: String?

    @OptionGroup var library: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: library.json) {
            let store = try LibraryCLI.open(library.vault)
            let patch = UpdateItemInput(
                itemType: type,
                title: title,
                authors: author.isEmpty ? nil : author,
                year: year,
                dateRaw: date,
                venue: venue,
                publisher: publisher,
                pages: pages,
                volume: volume,
                issue: issue,
                place: place,
                doi: doi,
                arxivID: arxiv,
                url: url,
                abstract: abstract
            )
            try store.updateItem(key: id, patch: patch)
            if library.json {
                let detail = try store.show(id: id)
                try LibraryCLI.writeJSONObject(detail.jsonObject())
            } else if !library.quiet {
                print("updated \(id)")
            }
        }
    }
}

struct ItemDeleteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "delete",
        abstract: "Delete an item, trash its local folder, and enqueue a Zotero delete."
    )

    @Argument(help: "Zotero key, citation key, or arXiv id.")
    var id: String

    @OptionGroup var library: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: library.json) {
            let store = try LibraryCLI.open(library.vault)
            let detail = try store.show(id: id)
            try store.deleteItem(key: detail.itemKey)
            if library.json {
                try LibraryCLI.writeJSONObject(["deleted": detail.itemKey])
            } else if !library.quiet {
                print("deleted \(detail.itemKey)")
            }
        }
    }
}

// MARK: - Attachment CRUD

struct AttachCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "attach",
        abstract: "Attach a local PDF to an item or delete an attachment.",
        subcommands: [
            AttachAddCommand.self,
            AttachAddLinkCommand.self,
            AttachRenameCommand.self,
            AttachSetPrimaryCommand.self,
            AttachDeleteCommand.self,
        ]
    )
}

struct AttachAddCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add",
        abstract: "Copy a local file (PDF, slides, images, etc.) into an item's folder and attach it."
    )

    @Argument(help: "Zotero key, citation key, or arXiv id.")
    var id: String

    @Argument(help: "Local path to the file.")
    var filePath: String

    @Option(name: .long, help: "Optional display title for the attachment.")
    var title: String?

    @OptionGroup var library: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: library.json) {
            let store = try LibraryCLI.open(library.vault)
            let expanded = (filePath as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            let key = try store.attachLocalFile(itemKey: id, sourceURL: url, title: title)
            let detail = try store.show(id: id)
            if library.json {
                try LibraryCLI.writeJSONObject(["attachment_key": key, "item_key": detail.itemKey])
            } else if !library.quiet {
                print(key)
            }
        }
    }
}

struct AttachAddLinkCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add-link",
        abstract: "Attach an external web URL (linked_url) to an item."
    )

    @Argument(help: "Zotero key, citation key, or arXiv id.")
    var id: String

    @Argument(help: "HTTP or HTTPS URL.")
    var url: String

    @Option(name: .long, help: "Optional display title for the link.")
    var title: String?

    @OptionGroup var library: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: library.json) {
            let store = try LibraryCLI.open(library.vault)
            let key = try store.addLinkAttachment(itemKey: id, url: url, title: title)
            let detail = try store.show(id: id)
            if library.json {
                try LibraryCLI.writeJSONObject(["attachment_key": key, "item_key": detail.itemKey])
            } else if !library.quiet {
                print(key)
            }
        }
    }
}

struct AttachRenameCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rename",
        abstract: "Rename an attachment's display title."
    )

    @Argument(help: "Attachment Zotero key.")
    var attachmentKey: String

    @Option(name: .long, help: "New display title.")
    var title: String

    @OptionGroup var library: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: library.json) {
            let store = try LibraryCLI.open(library.vault)
            try store.renameAttachment(attachmentKey: attachmentKey, title: title)
            if library.json {
                try LibraryCLI.writeJSONObject(["attachment_key": attachmentKey, "title": title])
            } else if !library.quiet {
                print("renamed \(attachmentKey)")
            }
        }
    }
}

struct AttachSetPrimaryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set-primary",
        abstract: "Set a PDF attachment as the item's primary PDF."
    )

    @Argument(help: "Zotero key, citation key, or arXiv id.")
    var id: String

    @Argument(help: "PDF attachment Zotero key.")
    var attachmentKey: String

    @OptionGroup var library: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: library.json) {
            let store = try LibraryCLI.open(library.vault)
            try store.setPrimaryAttachment(itemKey: id, attachmentKey: attachmentKey)
            let detail = try store.show(id: id)
            if library.json {
                try LibraryCLI.writeJSONObject(["item_key": detail.itemKey, "primary_attachment_key": attachmentKey])
            } else if !library.quiet {
                print("primary \(attachmentKey)")
            }
        }
    }
}

struct AttachDeleteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "delete",
        abstract: "Delete an attachment and trash its local file."
    )

    @Argument(help: "Attachment Zotero key.")
    var attachmentKey: String

    @OptionGroup var library: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: library.json) {
            let store = try LibraryCLI.open(library.vault)
            try store.deleteAttachment(attachmentKey: attachmentKey)
            if library.json {
                try LibraryCLI.writeJSONObject(["deleted": attachmentKey])
            } else if !library.quiet {
                print("deleted \(attachmentKey)")
            }
        }
    }
}

// MARK: - Helpers

private enum CollectionLookup {
    static func resolveKey(_ spec: String, store: LibraryStore) throws -> String {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LibraryError.invalidArgument("Collection specifier must not be empty")
        }
        let tree = try store.listTree()
        var flat: [(key: String, name: String, path: String)] = []
        func walk(_ nodes: [CollectionNode]) {
            for node in nodes {
                flat.append((node.key, node.name, node.path))
                walk(node.children)
            }
        }
        walk(tree.collections)

        if let byKey = flat.first(where: { $0.key.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return byKey.key
        }
        let byPath = flat.filter { $0.path.caseInsensitiveCompare(trimmed) == .orderedSame }
        if byPath.count == 1 { return byPath[0].key }
        if byPath.count > 1 { throw LibraryError.ambiguousCollection(query: trimmed, candidates: byPath.map(\.path)) }

        let byName = flat.filter { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
        if byName.count == 1 { return byName[0].key }
        if byName.count > 1 { throw LibraryError.ambiguousCollection(query: trimmed, candidates: byName.map(\.path)) }

        throw LibraryError.collectionNotFound(trimmed)
    }
}
