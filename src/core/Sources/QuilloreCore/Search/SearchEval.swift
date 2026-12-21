#if os(macOS)
import Foundation
import GRDB

public enum SearchEvalError: Error, Equatable, Sendable, CustomStringConvertible {
    case fileNotFound(String)
    case emptyQueries
    case invalidJSONL(line: Int, reason: String)
    case invalidModes(String)
    case missingEmbedder

    public var description: String {
        switch self {
        case .fileNotFound(let path):
            return "Eval queries file not found: \(path)"
        case .emptyQueries:
            return "Eval queries file contains no queries."
        case .invalidJSONL(let line, let reason):
            return "Invalid eval query JSONL at line \(line): \(reason)"
        case .invalidModes(let spec):
            return "Invalid eval modes: \(spec). Expected comma-separated values from hybrid, semantic, lexical."
        case .missingEmbedder:
            return "An embedder is required for semantic or hybrid evaluation."
        }
    }
}

public struct EvalQuery: Codable, Equatable, Sendable {
    public var id: String
    public var query: String
    public var category: String
    public var lang: String
    public var relevant: [String]
    public var collection: String?
    public var tag: String?
    public var year: String?

    public init(
        id: String,
        query: String,
        category: String,
        lang: String,
        relevant: [String],
        collection: String? = nil,
        tag: String? = nil,
        year: String? = nil
    ) {
        self.id = id
        self.query = query
        self.category = category
        self.lang = lang
        self.relevant = relevant
        self.collection = collection
        self.tag = tag
        self.year = year
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case query
        case category
        case lang
        case relevant
        case collection
        case tag
        case year
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        query = try container.decode(String.self, forKey: .query)
        category = try container.decode(String.self, forKey: .category)
        lang = try container.decode(String.self, forKey: .lang)
        relevant = try container.decode([String].self, forKey: .relevant)
        collection = try container.decodeIfPresent(String.self, forKey: .collection)
        tag = try container.decodeIfPresent(String.self, forKey: .tag)
        if let yearString = try? container.decodeIfPresent(String.self, forKey: .year) {
            year = yearString
        } else if let yearInt = try? container.decodeIfPresent(Int.self, forKey: .year) {
            year = String(yearInt)
        } else {
            year = nil
        }
    }
}

public struct EvalQueryResult: Codable, Equatable, Sendable {
    public var id: String
    public var query: String
    public var category: String
    public var lang: String
    public var relevant: [String]
    public var returned: [String]
    public var firstRelevantRank: Int?
    public var recallAt5: Double
    public var recallAt10: Double
    public var mrrAt10: Double
    public var ndcgAt10: Double
    public var tookMs: Double
    public var top1LexicalScore: Double?
    public var top1DenseScore: Double?

    public init(
        id: String,
        query: String,
        category: String,
        lang: String,
        relevant: [String],
        returned: [String],
        firstRelevantRank: Int?,
        recallAt5: Double,
        recallAt10: Double,
        mrrAt10: Double,
        ndcgAt10: Double,
        tookMs: Double,
        top1LexicalScore: Double?,
        top1DenseScore: Double?
    ) {
        self.id = id
        self.query = query
        self.category = category
        self.lang = lang
        self.relevant = relevant
        self.returned = returned
        self.firstRelevantRank = firstRelevantRank
        self.recallAt5 = recallAt5
        self.recallAt10 = recallAt10
        self.mrrAt10 = mrrAt10
        self.ndcgAt10 = ndcgAt10
        self.tookMs = tookMs
        self.top1LexicalScore = top1LexicalScore
        self.top1DenseScore = top1DenseScore
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case query
        case category
        case lang
        case relevant
        case returned
        case firstRelevantRank = "first_relevant_rank"
        case recallAt5 = "recall_at_5"
        case recallAt10 = "recall_at_10"
        case mrrAt10 = "mrr_at_10"
        case ndcgAt10 = "ndcg_at_10"
        case tookMs = "took_ms"
        case top1LexicalScore = "top1_lexical_score"
        case top1DenseScore = "top1_dense_score"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(query, forKey: .query)
        try container.encode(category, forKey: .category)
        try container.encode(lang, forKey: .lang)
        try container.encode(relevant, forKey: .relevant)
        try container.encode(returned, forKey: .returned)
        try container.encode(firstRelevantRank, forKey: .firstRelevantRank)
        try container.encode(recallAt5, forKey: .recallAt5)
        try container.encode(recallAt10, forKey: .recallAt10)
        try container.encode(mrrAt10, forKey: .mrrAt10)
        try container.encode(ndcgAt10, forKey: .ndcgAt10)
        try container.encode(tookMs, forKey: .tookMs)
        try container.encode(top1LexicalScore, forKey: .top1LexicalScore)
        try container.encode(top1DenseScore, forKey: .top1DenseScore)
    }
}

