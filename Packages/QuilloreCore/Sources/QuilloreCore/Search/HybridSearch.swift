import Foundation
import GRDB
import NaturalLanguage

public enum SearchMode: String, Sendable, Codable, CaseIterable {
    case hybrid
    case semantic
    case lexical
}

public struct YearRange: Equatable, Sendable {
    public var range: ClosedRange<Int>

    public init(range: ClosedRange<Int>) {
        self.range = range
    }

    public static func parse(_ spec: String) throws -> YearRange {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 1, let year = Int(parts[0]) {
            return YearRange(range: year...year)
        }
        if parts.count == 2, let start = Int(parts[0]), let end = Int(parts[1]), start <= end {
            return YearRange(range: start...end)
        }
        throw SearchError.invalidYearRange(spec)
    }
}

public struct SearchPassage: Equatable, Sendable {
    public var pageNum: Int?
    public var text: String
    public var score: Double

    public init(pageNum: Int?, text: String, score: Double) {
        self.pageNum = pageNum
        self.text = text
        self.score = score
    }

    public func jsonObject() -> [String: Any] {
        [
            "page_num": StableJSON.value(pageNum),
            "score": score,
            "text": text,
        ]
    }
}

public struct RRFConfig: Equatable, Sendable {
    public var k: Double
    public var denseWeight: Double
    public var bodyBM25Weight: Double
    public var metaBM25Weight: Double
    public var denseCandidateLimit: Int
    public var bodyCandidateLimit: Int
    public var metaCandidateLimit: Int
    public var maxPassagesPerPaper: Int

    public init(
        k: Double = 60,
        denseWeight: Double = 1.0,
        bodyBM25Weight: Double = 1.0,
        metaBM25Weight: Double = 0.7,
        denseCandidateLimit: Int = 200,
        bodyCandidateLimit: Int = 200,
        metaCandidateLimit: Int = 50,
        maxPassagesPerPaper: Int = 3
    ) {
        self.k = k
        self.denseWeight = denseWeight
        self.bodyBM25Weight = bodyBM25Weight
        self.metaBM25Weight = metaBM25Weight
        self.denseCandidateLimit = denseCandidateLimit
        self.bodyCandidateLimit = bodyCandidateLimit
        self.metaCandidateLimit = metaCandidateLimit
        self.maxPassagesPerPaper = maxPassagesPerPaper
    }
}

public struct SearchHit: Equatable, Sendable {
    public var itemKey: String
    public var citeKey: String?
    public var title: String
    public var year: Int?
    public var score: Double
    public var denseScore: Double
    public var lexicalScore: Double
    public var folderPath: String
    public var pageNum: Int?
    public var text: String
    public var passages: [SearchPassage]

    public init(
        itemKey: String,
        citeKey: String?,
        title: String,
        year: Int?,
        score: Double,
        denseScore: Double,
        lexicalScore: Double,
        folderPath: String,
        pageNum: Int?,
        text: String,
        passages: [SearchPassage] = []
    ) {
        self.itemKey = itemKey
        self.citeKey = citeKey
        self.title = title
        self.year = year
        self.score = score
        self.denseScore = denseScore
        self.lexicalScore = lexicalScore
        self.folderPath = folderPath
        self.pageNum = pageNum
        self.text = text
        self.passages = passages
    }

    public func jsonObject() -> [String: Any] {
        [
            "cite_key": StableJSON.value(citeKey),
            "dense_score": denseScore,
            "folder_path": folderPath,
            "item_key": itemKey,
            "lexical_score": lexicalScore,
            "page_num": StableJSON.value(pageNum),
            "passages": passages.map { $0.jsonObject() },
            "score": score,
            "text": text,
            "title": title,
            "year": StableJSON.value(year),
        ]
    }
}

public struct SearchResponse: Equatable, Sendable {
    public var query: String
    public var mode: String
    public var tookMs: Int
    public var results: [SearchHit]

    public init(query: String, mode: String, tookMs: Int, results: [SearchHit]) {
        self.query = query
        self.mode = mode
        self.tookMs = tookMs
        self.results = results
    }

    public func jsonObject() -> [String: Any] {
        [
            "mode": mode,
            "query": query,
            "results": results.map { $0.jsonObject() },
            "took_ms": tookMs,
        ]
    }
}

