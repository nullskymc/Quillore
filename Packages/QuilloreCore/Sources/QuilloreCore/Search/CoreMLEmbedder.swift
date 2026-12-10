import CoreML
import Foundation
import Tokenizers

/// On-demand Qwen3-Embedding Core ML runner.
///
/// Load with ``load()``, embed, then call ``release()``. The compiled model and
/// tokenizer are dropped so idle memory goes back to zero. The initializer
/// throws if the model package or the Neural Engine is unavailable.
public final class CoreMLEmbedder: TextEmbedder, @unchecked Sendable {
    public var embedderID: String { EmbeddingContract.embedderID }

    private let lock = NSLock()
    private var model: MLModel?
    private var tokenizer: (any Tokenizer)?

    public static func load(
        modelURL: URL = EmbeddingContract.defaultModelURL,
        tokenizerURL: URL = EmbeddingContract.defaultTokenizerURL
    ) async throws -> CoreMLEmbedder {
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw EmbedderError.modelNotFound(modelURL.path)
        }
        guard FileManager.default.fileExists(atPath: tokenizerURL.path) else {
            throw EmbedderError.tokenizerNotFound(tokenizerURL.path)
        }
        try requireNeuralEngine()

        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        let compiled: MLModel
        do {
            compiled = try MLModel(contentsOf: modelURL, configuration: configuration)
        } catch {
            throw EmbedderError.modelLoadFailed(error.localizedDescription)
        }

        let tokenizer: any Tokenizer
        do {
            tokenizer = try await QwenTokenizerFactory.load(from: tokenizerURL)
        } catch let error as EmbedderError {
            throw error
        } catch {
            throw EmbedderError.tokenizerLoadFailed(error.localizedDescription)
        }

        return CoreMLEmbedder(model: compiled, tokenizer: tokenizer)
    }

    private init(model: MLModel, tokenizer: any Tokenizer) {
        self.model = model
        self.tokenizer = tokenizer
    }

    public func release() {
        lock.lock()
        model = nil
        tokenizer = nil
        lock.unlock()
    }

    deinit {
        model = nil
        tokenizer = nil
    }

    /// Token ids and mask for `text`, using the same preparation as ``embed(text:purpose:)``.
    func prepareTokens(text: String, purpose: EmbeddingPurpose) throws -> PreparedEmbeddingTokens {
        lock.lock()
        let tokenizer = self.tokenizer
        lock.unlock()
        guard let tokenizer else {
            throw EmbedderError.released
        }
        return EmbeddingTokenization.prepare(tokenizer: tokenizer, text: text, purpose: purpose)
    }

    public func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        lock.lock()
        let model = self.model
        let tokenizer = self.tokenizer
        lock.unlock()
        guard let model, let tokenizer else {
            throw EmbedderError.released
        }

        let prepared = EmbeddingTokenization.prepare(tokenizer: tokenizer, text: text, purpose: purpose)
        let inputIDs = prepared.inputIDs
        let attentionMask = prepared.attentionMask

        let inputArray = try multiArray(inputIDs, name: "input_ids")
        let maskArray = try multiArray(attentionMask, name: "attention_mask")
        let features = try MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: inputArray),
            "attention_mask": MLFeatureValue(multiArray: maskArray),
        ])

        let output: MLFeatureProvider
        do {
            output = try model.prediction(from: features)
        } catch {
            throw EmbedderError.predictionFailed(error.localizedDescription)
        }

        let embedding = output.featureValue(for: "embedding")?.multiArrayValue
            ?? output.featureNames.sorted().compactMap { output.featureValue(for: $0)?.multiArrayValue }.first
        guard let embedding else {
            throw EmbedderError.predictionFailed("Model returned no embedding.")
        }
        return VectorMath.l2Normalize(float32Values(from: embedding))
    }

    private static func requireNeuralEngine() throws {
        let devices = MLComputeDevice.allComputeDevices
        let available = devices.contains { device in
            if case .neuralEngine = device {
                return true
            }
            return false
        }
        if !available {
            throw EmbedderError.neuralEngineUnavailable("MLComputeDevice lists no Neural Engine.")
        }
    }

    private func multiArray(_ values: [Int32], name: String) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [1, NSNumber(value: EmbeddingContract.sequenceLength)], dataType: .int32)
        for index in values.indices {
            array[index] = NSNumber(value: values[index])
        }
        if array.count != values.count {
            throw EmbedderError.predictionFailed("\(name) length \(array.count) != \(values.count)")
        }
        return array
    }

    private func float32Values(from array: MLMultiArray) -> [Float] {
        (0..<array.count).map { index in array[index].floatValue }
    }
}
