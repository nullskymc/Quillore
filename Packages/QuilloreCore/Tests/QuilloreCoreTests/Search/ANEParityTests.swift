import Foundation
import PDFKit
import SQLite3
import XCTest
@testable import QuilloreCore

/// Token-id fixtures copied from `.build/ane-parity/python_parity.json` (Python `tokenizers` + the imported pad).
/// This test does not load the Core ML model. It skips when `tokenizer.json` is absent.
final class ANEParityTests: XCTestCase {
    func testTokenizerMatchesPythonFixture() async throws {
        let tokenizerURL = EmbeddingContract.defaultTokenizerURL
        guard FileManager.default.fileExists(atPath: tokenizerURL.path) else {
            throw XCTSkip("tokenizer.json is not available at \(tokenizerURL.path)")
        }
        let samples = try JSONDecoder().decode([ANEParityFixture.Sample].self, from: Data(ANEParityFixture.json.utf8))
        XCTAssertGreaterThanOrEqual(samples.count, 8)
        let tokenizer = try await EmbeddingTokenizer.load(tokenizerURL: tokenizerURL)
        for sample in samples {
            let purpose: EmbeddingPurpose = sample.kind == "query" ? .query : .passage
            let prepared = tokenizer.prepare(text: sample.text, purpose: purpose)
            XCTAssertEqual(prepared.preparedText, sample.preparedText, sample.id)
            XCTAssertEqual(prepared.inputIDs, sample.inputIDs.map(Int32.init), "\(sample.id) input ids")
            XCTAssertEqual(prepared.attentionMask, sample.attentionMask.map(Int32.init), "\(sample.id) attention mask")
        }
    }

    func testChunkAlgorithmMatchesPythonWhenParityJSONSet() throws {
        let file = try loadParityFile()
        guard let file else {
            throw XCTSkip("Set QUILLORE_ANE_PARITY to python_parity.json to compare chunking.")
        }
        var algorithmFailures: [String] = []
        var extractionNotes: [[String: Any]] = []
        for pdf in file.chunks.pdfs {
            if let error = pdf.error {
                extractionNotes.append(["path": pdf.path, "error": error])
                continue
            }
            guard let title = pdf.title, let pages = pdf.pages, let pythonChunks = pdf.chunks else {
                algorithmFailures.append("\(pdf.path) is missing title, pages, or chunks")
                continue
            }
            let sanitized = pages.map(\.sanitized)
            let swiftChunks = Chunker(title: title).chunk(pages: sanitized, attachmentKey: "parity")
            if swiftChunks.count != pythonChunks.count {
                algorithmFailures.append(
                    "\(pdf.filename ?? pdf.path) chunk count swift=\(swiftChunks.count) python=\(pythonChunks.count)"
                )
            }
            let paired = min(swiftChunks.count, pythonChunks.count)
            for index in 0..<paired {
                let swift = swiftChunks[index]
                let python = pythonChunks[index]
                let swiftEmbed = EmbeddingContract.sanitizePassage(swift.embedText)
                if swift.pageNumber != python.page
                    || swift.chunkIndex != python.chunkIndex
                    || swift.text != python.text
                    || swiftEmbed != python.embedText
                {
                    algorithmFailures.append(
                        "\(pdf.filename ?? pdf.path) #\(index) swift p\(swift.pageNumber) i\(swift.chunkIndex) "
                            + "python p\(python.page) i\(python.chunkIndex) "
                            + "textEqual=\(swift.text == python.text) embedEqual=\(swiftEmbed == python.embedText)"
                    )
                    break
                }
            }

            let kit = pdfKitSanitizedPages(path: pdf.path, limit: sanitized.count)
            var pageDiffs: [[String: Any]] = []
            for index in 0..<min(kit.count, sanitized.count) where kit[index] != sanitized[index] {
                pageDiffs.append(extractionDiff(page: index + 1, pdfKit: kit[index], pypdf: sanitized[index]))
            }
            let swiftOnKit = Chunker(title: title).chunk(pages: kit, attachmentKey: "parity")
            let compared = min(swiftOnKit.count, pythonChunks.count)
            var chunkTextMismatches = 0
            for index in 0..<compared where swiftOnKit[index].text != pythonChunks[index].text {
                chunkTextMismatches += 1
            }
            extractionNotes.append([
                "path": pdf.path,
                "pypdf_pages": sanitized.count,
                "pdfkit_pages": kit.count,
                "sanitized_page_diffs": pageDiffs,
                "python_chunks": pythonChunks.count,
                "swift_chunks_on_pypdf_text": swiftChunks.count,
                "swift_chunks_on_pdfkit_text": swiftOnKit.count,
                "pdfkit_vs_pypdf_chunk_text_mismatches": chunkTextMismatches + abs(swiftOnKit.count - pythonChunks.count),
            ])
        }
        let report: [String: Any] = [
            "algorithm_failures": algorithmFailures,
            "extraction": extractionNotes,
            "pypdf_source": file.chunks.pypdfSource ?? "",
            "pypdf_error": file.chunks.error ?? "",
        ]
        try writeReport(["chunks": report], name: "swift_chunk_parity.json")
        XCTAssertTrue(
            algorithmFailures.isEmpty,
            "Chunk algorithm diverged from build_vector_index.py:\n\(algorithmFailures.joined(separator: "\n"))"
        )
    }

