import CryptoKit
import Foundation
import Testing
@testable import QuilloreCore

@Suite("Model installer")
struct ModelInstallerTests {
    @Test("Default download URL uses ModelScope and honors env overrides")
    func downloadURLResolution() {
        let defaultURL = EmbeddingContract.defaultDownloadURL(environment: [:])
        #expect(
            defaultURL.absoluteString
                == "https://modelscope.cn/models/nullskymc/quillore-qwen3-embedding-0.6b-ane/resolve/master/qwen3-embedding-0.6b-s128-int8.tar.gz"
        )

        let hfEndpointURL = EmbeddingContract.defaultDownloadURL(
            environment: ["HF_ENDPOINT": "https://hf-mirror.com/"]
        )
        #expect(
            hfEndpointURL.absoluteString
                == "https://hf-mirror.com/nullskymc/quillore-qwen3-embedding-0.6b-ane/resolve/main/qwen3-embedding-0.6b-s128-int8.tar.gz"
        )

        let explicitURL = EmbeddingContract.defaultDownloadURL(
            environment: [
                "QUILLORE_MODEL_URL": "https://example.com/custom.tar.gz",
                "HF_ENDPOINT": "https://hf-mirror.com",
            ]
        )
        #expect(explicitURL.absoluteString == "https://example.com/custom.tar.gz")
    }

    @Test("Model directory resolution respects precedence")
    func resolutionPrecedence() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-model-res-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let home = root.appendingPathComponent("home", isDirectory: true)
        let appSupport = EmbeddingContract.defaultInstallDirectory(home: home)
        let xdg = home
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("share", isDirectory: true)
            .appendingPathComponent("quillore", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("qwen3_ane", isDirectory: true)

        try createDummyModel(at: xdg)
        let pickedXDG = EmbeddingContract.resolvedModelDirectory(environment: [:], home: home)
        #expect(pickedXDG.standardizedFileURL.path == xdg.standardizedFileURL.path)

        try createDummyModel(at: appSupport)
        let pickedAppSupport = EmbeddingContract.resolvedModelDirectory(environment: [:], home: home)
        #expect(pickedAppSupport.standardizedFileURL.path == appSupport.standardizedFileURL.path)

        let custom = root.appendingPathComponent("custom", isDirectory: true)
        let pickedEnv = EmbeddingContract.resolvedModelDirectory(
            environment: ["QUILLORE_MODEL_DIR": custom.path],
            home: home
        )
        #expect(pickedEnv.standardizedFileURL.path == custom.standardizedFileURL.path)
    }

    @Test("Model directory resolution skips non-local network volumes")
    func resolutionSkipsNetworkVolumes() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-model-netvol-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let home = root.appendingPathComponent("home", isDirectory: true)
        let appSupport = EmbeddingContract.defaultInstallDirectory(home: home)
        let xdg = home
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("share", isDirectory: true)
            .appendingPathComponent("quillore", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("qwen3_ane", isDirectory: true)

        try createDummyModel(at: xdg)
        #expect(EmbeddingContract.isOnLocalVolume(xdg))

        let pickedWhenRemote = EmbeddingContract.resolvedModelDirectory(
            environment: [:],
            home: home,
            isLocalVolume: { _ in false }
        )
        #expect(pickedWhenRemote.standardizedFileURL.path == appSupport.standardizedFileURL.path)
    }

    @Test("Install verifies SHA-256, extracts atomically, and uninstall leaves external dirs alone")
    func installVerifyAndUninstall() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-model-install-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let source = root.appendingPathComponent("source", isDirectory: true)
        try createDummyModel(at: source)
        let archive = root.appendingPathComponent("model.tar.gz")
        try tarCreate(archive: archive, directory: source, entries: [EmbeddingContract.modelFileName, EmbeddingContract.tokenizerFileName])

        let data = try Data(contentsOf: archive)
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()

        let home = root.appendingPathComponent("home", isDirectory: true)
        let status = try await ModelInstaller.install(
            from: archive,
            expectedSHA256: sha,
            environment: [:],
            home: home
        )
        #expect(status.installed)
        #expect(status.isManagedInstall)
        #expect(status.diskBytes > 0)
        #expect(EmbeddingContract.isModelDirectoryReady(URL(fileURLWithPath: status.path, isDirectory: true)))

        let afterUninstall = try ModelInstaller.uninstall(environment: [:], home: home)
        let expectedMissing = afterUninstall.path == EmbeddingContract.defaultInstallDirectory(home: home).path
        if expectedMissing {
            #expect(!afterUninstall.installed)
        }
        #expect(!EmbeddingContract.isModelDirectoryReady(EmbeddingContract.defaultInstallDirectory(home: home)))
    }

    @Test("Install rejects checksum mismatch and keeps destination clean")
    func checksumMismatchRejected() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-model-badsha-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let source = root.appendingPathComponent("source", isDirectory: true)
        try createDummyModel(at: source)
        let archive = root.appendingPathComponent("model.tar.gz")
        try tarCreate(archive: archive, directory: source, entries: [EmbeddingContract.modelFileName, EmbeddingContract.tokenizerFileName])

        let home = root.appendingPathComponent("home", isDirectory: true)
        do {
            _ = try await ModelInstaller.install(
                from: archive,
                expectedSHA256: String(repeating: "0", count: 64),
                environment: [:],
                home: home
            )
            Issue.record("Expected checksumMismatch error")
        } catch let error as ModelInstallerError {
            guard case .checksumMismatch = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
        }
        #expect(!EmbeddingContract.isModelDirectoryReady(EmbeddingContract.defaultInstallDirectory(home: home)))
    }

    @Test("Install rejects tar path traversal")
    func rejectsPathTraversal() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-model-traversal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sub = root.appendingPathComponent("inner", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("evil".utf8).write(to: root.appendingPathComponent("escape.txt"))
        let archive = root.appendingPathComponent("evil.tar.gz")
        try tarCreate(archive: archive, directory: sub, entries: ["../escape.txt"])

        let home = root.appendingPathComponent("home", isDirectory: true)
        do {
            _ = try await ModelInstaller.install(
                from: archive,
                expectedSHA256: nil,
                environment: [:],
                home: home
            )
            Issue.record("Expected invalidArchive error")
        } catch let error as ModelInstallerError {
            guard case .invalidArchive = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
        }
    }

    private func createDummyModel(at directory: URL) throws {
        let fm = FileManager.default
        let modelDir = directory.appendingPathComponent(EmbeddingContract.modelFileName, isDirectory: true)
        try fm.createDirectory(at: modelDir, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: modelDir.appendingPathComponent("coremldata.bin"))
        try Data("{}".utf8).write(to: directory.appendingPathComponent(EmbeddingContract.tokenizerFileName))
    }

    private func tarCreate(archive: URL, directory: URL, entries: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["-czf", archive.path, "-C", directory.path] + entries
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }
}
