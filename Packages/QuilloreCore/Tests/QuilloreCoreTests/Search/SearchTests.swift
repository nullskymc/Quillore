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
