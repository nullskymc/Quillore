import Accelerate
import Foundation

public enum VectorMath {
    public static func l2Norm(_ vector: [Float]) -> Float {
        guard !vector.isEmpty else { return 0 }
        var sum: Float = 0
        vector.withUnsafeBufferPointer { buffer in
            vDSP_svesq(buffer.baseAddress!, 1, &sum, vDSP_Length(buffer.count))
        }
        return sqrt(sum)
    }

    public static func l2Normalize(_ vector: [Float]) -> [Float] {
        let norm = l2Norm(vector)
        guard norm > 0 else {
            guard !vector.isEmpty else { return vector }
            var basis = [Float](repeating: 0, count: vector.count)
            basis[0] = 1
            return basis
        }
        var scale = 1 / norm
        var result = [Float](repeating: 0, count: vector.count)
        vector.withUnsafeBufferPointer { source in
            result.withUnsafeMutableBufferPointer { destination in
                vDSP_vsmul(source.baseAddress!, 1, &scale, destination.baseAddress!, 1, vDSP_Length(vector.count))
            }
        }
        return result
    }

    /// Dot product. For L2-normalized vectors this is cosine similarity.
    public static func dot(_ lhs: [Float], _ rhs: [Float]) -> Float {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 0 }
        var result: Float = 0
        lhs.withUnsafeBufferPointer { left in
            rhs.withUnsafeBufferPointer { right in
                vDSP_dotpr(left.baseAddress!, 1, right.baseAddress!, 1, &result, vDSP_Length(lhs.count))
            }
        }
        return result
    }

    public static func float32Data(_ vector: [Float]) -> Data {
        var copy = vector
        return Data(bytes: &copy, count: copy.count * MemoryLayout<Float>.size)
    }

    public static func floats(from data: Data) -> [Float] {
        let count = data.count / MemoryLayout<Float>.size
        guard count > 0 else { return [] }
        var vector = [Float](repeating: 0, count: count)
        _ = vector.withUnsafeMutableBytes { buffer in
            data.copyBytes(to: buffer)
        }
        return vector
    }
}
