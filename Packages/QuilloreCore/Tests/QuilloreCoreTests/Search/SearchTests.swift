import AppKit
import CryptoKit
import CoreGraphics
import XCTest
@testable import QuilloreCore

final class SearchTests: XCTestCase {
    func testChunkBoundsMatchPythonIndexer() {
        let titled = Chunker(title: "Clean Title")
        let page = String(repeating: "t", count: 700)
        let chunks = titled.chunk(pages: [page], attachmentKey: "KEY")
        XCTAssertEqual(chunks.count, 3)
        XCTAssertEqual(chunks.map(\.pageNumber), [1, 1, 1])
        XCTAssertEqual(chunks.map(\.chunkIndex), [0, 1, 2])
        XCTAssertEqual(chunks[0].text.count, 400)
        XCTAssertEqual(chunks[1].text.count, 400)
        XCTAssertEqual(chunks[2].text.count, 180)
        XCTAssertEqual(chunks[0].text, String(page.prefix(400)))
        XCTAssertEqual(chunks[1].text, String(page.dropFirst(260).prefix(400)))
        XCTAssertEqual(chunks[2].text, String(page.dropFirst(520)))
        XCTAssertEqual(chunks[0].embedText, chunks[0].text)
        XCTAssertEqual(chunks[1].embedText, "Clean Title\n" + chunks[1].text)
        XCTAssertFalse(chunks[0].text.contains("Clean Title"))

        XCTAssertTrue(Chunker().chunk(pages: [String(repeating: "s", count: 49)], attachmentKey: "KEY").isEmpty)

        let shortTail = Chunker().chunk(pages: [String(repeating: "m", count: 299)], attachmentKey: "KEY")
        XCTAssertEqual(shortTail.count, 1)
        XCTAssertEqual(shortTail[0].chunkIndex, 0)
        XCTAssertEqual(shortTail[0].text.count, 299)

        let longPage = String(repeating: "q", count: 3000)
        let longChunks = Chunker().chunk(pages: [longPage], attachmentKey: "KEY")
        XCTAssertEqual(longChunks.map(\.chunkIndex), Array(0..<10))
        XCTAssertEqual(longChunks.last?.text.count, 400)

        let thirteen = Array(repeating: String(repeating: "p", count: 80), count: 13)
        let limited = Chunker().chunk(pages: thirteen, attachmentKey: "KEY")
        XCTAssertEqual(limited.count, 12)
        XCTAssertEqual(limited.map(\.pageNumber), Array(1...12))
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
