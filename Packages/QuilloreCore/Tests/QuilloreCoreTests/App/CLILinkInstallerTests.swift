import Foundation
import XCTest
@testable import QuilloreCore

final class CLILinkInstallerTests: XCTestCase {
    private var home: URL!
    private var bundled: URL!

    override func setUpWithError() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-cli-link-\(UUID().uuidString)", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        let helpers = root.appendingPathComponent("Helpers", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        bundled = helpers.appendingPathComponent("quillore")
        try Data("#!/bin/sh\necho quillore\n".utf8).write(to: bundled)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundled.path)
    }

    override func tearDownWithError() throws {
        if let home {
            try? FileManager.default.removeItem(at: home.deletingLastPathComponent())
        }
        home = nil
        bundled = nil
    }

    func testStatusBeforeInstall() {
        let status = CLILinkInstaller.status(home: home, bundledCLI: bundled, pathEnvironment: nil)
        XCTAssertTrue(status.bundled)
        XCTAssertEqual(status.bundledPath, bundled.standardizedFileURL.path)
        XCTAssertEqual(status.linkPath, "~/.local/bin/quillore")
        XCTAssertEqual(status.installed, .none)
        XCTAssertNil(status.target)
        XCTAssertFalse(status.pathContainsBin)
    }

    func testPathContainsBinUsesInjectedHomeAndTreatsShellFailureAsFalse() {
        let bin = home.appendingPathComponent(".local/bin").standardizedFileURL.path
        XCTAssertTrue(CLILinkInstaller.pathContainsBin(pathEnvironment: "/usr/bin:\(bin)", home: home))
        XCTAssertTrue(CLILinkInstaller.pathContainsBin(pathEnvironment: "$HOME/.local/bin:/usr/bin", home: home))
        XCTAssertTrue(CLILinkInstaller.pathContainsBin(pathEnvironment: "~/.local/bin", home: home))
        XCTAssertFalse(CLILinkInstaller.pathContainsBin(pathEnvironment: "/usr/bin:/bin", home: home))
        XCTAssertFalse(CLILinkInstaller.pathContainsBin(pathEnvironment: nil, home: home))
        XCTAssertFalse(CLILinkInstaller.pathContainsBin(pathEnvironment: "", home: home))
    }

    func testInstallCreatesSymlinkAndIsIdempotent() throws {
        try CLILinkInstaller.install(home: home, bundledCLI: bundled, force: false)
        let link = CLILinkInstaller.linkURL(home: home)
        let destination = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
        XCTAssertEqual(URL(fileURLWithPath: destination).standardizedFileURL.path, bundled.standardizedFileURL.path)
        let status = CLILinkInstaller.status(home: home, bundledCLI: bundled, pathEnvironment: "$HOME/.local/bin")
        XCTAssertEqual(status.installed, .linked)
        XCTAssertEqual(status.target, bundled.standardizedFileURL.path)
        XCTAssertTrue(status.pathContainsBin)
        try CLILinkInstaller.install(home: home, bundledCLI: bundled, force: false)
        XCTAssertEqual(CLILinkInstaller.status(home: home, bundledCLI: bundled, pathEnvironment: nil).installed, .linked)
    }

    func testRegularFileAndForeignLinkNeedForce() throws {
        let link = CLILinkInstaller.linkURL(home: home)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not-the-cli".utf8).write(to: link)
        XCTAssertThrowsError(try CLILinkInstaller.install(home: home, bundledCLI: bundled, force: false)) { error in
            XCTAssertEqual(error as? CLILinkError, .needsConfirmation(.file))
        }
        XCTAssertEqual(try Data(contentsOf: link), Data("not-the-cli".utf8))

        try CLILinkInstaller.install(home: home, bundledCLI: bundled, force: true)
        XCTAssertEqual(CLILinkInstaller.status(home: home, bundledCLI: bundled, pathEnvironment: nil).installed, .linked)

        let other = home.appendingPathComponent("other-tool")
        try Data("other".utf8).write(to: other)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        XCTAssertEqual(CLILinkInstaller.status(home: home, bundledCLI: bundled, pathEnvironment: nil).installed, .otherLink)
        XCTAssertThrowsError(try CLILinkInstaller.install(home: home, bundledCLI: bundled, force: false)) { error in
            XCTAssertEqual(error as? CLILinkError, .needsConfirmation(.otherLink))
        }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), other.path)
        try CLILinkInstaller.install(home: home, bundledCLI: bundled, force: true)
        XCTAssertEqual(CLILinkInstaller.status(home: home, bundledCLI: bundled, pathEnvironment: nil).installed, .linked)
    }

    func testUninstallRemovesOnlyOurLink() throws {
        try CLILinkInstaller.install(home: home, bundledCLI: bundled, force: false)
        try CLILinkInstaller.uninstall(home: home, bundledCLI: bundled)
        XCTAssertEqual(CLILinkInstaller.status(home: home, bundledCLI: bundled, pathEnvironment: nil).installed, .none)
        try CLILinkInstaller.uninstall(home: home, bundledCLI: bundled)

        let link = CLILinkInstaller.linkURL(home: home)
        try Data("keep".utf8).write(to: link)
        XCTAssertThrowsError(try CLILinkInstaller.uninstall(home: home, bundledCLI: bundled)) { error in
            XCTAssertEqual(error as? CLILinkError, .notOurLink)
        }
        XCTAssertEqual(try Data(contentsOf: link), Data("keep".utf8))

        let other = home.appendingPathComponent("other-tool")
        try Data("other".utf8).write(to: other)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        XCTAssertThrowsError(try CLILinkInstaller.uninstall(home: home, bundledCLI: bundled)) { error in
            XCTAssertEqual(error as? CLILinkError, .notOurLink)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    func testInstallRefusesMissingBundle() {
        let missing = bundled.deletingLastPathComponent().appendingPathComponent("missing-quillore")
        XCTAssertThrowsError(try CLILinkInstaller.install(home: home, bundledCLI: missing, force: true)) { error in
            XCTAssertEqual(error as? CLILinkError, .bundledCLIMissing)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: CLILinkInstaller.linkURL(home: home).path))
    }
}
