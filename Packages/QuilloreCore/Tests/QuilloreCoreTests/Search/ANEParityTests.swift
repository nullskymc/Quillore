import CoreML
import Foundation
import XCTest
@testable import QuilloreCore

final class ANEParityTests: XCTestCase {
    func testEmbeddingContractV2Constants() {
        XCTAssertEqual(EmbeddingContract.embedderID, "qwen3-embedding-0.6b-s128-int8-v2")
        XCTAssertEqual(EmbeddingContract.sequenceLength, 128)
        XCTAssertEqual(EmbeddingContract.padTokenID, 151643)
        XCTAssertEqual(EmbeddingContract.eosTokenID, 151643)
        XCTAssertEqual(
            EmbeddingContract.defaultQueryPrefix,
            "Instruct: Given a web search query, retrieve relevant passages that answer the query\nQuery:"
        )
        XCTAssertEqual(
            EmbeddingContract.academicQueryPrefix,
            "Instruct: Given an academic research query, retrieve relevant passages from scientific papers that answer the query\nQuery:"
        )
        XCTAssertEqual(EmbeddingContract.queryPrefix, EmbeddingContract.academicQueryPrefix)
    }

    func testTokenizerPreservesEOSAndLeftPadding() async throws {
        let tokenizerURL = EmbeddingContract.defaultTokenizerURL
        guard FileManager.default.fileExists(atPath: tokenizerURL.path) else {
            throw XCTSkip("tokenizer.json is not available at \(tokenizerURL.path)")
        }
        let tokenizer = try await EmbeddingTokenizer.load(tokenizerURL: tokenizerURL)

        let longPassage = String(
            repeating: "Source-free domain adaptation updates a deployed model on unlabeled target images using entropy minimization and pseudo-label denoising. ",
            count: 20
        )
        XCTAssertGreaterThan(tokenizer.tokenCount(for: longPassage), EmbeddingContract.sequenceLength)

        let cases: [(id: String, text: String, purpose: EmbeddingPurpose)] = [
            ("short_query", "entropy minimization", .query),
            ("zh_query", "无源域自适应中的伪标签去噪", .query),
            ("short_passage", "LoRA", .passage),
            ("empty_passage", "   \n\t  ", .passage),
            ("punctuation_passage", "state-of-the-art\nadaptation—TENT’s entropy (≤ 0.1)…「伪标签」", .passage),
            ("over_128_passage", longPassage, .passage),
            ("over_128_query", longPassage, .query),
        ]

        for sample in cases {
            let prepared = tokenizer.prepare(text: sample.text, purpose: sample.purpose)
            XCTAssertEqual(prepared.inputIDs.count, EmbeddingContract.sequenceLength, sample.id)
            XCTAssertEqual(prepared.attentionMask.count, EmbeddingContract.sequenceLength, sample.id)
            XCTAssertEqual(
                prepared.inputIDs.last,
                Int32(EmbeddingContract.eosTokenID),
                "\(sample.id): EOS must always occupy the final position (index 127)"
            )
            XCTAssertEqual(
                prepared.contentTokenIDs.last,
                EmbeddingContract.eosTokenID,
                "\(sample.id): contentTokenIDs must end with EOS"
            )
            XCTAssertLessThanOrEqual(prepared.contentTokenIDs.count, EmbeddingContract.sequenceLength, sample.id)
            XCTAssertEqual(prepared.attentionMask.last, 1, sample.id)

            let padLength = EmbeddingContract.sequenceLength - prepared.contentTokenIDs.count
            for index in 0..<padLength {
                XCTAssertEqual(prepared.inputIDs[index], Int32(EmbeddingContract.padTokenID), "\(sample.id) pad[\(index)]")
                XCTAssertEqual(prepared.attentionMask[index], 0, "\(sample.id) mask[\(index)]")
            }
            for index in padLength..<EmbeddingContract.sequenceLength {
                XCTAssertEqual(prepared.attentionMask[index], 1, "\(sample.id) active mask[\(index)]")
            }

            if sample.purpose == .query {
                XCTAssertTrue(
                    prepared.preparedText.hasPrefix(EmbeddingContract.academicQueryPrefix),
                    "\(sample.id): query should use academicQueryPrefix"
                )
            }
        }
    }

