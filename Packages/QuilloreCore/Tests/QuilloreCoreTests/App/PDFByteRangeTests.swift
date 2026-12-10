import Foundation
import Testing
@testable import QuilloreCore

@Suite("PDF byte range")
struct PDFByteRangeTests {
    @Test func missingHeaderServesTheWholeFile() {
        #expect(PDFByteRange.parse(header: nil, fileLength: 1000) == .complete)
        #expect(PDFByteRange.parse(header: "  ", fileLength: 1000) == .complete)
        #expect(PDFByteRange.parse(header: "items=0-1", fileLength: 1000) == .complete)
    }

    @Test func parsesSingleClosedOpenAndSuffixRanges() {
        #expect(PDFByteRange.parse(header: "bytes=0-99", fileLength: 1000) == .partial(start: 0, end: 99))
        #expect(PDFByteRange.parse(header: "BYTES=100-", fileLength: 1000) == .partial(start: 100, end: 999))
        #expect(PDFByteRange.parse(header: "bytes=-500", fileLength: 1000) == .partial(start: 500, end: 999))
        #expect(PDFByteRange.parse(header: "bytes=-500", fileLength: 100) == .partial(start: 0, end: 99))
        #expect(PDFByteRange.parse(header: "bytes=0-9999", fileLength: 100) == .partial(start: 0, end: 99))
        #expect(PDFByteRange.parse(header: " bytes=5-5 ", fileLength: 10) == .partial(start: 5, end: 5))
    }

    @Test func rejectsUnsatisfiableRangesAndIgnoresMultipart() {
        #expect(PDFByteRange.parse(header: "bytes=1000-1999", fileLength: 1000) == .unsatisfiable)
        #expect(PDFByteRange.parse(header: "bytes=100-", fileLength: 100) == .unsatisfiable)
        #expect(PDFByteRange.parse(header: "bytes=50-10", fileLength: 1000) == .unsatisfiable)
        #expect(PDFByteRange.parse(header: "bytes=-0", fileLength: 1000) == .unsatisfiable)
        #expect(PDFByteRange.parse(header: "bytes=0-0", fileLength: 0) == .unsatisfiable)
        #expect(PDFByteRange.parse(header: "bytes=0-1,2-3", fileLength: 1000) == .complete)
    }

    @Test func pathMustStayInsideTheLibraryDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-pdf-range-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let paper = library.appendingPathComponent("paper.pdf")
        try Data("%PDF-1.4\n".utf8).write(to: paper)
        let outside = root.appendingPathComponent("secret.pdf")
        try Data("secret".utf8).write(to: outside)
        let escape = library.appendingPathComponent("escape.pdf")
        try FileManager.default.createSymbolicLink(at: escape, withDestinationURL: outside)

        guard case .allowed(let allowed) = PDFByteRange.resolve(vaultRoot: root, relativePath: "library/paper.pdf") else {
            Issue.record("paper.pdf should be allowed")
            return
        }
        #expect(allowed.resolvingSymlinksInPath().path == paper.resolvingSymlinksInPath().path)

        #expect(PDFByteRange.resolve(vaultRoot: root, relativePath: "library/escape.pdf") == .rejected)
        #expect(PDFByteRange.resolve(vaultRoot: root, relativePath: "library/../../secret.pdf") == .rejected)
        #expect(PDFByteRange.resolve(vaultRoot: root, relativePath: "../secret.pdf") == .rejected)
        #expect(PDFByteRange.resolve(vaultRoot: root, relativePath: ".quillore/library.sqlite") == .rejected)
        #expect(PDFByteRange.resolve(vaultRoot: root, relativePath: "/etc/passwd") == .rejected)
        #expect(PDFByteRange.resolve(vaultRoot: root, relativePath: "") == .rejected)
    }
}
