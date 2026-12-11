import AppKit
import CryptoKit
import CoreGraphics
import XCTest
@testable import QuilloreCore

final class SearchTests: XCTestCase {
    func testChunkerV2BoundsAndFullPageCoverage() {
        let titled = Chunker(title: "Clean Title")
        let page = String(repeating: "t", count: 700)
        let chunks = titled.chunk(pages: [page], attachmentKey: "KEY")
        XCTAssertGreaterThanOrEqual(chunks.count, 2)
        XCTAssertTrue(chunks.allSatisfy { $0.pageNumber == 1 })
        XCTAssertEqual(chunks.map(\.chunkIndex), Array(0..<chunks.count))
        for chunk in chunks {
            XCTAssertTrue(chunk.embedText.hasPrefix("Clean Title\n"))
            XCTAssertFalse(chunk.text.contains("Clean Title"))
            XCTAssertLessThanOrEqual(Chunker.estimateTokenCount(chunk.embedText), EmbeddingContract.sequenceLength - 1)
        }

        XCTAssertTrue(Chunker().chunk(pages: [String(repeating: "s", count: 49)], attachmentKey: "KEY").isEmpty)

        // All pages beyond page 12 are indexed (no 12-page cap).
        let fifteen = Array(repeating: String(repeating: "paper content sentence. ", count: 5), count: 15)
        let allPages = Chunker().chunk(pages: fifteen, attachmentKey: "KEY")
        XCTAssertEqual(Set(allPages.map(\.pageNumber)), Set(1...15))

        // Long pages beyond 2400 characters are fully indexed (no 2400-char cap).
        let longPage = (1...80).map { "Sentence number \($0) describes experimental findings in detail." }.joined(separator: " ")
        XCTAssertGreaterThan(longPage.count, 4000)
        let longChunks = Chunker().chunk(pages: [longPage], attachmentKey: "KEY")
        XCTAssertGreaterThan(longChunks.count, 5)
        XCTAssertTrue(longChunks.contains { $0.text.contains("Sentence number 80") })
    }

    func testChunkIDStability() {
        let first = ChunkIdentifier.make(attachmentKey: "ABCDEFGH", pageNumber: 2, chunkIndex: 3)
        let second = ChunkIdentifier.make(attachmentKey: "ABCDEFGH", pageNumber: 2, chunkIndex: 3)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, 64)
        XCTAssertNotEqual(first, ChunkIdentifier.make(attachmentKey: "ABCDEFGH", pageNumber: 2, chunkIndex: 4))
        XCTAssertNotEqual(first, ChunkIdentifier.make(attachmentKey: "ABCDEFGH", pageNumber: 3, chunkIndex: 3))
        XCTAssertNotEqual(first, ChunkIdentifier.make(attachmentKey: "XXXXXXXX", pageNumber: 2, chunkIndex: 3))

