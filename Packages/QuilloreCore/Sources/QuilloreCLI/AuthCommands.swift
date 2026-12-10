import ArgumentParser
import Darwin
import Foundation
import QuilloreCore

// Register on `QuilloreCommand` with `AuthCommand.self` inside `subcommands`.
// This file stays out of `QuilloreMain.swift` so it can compile before that edit.

struct AuthCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "auth",
        abstract: "Manage saved credentials.",
        subcommands: [ZoteroAuthCommand.self, GoogleDriveAuthCommand.self]
    )
}

struct ZoteroAuthCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "zotero",
        abstract: "Zotero Personal API Key in the Keychain.",
        subcommands: [
            ZoteroLoginCommand.self,
            ZoteroStatusCommand.self,
            ZoteroLogoutCommand.self,
        ]
    )
}

struct AuthOutputOptions: ParsableArguments {
    @Flag(name: .long, help: "Print one JSON document on stdout. Errors use the same shape.")
    var json: Bool = false

    @Flag(name: .long, help: "Suppress progress text.")
    var quiet: Bool = false
}

private enum AuthInputError: Error, CustomStringConvertible {
    case unavailable
    case empty

    var exitCode: Int32 { 2 }

    var description: String {
        switch self {
        case .unavailable:
            return "无法读取 API Key。在非交互终端请使用 --key-stdin。"
        case .empty:
            return "请输入 API Key。"
        }
    }
}

enum AuthCLI {
    static func emit(_ value: some Encodable, json: Bool) throws {
        if json {
            var data = try QuilloreJSON.encode(value)
            data.append(0x0A)
            try FileHandle.standardOutput.write(contentsOf: data)
            return
        }
        guard let account = value as? ZoteroAccountSnapshot else { return }
        printAccount(account)
    }

    static func printAccount(_ account: ZoteroAccountSnapshot) {
        guard account.connected else {
            print("未连接 Zotero")
            return
        }
        print("已连接 Zotero")
        if let username = account.username {
            print("用户名: \(username)")
        }
        if let displayName = account.displayName {
            print("显示名: \(displayName)")
        }
        if let userID = account.userID {
            print("userID: \(userID)")
        }
        if let maskedKey = account.maskedKey {
            print("Key: \(maskedKey)")
        }
        if let permissions = account.permissions {
            let library = mark(permissions.library)
            let notes = mark(permissions.notes)
            let files = mark(permissions.files)
            let write = mark(permissions.write)
            print("权限: 文献库 \(library)  笔记 \(notes)  附件 \(files)  写入 \(write)")
        }
        for warning in account.warnings ?? [] {
            print("警告: \(warning)")
        }
    }

    static func fail(_ error: Error, json: Bool) -> ExitCode {
        let code: Int32
        let message: String
        switch error {
        case let error as ZoteroCredentialError:
            code = error.exitCode
            message = error.message
        case let error as AuthInputError:
            code = error.exitCode
            message = error.description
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

    private static func mark(_ allowed: Bool) -> String {
        allowed ? "✓" : "✗"
    }
}

private struct CLIErrorEnvelope: Encodable {
    struct Body: Encodable {
        var code: Int
        var message: String
    }

    var error: Body
}

private enum HiddenInput {
    private static let requireTTY: Int32 = 0x02
    private static let fromStdin: Int32 = 0x20

    static func prompt(_ text: String) -> String? {
        read(prompt: text, flags: requireTTY)
    }

    static func stdinLine() -> String? {
        read(prompt: "", flags: fromStdin)
    }

    private static func read(prompt: String, flags: Int32) -> String? {
        let capacity = 1024
        let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: capacity)
        buffer.initialize(repeating: 0, count: capacity)
        defer {
            memset(buffer, 0, capacity)
            buffer.deinitialize(count: capacity)
            buffer.deallocate()
        }
        let pointer = prompt.withCString { promptPointer in
            readpassphrase(promptPointer, buffer, capacity, flags)
        }
        guard let pointer else { return nil }
        return String(cString: pointer)
    }
}

private func readAPIKey(fromStdin: Bool) throws -> String {
    let raw = fromStdin ? HiddenInput.stdinLine() : HiddenInput.prompt("Zotero API Key: ")
    guard let raw else { throw AuthInputError.unavailable }
    let trimmed = ZoteroAPIKeyFormat.normalize(raw)
    guard !trimmed.isEmpty else { throw AuthInputError.empty }
    return trimmed
}

struct ZoteroLoginCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "login",
        abstract: "Validate a Zotero Personal API Key and save it in the Keychain."
    )

    @Flag(name: .long, help: "Read one line from stdin. The key is never a command-line argument.")
    var keyStdin: Bool = false

    @OptionGroup var output: AuthOutputOptions

    func run() async throws {
        do {
            let apiKey = try readAPIKey(fromStdin: keyStdin)
            if !output.quiet && !output.json {
                try? FileHandle.standardError.write(contentsOf: Data("正在验证…\n".utf8))
            }
            let account = try await ZoteroCredentialCenter.production().verifyAndSave(apiKey: apiKey)
            try AuthCLI.emit(account, json: output.json)
        } catch let code as ExitCode {
            throw code
        } catch {
            throw AuthCLI.fail(error, json: output.json)
        }
    }
}

struct ZoteroStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show the saved Zotero account. The API key is masked."
    )

    @Flag(name: .long, help: "Ask Zotero to confirm the saved key.")
    var verify: Bool = false

    @OptionGroup var output: AuthOutputOptions

    func run() async throws {
        do {
            let center = ZoteroCredentialCenter.production()
            if !output.quiet && !output.json && verify {
                try? FileHandle.standardError.write(contentsOf: Data("正在验证…\n".utf8))
            }
            let account: ZoteroAccountSnapshot
            if verify {
                account = try await center.verifyStored()
            } else {
                account = try center.status()
            }
            try AuthCLI.emit(account, json: output.json)
        } catch let code as ExitCode {
            throw code
        } catch {
            throw AuthCLI.fail(error, json: output.json)
        }
    }
}

struct ZoteroLogoutCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "logout",
        abstract: "Delete the local Zotero key. The key is not revoked on zotero.org."
    )

    @OptionGroup var output: AuthOutputOptions

    func run() async throws {
        do {
            try ZoteroCredentialCenter.production().disconnect()
            try AuthCLI.emit(ZoteroAccountSnapshot.disconnected, json: output.json)
            if !output.json {
                print("本机钥匙串中的 Key 已删除，Zotero 上的 Key 未撤销。")
            }
        } catch let code as ExitCode {
            throw code
        } catch {
            throw AuthCLI.fail(error, json: output.json)
        }
    }
}
