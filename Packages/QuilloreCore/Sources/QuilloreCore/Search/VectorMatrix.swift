import Accelerate
import Foundation
import GRDB

public struct ScoredChunkID: Equatable, Sendable {
    public var chunkID: String
    public var itemKey: String
    public var score: Float

    public init(chunkID: String, itemKey: String, score: Float) {
        self.chunkID = chunkID
        self.itemKey = itemKey
        self.score = score
    }
}

/// Contiguous row-major embedding matrix for Accelerate-backed similarity search.
///
/// Stores only chunk identifiers, item keys, and packed Float32 vectors — never
/// `text_content` — so the full library can stay compact in memory while passage
/// text is hydrated lazily only for final top hits.
public struct VectorMatrix: Sendable {
    public let rowCount: Int
    public let dimension: Int
    public let chunkIDs: [String]
    public let itemKeys: [String]
    public let storage: [Float]

    public var isEmpty: Bool {
        rowCount == 0
    }

    public init(
        chunkIDs: [String],
        itemKeys: [String],
        dimension: Int,
        storage: [Float]
    ) throws {
        guard dimension > 0 else {
            throw SearchError.dimensionMismatch(expected: EmbeddingContract.vectorDimension, actual: dimension)
        }
        guard chunkIDs.count == itemKeys.count else {
            throw SearchError.dimensionMismatch(expected: chunkIDs.count, actual: itemKeys.count)
        }
        let expectedFloats = chunkIDs.count * dimension
        guard storage.count == expectedFloats else {
            throw SearchError.dimensionMismatch(expected: expectedFloats, actual: storage.count)
        }
        self.rowCount = chunkIDs.count
        self.dimension = dimension
        self.chunkIDs = chunkIDs
        self.itemKeys = itemKeys
        self.storage = storage
    }

    public static func empty(dimension: Int = EmbeddingContract.vectorDimension) throws -> VectorMatrix {
        try VectorMatrix(chunkIDs: [], itemKeys: [], dimension: dimension, storage: [])
    }

    /// Loads chunk embeddings from SQLite without touching `text_content`.
    public static func load(
        from database: Database,
        itemKeys: Set<String>? = nil,
        dimension: Int = EmbeddingContract.vectorDimension
    ) throws -> VectorMatrix {
        guard dimension > 0 else {
            throw SearchError.dimensionMismatch(expected: EmbeddingContract.vectorDimension, actual: dimension)
        }
        if let itemKeys, itemKeys.isEmpty {
            return try .empty(dimension: dimension)
        }

        let expectedBytes = dimension * MemoryLayout<Float>.size
        var loadedChunkIDs: [String] = []
        var loadedItemKeys: [String] = []
        var storage: [Float] = []

        func appendRow(_ row: Row) throws {
            let chunkID: String = row["chunk_id"]
            let itemKey: String = row["item_key"]
            let data: Data = row["embedding"]
            guard data.count == expectedBytes else {
                let actual: Int
                if data.count % MemoryLayout<Float>.size == 0 {
                    actual = data.count / MemoryLayout<Float>.size
                } else {
                    actual = data.count
                }
                throw SearchError.dimensionMismatch(expected: dimension, actual: actual)
            }
            loadedChunkIDs.append(chunkID)
            loadedItemKeys.append(itemKey)
            let offset = storage.count
            storage.append(contentsOf: repeatElement(0, count: dimension))
            storage.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                let destination = UnsafeMutableRawBufferPointer(
                    start: base.advanced(by: offset),
                    count: expectedBytes
                )
                _ = data.copyBytes(to: destination)
            }
        }

        if let itemKeys {
            let sortedKeys = itemKeys.sorted()
            let batchSize = 500
            var index = 0
            while index < sortedKeys.count {
                let end = min(index + batchSize, sortedKeys.count)
                let batch = Array(sortedKeys[index..<end])
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
                let cursor = try Row.fetchCursor(
                    database,
                    sql: """
                    SELECT chunk_id, item_key, embedding
                    FROM chunks
                    WHERE item_key IN (\(placeholders))
                    ORDER BY rowid
                    """,
                    arguments: StatementArguments(batch)
                )
                while let row = try cursor.next() {
                    try appendRow(row)
                }
                index = end
            }
        } else {
            let count = try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM chunks") ?? 0
            if count == 0 {
                return try .empty(dimension: dimension)
            }
            loadedChunkIDs.reserveCapacity(count)
            loadedItemKeys.reserveCapacity(count)
            storage.reserveCapacity(count * dimension)
            let cursor = try Row.fetchCursor(
                database,
                sql: "SELECT chunk_id, item_key, embedding FROM chunks ORDER BY rowid"
            )
            while let row = try cursor.next() {
                try appendRow(row)
            }
        }

