import ArgumentParser
import Foundation
import QuilloreCore

enum NoteAction: String, ExpressibleByArgument {
    case get
    case set
    case append
    case create
    case delete
}

struct NoteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "note",
        abstract: "Read, create, edit, or delete notes attached to an item."
    )

    @Argument(help: "Zotero key, citation key, or arXiv id.")
    var id: String

    @Argument(help: "get, set, append, create, or delete.")
    var action: NoteAction

    @Argument(help: "Note key for delete (or optional target note key for set).")
    var targetKey: String?

    @Flag(name: .customLong("stdin"), help: "Read note markdown from stdin (for set, append, or create).")
    var stdin: Bool = false

    @Option(name: .customLong("text"), help: "Markdown text (for append, create, or set).")
    var text: String?

    @Option(name: .customLong("note-key"), help: "Target a specific note key when replacing with set.")
    var noteKey: String?

    @OptionGroup var library: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: library.json) {
            let store = try LibraryCLI.open(library.vault)
            switch action {
            case .get:
                let document = try store.notes(id: id)
                if library.json {
                    try LibraryCLI.writeJSONObject(document.jsonObject())
                } else {
                    print(document.fileText, terminator: "")
                }
            case .set:
                let markdown = try readMarkdown(requireFlagForSet: true)
                let chosenKey = noteKey ?? targetKey
                if let chosenKey, !chosenKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let detail = try store.show(id: id)
                    let saved = try store.saveNote(itemKey: detail.itemKey, noteKey: chosenKey, markdown: markdown)
                    VaultWriteNotice.finish(.noteSet, notifier: VaultChangeNotifier.shared)
                    if library.json {
                        try LibraryCLI.writeJSONObject([
                            "item_key": detail.itemKey,
                            "note_key": saved.noteKey,
                            "updated_at": saved.updatedAt,
                        ])
                    } else if !library.quiet {
                        print("updated \(saved.noteKey)")
                    }
                } else {
                    let document = try store.setNote(id: id, markdown: markdown)
                    VaultWriteNotice.finish(.noteSet, notifier: VaultChangeNotifier.shared)
                    if library.json {
                        try LibraryCLI.writeJSONObject(document.jsonObject())
                    } else if !library.quiet {
                        print("updated \(document.itemKey)")
                    }
                }
            case .append:
                let markdown = try readMarkdown(requireFlagForSet: false)
                guard !markdown.isEmpty else {
                    throw LibraryError.invalidArgument("--text or --stdin must not be empty")
                }
                let document = try store.appendNote(id: id, text: markdown)
                VaultWriteNotice.finish(.noteAppend, notifier: VaultChangeNotifier.shared)
                if library.json {
                    try LibraryCLI.writeJSONObject(document.jsonObject())
                } else if !library.quiet {
                    print("updated \(document.itemKey)")
                }
            case .create:
                let markdown = try readMarkdown(requireFlagForSet: false)
                let detail = try store.show(id: id)
                let saved = try store.saveNote(itemKey: detail.itemKey, noteKey: nil, markdown: markdown)
                VaultWriteNotice.finish(.noteSet, notifier: VaultChangeNotifier.shared)
                if library.json {
                    try LibraryCLI.writeJSONObject([
                        "item_key": detail.itemKey,
                        "note_key": saved.noteKey,
                        "updated_at": saved.updatedAt,
                    ])
                } else if !library.quiet {
                    print(saved.noteKey)
                }
            case .delete:
                let key = (noteKey ?? targetKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !key.isEmpty else {
                    throw LibraryError.invalidArgument("delete requires a note key")
                }
                try store.deleteNote(noteKey: key)
                VaultChangeNotifier.shared.vaultDidChange()
                if library.json {
                    try LibraryCLI.writeJSONObject(["deleted": key])
                } else if !library.quiet {
                    print("deleted \(key)")
                }
            }
        }
    }

    private func readMarkdown(requireFlagForSet: Bool) throws -> String {
        if stdin {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let markdown = String(data: data, encoding: .utf8) else {
                throw LibraryError.invalidArgument("stdin is not valid UTF-8")
            }
            return markdown
        }
        if let text {
            return text
        }
        if requireFlagForSet {
            throw LibraryError.invalidArgument("set requires --stdin or --text")
        }
        throw LibraryError.invalidArgument("create requires --text or --stdin")
    }
}
