import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import QuilloreCore

final class ExternalURLPolicyTests: XCTestCase {
    func testAllowedURLPreservesStrictHostAllowlist() {
        XCTAssertNotNil(ExternalURLPolicy.allowedURL("https://arxiv.org/abs/2401.00001"))
        XCTAssertNotNil(ExternalURLPolicy.allowedURL("https://doi.org/10.1000/xyz"))
        XCTAssertNotNil(ExternalURLPolicy.allowedURL("https://drive.google.com/file/d/123"))

        XCTAssertNil(ExternalURLPolicy.allowedURL("http://arxiv.org/abs/2401.00001"))
        XCTAssertNil(ExternalURLPolicy.allowedURL("https://example.com/paper"))
        XCTAssertNil(ExternalURLPolicy.allowedURL("https://user@arxiv.org/abs/2401.00001"))
        XCTAssertNil(ExternalURLPolicy.allowedURL("https://user:pass@doi.org/10.1000/xyz"))
    }

    func testWebURLAcceptsValidHTTPAndHTTPS() {
        XCTAssertEqual(
            ExternalURLPolicy.webURL("http://example.com")?.absoluteString,
            "http://example.com"
        )
        XCTAssertEqual(
            ExternalURLPolicy.webURL("https://example.com/papers/123?q=test#sec")?.absoluteString,
            "https://example.com/papers/123?q=test#sec"
        )
        XCTAssertNotNil(ExternalURLPolicy.webURL("  HTTPS://Sub.Example.ORG:8443/path  "))
        XCTAssertNotNil(ExternalURLPolicy.webURL(URL(string: "https://github.com/example/repo")!))
    }

    func testWebURLRejectsUnsafeSchemesMissingHostAndUserinfo() {
        let rejected = [
            "file:///Applications/Calculator.app",
            "file://localhost/etc/passwd",
            "ssh://host.example.com",
            "smb://fileserver.local/share",
            "vnc://desktop.local",
            "javascript:alert(1)",
            "ftp://example.com/file",
            "myapp://open?target=1",
            "data:text/html,<script>alert(1)</script>",
            "https:///path-without-host",
            "http://",
            "https://user@example.com",
            "https://user:pass@example.com/path",
            "https://:pass@example.com",
            "https://@example.com",
            "",
            "   ",
        ]

        for raw in rejected {
            XCTAssertNil(ExternalURLPolicy.webURL(raw), "Expected webURL to reject \(raw)")
        }
    }

    func testLinkActivatedURLAllowsWebAndMailtoAndBlocksFileAndCustomSchemes() {
        XCTAssertNotNil(ExternalURLPolicy.linkActivatedURL(URL(string: "https://example.com/paper")!))
        XCTAssertNotNil(ExternalURLPolicy.linkActivatedURL(URL(string: "http://example.org")!))
        XCTAssertNotNil(ExternalURLPolicy.linkActivatedURL(URL(string: "mailto:author@example.com")!))
        XCTAssertNotNil(ExternalURLPolicy.linkActivatedURL(URL(string: "mailto:?subject=Hello")!))

        XCTAssertNil(ExternalURLPolicy.linkActivatedURL(URL(string: "file:///System/Applications/Calculator.app")!))
        XCTAssertNil(ExternalURLPolicy.linkActivatedURL(URL(string: "mailto:")!))
        XCTAssertNil(ExternalURLPolicy.linkActivatedURL(URL(string: "ssh://example.com")!))
        XCTAssertNil(ExternalURLPolicy.linkActivatedURL(URL(string: "https://user:pass@example.com")!))
        XCTAssertNil(ExternalURLPolicy.linkActivatedURL(URL(string: "javascript:void(0)")!))
    }

    func testSafeFileOpenPolicyBlocksExecutableScriptAndInstallerExtensions() {
        let unsafeNames = [
            "Calculator.app",
            "launch.command",
            "run.sh",
            "script.scpt",
            "script.applescript",
            "automator.workflow",
            "installer.pkg",
            "profile.terminal",
            "image.dmg",
            "UPPER.APP",
            "SCRIPT.SH",
            "shortcut.webloc",
        ]

        for name in unsafeNames {
            let url = URL(fileURLWithPath: "/tmp/\(name)")
            XCTAssertTrue(
                SafeFileOpenPolicy.shouldRevealInsteadOfOpen(url),
                "Expected shouldRevealInsteadOfOpen to return true for \(name)"
            )
        }
    }

    func testSafeFileOpenPolicyAllowsSafeDocumentAndMediaTypes() {
        let safeNames = [
            "paper.pdf",
            "figure.png",
            "photo.jpg",
            "notes.txt",
            "README.md",
            "supplement.docx",
            "results.csv",
            "metadata.json",
        ]

        for name in safeNames {
            let url = URL(fileURLWithPath: "/tmp/\(name)")
            XCTAssertFalse(
                SafeFileOpenPolicy.shouldRevealInsteadOfOpen(url),
                "Expected shouldRevealInsteadOfOpen to return false for \(name)"
            )
        }
    }

    func testSafeFileOpenPolicyClassifiesUTTypes() {
        XCTAssertTrue(SafeFileOpenPolicy.isUnsafeType(.executable))
        XCTAssertTrue(SafeFileOpenPolicy.isUnsafeType(.application))
        XCTAssertTrue(SafeFileOpenPolicy.isUnsafeType(.script))

        XCTAssertFalse(SafeFileOpenPolicy.isUnsafeType(.pdf))
        XCTAssertFalse(SafeFileOpenPolicy.isUnsafeType(.plainText))
        XCTAssertFalse(SafeFileOpenPolicy.isUnsafeType(.png))
    }

    func testSafeFileOpenPolicyDetectsOnDiskExecutablesAndSymlinks() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-safe-open-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdfFile = dir.appendingPathComponent("paper.pdf")
        try Data("%PDF-1.4\n".utf8).write(to: pdfFile)
        XCTAssertFalse(SafeFileOpenPolicy.shouldRevealInsteadOfOpen(pdfFile))

        let extensionlessExec = dir.appendingPathComponent("payload")
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: extensionlessExec)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: extensionlessExec.path)
        XCTAssertTrue(SafeFileOpenPolicy.shouldRevealInsteadOfOpen(extensionlessExec))

        let targetScript = dir.appendingPathComponent("helper.sh")
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: targetScript)
        let disguisedSymlink = dir.appendingPathComponent("disguised.pdf")
        try FileManager.default.createSymbolicLink(at: disguisedSymlink, withDestinationURL: targetScript)
        XCTAssertTrue(SafeFileOpenPolicy.shouldRevealInsteadOfOpen(disguisedSymlink))
    }
}
