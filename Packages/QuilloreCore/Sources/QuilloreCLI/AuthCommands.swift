import ArgumentParser
import Foundation
import QuilloreCore

struct AuthCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "auth",
        abstract: "Manage saved cloud storage credentials.",
        subcommands: [GoogleDriveAuthCommand.self]
    )
}

struct AuthOutputOptions: ParsableArguments {
    @Flag(name: .long, help: "Print one JSON document on stdout. Errors use the same shape.")
    var json: Bool = false

    @Flag(name: .long, help: "Suppress progress text.")
    var quiet: Bool = false
}

enum AuthCLI {
    static func fail(_ error: Error, json: Bool) -> ExitCode {
        let code: Int32
        let message: String
        switch error {
        case let error as GoogleDriveAuthError:
            code = error.exitCode
            message = error.message
        case let error as QuilloreUserConfigError:
            code = 1
            message = error.description
        default:
            code = 1
            message = "操作失败"
        }
        if json {
            let envelope = CLIErrorEnvelope(error: .init(code: Int(code), message: message))
            if var data = try? QuilloreJSON.encode(envelope) {
                data.append(0x0A)
                try? FileHandle.standardOutput.write(contentsOf: data)
            }
        } else {
            try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
        }
        return ExitCode(code)
    }
}

private struct CLIErrorEnvelope: Encodable {
    struct Body: Encodable {
        var code: Int
        var message: String
    }

    var error: Body
}