        let digest = SHA256.hash(data: Data("ABCDEFGH|2|3".utf8))
        let expected = digest.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(first, expected)
    }

    func testNoteAppendUsesTempFileAndRefusesVault() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-note-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let note = directory.appendingPathComponent("notes.md")
        try QuilloreSearch.appendNote("first line", to: note)
        try QuilloreSearch.appendNote("second line", to: note)
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "first line\nsecond line\n")

        let forbidden = URL(fileURLWithPath: "/Volumes/Data/QuilloreVault/library/item/notes.md")
        try VaultGuard.withEnabled(true) {
            XCTAssertThrowsError(try QuilloreSearch.appendNote("do not write", to: forbidden)) { error in
                guard case SearchError.vaultWriteRefused = error else {
                    return XCTFail("expected vault refusal, got \(error)")
                }
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: forbidden.path))
    }

    func testReadMissingFileThrows() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-missing-\(UUID().uuidString).txt")
        XCTAssertThrowsError(try QuilloreSearch.read(url: url, pages: "1-2")) { error in
            guard case SearchError.fileNotFound = error else {
                return XCTFail("expected fileNotFound, got \(error)")
            }
        }
    }

    func testReadPlainTextPageRange() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-read-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("paper.txt")
        try "Page one about entropy.\u{000C}Page two about adapters.\u{000C}Page three.\u{000C}".write(
            to: url,
            atomically: true,
            encoding: .utf8
        )
        let document = try QuilloreSearch.read(url: url, pages: "1-2", maxCharacters: 12_000)
        XCTAssertEqual(document.pages.map(\.page), [1, 2])
        XCTAssertTrue(document.pages[0].text.contains("entropy"))
        XCTAssertTrue(document.pages[1].text.contains("adapters"))
        XCTAssertFalse(document.truncated)
    }

    func testReadDrawnPDFPage() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-read-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        var box = CGRect(x: 0, y: 0, width: 360, height: 240)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            XCTFail("could not create a PDF context")
            return
        }
        context.beginPDFPage(nil)
        let line = NSAttributedString(
            string: "Quillore entropy page",
            attributes: [.font: NSFont.systemFont(ofSize: 18)]
        )
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        line.draw(at: CGPoint(x: 24, y: 120))
        NSGraphicsContext.restoreGraphicsState()
        context.endPDFPage()
        context.closePDF()
        try (data as Data).write(to: url)

        let document = try QuilloreSearch.read(url: url, pages: "1")
        XCTAssertEqual(document.pages.map(\.page), [1])
        XCTAssertTrue(document.pages[0].text.localizedCaseInsensitiveContains("Quillore"))
        XCTAssertNil(document.outlineSource)
        XCTAssertTrue(document.outline.isEmpty)
    }

    func testReadLayoutAwareTableAndInferredOutlineAndRenderPNG() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-pdf-layout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdfURL = dir.appendingPathComponent("synthetic.pdf")
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            XCTFail("could not create a PDF context")
            return
        }

        func draw(_ text: String, x: CGFloat, y: CGFloat, size: CGFloat = 10, bold: Bool = false) {
            let font = bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)
            let attr = NSAttributedString(string: text, attributes: [.font: font])
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            attr.draw(at: CGPoint(x: x, y: y))
            NSGraphicsContext.restoreGraphicsState()
        }

        // Page 1: headings + prose
        context.beginPDFPage(nil)
        draw("Abstract", x: 60, y: 720, size: 12, bold: true)
        draw("This paper studies null space projection for model editing across multiple layers.", x: 60, y: 695, size: 10)
        draw("1 Introduction", x: 60, y: 650, size: 13, bold: true)
        draw("Locating and editing factual associations requires balancing plasticity and specificity.", x: 60, y: 625, size: 10)
        draw("2 Method", x: 60, y: 580, size: 13, bold: true)
        draw("2.1 Null-Space Projection", x: 60, y: 550, size: 11, bold: true)
        draw("We construct an orthogonal projector onto the preserved knowledge subspace.", x: 60, y: 525, size: 10)
        context.endPDFPage()

        // Page 2: wide table with separated method names and multi-column numbers + References
        context.beginPDFPage(nil)
        draw("Method", x: 60, y: 700, size: 10, bold: true)
        draw("Eff.   Gen.   Spe.   Eff.   Gen.   Spe.", x: 180, y: 700, size: 10, bold: true)
        draw("AlphaEdit", x: 60, y: 678, size: 10)
        draw("98.5   74.1   12.8   97.9   93.3   37.0", x: 180, y: 678, size: 10)
        draw("BetaEdit", x: 60, y: 658, size: 10)
        draw("98.0   73.5   13.0   97.5   93.0   36.7", x: 180, y: 658, size: 10)
        draw("References", x: 60, y: 580, size: 12, bold: true)
        draw("[1] Meng et al. Locating and Editing Factual Associations in GPT. NeurIPS 2022.", x: 60, y: 555, size: 10)
        context.endPDFPage()
        context.closePDF()
        try (data as Data).write(to: pdfURL)

        let doc = try QuilloreSearch.read(url: pdfURL, includeOutline: true)
        XCTAssertEqual(doc.outlineSource, .inferred)
        XCTAssertEqual(doc.outline.map(\.title), ["Abstract", "1 Introduction", "2 Method", "References"])
        XCTAssertEqual(doc.outline[2].children.map(\.title), ["2.1 Null-Space Projection"])
        XCTAssertEqual(doc.outline[2].children.first?.page, 1)
        XCTAssertEqual(doc.outline[3].page, 2)

        let page2Lines = doc.pages[1].text.split(separator: "\n").map(String.init)
        XCTAssertTrue(page2Lines.contains { $0.hasPrefix("AlphaEdit") && $0.contains("98.5") && $0.contains("37.0") })
        XCTAssertTrue(page2Lines.contains { $0.hasPrefix("BetaEdit") && $0.contains("98.0") && $0.contains("36.7") })

        // Render PNGs and validate output + error on out-of-range page
        let renderDir = dir.appendingPathComponent("renders", isDirectory: true)
        let rendered = try QuilloreSearch.render(url: pdfURL, pages: "2", dpi: 144, outputDirectory: renderDir)
        XCTAssertEqual(rendered.dpi, 144)
        XCTAssertEqual(rendered.pages.count, 1)
        XCTAssertEqual(rendered.pages[0].page, 2)
        XCTAssertGreaterThan(rendered.pages[0].width, 500)
        XCTAssertGreaterThan(rendered.pages[0].height, 700)
        let pngData = try Data(contentsOf: URL(fileURLWithPath: rendered.pages[0].imagePath))
        XCTAssertEqual(Array(pngData.prefix(4)), [0x89, 0x50, 0x4E, 0x47])

        XCTAssertThrowsError(try QuilloreSearch.render(url: pdfURL, pages: "3", dpi: 144, outputDirectory: renderDir)) { error in
            guard case SearchError.invalidPageRange = error else {
                return XCTFail("expected invalidPageRange, got \(error)")
            }
        }
    }

    func testCoreMLFixedStringWhenAvailable() async throws {
        let embedder: CoreMLEmbedder
        do {
            embedder = try await CoreMLEmbedder.load()
        } catch let error as EmbedderError {
            throw XCTSkip("Core ML numeric check skipped: \(error)")
        }
        defer { embedder.release() }

        let text = "entropy minimization"
        let vector = try embedder.embed(text: text, purpose: .query)
        let norm = VectorMath.l2Norm(vector)
        XCTAssertEqual(vector.count, EmbeddingContract.vectorDimension)
        XCTAssertEqual(norm, 1, accuracy: 0.001)

        let saved = SavedEmbedding(text: text, purpose: "query", dimension: vector.count, l2: norm, vector: vector)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("quillore-coreml-fixed-embedding.json")
        let encoder = JSONEncoder()
        try encoder.encode(saved).write(to: output)
        print("QUILLORE_COREML path=\(output.path) dimension=\(vector.count) l2=\(norm)")
    }
}

private struct SavedEmbedding: Codable {
    var text: String
    var purpose: String
    var dimension: Int
    var l2: Float
    var vector: [Float]
}