public struct EvalMetricsSummary: Codable, Equatable, Sendable {
    public var queryCount: Int
    public var recallAt5: Double
    public var recallAt10: Double
    public var mrrAt10: Double
    public var ndcgAt10: Double
    public var latencyP50Ms: Double
    public var latencyP95Ms: Double
    public var meanLatencyMs: Double

    public init(
        queryCount: Int,
        recallAt5: Double,
        recallAt10: Double,
        mrrAt10: Double,
        ndcgAt10: Double,
        latencyP50Ms: Double,
        latencyP95Ms: Double,
        meanLatencyMs: Double
    ) {
        self.queryCount = queryCount
        self.recallAt5 = recallAt5
        self.recallAt10 = recallAt10
        self.mrrAt10 = mrrAt10
        self.ndcgAt10 = ndcgAt10
        self.latencyP50Ms = latencyP50Ms
        self.latencyP95Ms = latencyP95Ms
        self.meanLatencyMs = meanLatencyMs
    }

    private enum CodingKeys: String, CodingKey {
        case queryCount = "query_count"
        case recallAt5 = "recall_at_5"
        case recallAt10 = "recall_at_10"
        case mrrAt10 = "mrr_at_10"
        case ndcgAt10 = "ndcg_at_10"
        case latencyP50Ms = "latency_p50_ms"
        case latencyP95Ms = "latency_p95_ms"
        case meanLatencyMs = "mean_latency_ms"
    }
}

public struct EvalModeReport: Codable, Equatable, Sendable {
    public var mode: String
    public var overall: EvalMetricsSummary
    public var byCategory: [String: EvalMetricsSummary]
    public var byLang: [String: EvalMetricsSummary]
    public var queries: [EvalQueryResult]

    public init(
        mode: String,
        overall: EvalMetricsSummary,
        byCategory: [String: EvalMetricsSummary],
        byLang: [String: EvalMetricsSummary],
        queries: [EvalQueryResult]
    ) {
        self.mode = mode
        self.overall = overall
        self.byCategory = byCategory
        self.byLang = byLang
        self.queries = queries
    }

    private enum CodingKeys: String, CodingKey {
        case mode
        case overall
        case byCategory = "by_category"
        case byLang = "by_lang"
        case queries
    }
}

public struct EvalReport: Codable, Equatable, Sendable {
    public var timestamp: String
    public var vaultPath: String
    public var queriesPath: String?
    public var queryCount: Int
    public var top: Int
    public var modes: [String: EvalModeReport]

    public init(
        timestamp: String,
        vaultPath: String,
        queriesPath: String?,
        queryCount: Int,
        top: Int,
        modes: [String: EvalModeReport]
    ) {
        self.timestamp = timestamp
        self.vaultPath = vaultPath
        self.queriesPath = queriesPath
        self.queryCount = queryCount
        self.top = top
        self.modes = modes
    }

    private enum CodingKeys: String, CodingKey {
        case timestamp
        case vaultPath = "vault_path"
        case queriesPath = "queries_path"
        case queryCount = "query_count"
        case top
        case modes
    }
}

public enum SearchEval {
    public static func parseModes(_ spec: String) throws -> [SearchMode] {
        let parts = spec
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else {
            throw SearchEvalError.invalidModes(spec)
        }
        var seen = Set<SearchMode>()
        var result: [SearchMode] = []
        for part in parts {
            guard let mode = SearchMode(rawValue: part) else {
                throw SearchEvalError.invalidModes(spec)
            }
            if seen.insert(mode).inserted {
                result.append(mode)
            }
        }
        return result
    }

    public static func loadQueries(from url: URL) throws -> [EvalQuery] {
        let path = url.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else {
            throw SearchEvalError.fileNotFound(path)
        }
        let data = try Data(contentsOf: url)
        return try parseQueries(from: data)
    }