    func testCoreMLMatchesPythonWhenParityJSONSet() async throws {
        let file = try loadParityFile()
        guard let file else {
            throw XCTSkip("Set QUILLORE_ANE_PARITY to python_parity.json to compare embeddings.")
        }

        let embedder: CoreMLEmbedder
        let loadSeconds: Double
        let coldSeconds: Double
        let loadStart = CFAbsoluteTimeGetCurrent()
        do {
            embedder = try await CoreMLEmbedder.load()
        } catch let error as EmbedderError {
            throw XCTSkip("Core ML numeric check skipped: \(error)")
        }
        defer { embedder.release() }
        let afterLoad = CFAbsoluteTimeGetCurrent()
        _ = try embedder.embed(text: "entropy minimization", purpose: .query)
        let afterFirst = CFAbsoluteTimeGetCurrent()
        loadSeconds = afterLoad - loadStart
        coldSeconds = afterFirst - loadStart

        var steady: [Double] = []
        _ = try embedder.embed(text: "entropy minimization", purpose: .query)
        for _ in 0..<5 {
            let started = CFAbsoluteTimeGetCurrent()
            _ = try embedder.embed(text: "entropy minimization", purpose: .query)
            steady.append(CFAbsoluteTimeGetCurrent() - started)
        }
        steady.sort()

        var rows: [[String: Any]] = []
        var tokenFailures: [String] = []
        var vectorFailures: [String] = []
        for sample in file.cases {
            let purpose: EmbeddingPurpose = sample.kind == "query" ? .query : .passage
            let prepared = try embedder.prepareTokens(text: sample.text, purpose: purpose)
            let vector = try embedder.embed(text: sample.text, purpose: purpose)
            let row = compareRow(
                id: sample.id,
                kind: sample.kind,
                swiftTokens: prepared,
                pythonPrepared: sample.preparedText,
                pythonContent: sample.contentTokenIDs,
                pythonInput: sample.inputIDs,
                pythonMask: sample.attentionMask,
                pythonVector: sample.vector,
                swiftVector: vector
            )
            rows.append(row.report)
            if let token = row.tokenFailure { tokenFailures.append(token) }
            if let vector = row.vectorFailure { vectorFailures.append(vector) }
        }

        var storedRows: [[String: Any]] = []
        for sample in file.stored {
            let prepared = try embedder.prepareTokens(text: sample.embedInput, purpose: .passage)
            let vector = try embedder.embed(text: sample.embedInput, purpose: .passage)
            let row = compareRow(
                id: sample.chunkID,
                kind: "stored",
                swiftTokens: prepared,
                pythonPrepared: sample.preparedText,
                pythonContent: sample.contentTokenIDs,
                pythonInput: sample.inputIDs,
                pythonMask: sample.attentionMask,
                pythonVector: sample.pythonVector,
                swiftVector: vector
            )
            var report = row.report
            let versusStored = vectorMetrics(vector, sample.storedVector)
            report["swift_vs_stored_cosine"] = versusStored.cosine
            report["swift_vs_stored_one_minus_cosine"] = versusStored.oneMinus
            report["swift_vs_stored_max_abs"] = versusStored.maxAbs
            report["python_vs_stored_cosine"] = sample.pythonVsStoredCosine
            storedRows.append(report)
            if let token = row.tokenFailure { tokenFailures.append("stored \(token)") }
            if let vector = row.vectorFailure { vectorFailures.append("stored \(vector)") }
        }

        let database = try loadEmbeddingDatabase()
        var rankingRows: [[String: Any]] = []
        let queryCases = Dictionary(uniqueKeysWithValues: file.cases.map { ($0.id, $0) })
        for ranked in file.ranking {
            guard let sample = queryCases[ranked.id] else {
                rankingRows.append(["id": ranked.id, "error": "missing query case"])
                continue
            }
            let swiftVector = try embedder.embed(text: sample.text, purpose: .query)
            let pythonTop = ranked.top10.map(\.chunkID)
            let withPythonVector = topIDs(database: database, query: sample.vector.map(Float.init))
            let withSwiftVector = topIDs(database: database, query: swiftVector)
            rankingRows.append([
                "id": ranked.id,
                "python_top10": pythonTop,
                "swift_vector_top10": withSwiftVector,
                "python_vector_rerank_top10": withPythonVector,
                "swift_overlap": overlapCount(pythonTop, withSwiftVector),
                "python_vector_overlap": overlapCount(pythonTop, withPythonVector),
                "swift_exact_positions": exactPositions(pythonTop, withSwiftVector),
            ])
        }

        let oneMinus = (rows + storedRows).compactMap { $0["one_minus_cosine"] as? Double }
        let maxAbs = (rows + storedRows).compactMap { $0["max_abs"] as? Double }
        let summary: [String: Any] = [
            "cases": rows.count,
            "stored": storedRows.count,
            "token_failures": tokenFailures.count,
            "vector_failures": vectorFailures.count,
            "max_one_minus_cosine": oneMinus.max() ?? -1,
            "mean_one_minus_cosine": oneMinus.isEmpty ? -1 : oneMinus.reduce(0, +) / Double(oneMinus.count),
            "max_abs": maxAbs.max() ?? -1,
            "mean_max_abs": maxAbs.isEmpty ? -1 : maxAbs.reduce(0, +) / Double(maxAbs.count),
            "swift_load_s": loadSeconds,
            "swift_cold_s": coldSeconds,
            "swift_steady_s": steady,
            "swift_steady_median_s": steady[steady.count / 2],
            "python_cold_wall_s": file.timings.pythonColdWallS ?? -1,
            "python_steady_median_s": file.timings.pythonSteadyMedianS ?? -1,
        ]
        try writeReport(
            [
                "summary": summary,
                "cases": rows,
                "stored": storedRows,
                "ranking": rankingRows,
                "token_failures": tokenFailures,
                "vector_failures": vectorFailures,
            ],
            name: "swift_parity.json"
        )

        XCTAssertTrue(tokenFailures.isEmpty, tokenFailures.joined(separator: "\n"))
        XCTAssertTrue(vectorFailures.isEmpty, vectorFailures.joined(separator: "\n"))
        for row in rankingRows {
            let overlap = row["swift_overlap"] as? Int ?? 0
            let sanity = row["python_vector_overlap"] as? Int ?? 0
            XCTAssertEqual(sanity, 10, "re-ranking the Python vector did not reproduce Python top-10 for \(row["id"] ?? "")")
            XCTAssertEqual(overlap, 10, "Swift query vector top-10 diverged for \(row["id"] ?? "")")
        }
    }

