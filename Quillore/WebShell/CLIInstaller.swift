import Foundation
import QuilloreCore

/// App wrapper around `CLILinkInstaller`. Paths come from the current user and this bundle.
enum CLIBridge {
    static func status() -> SettingsReply {
        let paths = locations()
        return .success(CLILinkInstaller.status(
            home: paths.home,
            bundledCLI: paths.bundledCLI,
            pathEnvironment: loginPath()
        ))
    }

    static func install(force: Bool) -> SettingsReply {
        let paths = locations()
        do {
            try CLILinkInstaller.install(home: paths.home, bundledCLI: paths.bundledCLI, force: force)
            return status()
        } catch {
            return .failure(error)
        }
    }

    static func uninstall() -> SettingsReply {
        let paths = locations()
        do {
            try CLILinkInstaller.uninstall(home: paths.home, bundledCLI: paths.bundledCLI)
            return status()
        } catch {
            return .failure(error)
        }
    }

    private static func locations() -> (home: URL, bundledCLI: URL) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        // Resolve Contents/Helpers directly: url(forAuxiliaryExecutable:) searches Contents/MacOS first and matches the GUI "Quillore" binary on case-insensitive APFS.
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/quillore")
        return (home, bundled)
    }

    /// `$SHELL -lc 'echo $PATH'`. A missing shell or a non-zero exit means the bin is not on PATH.
    private static func loginPath() -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        guard shell.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: shell) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-lc", "echo $PATH"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let text, !text.isEmpty else { return nil }
            return text
        } catch {
            return nil
        }
    }
}