        return try VectorMatrix(
            chunkIDs: loadedChunkIDs,
            itemKeys: loadedItemKeys,
            dimension: dimension,
            storage: storage
        )
    }

    /// Returns true if the matrix contains at least one chunk belonging to `allowedItemKeys` (or any chunk when nil).
    public func containsAnyChunk(in allowedItemKeys: Set<String>?) -> Bool {
        guard rowCount > 0 else { return false }
        guard let allowedItemKeys else { return true }
        guard !allowedItemKeys.isEmpty else { return false }
        return itemKeys.contains { allowedItemKeys.contains($0) }
    }

    /// Computes dot-product similarities against `query` using Accelerate (`vDSP_mmul` for full dimension)
    /// and returns up to `limit` highest-scoring chunks.
    public func topChunks(
        query: [Float],
        allowedItemKeys: Set<String>? = nil,
        limit: Int = 200,
        activeDimension: Int? = nil
    ) throws -> [ScoredChunkID] {
        guard query.count == dimension else {
            throw SearchError.dimensionMismatch(expected: dimension, actual: query.count)
        }
        let effectiveDimension = activeDimension ?? dimension
        guard effectiveDimension > 0, effectiveDimension <= dimension else {
            throw SearchError.dimensionMismatch(expected: dimension, actual: effectiveDimension)
        }
        guard rowCount > 0, limit > 0 else { return [] }
        if let allowedItemKeys, allowedItemKeys.isEmpty {
            return []
        }

        if effectiveDimension == dimension {
            var scores = [Float](repeating: 0, count: rowCount)
            storage.withUnsafeBufferPointer { matrixBuffer in
                query.withUnsafeBufferPointer { queryBuffer in
                    scores.withUnsafeMutableBufferPointer { scoreBuffer in
                        guard let matrixPtr = matrixBuffer.baseAddress,
                              let queryPtr = queryBuffer.baseAddress,
                              let scorePtr = scoreBuffer.baseAddress else {
                            return
                        }
                        vDSP_mmul(
                            matrixPtr,
                            1,
                            queryPtr,
                            1,
                            scorePtr,
                            1,
                            vDSP_Length(rowCount),
                            1,
                            vDSP_Length(dimension)
                        )
                    }
                }
            }
            return selectTop(scores: scores, allowedItemKeys: allowedItemKeys, limit: limit)
        } else {
            // Matryoshka prefix path: rows in `storage` are strided by `dimension`,
            // so compute prefix dot products over `0..<effectiveDimension` per eligible row.
            var heap = TopKMinHeap(capacity: limit)
            storage.withUnsafeBufferPointer { matrixBuffer in
                query.withUnsafeBufferPointer { queryBuffer in
                    guard let matrixPtr = matrixBuffer.baseAddress,
                          let queryPtr = queryBuffer.baseAddress else {
                        return
                    }
                    let length = vDSP_Length(effectiveDimension)
                    for row in 0..<rowCount {
                        let itemKey = itemKeys[row]
                        if let allowedItemKeys, !allowedItemKeys.contains(itemKey) {
                            continue
                        }
                        var dot: Float = 0
                        vDSP_dotpr(
                            matrixPtr.advanced(by: row * dimension),
                            1,
                            queryPtr,
                            1,
                            &dot,
                            length
                        )
                        let sanitized = dot.isNaN ? -Float.infinity : dot
                        heap.insert(ScoredChunkID(chunkID: chunkIDs[row], itemKey: itemKey, score: sanitized))
                    }
                }
            }
            return heap.sortedDescending()
        }
    }

    private func selectTop(
        scores: [Float],
        allowedItemKeys: Set<String>?,
        limit: Int
    ) -> [ScoredChunkID] {
        var heap = TopKMinHeap(capacity: limit)
        for row in 0..<rowCount {
            let itemKey = itemKeys[row]
            if let allowedItemKeys, !allowedItemKeys.contains(itemKey) {
                continue
            }
            let raw = scores[row]
            let sanitized = raw.isNaN ? -Float.infinity : raw
            heap.insert(ScoredChunkID(chunkID: chunkIDs[row], itemKey: itemKey, score: sanitized))
        }
        return heap.sortedDescending()
    }
}

/// Fixed-capacity min-heap keeping the best `capacity` scored chunks.
/// "Better" means higher `score`, breaking ties by lexicographically smaller `chunkID`.
private struct TopKMinHeap {
    private let capacity: Int
    private var storage: [ScoredChunkID] = []

    init(capacity: Int) {
        self.capacity = capacity
        self.storage.reserveCapacity(min(capacity, 1024))
    }

    mutating func insert(_ candidate: ScoredChunkID) {
        guard capacity > 0 else { return }
        if storage.count < capacity {
            storage.append(candidate)
            siftUp(storage.count - 1)
        } else if Self.isBetter(candidate, than: storage[0]) {
            storage[0] = candidate
            siftDown(0)
        }
    }

    func sortedDescending() -> [ScoredChunkID] {
        storage.sorted(by: Self.isBetter)
    }

    private static func isBetter(_ lhs: ScoredChunkID, than rhs: ScoredChunkID) -> Bool {
        if lhs.score != rhs.score {
            return lhs.score > rhs.score
        }
        return lhs.chunkID < rhs.chunkID
    }

    private mutating func siftUp(_ startIndex: Int) {
        var child = startIndex
        while child > 0 {
            let parent = (child - 1) / 2
            // Min-heap root holds the WORST element so it can be evicted in O(log k).
            if Self.isBetter(storage[parent], than: storage[child]) {
                storage.swapAt(parent, child)
                child = parent
            } else {
                break
            }
        }
    }

    private mutating func siftDown(_ startIndex: Int) {
        var parent = startIndex
        let count = storage.count
        while true {
            let left = parent * 2 + 1
            let right = left + 1
            var worst = parent
            if left < count, Self.isBetter(storage[worst], than: storage[left]) {
                worst = left
            }
            if right < count, Self.isBetter(storage[worst], than: storage[right]) {
                worst = right
            }
            if worst == parent {
                break
            }
            storage.swapAt(parent, worst)
            parent = worst
        }
    }
}