    private func extractionDiff(page: Int, pdfKit: String, pypdf: String) -> [String: Any] {
        let kitScalars = Array(pdfKit.unicodeScalars)
        let pyScalars = Array(pypdf.unicodeScalars)
        var index = 0
        let limit = min(kitScalars.count, pyScalars.count)
        while index < limit, kitScalars[index] == pyScalars[index] {
            index += 1
        }
        let kitSnippet = scalarSlice(kitScalars, start: index, length: 48)
        let pySnippet = scalarSlice(pyScalars, start: index, length: 48)
        return [
            "page": page,
            "pdfkit_scalars": kitScalars.count,
            "pypdf_scalars": pyScalars.count,
            "first_mismatch_scalar": index,
            "pdfkit_snippet": kitSnippet,
            "pypdf_snippet": pySnippet,
        ]
    }

    private func scalarSlice(_ scalars: [Unicode.Scalar], start: Int, length: Int) -> String {
        guard start < scalars.count else { return "" }
        let end = min(start + length, scalars.count)
        return String(String.UnicodeScalarView(scalars[start..<end]))
    }

    private func pdfKitSanitizedPages(path: String, limit: Int) -> [String] {
        let url = URL(fileURLWithPath: path)
        guard let document = PDFDocument(url: url) else { return [] }
        var pages: [String] = []
        let count = min(limit, document.pageCount)
        for index in 0..<count {
            let text = document.page(at: index)?.string ?? ""
            pages.append(EmbeddingContract.sanitizePassage(text))
        }
        return pages
    }
}