    public static func parseQueries(from data: Data) throws -> [EvalQuery] {
        guard let text = String(data: data, encoding: .utf8) else {
            throw SearchEvalError.invalidJSONL(line: 1, reason: "file is not valid UTF-8")
        }
        let decoder = JSONDecoder()
        var queries: [EvalQuery] = []
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for (index, rawLine) in lines.enumerated() {
            let lineNumber = index + 1
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                continue
            }
            let item: EvalQuery
            do {
                item = try decoder.decode(EvalQuery.self, from: Data(trimmed.utf8))
            } catch {
                throw SearchEvalError.invalidJSONL(line: lineNumber, reason: error.localizedDescription)
            }
            if item.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw SearchEvalError.invalidJSONL(line: lineNumber, reason: "id must not be empty")
            }
            if item.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw SearchEvalError.invalidJSONL(line: lineNumber, reason: "query must not be empty")
            }
            if item.relevant.isEmpty {
                throw SearchEvalError.invalidJSONL(line: lineNumber, reason: "relevant must contain at least one item_key")
            }
            queries.append(item)
        }
        if queries.isEmpty {
            throw SearchEvalError.emptyQueries
        }
        return queries
    }

    /// Binary Recall@K over unique item keys.
    public static func recall(returned: [String], relevant: Set<String>, at k: Int) -> Double {
        guard k > 0, !relevant.isEmpty else { return 0.0 }
        let topK = Set(returned.prefix(k))
        let hits = topK.intersection(relevant).count
        return Double(hits) / Double(relevant.count)
    }

    /// 1-based rank of the first relevant item within the top `k` returned items, or nil.
    public static func firstRelevantRank(returned: [String], relevant: Set<String>, within k: Int = 10) -> Int? {
        guard k > 0, !relevant.isEmpty else { return nil }
        for (index, key) in returned.prefix(k).enumerated() {
            if relevant.contains(key) {
                return index + 1
            }
        }
        return nil
    }

    /// Binary MRR@K.
    public static func mrr(returned: [String], relevant: Set<String>, at k: Int = 10) -> Double {
        guard let rank = firstRelevantRank(returned: returned, relevant: relevant, within: k) else {
            return 0.0
        }
        return 1.0 / Double(rank)
    }

    /// Binary nDCG@K with standard `1 / log2(rank + 1)` discount.
    public static func ndcg(returned: [String], relevant: Set<String>, at k: Int = 10) -> Double {
        guard k > 0, !relevant.isEmpty else { return 0.0 }
        let idealCount = min(k, relevant.count)
        var idcg = 0.0
        for rank in 1...idealCount {
            idcg += 1.0 / log2(Double(rank + 1))
        }
        guard idcg > 0 else { return 0.0 }

        var dcg = 0.0
        var seen = Set<String>()
        for (index, key) in returned.prefix(k).enumerated() {
            if relevant.contains(key), seen.insert(key).inserted {
                let rank = index + 1
                dcg += 1.0 / log2(Double(rank + 1))
            }
        }
        return dcg / idcg
    }

    /// Linear-interpolation percentile (p in 0.0...1.0, e.g. 0.50 for p50, 0.95 for p95).
    public static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0.0 }
        let sorted = values.sorted()
        if sorted.count == 1 {
            return sorted[0]
        }
        let clamped = min(max(p, 0.0), 1.0)
        let position = clamped * Double(sorted.count - 1)
        let lower = Int(floor(position))
        let upper = Int(ceil(position))
        if lower == upper {
            return sorted[lower]
        }
        let fraction = position - Double(lower)
        return sorted[lower] + fraction * (sorted[upper] - sorted[lower])
    }

    public static func summarize(_ results: [EvalQueryResult]) -> EvalMetricsSummary {
        guard !results.isEmpty else {
            return EvalMetricsSummary(
                queryCount: 0,
                recallAt5: 0,
                recallAt10: 0,
                mrrAt10: 0,
                ndcgAt10: 0,
                latencyP50Ms: 0,
                latencyP95Ms: 0,
                meanLatencyMs: 0
            )
        }
        let count = Double(results.count)
        let r5 = results.reduce(0.0) { $0 + $1.recallAt5 } / count
        let r10 = results.reduce(0.0) { $0 + $1.recallAt10 } / count
        let mrr = results.reduce(0.0) { $0 + $1.mrrAt10 } / count
        let ndcg = results.reduce(0.0) { $0 + $1.ndcgAt10 } / count
        let latencies = results.map(\.tookMs)
        let meanLatency = latencies.reduce(0.0, +) / count
        return EvalMetricsSummary(
            queryCount: results.count,
            recallAt5: r5,
            recallAt10: r10,
            mrrAt10: mrr,
            ndcgAt10: ndcg,
            latencyP50Ms: percentile(latencies, 0.50),
            latencyP95Ms: percentile(latencies, 0.95),
            meanLatencyMs: meanLatency
        )
    }

    public static func evaluate(
        queries: [EvalQuery],
        in store: LibraryStore,
        embedder: (any TextEmbedder)?,
        modes: [SearchMode] = [.hybrid, .semantic, .lexical],
        top: Int = 10,
        warmup: Bool = true,
        queriesPath: String? = nil
    ) throws -> EvalReport {
        guard !queries.isEmpty else {
            throw SearchEvalError.emptyQueries
        }
        guard !modes.isEmpty else {
            throw SearchEvalError.invalidModes("")
        }
        let chunkCount = try store.database.read { database in
            try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM chunks") ?? 0
        }
        let needsVector = modes.contains { $0 == .hybrid || $0 == .semantic } && chunkCount > 0
        if needsVector && embedder == nil {
            throw SearchEvalError.missingEmbedder
        }

        let effectiveEmbedder: any TextEmbedder = embedder ?? EvalUnusedEmbedder()
        let fetchTop = max(top, 10)
        let preloadedMatrix: VectorMatrix?
        if needsVector {
            preloadedMatrix = try store.database.read { database in
                let firstBytes = try Int.fetchOne(
                    database,
                    sql: "SELECT length(embedding) FROM chunks LIMIT 1"
                ) ?? (EmbeddingContract.vectorDimension * MemoryLayout<Float>.size)
                let dimension = max(1, firstBytes / MemoryLayout<Float>.size)
                return try VectorMatrix.load(from: database, dimension: dimension)
            }
        } else {
            preloadedMatrix = nil
        }

        if warmup, let first = queries.first {
            let warmupMode: SearchMode
            if modes.contains(.hybrid) {
                warmupMode = .hybrid
            } else if modes.contains(.semantic) {
                warmupMode = .semantic
            } else {
                warmupMode = modes[0]
            }
            _ = try QuilloreSearch.search(
                query: first.query,
                in: store,
                embedder: warmupMode == .lexical ? EvalUnusedEmbedder() : effectiveEmbedder,
                mode: warmupMode,
                top: fetchTop,
                collection: first.collection,
                tag: first.tag,
                year: first.year,
                matrix: warmupMode == .lexical ? nil : preloadedMatrix
            )
        }

        let clock = ContinuousClock()
        var modeReports: [String: EvalModeReport] = [:]

        for mode in modes {
            let modeEmbedder: any TextEmbedder = (mode == .lexical || chunkCount == 0)
                ? EvalUnusedEmbedder()
                : effectiveEmbedder
            let modeMatrix: VectorMatrix? = (mode == .lexical || chunkCount == 0)
                ? nil
                : preloadedMatrix
            var queryResults: [EvalQueryResult] = []
            queryResults.reserveCapacity(queries.count)

            for item in queries {
                let start = clock.now
                let response = try QuilloreSearch.search(
                    query: item.query,
                    in: store,
                    embedder: modeEmbedder,
                    mode: mode,
                    top: fetchTop,
                    collection: item.collection,
                    tag: item.tag,
                    year: item.year,
                    matrix: modeMatrix
                )
                let duration = start.duration(to: clock.now)
                let elapsedMs = Double(duration.components.seconds) * 1000.0
                    + Double(duration.components.attoseconds) / 1e15

                let allReturnedKeys = response.results.map(\.itemKey)
                let relevantSet = Set(item.relevant)
                let firstRank = firstRelevantRank(returned: allReturnedKeys, relevant: relevantSet, within: 10)
                let r5 = recall(returned: allReturnedKeys, relevant: relevantSet, at: 5)
                let r10 = recall(returned: allReturnedKeys, relevant: relevantSet, at: 10)
                let mrr10 = mrr(returned: allReturnedKeys, relevant: relevantSet, at: 10)
                let ndcg10 = ndcg(returned: allReturnedKeys, relevant: relevantSet, at: 10)
                let topHit = response.results.first

                queryResults.append(
                    EvalQueryResult(
                        id: item.id,
                        query: item.query,
                        category: item.category,
                        lang: item.lang,
                        relevant: item.relevant,
                        returned: Array(allReturnedKeys.prefix(max(1, top))),
                        firstRelevantRank: firstRank,
                        recallAt5: r5,
                        recallAt10: r10,
                        mrrAt10: mrr10,
                        ndcgAt10: ndcg10,
                        tookMs: (elapsedMs * 1000.0).rounded() / 1000.0,
                        top1LexicalScore: topHit?.lexicalScore,
                        top1DenseScore: topHit?.denseScore
                    )
                )
            }

            let overall = summarize(queryResults)
            let groupedByCategory = Dictionary(grouping: queryResults, by: \.category)
            var byCategory: [String: EvalMetricsSummary] = [:]
            for (category, bucket) in groupedByCategory {
                byCategory[category] = summarize(bucket)
            }
            let groupedByLang = Dictionary(grouping: queryResults, by: \.lang)
            var byLang: [String: EvalMetricsSummary] = [:]
            for (lang, bucket) in groupedByLang {
                byLang[lang] = summarize(bucket)
            }

            modeReports[mode.rawValue] = EvalModeReport(
                mode: mode.rawValue,
                overall: overall,
                byCategory: byCategory,
                byLang: byLang,
                queries: queryResults
            )
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        return EvalReport(
            timestamp: formatter.string(from: Date()),
            vaultPath: store.vaultRoot.storagePath,
            queriesPath: queriesPath,
            queryCount: queries.count,
            top: max(1, top),
            modes: modeReports
        )
    }
}

private struct EvalUnusedEmbedder: TextEmbedder {
    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        throw EmbedderError.predictionFailed("no embedding model was loaded")
    }
}
#endif