/// Hybrid search v2 combining 3-way recall (Accelerate dense `VectorMatrix`,
/// `fts_chunks` body BM25, and `fts_items` metadata BM25) with paper-level
/// Reciprocal Rank Fusion and lazy multi-passage hydration.
public struct VaultSearch: Sendable {
    public let store: LibraryStore

    public init(store: LibraryStore) {
        self.store = store
    }

    public func search(
        query: String,
        embedder: any TextEmbedder,
        mode: SearchMode,
        top: Int,
        collection: String?,
        tag: String?,
        year: YearRange?,
        matrix: VectorMatrix? = nil,
        config: RRFConfig = RRFConfig()
    ) throws -> SearchResponse {
        let cleaned = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            throw SearchError.emptyQuery
        }
        let started = Date()
        let limit = max(1, top)
        let isFiltered = collection != nil || tag != nil || year != nil

        // INTEGRATE: replace with SearchTextTokenizer.ftsMatchQuery
        let ftsMatch = LocalQueryTokenizer.ftsMatchQuery(from: cleaned)
        let fallbackKeywords = LocalQueryTokenizer.queryKeywords(from: cleaned)

        let hits: [SearchHit] = try store.database.read { database in
            let items = try fetchFilteredItems(database, collection: collection, tag: tag, year: year)
            guard !items.isEmpty else { return [] }

            let itemByKey = Dictionary(uniqueKeysWithValues: items.map { ($0.key, $0) })
            let allowedItemKeys = Set(itemByKey.keys)
            let filterKeys: Set<String>? = isFiltered ? allowedItemKeys : nil

            // 1. Dense leg (hybrid / semantic)
            var densePaperRank: [String: Int] = [:]
            var bestDenseScore: [String: Float] = [:]
            var densePassagesByItem: [String: [DensePassageCandidate]] = [:]

            if mode != .lexical {
                let hasDenseCandidates: Bool
                if let matrix {
                    hasDenseCandidates = matrix.containsAnyChunk(in: filterKeys)
                } else {
                    hasDenseCandidates = try hasChunks(database, itemKeys: filterKeys)
                }

                if hasDenseCandidates {
                    let rawQuery = try embedder.embed(text: cleaned, purpose: .query)
                    let queryVector = Self.normalizedIfNeeded(rawQuery)
                    let activeMatrix: VectorMatrix
                    if let matrix {
                        activeMatrix = matrix
                    } else {
                        activeMatrix = try VectorMatrix.load(
                            from: database,
                            itemKeys: filterKeys,
                            dimension: queryVector.count
                        )
                    }
                    let topDense = try activeMatrix.topChunks(
                        query: queryVector,
                        allowedItemKeys: filterKeys,
                        limit: config.denseCandidateLimit
                    )
                    var denseRankOrder: [String] = []
                    for (idx, scored) in topDense.enumerated() {
                        guard itemByKey[scored.itemKey] != nil else { continue }
                        let chunkRank = idx + 1
                        if bestDenseScore[scored.itemKey] == nil {
                            bestDenseScore[scored.itemKey] = scored.score
                            denseRankOrder.append(scored.itemKey)
                        }
                        var existing = densePassagesByItem[scored.itemKey] ?? []
                        if existing.count < config.maxPassagesPerPaper,
                           !existing.contains(where: { $0.chunkID == scored.chunkID }) {
                            existing.append(DensePassageCandidate(
                                chunkID: scored.chunkID,
                                denseScore: scored.score,
                                rank: chunkRank
                            ))
                            densePassagesByItem[scored.itemKey] = existing
                        }
                    }
                    // Break exact score ties by itemKey deterministically when assigning paper ranks.
                    denseRankOrder.sort { lhs, rhs in
                        let lScore = bestDenseScore[lhs] ?? -Float.infinity
                        let rScore = bestDenseScore[rhs] ?? -Float.infinity
                        if lScore != rScore {
                            return lScore > rScore
                        }
                        return lhs < rhs
                    }
                    for (index, itemKey) in denseRankOrder.enumerated() {
                        densePaperRank[itemKey] = index + 1
                    }
                }
            }

            // 2. Body BM25 leg (hybrid / lexical)
            var bodyPaperRank: [String: Int] = [:]
            var bodyPassagesByItem: [String: [BodyPassageCandidate]] = [:]

            if mode != .semantic, let ftsMatch, try tableExists(database, name: "fts_chunks") {
                let bodyChunks = try fetchBodyBM25Chunks(
                    database,
                    match: ftsMatch,
                    allowedItemKeys: filterKeys,
                    limit: config.bodyCandidateLimit
                )
                var bestBodyBM25: [String: Double] = [:]
                var bodyRankOrder: [String] = []
                for (idx, candidate) in bodyChunks.enumerated() {
                    guard itemByKey[candidate.itemKey] != nil else { continue }
                    let chunkRank = idx + 1
                    if bestBodyBM25[candidate.itemKey] == nil {
                        bestBodyBM25[candidate.itemKey] = candidate.bm25
                        bodyRankOrder.append(candidate.itemKey)
                    }
                    var existing = bodyPassagesByItem[candidate.itemKey] ?? []
                    if existing.count < config.maxPassagesPerPaper,
                       !existing.contains(where: { $0.chunkID == candidate.chunkID }) {
                        existing.append(BodyPassageCandidate(
                            chunkID: candidate.chunkID,
                            bm25: candidate.bm25,
                            rank: chunkRank
                        ))
                        bodyPassagesByItem[candidate.itemKey] = existing
                    }
                }
                bodyRankOrder.sort { lhs, rhs in
                    let lScore = bestBodyBM25[lhs] ?? Double.infinity
                    let rScore = bestBodyBM25[rhs] ?? Double.infinity
                    if lScore != rScore {
                        return lScore < rScore
                    }
                    return lhs < rhs
                }
                for (index, itemKey) in bodyRankOrder.enumerated() {
                    bodyPaperRank[itemKey] = index + 1
                }
            }

            // 3. Meta BM25 leg (hybrid / lexical)
            var metaPaperRank: [String: Int] = [:]
            if mode != .semantic, let ftsMatch {
                let metaHits = try fetchMetaBM25Items(
                    database,
                    match: ftsMatch,
                    allowedItemKeys: allowedItemKeys,
                    limit: config.metaCandidateLimit
                )
                for (index, entry) in metaHits.enumerated() {
                    metaPaperRank[entry.itemKey] = index + 1
                }
            }

            // 4. Paper-level RRF fusion
            var candidateKeys = Set<String>()
            switch mode {
            case .semantic:
                candidateKeys = Set(densePaperRank.keys)
            case .lexical:
                candidateKeys = Set(bodyPaperRank.keys)
                candidateKeys.formUnion(metaPaperRank.keys)
            case .hybrid:
                candidateKeys = Set(densePaperRank.keys)
                candidateKeys.formUnion(bodyPaperRank.keys)
                candidateKeys.formUnion(metaPaperRank.keys)
            }

            var ranked: [RankedPaper] = []
            ranked.reserveCapacity(candidateKeys.count)
            for key in candidateKeys {
                guard let item = itemByKey[key] else { continue }
                let denseContrib = densePaperRank[key].map { config.denseWeight / (config.k + Double($0)) } ?? 0
                let bodyContrib = bodyPaperRank[key].map { config.bodyBM25Weight / (config.k + Double($0)) } ?? 0
                let metaContrib = metaPaperRank[key].map { config.metaBM25Weight / (config.k + Double($0)) } ?? 0
                let denseCosine = bestDenseScore[key].map(Double.init) ?? 0
                let lexicalTotal = bodyContrib + metaContrib

                let finalScore: Double
                let reportedDense: Double
                let reportedLexical: Double
                switch mode {
                case .hybrid:
                    finalScore = denseContrib + lexicalTotal
                    reportedDense = denseCosine
                    reportedLexical = lexicalTotal
                case .lexical:
                    finalScore = lexicalTotal
                    reportedDense = 0
                    reportedLexical = lexicalTotal
                case .semantic:
                    finalScore = denseCosine
                    reportedDense = denseCosine
                    reportedLexical = 0
                }
                ranked.append(RankedPaper(
                    item: item,
                    score: finalScore,
                    denseScore: reportedDense,
                    lexicalScore: reportedLexical
                ))
            }

            ranked.sort { lhs, rhs in
                let lQuant = (lhs.score * 1_000_000_000).rounded()
                let rQuant = (rhs.score * 1_000_000_000).rounded()
                if lQuant != rQuant {
                    return lQuant > rQuant
                }
                let lDense = (lhs.denseScore * 1_000_000_000).rounded()
                let rDense = (rhs.denseScore * 1_000_000_000).rounded()
                if lDense != rDense {
                    return lDense > rDense
                }
                return lhs.item.key < rhs.item.key
            }

            let topPapers = Array(ranked.prefix(limit))

            // 5. Lazy passage hydration ONLY for final top papers
            var plannedPassagesByItem: [String: [(chunkID: String, score: Double)]] = [:]
            var chunkIDsToHydrate = Set<String>()
            var itemsNeedingFallbackChunk: [String] = []

            for paper in topPapers {
                let key = paper.item.key
                let planned = selectPassageIDs(
                    mode: mode,
                    dense: densePassagesByItem[key] ?? [],
                    body: bodyPassagesByItem[key] ?? [],
                    config: config
                )
                if planned.isEmpty {
                    itemsNeedingFallbackChunk.append(key)
                } else {
                    plannedPassagesByItem[key] = planned
                    for entry in planned {
                        chunkIDsToHydrate.insert(entry.chunkID)
                    }
                }
            }

            let hydratedChunks = try fetchChunkTexts(database, chunkIDs: chunkIDsToHydrate)
            let fallbackChunks = try fetchFallbackChunks(
                database,
                itemKeys: itemsNeedingFallbackChunk,
                keywords: fallbackKeywords
            )

            return topPapers.map { paper in
                let key = paper.item.key
                let folder = store.absolutePath(paper.item.folderRelative) ?? store.vaultRoot.storagePath
                var passages: [SearchPassage] = []
                if let planned = plannedPassagesByItem[key] {
                    passages.reserveCapacity(planned.count)
                    for entry in planned {
                        if let hydrated = hydratedChunks[entry.chunkID] {
                            passages.append(SearchPassage(
                                pageNum: hydrated.pageNumber,
                                text: hydrated.text,
                                score: Self.round4(entry.score)
                            ))
                        }
                    }
                } else if let fallback = fallbackChunks[key] {
                    passages.append(SearchPassage(
                        pageNum: fallback.pageNumber,
                        text: fallback.text,
                        score: Self.round4(paper.score)
                    ))
                }

                let topPage = passages.first?.pageNum
                let topText = passages.first?.text ?? metadataText(paper.item)

                return SearchHit(
                    itemKey: paper.item.key,
                    citeKey: paper.item.citeKey,
                    title: paper.item.title,
                    year: paper.item.year,
                    score: Self.round4(paper.score),
                    denseScore: Self.round4(paper.denseScore),
                    lexicalScore: Self.round4(paper.lexicalScore),
                    folderPath: folder,
                    pageNum: topPage,
                    text: topText,
                    passages: passages
                )
            }
        }