private struct ParityFile: Decodable {
    var timings: ParityTimings
    var cases: [ParityCase]
    var stored: [StoredParityCase]
    var ranking: [RankedQuery]
    var chunks: ChunkReport
}

private struct ParityTimings: Decodable {
    var pythonColdWallS: Double?
    var pythonSteadyMedianS: Double?

    enum CodingKeys: String, CodingKey {
        case pythonColdWallS = "python_cold_wall_s"
        case pythonSteadyMedianS = "python_steady_median_s"
    }
}

private struct ParityCase: Decodable {
    var id: String
    var kind: String
    var text: String
    var preparedText: String
    var contentTokenIDs: [Int]
    var inputIDs: [Int]
    var attentionMask: [Int]
    var vector: [Double]

    enum CodingKeys: String, CodingKey {
        case id, kind, text, vector
        case preparedText = "prepared_text"
        case contentTokenIDs = "content_token_ids"
        case inputIDs = "input_ids"
        case attentionMask = "attention_mask"
    }
}

private struct StoredParityCase: Decodable {
    var chunkID: String
    var embedInput: String
    var preparedText: String
    var contentTokenIDs: [Int]
    var inputIDs: [Int]
    var attentionMask: [Int]
    var pythonVector: [Double]
    var storedVector: [Double]
    var pythonVsStoredCosine: Double

    enum CodingKeys: String, CodingKey {
        case chunkID = "chunk_id"
        case embedInput = "embed_input"
        case preparedText = "prepared_text"
        case contentTokenIDs = "content_token_ids"
        case inputIDs = "input_ids"
        case attentionMask = "attention_mask"
        case pythonVector = "python_vector"
        case storedVector = "stored_vector"
        case pythonVsStoredCosine = "python_vs_stored_cosine"
    }
}

private struct RankedQuery: Decodable {
    var id: String
    var top10: [RankedHit]
}

private struct RankedHit: Decodable {
    var chunkID: String

    enum CodingKeys: String, CodingKey {
        case chunkID = "chunk_id"
    }
}

private struct ChunkReport: Decodable {
    var pypdfSource: String?
    var error: String?
    var pdfs: [PDFParity]

    enum CodingKeys: String, CodingKey {
        case pypdfSource = "pypdf_source"
        case error, pdfs
    }
}

private struct PDFParity: Decodable {
    var path: String
    var filename: String?
    var title: String?
    var error: String?
    var pypdfVersion: String?
    var pages: [PDFPageText]?
    var chunks: [PDFChunk]?

