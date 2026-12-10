import ArgumentParser
import Foundation
import QuilloreCore

struct NoteContext: ParsableArguments {
    @Argument(help: "Zotero key, citation key, or arXiv id.")
    var id: String

    @Flag(name: .long, help: "Print stable JSON on stdout.")
    var json: Bool = false

    @Option(name: .long, help: "Vault root. Defaults to vaultRoot in ~/.config/quillore/config.json.")
    var vault: String?

    @Flag(name: .long, help: "Suppress progress logs.")
    var quiet: Bool = false
}

struct NoteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "note",
        abstract: "Read or edit the notes attached to an item.",
        subcommands: [NoteGetCommand.self, NoteSetCommand.self, NoteAppendCommand.self]
    )

    @OptionGroup var context: NoteContext
}

struct NoteGetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "get",
        abstract: "Print the item notes."
    )

    @OptionGroup var context: NoteContext

    func run() throws {
        try LibraryCLI.run(json: context.json) {
            if context.quiet {
                // This command has no progress log.
            }
            let store = try LibraryCLI.open(context.vault)
            let document = try store.notes(id: context.id)
            if context.json {
                try LibraryCLI.writeJSONObject(document.jsonObject())
            } else {
                print(document.fileText, terminator: "")
            }
        }
    }
}

struct NoteSetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Replace the primary note with the full text of stdin."
    )

    @OptionGroup var context: NoteContext

    @Flag(name: .customLong("stdin"), help: "Read the replacement note from stdin.")
    var stdin: Bool = false

    func run() throws {
        try LibraryCLI.run(json: context.json) {
            if !stdin {
                throw LibraryError.invalidArgument("set requires --stdin")
            }
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let markdown = String(data: data, encoding: .utf8) else {
                throw LibraryError.invalidArgument("stdin is not valid UTF-8")
            }
            let store = try LibraryCLI.open(context.vault)
            let document = try store.setNote(id: context.id, markdown: markdown)
            VaultWriteNotice.finish(.noteSet, notifier: VaultChangeNotifier.shared)
            if context.json {
                try LibraryCLI.writeJSONObject(document.jsonObject())
            } else if !context.quiet {
                print("updated \(document.itemKey)")
            }
        }
    }
}

struct NoteAppendCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "append",
        abstract: "Append markdown to the primary note."
    )

    @OptionGroup var context: NoteContext

    @Option(name: .customLong("text"), help: "Markdown appended to the primary note.")
    var text: String?

    func run() throws {
        try LibraryCLI.run(json: context.json) {
            guard let text, !text.isEmpty else {
                throw LibraryError.invalidArgument("--text must not be empty")
            }
            let store = try LibraryCLI.open(context.vault)
            let document = try store.appendNote(id: context.id, text: text)
            VaultWriteNotice.finish(.noteAppend, notifier: VaultChangeNotifier.shared)
            if context.json {
                try LibraryCLI.writeJSONObject(document.jsonObject())
            } else if !context.quiet {
                print("updated \(document.itemKey)")
            }
        }
    }
}