        let took = Int(Date().timeIntervalSince(started) * 1000)
        return SearchResponse(query: cleaned, mode: mode.rawValue, tookMs: max(took, 0), results: hits)
    }

    // MARK: - Internal Models

    private struct ItemRow {
        var key: String
        var title: String
        var year: Int?
        var citeKey: String?
        var folderRelative: String
        var abstractText: String
    }

    private struct DensePassageCandidate {
        var chunkID: String
        var denseScore: Float
        var rank: Int
    }

    private struct BodyPassageCandidate {
        var chunkID: String
        var bm25: Double
        var rank: Int
    }

    private struct BodyChunkMatch {
        var chunkID: String
        var itemKey: String
        var bm25: Double
    }

    private struct MetaItemMatch {
        var itemKey: String
        var bm25: Double
    }

    private struct HydratedChunk {
        var chunkID: String
        var pageNumber: Int
        var chunkIndex: Int
        var text: String
    }

    private struct RankedPaper {
        var item: ItemRow
        var score: Double
        var denseScore: Double
        var lexicalScore: Double
    }

    // MARK: - Filtering & SQL Queries

    private func fetchFilteredItems(
        _ database: Database,
        collection: String?,
        tag: String?,
        year: YearRange?
    ) throws -> [ItemRow] {
        var items = try fetchItems(database, year: year)
        if let collection {
            let root = try LibraryStore.resolveCollectionKey(collection, db: database)
            let subtree = try collectionSubtree(root, database: database)
            let rows = try Row.fetchAll(database, sql: "SELECT collection_key, item_key FROM collection_items")
            var members = Set<String>()
            for row in rows {
                let collectionKey: String = row["collection_key"]
                if subtree.contains(collectionKey) {
                    let itemKey: String = row["item_key"]
                    members.insert(itemKey)
                }
            }
            items = items.filter { members.contains($0.key) }
        }
        if let tag {
            let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            let keys = try String.fetchAll(
                database,
                sql: "SELECT item_key FROM item_tags WHERE tag_name = ? COLLATE NOCASE",
                arguments: [trimmed]
            )
            let allowed = Set(keys)
            items = items.filter { allowed.contains($0.key) }
        }
        return items
    }

    private func fetchItems(_ database: Database, year: YearRange?) throws -> [ItemRow] {
        var sql = """
        SELECT zotero_key, title, year, cite_key, folder_rel_path, IFNULL(abstract, '') AS abstract
        FROM items
        """
        var arguments = StatementArguments()
        if let year {
            sql += " WHERE year >= ? AND year <= ?"
            arguments = [year.range.lowerBound, year.range.upperBound]
        }
        sql += " ORDER BY zotero_key"
        return try Row.fetchAll(database, sql: sql, arguments: arguments).map { row in
            let yearValue: Int? = row["year"]
            let cite: String? = row["cite_key"]
            return ItemRow(
                key: row["zotero_key"],
                title: row["title"],
                year: yearValue,
                citeKey: cite,
                folderRelative: row["folder_rel_path"],
                abstractText: row["abstract"]
            )
        }
    }

    private func hasChunks(_ database: Database, itemKeys: Set<String>?) throws -> Bool {
        guard let itemKeys else {
            return try Int.fetchOne(database, sql: "SELECT 1 FROM chunks LIMIT 1") != nil
        }
        guard !itemKeys.isEmpty else { return false }
        let sorted = itemKeys.sorted()
        let batchSize = 500
        var index = 0
        while index < sorted.count {
            let end = min(index + batchSize, sorted.count)
            let batch = Array(sorted[index..<end])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
            if try Int.fetchOne(
                database,
                sql: "SELECT 1 FROM chunks WHERE item_key IN (\(placeholders)) LIMIT 1",
                arguments: StatementArguments(batch)
            ) != nil {
                return true
            }
            index = end
        }
        return false
    }

    private func tableExists(_ database: Database, name: String) throws -> Bool {
        let count = try Int.fetchOne(
            database,
            sql: "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?",
            arguments: [name]
        ) ?? 0
        return count > 0
    }

    private func fetchBodyBM25Chunks(
        _ database: Database,
        match: String,
        allowedItemKeys: Set<String>?,
        limit: Int
    ) throws -> [BodyChunkMatch] {
        guard limit > 0 else { return [] }
        if let allowedItemKeys {
            guard !allowedItemKeys.isEmpty else { return [] }
            if allowedItemKeys.count <= 500 {
                let sorted = allowedItemKeys.sorted()
                let placeholders = Array(repeating: "?", count: sorted.count).joined(separator: ", ")
                var args: [any DatabaseValueConvertible] = [match]
                args.append(contentsOf: sorted)
                args.append(limit)
                let rows = try Row.fetchAll(
                    database,
                    sql: """
                    SELECT chunk_id, item_key, bm25(fts_chunks) AS rank
                    FROM fts_chunks
                    WHERE fts_chunks MATCH ? AND item_key IN (\(placeholders))
                    ORDER BY rank, chunk_id
                    LIMIT ?
                    """,
                    arguments: StatementArguments(args)
                )
                return rows.map { row in
                    BodyChunkMatch(
                        chunkID: row["chunk_id"],
                        itemKey: row["item_key"],
                        bm25: row["rank"]
                    )
                }
            } else {
                let cursor = try Row.fetchCursor(
                    database,
                    sql: """
                    SELECT chunk_id, item_key, bm25(fts_chunks) AS rank
                    FROM fts_chunks
                    WHERE fts_chunks MATCH ?
                    ORDER BY rank, chunk_id
                    """,
                    arguments: [match]
                )
                var results: [BodyChunkMatch] = []
                results.reserveCapacity(limit)
                while let row = try cursor.next() {
                    let itemKey: String = row["item_key"]
                    guard allowedItemKeys.contains(itemKey) else { continue }
                    results.append(BodyChunkMatch(
                        chunkID: row["chunk_id"],
                        itemKey: itemKey,
                        bm25: row["rank"]
                    ))
                    if results.count >= limit {
                        break
                    }
                }
                return results
            }
        } else {
            let rows = try Row.fetchAll(
                database,
                sql: """
                SELECT chunk_id, item_key, bm25(fts_chunks) AS rank
                FROM fts_chunks
                WHERE fts_chunks MATCH ?
                ORDER BY rank, chunk_id
                LIMIT ?
                """,
                arguments: [match, limit]
            )
            return rows.map { row in
                BodyChunkMatch(
                    chunkID: row["chunk_id"],
                    itemKey: row["item_key"],
                    bm25: row["rank"]
                )
            }
        }
    }

    private func fetchMetaBM25Items(
        _ database: Database,
        match: String,
        allowedItemKeys: Set<String>,
        limit: Int
    ) throws -> [MetaItemMatch] {
        guard limit > 0, !allowedItemKeys.isEmpty else { return [] }
        let rows = try Row.fetchAll(
            database,
            sql: """
            SELECT item_key, bm25(fts_items) AS rank
            FROM fts_items
            WHERE fts_items MATCH ?
            ORDER BY rank, item_key
            """,
            arguments: [match]
        )
        var bestByItem: [String: Double] = [:]
        for row in rows {
            let itemKey: String = row["item_key"]
            guard allowedItemKeys.contains(itemKey) else { continue }
            let rank: Double = row["rank"]
            if let existing = bestByItem[itemKey] {
                bestByItem[itemKey] = min(existing, rank)
            } else {
                bestByItem[itemKey] = rank
            }
        }
        let sorted = bestByItem.map { MetaItemMatch(itemKey: $0.key, bm25: $0.value) }.sorted { lhs, rhs in
            if lhs.bm25 != rhs.bm25 {
                return lhs.bm25 < rhs.bm25
            }
            return lhs.itemKey < rhs.itemKey
        }
        return Array(sorted.prefix(limit))
    }

    private func fetchChunkTexts(
        _ database: Database,
        chunkIDs: Set<String>
    ) throws -> [String: HydratedChunk] {
        guard !chunkIDs.isEmpty else { return [:] }
        let sorted = chunkIDs.sorted()
        var result: [String: HydratedChunk] = [:]
        result.reserveCapacity(sorted.count)
        let batchSize = 500
        var index = 0
        while index < sorted.count {
            let end = min(index + batchSize, sorted.count)
            let batch = Array(sorted[index..<end])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
            let rows = try Row.fetchAll(
                database,
                sql: """
                SELECT chunk_id, page_num, chunk_index, text_content
                FROM chunks
                WHERE chunk_id IN (\(placeholders))
                """,
                arguments: StatementArguments(batch)
            )
            for row in rows {
                let id: String = row["chunk_id"]
                result[id] = HydratedChunk(
                    chunkID: id,
                    pageNumber: row["page_num"],
                    chunkIndex: row["chunk_index"],
                    text: row["text_content"]
                )
            }
            index = end
        }
        return result
    }

    /// Fallback chunk hydration for papers matched solely via `fts_items` (e.g. legacy vaults without `fts_chunks`).
    private func fetchFallbackChunks(
        _ database: Database,
        itemKeys: [String],
        keywords: [String]
    ) throws -> [String: HydratedChunk] {
        guard !itemKeys.isEmpty else { return [:] }
        var result: [String: HydratedChunk] = [:]
        for itemKey in itemKeys {
            let rows = try Row.fetchAll(
                database,
                sql: """
                SELECT chunk_id, page_num, chunk_index, text_content
                FROM chunks
                WHERE item_key = ?
                ORDER BY page_num, chunk_index, chunk_id
                LIMIT 20
                """,
                arguments: [itemKey]
            )
            guard !rows.isEmpty else { continue }
            let chunks = rows.map { row in
                HydratedChunk(
                    chunkID: row["chunk_id"],
                    pageNumber: row["page_num"],
                    chunkIndex: row["chunk_index"],
                    text: row["text_content"]
                )
            }
            if keywords.isEmpty {
                result[itemKey] = chunks[0]
            } else {
                let best = chunks.max { lhs, rhs in
                    let lHits = Self.keywordHits(keywords, in: lhs.text)
                    let rHits = Self.keywordHits(keywords, in: rhs.text)
                    if lHits != rHits { return lHits < rHits }
                    if lhs.pageNumber != rhs.pageNumber { return lhs.pageNumber > rhs.pageNumber }
                    if lhs.chunkIndex != rhs.chunkIndex { return lhs.chunkIndex > rhs.chunkIndex }
                    return lhs.chunkID > rhs.chunkID
                }
                result[itemKey] = best ?? chunks[0]
            }
        }
        return result
    }

    private func collectionSubtree(_ root: String, database: Database) throws -> Set<String> {
        let collections = try LibraryStore.fetchCollections(database)
        var children: [String: [String]] = [:]
        for collection in collections {
            if let parent = collection.parentKey {
                children[parent, default: []].append(collection.key)
            }
        }
        var keys: Set<String> = []
        var stack = [root]
        while let current = stack.popLast() {
            if keys.insert(current).inserted {
                stack.append(contentsOf: children[current] ?? [])
            }
        }
        return keys
    }

    // MARK: - Passage Selection & Helpers

    private func selectPassageIDs(
        mode: SearchMode,
        dense: [DensePassageCandidate],
        body: [BodyPassageCandidate],
        config: RRFConfig
    ) -> [(chunkID: String, score: Double)] {
        let cap = max(0, config.maxPassagesPerPaper)
        guard cap > 0 else { return [] }

        switch mode {
        case .semantic:
            return dense.prefix(cap).map { ($0.chunkID, Double($0.denseScore)) }

        case .lexical:
            return body.prefix(cap).map { ($0.chunkID, config.bodyBM25Weight / (config.k + Double($0.rank))) }

        case .hybrid:
            var scoresByChunk: [String: (rrf: Double, dense: Double)] = [:]
            for entry in dense {
                let contrib = config.denseWeight / (config.k + Double(entry.rank))
                scoresByChunk[entry.chunkID] = (contrib, Double(entry.denseScore))
            }
            for entry in body {
                let contrib = config.bodyBM25Weight / (config.k + Double(entry.rank))
                if let existing = scoresByChunk[entry.chunkID] {
                    scoresByChunk[entry.chunkID] = (existing.rrf + contrib, existing.dense)
                } else {
                    scoresByChunk[entry.chunkID] = (contrib, 0)
                }
            }
            let sorted = scoresByChunk.sorted { lhs, rhs in
                let lQuant = (lhs.value.rrf * 1_000_000_000).rounded()
                let rQuant = (rhs.value.rrf * 1_000_000_000).rounded()
                if lQuant != rQuant {
                    return lQuant > rQuant
                }
                if lhs.value.dense != rhs.value.dense {
                    return lhs.value.dense > rhs.value.dense
                }
                return lhs.key < rhs.key
            }
            return sorted.prefix(cap).map { ($0.key, $0.value.rrf) }
        }
    }

    private func metadataText(_ item: ItemRow) -> String {
        let trimmed = item.abstractText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return item.title
    }

    private static func normalizedIfNeeded(_ vector: [Float]) -> [Float] {
        let norm = VectorMath.l2Norm(vector)
        if abs(norm - 1.0) > 1e-3 {
            return VectorMath.l2Normalize(vector)
        }
        return vector
    }

    private static func keywordHits(_ keywords: [String], in text: String) -> Int {
        guard !keywords.isEmpty else { return 0 }
        let lowered = text.lowercased()
        return keywords.reduce(into: 0) { count, keyword in
            if lowered.contains(keyword) {
                count += 1
            }
        }
    }

    private static func round4(_ value: Double) -> Double {
        (value * 10_000).rounded() / 10_000
    }
}