    enum CodingKeys: String, CodingKey {
        case path, filename, title, error, pages, chunks
        case pypdfVersion = "pypdf_version"
    }
}

private struct PDFPageText: Decodable {
    var sanitized: String
}

private struct PDFChunk: Decodable {
    var page: Int
    var chunkIndex: Int
    var text: String
    var embedText: String

    enum CodingKeys: String, CodingKey {
        case page, text
        case chunkIndex = "chunk_index"
        case embedText = "embed_text"
    }
}

private struct DatabaseChunk {
    var chunkID: String
    var vector: [Float]
}

private struct RowComparison {
    var report: [String: Any]
    var tokenFailure: String?
    var vectorFailure: String?
}

private func loadParityFile() throws -> ParityFile? {
    guard let path = ProcessInfo.processInfo.environment["QUILLORE_ANE_PARITY"], !path.isEmpty else {
        return nil
    }
    let url = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: url.path) else {
        XCTFail("QUILLORE_ANE_PARITY file does not exist: \(path)")
        return nil
    }
    let data = try Data(contentsOf: url)
    return try JSONDecoder().decode(ParityFile.self, from: data)
}

private func writeReport(_ object: [String: Any], name: String) throws {
    let directory = URL(fileURLWithPath: "/Volumes/Data/DevelopProject/Quillore/.build/ane-parity", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: directory.appendingPathComponent(name))
}

private func compareRow(
    id: String,
    kind: String,
    swiftTokens: PreparedEmbeddingTokens,
    pythonPrepared: String,
    pythonContent: [Int],
    pythonInput: [Int],
    pythonMask: [Int],
    pythonVector: [Double],
    swiftVector: [Float]
) -> RowComparison {
    let inputEqual = swiftTokens.inputIDs.map(Int.init) == pythonInput
    let maskEqual = swiftTokens.attentionMask.map(Int.init) == pythonMask
    let contentEqual = swiftTokens.contentTokenIDs == pythonContent
    let textEqual = swiftTokens.preparedText == pythonPrepared
    let metrics = vectorMetrics(swiftVector, pythonVector)
    var tokenFailure: String?
    if !inputEqual || !maskEqual || !contentEqual || !textEqual {
        tokenFailure = "\(id) preparedEqual=\(textEqual) contentEqual=\(contentEqual) inputEqual=\(inputEqual) maskEqual=\(maskEqual) "
            + "firstInput=\(firstMismatch(swiftTokens.inputIDs.map(Int.init), pythonInput))"
    }
    var vectorFailure: String?
    if metrics.oneMinus >= 1e-3 || swiftVector.count != pythonVector.count {
        vectorFailure = "\(id) 1-cosine=\(metrics.oneMinus) maxAbs=\(metrics.maxAbs) dim=\(swiftVector.count)"
    }
    let report: [String: Any] = [
        "id": id,
        "kind": kind,
        "prepared_equal": textEqual,
        "content_equal": contentEqual,
        "input_equal": inputEqual,
        "mask_equal": maskEqual,
        "swift_content_len": swiftTokens.contentTokenIDs.count,
        "python_content_len": pythonContent.count,
        "first_input_mismatch": firstMismatch(swiftTokens.inputIDs.map(Int.init), pythonInput),
        "cosine": metrics.cosine,
        "one_minus_cosine": metrics.oneMinus,
        "max_abs": metrics.maxAbs,
    ]
    return RowComparison(report: report, tokenFailure: tokenFailure, vectorFailure: vectorFailure)
}

private func vectorMetrics(_ swift: [Float], _ python: [Double]) -> (cosine: Double, oneMinus: Double, maxAbs: Double) {
    guard swift.count == python.count, !swift.isEmpty else {
        return (0, 1, .infinity)
    }
    var dot = 0.0
    var left = 0.0
    var right = 0.0
    var maxAbs = 0.0
    for index in swift.indices {
        let a = Double(swift[index])
        let b = python[index]
        dot += a * b
        left += a * a
        right += b * b
        maxAbs = max(maxAbs, abs(a - b))
    }
    let denom = (left * right).squareRoot()
    let cosine = denom > 0 ? dot / denom : 0
    return (cosine, 1 - cosine, maxAbs)
}