    func testFloat32ValuesDirectPointerMatchesSubscript() throws {
        // Float16 [1, 1024] — matches the real Core ML Qwen3 model output type.
        let float16Array = try MLMultiArray(shape: [1, 1024], dataType: .float16)
        for index in 0..<1024 {
            float16Array[index] = NSNumber(value: sin(Float(index) * 0.03125) * 3.5)
        }
        float16Array[0] = NSNumber(value: Float(0.0))
        float16Array[1] = NSNumber(value: -Float(0.0))
        float16Array[2] = NSNumber(value: Float(1e-5))
        float16Array[3] = NSNumber(value: -Float(3.2e-5))
        let direct16 = CoreMLEmbedder.float32Values(from: float16Array)
        let subscript16 = (0..<float16Array.count).map { float16Array[$0].floatValue }
        XCTAssertEqual(direct16.count, 1024)
        for index in 0..<1024 {
            XCTAssertEqual(direct16[index], subscript16[index], accuracy: 1e-5, "float16 mismatch at \(index)")
        }

        // Float32 [1, 1024]
        let float32Array = try MLMultiArray(shape: [1, 1024], dataType: .float32)
        for index in 0..<1024 {
            float32Array[index] = NSNumber(value: cos(Float(index) * 0.05) * 7.25)
        }
        let direct32 = CoreMLEmbedder.float32Values(from: float32Array)
        let subscript32 = (0..<float32Array.count).map { float32Array[$0].floatValue }
        XCTAssertEqual(direct32.count, 1024)
        for index in 0..<1024 {
            XCTAssertEqual(direct32[index], subscript32[index], accuracy: 1e-6, "float32 mismatch at \(index)")
        }

        // Fallback data type (.double)
        let doubleArray = try MLMultiArray(shape: [1, 16], dataType: .double)
        for index in 0..<16 {
            doubleArray[index] = NSNumber(value: Double(index) * 0.25 - 2.0)
        }
        let fallback = CoreMLEmbedder.float32Values(from: doubleArray)
        let expected = (0..<16).map { doubleArray[$0].floatValue }
        XCTAssertEqual(fallback, expected)
    }

    func testCoreMLFloat16DirectPointerMatchesSubscriptWhenModelPresent() async throws {
        let embedder: CoreMLEmbedder
        do {
            embedder = try await CoreMLEmbedder.load()
        } catch let error as EmbedderError {
            throw XCTSkip("Core ML numeric check skipped: \(error)")
        }
        defer { embedder.release() }

        XCTAssertEqual(embedder.embedderID, "qwen3-embedding-0.6b-s128-int8-v2")
        let count = embedder.tokenCount(for: "entropy minimization for source-free domain adaptation")
        XCTAssertNotNil(count)
        XCTAssertGreaterThan(count ?? 0, 3)

        let longPassage = String(
            repeating: "Test-time adaptation minimizes prediction entropy over unlabeled target batches without source data. ",
            count: 20
        )
        let prepared = try embedder.prepareTokens(text: longPassage, purpose: .passage)
        XCTAssertEqual(prepared.inputIDs.count, EmbeddingContract.sequenceLength)
        XCTAssertEqual(prepared.inputIDs.last, Int32(EmbeddingContract.eosTokenID))
        XCTAssertEqual(prepared.attentionMask.last, 1)

        let rawOutput = try embedder.rawEmbeddingArray(text: "entropy minimization", purpose: .query)
        XCTAssertEqual(rawOutput.count, EmbeddingContract.vectorDimension)
        let direct = CoreMLEmbedder.float32Values(from: rawOutput)
        let subscripted = (0..<rawOutput.count).map { rawOutput[$0].floatValue }
        XCTAssertEqual(direct.count, EmbeddingContract.vectorDimension)
        for index in direct.indices {
            XCTAssertEqual(direct[index], subscripted[index], accuracy: 1e-5, "Core ML output mismatch at \(index)")
        }

        let normalized = try embedder.embed(text: "entropy minimization", purpose: .query)
        XCTAssertEqual(normalized.count, EmbeddingContract.vectorDimension)
        XCTAssertEqual(VectorMath.l2Norm(normalized), 1.0, accuracy: 1e-3)

        embedder.release()
        XCTAssertNil(embedder.tokenCount(for: "released"))
    }
}
