import ArgumentParser
import Darwin
import Foundation
import QuilloreCore

struct ServeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "serve",
        abstract: "Run a lightweight HTTP/1.1 JSON-RPC 2.0 search server backed by QuilloreSearchService."
    )

    @Option(name: .long, help: "Host IP address to bind (default: 127.0.0.1).")
    var host: String = "127.0.0.1"

    @Option(name: .long, help: "TCP port to listen on (default: 7420).")
    var port: UInt16 = 7420

    @Option(name: .long, help: "Bearer token (defaults to QUILLORE_REMOTE_TOKEN or credential store).")
    var token: String?

    @Option(name: .customLong("idle-timeout"), help: "Idle timeout in seconds before unloading model and matrix (default: 600).")
    var idleTimeout: Int = 600

    @Option(name: .long, help: "Vault root. Defaults to vaultRoot in ~/.config/quillore/config.json.")
    var vault: String?

    @Flag(name: .long, help: "Suppress startup and shutdown logs.")
    var quiet: Bool = false

    func run() async throws {
        do {
            guard idleTimeout >= 1 else {
                throw LibraryError.invalidArgument("--idle-timeout must be >= 1")
            }
            let resolvedToken = resolveBearerToken()
            guard let resolvedToken, !resolvedToken.isEmpty else {
                throw LibraryError.invalidArgument(
                    "Bearer token is required (pass --token, set QUILLORE_REMOTE_TOKEN, or store \(RemoteSearchConfiguration.credentialAccount) in credentials)"
                )
            }
            let vaultRoot = try resolveVaultRoot()
            let server = RemoteSearchServer(
                configuration: RemoteSearchServerConfiguration(
                    host: host,
                    port: port,
                    vaultRoot: vaultRoot,
                    bearerToken: resolvedToken,
                    idleTimeout: .seconds(idleTimeout)
                )
            )
            let boundPort = try await server.start()
            if !quiet {
                let message = "quillore serve listening on http://\(host):\(boundPort) (idle-timeout: \(idleTimeout)s)\n"
                try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
            }
            await waitForTerminationSignal()
            if !quiet {
                try? FileHandle.standardError.write(contentsOf: Data("shutting down quillore serve\n".utf8))
            }
            await server.stop()
        } catch let code as ExitCode {
            throw code
        } catch {
            throw LibraryCLI.fail(error, json: false)
        }
    }

    private func resolveVaultRoot() throws -> URL {
        if let vault {
            let trimmed = vault.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return URL(fileURLWithPath: QuilloreUserConfigStore.absolutePath(trimmed), isDirectory: true)
            }
        }
        let store = QuilloreUserConfigStore(directory: QuilloreUserConfigStore.defaultDirectory())
        if let configured = try store.vaultRoot(), !configured.isEmpty {
            return URL(fileURLWithPath: QuilloreUserConfigStore.absolutePath(configured), isDirectory: true)
        }
        throw LibraryError.vaultUnspecified
    }

    private func resolveBearerToken() -> String? {
        if let explicit = token?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        if let env = ProcessInfo.processInfo.environment["QUILLORE_REMOTE_TOKEN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return env
        }
        let credentials = QuilloreCredentials.production()
        if let stored = try? credentials.copyPassword(
            service: RemoteSearchConfiguration.credentialService,
            account: RemoteSearchConfiguration.credentialAccount
        )?.trimmingCharacters(in: .whitespacesAndNewlines),
           !stored.isEmpty {
            return stored
        }
        return nil
    }

    private func waitForTerminationSignal() async {
        await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "com.nullskymc.quillore.serve.signals")
            let gate = SignalGate(continuation: continuation)
            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)

            let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
            let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
            sigint.setEventHandler {
                sigint.cancel()
                sigterm.cancel()
                gate.resumeOnce()
            }
            sigterm.setEventHandler {
                sigint.cancel()
                sigterm.cancel()
                gate.resumeOnce()
            }
            sigint.resume()
            sigterm.resume()
        }
    }
}

private final class SignalGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    init(continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func resumeOnce() {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }
}