private func firstMismatch(_ swift: [Int], _ python: [Int]) -> String {
    if swift.count != python.count {
        return "count \(swift.count) vs \(python.count)"
    }
    for index in swift.indices where swift[index] != python[index] {
        return "index \(index) swift=\(swift[index]) python=\(python[index])"
    }
    return "none"
}

private func loadEmbeddingDatabase() throws -> [DatabaseChunk] {
    let path = "/Volumes/Data/AcademicService/vector_db/papers_embeddings.sqlite"
    var database: OpaquePointer?
    guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        throw EmbedderError.predictionFailed("unable to open embeddings database")
    }
    defer { sqlite3_close(database) }
    var statement: OpaquePointer?
    let sql = "SELECT chunk_id, embedding FROM chunks"
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
        throw EmbedderError.predictionFailed("unable to read embeddings database")
    }
    defer { sqlite3_finalize(statement) }
    var rows: [DatabaseChunk] = []
    while sqlite3_step(statement) == SQLITE_ROW {
        guard let idPointer = sqlite3_column_text(statement, 0) else { continue }
        let chunkID = String(cString: idPointer)
        let byteCount = Int(sqlite3_column_bytes(statement, 1))
        guard let blob = sqlite3_column_blob(statement, 1), byteCount >= MemoryLayout<Float>.size else { continue }
        let count = byteCount / MemoryLayout<Float>.size
        var vector = [Float](repeating: 0, count: count)
        vector.withUnsafeMutableBytes { destination in
            destination.copyMemory(from: UnsafeRawBufferPointer(start: blob, count: count * MemoryLayout<Float>.size))
        }
        rows.append(DatabaseChunk(chunkID: chunkID, vector: vector))
    }
    return rows
}

private func topIDs(database: [DatabaseChunk], query: [Float]) -> [String] {
    var scored: [(id: String, score: Double)] = []
    scored.reserveCapacity(database.count)
    for row in database where row.vector.count == query.count {
        scored.append((row.chunkID, dotDouble(query, row.vector)))
    }
    scored.sort { lhs, rhs in
        if lhs.score != rhs.score {
            return lhs.score > rhs.score
        }
        return lhs.id < rhs.id
    }
    return Array(scored.prefix(10).map(\.id))
}

private func dotDouble(_ left: [Float], _ right: [Float]) -> Double {
    var sum = 0.0
    for index in left.indices {
        sum += Double(left[index]) * Double(right[index])
    }
    return sum
}

private func overlapCount(_ left: [String], _ right: [String]) -> Int {
    Set(left).intersection(right).count
}

private func exactPositions(_ left: [String], _ right: [String]) -> Int {
    zip(left, right).reduce(into: 0) { count, pair in
        if pair.0 == pair.1 { count += 1 }
    }
}

private enum ANEParityFixture {
    struct Sample: Decodable {
        var id: String
        var kind: String
        var text: String
        var preparedText: String
        var inputIDs: [Int]
        var attentionMask: [Int]

        enum CodingKeys: String, CodingKey {
            case id, kind, text
            case preparedText = "prepared_text"
            case inputIDs = "input_ids"
            case attentionMask = "attention_mask"
        }
    }