// INTEGRATE: replace with SearchTextTokenizer.ftsMatchQuery
internal enum LocalQueryTokenizer {
    /// Segments CJK words with `NLTokenizer(.word)` while preserving ASCII words, hyphens,
    /// underscores, and alphanumerics. Mirrors `SearchTextTokenizer.tokenizeForIndex`.
    static func tokenizeForIndex(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var output: [String] = []
        var buffer = ""
        var bufferIsCJK = false

        func flush() {
            guard !buffer.isEmpty else { return }
            if bufferIsCJK {
                let words = segmentCJK(buffer)
                output.append(contentsOf: words)
            } else {
                let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    output.append(trimmed)
                }
            }
            buffer.removeAll(keepingCapacity: true)
        }

        for scalar in text.unicodeScalars {
            let cjk = isCJKScalar(scalar)
            if buffer.isEmpty {
                bufferIsCJK = cjk
                buffer.unicodeScalars.append(scalar)
            } else if cjk == bufferIsCJK {
                buffer.unicodeScalars.append(scalar)
            } else {
                flush()
                bufferIsCJK = cjk
                buffer.unicodeScalars.append(scalar)
            }
        }
        flush()
        return output.joined(separator: " ")
    }

    /// Builds a safe, quoted, OR-joined FTS5 MATCH query from mixed CJK/ASCII input.
    /// Guarantees special characters (`C++`, `foo-bar`, `"quotes"`, `NOT`, `AND`, etc.)
    /// never cause FTS5 syntax errors or silently produce an empty query when searchable text exists.
    static func ftsMatchQuery(from query: String) -> String? {
        let rawTokens = extractRawTokens(from: query)
        guard !rawTokens.isEmpty else { return nil }

        // Apply English stopword / short-ASCII filtering only when non-stopword tokens remain,
        // so queries consisting solely of e.g. "NOT", "AND", or "C++" still search safely.
        let filtered = rawTokens.filter { token in
            if token.isCJK {
                return true
            }
            let lower = token.value.lowercased()
            return lower.count >= 2 && !stopwords.contains(lower)
        }
        let chosen = filtered.isEmpty ? rawTokens : filtered

        var seen = Set<String>()
        var quotedTerms: [String] = []
        for token in chosen {
            guard let escaped = sanitizeForFTS5Phrase(token.value) else { continue }
            let dedupeKey = escaped.lowercased()
            if seen.insert(dedupeKey).inserted {
                quotedTerms.append("\"\(escaped)\"")
            }
        }
        guard !quotedTerms.isEmpty else { return nil }
        return quotedTerms.joined(separator: " OR ")
    }

    static func queryKeywords(from query: String) -> [String] {
        let raw = extractRawTokens(from: query)
        var seen = Set<String>()
        var result: [String] = []
        for token in raw {
            let lower = token.value.lowercased()
            if !token.isCJK && (lower.count < 2 || stopwords.contains(lower)) {
                continue
            }
            if seen.insert(lower).inserted {
                result.append(lower)
            }
        }
        return result
    }

    private struct Token {
        var value: String
        var isCJK: Bool
    }

    private static func extractRawTokens(from query: String) -> [Token] {
        var tokens: [Token] = []
        var cjkRun = ""
        var asciiRun = ""

        func flushCJK() {
            guard !cjkRun.isEmpty else { return }
            let words = segmentCJK(cjkRun)
            for word in words {
                tokens.append(Token(value: word, isCJK: true))
            }
            // Also retain compact multi-char CJK runs so legacy un-segmented `fts_items` rows still match.
            if words.count > 1, cjkRun.count >= 2, cjkRun.count <= 12 {
                tokens.append(Token(value: cjkRun, isCJK: true))
            }
            cjkRun.removeAll(keepingCapacity: true)
        }

        func flushASCII() {
            guard !asciiRun.isEmpty else { return }
            let pieces = asciiRun.split { char in
                !(char.isLetter || char.isNumber || char == "-" || char == "_")
            }
            for piece in pieces {
                let cleaned = String(piece).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
                if !cleaned.isEmpty, cleaned.unicodeScalars.contains(where: isWordScalar) {
                    tokens.append(Token(value: cleaned, isCJK: false))
                }
            }
            asciiRun.removeAll(keepingCapacity: true)
        }

        for scalar in query.unicodeScalars {
            if isCJKScalar(scalar) {
                flushASCII()
                cjkRun.unicodeScalars.append(scalar)
            } else {
                flushCJK()
                asciiRun.unicodeScalars.append(scalar)
            }
        }
        flushCJK()
        flushASCII()
        return tokens
    }

    private static func segmentCJK(_ text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var words: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let piece = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty, piece.unicodeScalars.contains(where: isWordScalar) {
                words.append(piece)
            }
            return true
        }
        if words.isEmpty {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed.unicodeScalars.contains(where: isWordScalar) {
                return [trimmed]
            }
        }
        return words
    }

    private static func sanitizeForFTS5Phrase(_ raw: String) -> String? {
        var cleaned = ""
        cleaned.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            if scalar == "\"" || scalar.value < 32 {
                continue
            }
            cleaned.unicodeScalars.append(scalar)
        }
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.unicodeScalars.contains(where: isWordScalar) else {
            return nil
        }
        return trimmed
    }

    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || scalar.properties.numericType != nil
    }

    private static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xF900...0xFAFF,
             0x20000...0x2A6DF,
             0x2A700...0x2B73F,
             0x2B740...0x2B81F,
             0x2B820...0x2CEAF,
             0x3040...0x309F,
             0x30A0...0x30FF,
             0xAC00...0xD7AF:
            return true
        default:
            return false
        }
    }

    private static let stopwords: Set<String> = [
        "the", "and", "for", "with", "from", "that", "this", "using", "based",
        "into", "how", "can", "are", "what", "when", "where", "which", "without",
        "not", "model", "models", "paper", "method", "approach", "via",
    ]
}
