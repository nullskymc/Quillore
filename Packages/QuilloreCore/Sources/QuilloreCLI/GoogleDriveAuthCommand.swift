import ArgumentParser
import Foundation
import QuilloreCore

struct GoogleDriveAuthCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "gdrive",
        abstract: "Google Drive OAuth. Uses the built-in client when no custom client is saved.",
        subcommands: [GoogleDriveLoginCommand.self]
    )
}

struct GoogleDriveLoginCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "login",
        abstract: "Sign in to Google Drive with PKCE. Unconfigured clients use the built-in broker."
    )

    @OptionGroup var output: AuthOutputOptions

    func run() async throws {
        do {
            let keychain = QuilloreCredentials.production()
            let resolved = try GoogleDriveOAuth.resolve(keychain: keychain)
            if !output.quiet && !output.json {
                let mode = resolved.mode == .builtIn ? "内置模式" : "自定义模式"
                try? FileHandle.standardError.write(contentsOf: Data("正在登录 Google Drive（\(mode)）…\n".utf8))
            }
            let authenticator = GoogleDriveAuthenticator.production(
                configuration: resolved.oauthConfiguration(),
                transport: URLSessionHTTPTransport(),
                openURL: { url in
                    try GoogleDriveCLI.open(url)
                }
            )
            _ = try await authenticator.login()
            let mode = resolved.mode == .builtIn ? "内置模式" : "自定义模式"
            if output.json {
                var data = try QuilloreJSON.encode(GoogleDriveLoginReport(signedIn: true, clientMode: resolved.mode.rawValue))
                data.append(0x0A)
                try FileHandle.standardOutput.write(contentsOf: data)
            } else {
                print("已登录 Google Drive（\(mode)）")
            }
        } catch let code as ExitCode {
            throw code
        } catch {
            throw AuthCLI.fail(error, json: output.json)
        }
    }
}

private struct GoogleDriveLoginReport: Encodable {
    var signedIn: Bool
    var clientMode: String
}

enum GoogleDriveCLI {
    static func open(_ url: URL) throws {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "accounts.google.com",
              url.user == nil
        else {
            throw GoogleDriveAuthError.authorizationFailed(code: "host", description: "只打开 accounts.google.com")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [url.absoluteString]
        try process.run()
    }
}
