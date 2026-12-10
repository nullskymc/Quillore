import ArgumentParser
import QuilloreCore

struct VersionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "version",
        abstract: "Print the Quillore version."
    )

    func run() throws {
        print(QuilloreVersion.current)
    }
}
