#if os(macOS)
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
        guard EmbeddingContract.isOnLocalVolume(modelURL) else {
            throw EmbedderError.modelLoadFailed("模型位于网络卷而非本地文件系统，已拒绝加载以避免 mmap SIGBUS：\(modelURL.path)")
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

    public func tokenCount(for text: String) -> Int? {
        lock.lock()
        let tokenizer = self.tokenizer
        lock.unlock()
        guard let tokenizer else {
            return nil
        }
        return EmbeddingTokenization.tokenCount(tokenizer: tokenizer, text: text)
    }

    public func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        let embedding = try rawEmbeddingArray(text: text, purpose: purpose)
        return VectorMath.l2Normalize(Self.float32Values(from: embedding))
    }

    func rawEmbeddingArray(text: String, purpose: EmbeddingPurpose) throws -> MLMultiArray {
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
        return embedding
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
        if array.count != values.count {
            throw EmbedderError.predictionFailed("\(name) length \(array.count) != \(values.count)")
        }
        let shape = array.shape.map(\.intValue)
        let copied = array.withUnsafeMutableBytes { rawBuffer, strides -> Bool in
            guard Self.isContiguous(shape: shape, strides: strides) else {
                return false
            }
            let destination = rawBuffer.bindMemory(to: Int32.self)
            guard destination.count >= values.count else {
                return false
            }
            values.withUnsafeBufferPointer { source in
                if let sourceBase = source.baseAddress, let destinationBase = destination.baseAddress {
                    destinationBase.update(from: sourceBase, count: values.count)
                }
            }
            return true
        }
        if !copied {
            for index in values.indices {
                array[index] = NSNumber(value: values[index])
            }
        }
        return array
    }

    static func float32Values(from array: MLMultiArray) -> [Float] {
        let count = array.count
        guard count > 0 else { return [] }
        let shape = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        let contiguous = isContiguous(shape: shape, strides: strides)

        switch array.dataType {
        case .float16:
            let direct: [Float]? = array.withUnsafeBytes { rawBuffer in
                let elements = rawBuffer.bindMemory(to: UInt16.self)
                if contiguous, elements.count >= count {
                    var result = [Float](repeating: 0, count: count)
                    for index in 0..<count {
                        result[index] = Self.float(fromFloat16Bits: elements[index])
                    }
                    return result
                }
                if shape.count == 2, shape[0] == 1, strides.count == 2 {
                    let step = strides[1]
                    if step >= 0, (count - 1) * step < elements.count {
                        var result = [Float](repeating: 0, count: count)
                        for index in 0..<count {
                            result[index] = Self.float(fromFloat16Bits: elements[index * step])
                        }
                        return result
                    }
                }
                return nil
            }
            if let direct {
                return direct
            }
        case .float32:
            let direct: [Float]? = array.withUnsafeBytes { rawBuffer in
                let elements = rawBuffer.bindMemory(to: Float.self)
                if contiguous, elements.count >= count {
                    return Array(elements.prefix(count))
                }
                if shape.count == 2, shape[0] == 1, strides.count == 2 {
                    let step = strides[1]
                    if step >= 0, (count - 1) * step < elements.count {
                        var result = [Float](repeating: 0, count: count)
                        for index in 0..<count {
                            result[index] = elements[index * step]
                        }
                        return result
                    }
                }
                return nil
            }
            if let direct {
                return direct
            }
        default:
            break
        }
        return (0..<count).map { index in array[index].floatValue }
    }

    /// Decodes IEEE-754 binary16 bits into `Float` so universal `x86_64` builds avoid macOS `Float16` gaps.
    private static func float(fromFloat16Bits bits: UInt16) -> Float {
        let sign = UInt32(bits & 0x8000) << 16
        let exponent = UInt32((bits >> 10) & 0x1F)
        let mantissa = UInt32(bits & 0x03FF)
        if exponent == 0 {
            if mantissa == 0 {
                return Float(bitPattern: sign)
            }
            var normalizedMantissa = mantissa
            var normalizedExponent: UInt32 = 127 - 15 + 1
            while (normalizedMantissa & 0x0400) == 0 {
                normalizedMantissa <<= 1
                normalizedExponent -= 1
            }
            normalizedMantissa &= 0x03FF
            return Float(bitPattern: sign | (normalizedExponent << 23) | (normalizedMantissa << 13))
        }
        if exponent == 0x1F {
            let floatMantissa = mantissa == 0 ? 0 : (mantissa << 13) | 0x0040_0000
            return Float(bitPattern: sign | 0x7F80_0000 | floatMantissa)
        }
        let floatExponent = exponent + (127 - 15)
        return Float(bitPattern: sign | (floatExponent << 23) | (mantissa << 13))
    }

    private static func isContiguous(shape: [Int], strides: [Int]) -> Bool {
        guard shape.count == strides.count else { return false }
        var expectedStride = 1
        for dimension in stride(from: shape.count - 1, through: 0, by: -1) {
            let size = shape[dimension]
            if size > 1 && strides[dimension] != expectedStride {
                return false
            }
            expectedStride *= max(1, size)
        }
        return true
    }
}
#endif