    /// Token ids from `tokenizers.Tokenizer.encode` plus the left-pad in `ane_mcp_server.encode_query`
    /// and `build_vector_index.get_embedding`. Cases: short query, SFDA, trimmed query, newline query,
    /// Chinese query, two-token passage, punctuation passage, and a passage longer than 128 tokens.
    static let json = #"""
    [{"id":"q01","kind":"query","text":"entropy minimization","prepared_text":"Instruct: Given a web search query, retrieve relevant passages that answer the query\nQuery:entropy minimization","input_ids":[151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,641,1235,25,16246,264,3482,2711,3239,11,17179,9760,46769,429,4226,279,3239,198,2859,25,49150,21187,2022,151643],"attention_mask":[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1]},{"id":"q02","kind":"query","text":"SFDA pseudo labeling for medical image segmentation","prepared_text":"Instruct: Given a web search query, retrieve relevant passages that answer the query\nQuery:SFDA pseudo labeling for medical image segmentation","input_ids":[151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,641,1235,25,16246,264,3482,2711,3239,11,17179,9760,46769,429,4226,279,3239,198,2859,25,28667,6352,34750,54302,369,6457,2168,59752,151643],"attention_mask":[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1]},{"id":"q12","kind":"query","text":"  SFDA  ","prepared_text":"Instruct: Given a web search query, retrieve relevant passages that answer the query\nQuery:SFDA","input_ids":[151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,641,1235,25,16246,264,3482,2711,3239,11,17179,9760,46769,429,4226,279,3239,198,2859,25,28667,6352,151643],"attention_mask":[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1]},{"id":"q13","kind":"query","text":"TENT\nfully test-time adaptation","prepared_text":"Instruct: Given a web search query, retrieve relevant passages that answer the query\nQuery:TENT\nfully test-time adaptation","input_ids":[151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,641,1235,25,16246,264,3482,2711,3239,11,17179,9760,46769,429,4226,279,3239,198,2859,68661,1825,198,3641,1273,7246,33085,151643],"attention_mask":[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1]},{"id":"q14","kind":"query","text":"无源域自适应中的伪标签去噪","prepared_text":"Instruct: Given a web search query, retrieve relevant passages that answer the query\nQuery:无源域自适应中的伪标签去噪","input_ids":[151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,641,1235,25,16246,264,3482,2711,3239,11,17179,9760,46769,429,4226,279,3239,198,2859,25,42192,37984,99390,35926,104117,101047,101624,105151,85336,101793,151643],"attention_mask":[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1]},{"id":"d01","kind":"passage","text":"LoRA","prepared_text":"LoRA","input_ids":[151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,4262,5609,151643],"attention_mask":[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,1,1]},{"id":"d03","kind":"passage","text":"state-of-the-art\nadaptation—TENT’s entropy (≤ 0.1)…「伪标签」","prepared_text":"state-of-the-art adaptation—TENT’s entropy (≤ 0.1)…「伪标签」","input_ids":[151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,151643,2454,8668,10603,37821,33085,2293,51,1825,748,47502,320,144570,220,15,13,16,8,1940,12881,101624,105151,10429,151643],"attention_mask":[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1]},{"id":"d11","kind":"passage","text":"Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. ","prepared_text":"Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime. Source-free domain adaptation updates a deployed model on unlabeled target images without revisiting the source training set. Entropy minimization, pseudo-label denoising, and contrastive alignment are common strategies. TENT adapts batch-norm statistics by minimizing prediction entropy, while SFDA methods such as SHOT and DUET must avoid collapsing to a constant pseudo label. LoRA instead freezes the backbone and trains a low-rank update, which is a different parameter-efficient regime.","input_ids":[3608,12577,7947,33085,8837,264,26075,1614,389,64885,22320,2169,5335,2041,17493,5853,279,2530,4862,738,13,4863,17764,21187,2022,11,34750,6942,3371,78,3791,11,323,12872,533,17189,525,4185,14830,13,350,1825,38632,2576,7162,5279,493,13142,553,76291,19639,47502,11,1393,23463,6352,5413,1741,438,6434,1793,323,47055,1348,1969,5648,71518,311,264,6783,34750,2383,13,6485,5609,4518,93377,279,55427,323,27688,264,3347,3795,1180,2647,11,892,374,264,2155,5733,72816,17484,13,8748,12577,7947,33085,8837,264,26075,1614,389,64885,22320,2169,5335,2041,17493,5853,279,2530,4862,738,13,4863,17764,21187,2022,11,34750,6942,3371,78,3791,11,323],"attention_mask":[1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1]}]
    """#
}
