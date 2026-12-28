import Foundation
import GRDB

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

public struct SearchPassage: Codable, Equatable, Sendable {
    public var pageNum: Int?
    public var text: String
    public var score: Double

    private enum CodingKeys: String, CodingKey {
        case pageNum = "page_num"
        case text
        case score
    }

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
    public var minDenseCosine: Double
    public var relativeDenseFloorRatio: Double

    public init(
        k: Double = 4,
        denseWeight: Double = 1.0,
        bodyBM25Weight: Double = 0.18,
        metaBM25Weight: Double = 0.10,
        denseCandidateLimit: Int = 200,
        bodyCandidateLimit: Int = 200,
        metaCandidateLimit: Int = 50,
        maxPassagesPerPaper: Int = 3,
        minDenseCosine: Double = 0.42,
        relativeDenseFloorRatio: Double = 0.72
    ) {
        self.k = k
        self.denseWeight = denseWeight
        self.bodyBM25Weight = bodyBM25Weight
        self.metaBM25Weight = metaBM25Weight
        self.denseCandidateLimit = denseCandidateLimit
        self.bodyCandidateLimit = bodyCandidateLimit
        self.metaCandidateLimit = metaCandidateLimit
        self.maxPassagesPerPaper = maxPassagesPerPaper
        self.minDenseCosine = minDenseCosine
        self.relativeDenseFloorRatio = relativeDenseFloorRatio
    }
}

public struct SearchHit: Codable, Equatable, Sendable {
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

    private enum CodingKeys: String, CodingKey {
        case itemKey = "item_key"
        case citeKey = "cite_key"
        case title
        case year
        case score
        case denseScore = "dense_score"
        case lexicalScore = "lexical_score"
        case folderPath = "folder_path"
        case pageNum = "page_num"
        case text
        case passages
    }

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
        let deepLink = QuilloreDeepLink.open(
            itemKey: itemKey,
            page: pageNum,
            tab: pageNum != nil ? .read : nil
        ).urlString
        return [
            "cite_key": StableJSON.value(citeKey),
            "deep_link": deepLink,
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

public struct SearchResponse: Codable, Equatable, Sendable {
    public var query: String
    public var mode: String
    public var tookMs: Int
    public var results: [SearchHit]

    private enum CodingKeys: String, CodingKey {
        case query
        case mode
        case tookMs = "took_ms"
        case results
    }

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

        let ftsMatch = SearchTextTokenizer.ftsMatchQuery(from: cleaned)
        let fallbackKeywords = SearchTextTokenizer.queryKeywords(from: cleaned)
        let passagePoolLimit = max(config.maxPassagesPerPaper * 4, 12)

        // Short read #1: filtered items, dense candidate existence (cold-cache only), and FTS5 BM25 legs.
        let initialSnapshot: InitialSearchSnapshot = try store.database.read { database in
            let items = try fetchFilteredItems(database, collection: collection, tag: tag, year: year)
            guard !items.isEmpty else {
                return InitialSearchSnapshot(items: [], hasDenseChunksInDB: false, bodyChunks: [], metaHits: [])
            }

            let allowedItemKeys = Set(items.map(\.key))
            let filterKeys: Set<String>? = isFiltered ? allowedItemKeys : nil

            let hasDenseChunksInDB: Bool
            if mode != .lexical && matrix == nil {
                hasDenseChunksInDB = try hasChunks(database, itemKeys: filterKeys)
            } else {
                hasDenseChunksInDB = false
            }

            let bodyChunks: [BodyChunkMatch]
            if mode != .semantic, let ftsMatch, try tableExists(database, name: "fts_chunks") {
                bodyChunks = try fetchBodyBM25Chunks(
                    database,
                    match: ftsMatch,
                    allowedItemKeys: filterKeys,
                    paperLimit: config.bodyCandidateLimit,
                    maxPassagesPerPaper: passagePoolLimit
                )
            } else {
                bodyChunks = []
            }

            let metaHits: [MetaItemMatch]
            if mode != .semantic, let ftsMatch {
                metaHits = try fetchMetaBM25Items(
                    database,
                    match: ftsMatch,
                    allowedItemKeys: allowedItemKeys,
                    limit: config.metaCandidateLimit
                )
            } else {
                metaHits = []
            }

            return InitialSearchSnapshot(
                items: items,
                hasDenseChunksInDB: hasDenseChunksInDB,
                bodyChunks: bodyChunks,
                metaHits: metaHits
            )
        }

        let items = initialSnapshot.items
        guard !items.isEmpty else {
            let took = Int(Date().timeIntervalSince(started) * 1000)
            return SearchResponse(query: cleaned, mode: mode.rawValue, tookMs: max(took, 0), results: [])
        }

        let itemByKey = Dictionary(uniqueKeysWithValues: items.map { ($0.key, $0) })
        let allowedItemKeys = Set(itemByKey.keys)
        let filterKeys: Set<String>? = isFiltered ? allowedItemKeys : nil

        // 1. Dense leg (hybrid / semantic) — CoreML inference and SIMD scoring run outside SQLite.
        var densePaperRank: [String: Int] = [:]
        var bestDenseScore: [String: Float] = [:]
        var densePassagesByItem: [String: [DensePassageCandidate]] = [:]

        if mode != .lexical {
            let hasDenseCandidates: Bool
            if let matrix {
                hasDenseCandidates = matrix.containsAnyChunk(in: filterKeys)
            } else {
                hasDenseCandidates = initialSnapshot.hasDenseChunksInDB
            }

            if hasDenseCandidates {
                let rawQuery = try embedder.embed(text: cleaned, purpose: .query)
                let queryVector = Self.normalizedIfNeeded(rawQuery)
                let activeMatrix: VectorMatrix
                if let matrix {
                    activeMatrix = matrix
                } else {
                    // Short read #2 (cold-cache only): load vectors and immediately release the connection.
                    activeMatrix = try store.database.read { database in
                        try VectorMatrix.load(
                            from: database,
                            itemKeys: filterKeys,
                            dimension: queryVector.count
                        )
                    }
                }
                let topDensePapers = try activeMatrix.topPapers(
                    query: queryVector,
                    allowedItemKeys: filterKeys,
                    paperLimit: config.denseCandidateLimit,
                    maxPassagesPerPaper: passagePoolLimit
                )
                var allPassages: [ScoredChunkID] = []
                for paper in topDensePapers {
                    allPassages.append(contentsOf: paper.passages)
                }
                allPassages.sort { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    return lhs.chunkID < rhs.chunkID
                }
                var globalRankByChunkID: [String: Int] = [:]
                globalRankByChunkID.reserveCapacity(allPassages.count)
                for (idx, chunk) in allPassages.enumerated() {
                    globalRankByChunkID[chunk.chunkID] = idx + 1
                }

                var denseRankOrder: [String] = []
                denseRankOrder.reserveCapacity(topDensePapers.count)
                for paper in topDensePapers {
                    guard itemByKey[paper.itemKey] != nil else { continue }
                    bestDenseScore[paper.itemKey] = paper.bestScore
                    denseRankOrder.append(paper.itemKey)
                    densePassagesByItem[paper.itemKey] = paper.passages.map { chunk in
                        DensePassageCandidate(
                            chunkID: chunk.chunkID,
                            denseScore: chunk.score,
                            rank: globalRankByChunkID[chunk.chunkID] ?? 1
                        )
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
                var currentDenseRank = 1
                for (index, itemKey) in denseRankOrder.enumerated() {
                    if index > 0, bestDenseScore[denseRankOrder[index - 1]] != bestDenseScore[itemKey] {
                        currentDenseRank = index + 1
                    }
                    densePaperRank[itemKey] = currentDenseRank
                }
            }
        }

        // 2. Body BM25 leg ranking (hybrid / lexical) — in-memory outside SQLite.
        var bodyPaperRank: [String: Int] = [:]
        var bodyPassagesByItem: [String: [BodyPassageCandidate]] = [:]

        if mode != .semantic && !initialSnapshot.bodyChunks.isEmpty {
            var bestBodyBM25: [String: Double] = [:]
            var bodyRankOrder: [String] = []
            for (idx, candidate) in initialSnapshot.bodyChunks.enumerated() {
                guard itemByKey[candidate.itemKey] != nil else { continue }
                let chunkRank = idx + 1
                if bestBodyBM25[candidate.itemKey] == nil {
                    bestBodyBM25[candidate.itemKey] = candidate.bm25
                    bodyRankOrder.append(candidate.itemKey)
                }
                var existing = bodyPassagesByItem[candidate.itemKey] ?? []
                if existing.count < passagePoolLimit,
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
            var currentBodyRank = 1
            for (index, itemKey) in bodyRankOrder.enumerated() {
                if index > 0, bestBodyBM25[bodyRankOrder[index - 1]] != bestBodyBM25[itemKey] {
                    currentBodyRank = index + 1
                }
                bodyPaperRank[itemKey] = currentBodyRank
            }
        }

        // 3. Meta BM25 + identifier (cite_key / zotero_key / arxiv_id) leg (hybrid / lexical) — in-memory outside SQLite.
        var metaPaperRank: [String: Int] = [:]
        if mode != .semantic {
            var metaByItem: [String: (identifier: Double, bm25: Double)] = [:]
            for entry in initialSnapshot.metaHits {
                metaByItem[entry.itemKey] = (0, entry.bm25)
            }
            for item in items {
                let idScore = Self.identifierMatchScore(for: item, query: cleaned, keywords: fallbackKeywords)
                if idScore > 0 {
                    let existingBM25 = metaByItem[item.key]?.bm25 ?? 0
                    metaByItem[item.key] = (idScore, existingBM25)
                }
            }
            let combinedMeta = metaByItem.sorted { lhs, rhs in
                if lhs.value.identifier != rhs.value.identifier {
                    return lhs.value.identifier > rhs.value.identifier
                }
                if lhs.value.bm25 != rhs.value.bm25 {
                    return lhs.value.bm25 < rhs.value.bm25
                }
                return lhs.key < rhs.key
            }
            for (index, entry) in combinedMeta.prefix(max(config.metaCandidateLimit, items.count)).enumerated() {
                if index >= config.metaCandidateLimit && entry.value.identifier <= 0 {
                    break
                }
                metaPaperRank[entry.key] = index + 1
            }
        }

        // 4. Paper-level RRF fusion — in-memory outside SQLite.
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

        let topDense = bestDenseScore.values.max().map(Double.init) ?? 0
        let denseThreshold: Double
        if topDense > 0 && (config.minDenseCosine > 0 || config.relativeDenseFloorRatio > 0) {
            denseThreshold = topDense >= config.minDenseCosine
                ? max(config.minDenseCosine, topDense * config.relativeDenseFloorRatio)
                : topDense * config.relativeDenseFloorRatio
        } else {
            denseThreshold = 0
        }

        var ranked: [RankedPaper] = []
        ranked.reserveCapacity(candidateKeys.count)
        for key in candidateKeys {
            guard let item = itemByKey[key] else { continue }
            let denseCosine = bestDenseScore[key].map(Double.init) ?? 0
            let hasMetaMatch = metaPaperRank[key] != nil

            if mode == .semantic && denseThreshold > 0 && denseCosine < denseThreshold {
                continue
            }
            if mode == .hybrid && topDense > 0 && denseThreshold > 0 && !hasMetaMatch && denseCosine < denseThreshold {
                continue
            }

            let denseContrib = densePaperRank[key].map { config.denseWeight / (config.k + Double($0)) } ?? 0
            let bodyContrib = bodyPaperRank[key].map { config.bodyBM25Weight / (config.k + Double($0)) } ?? 0
            let metaContrib = metaPaperRank[key].map { config.metaBM25Weight / (config.k + Double($0)) } ?? 0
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
        guard !topPapers.isEmpty else {
            let took = Int(Date().timeIntervalSince(started) * 1000)
            return SearchResponse(query: cleaned, mode: mode.rawValue, tookMs: max(took, 0), results: [])
        }

        // 5. Lazy passage hydration ONLY for final top papers, then quality-aware passage selection outside SQLite.
        var candidatePassagesByItem: [String: [(chunkID: String, score: Double)]] = [:]
        var chunkIDsToHydrate = Set<String>()
        var itemsNeedingFallbackChunk: [String] = []

        for paper in topPapers {
            let key = paper.item.key
            let candidates = selectPassageCandidates(
                mode: mode,
                dense: densePassagesByItem[key] ?? [],
                body: bodyPassagesByItem[key] ?? [],
                config: config,
                poolLimit: passagePoolLimit
            )
            if candidates.isEmpty {
                itemsNeedingFallbackChunk.append(key)
            } else {
                candidatePassagesByItem[key] = candidates
                for entry in candidates {
                    chunkIDsToHydrate.insert(entry.chunkID)
                }
            }
        }

        // Short final read: verify top items still exist (not concurrently deleted/trashed),
        // hydrate passage text, and lazily fetch abstracts only for hits without passages.
        let passageCap = max(0, config.maxPassagesPerPaper)
        let hydrationSnapshot: HydrationSnapshot = try store.database.read { database in
            let existingItemKeys = try fetchExistingItemKeys(database, itemKeys: topPapers.map(\.item.key))
            let hydratedChunks = try fetchChunkTexts(database, chunkIDs: chunkIDsToHydrate)
            let fallbackChunkCandidates = try fetchFallbackChunkCandidates(
                database,
                itemKeys: itemsNeedingFallbackChunk
            )
            var itemsNeedingAbstract: [String] = []
            for paper in topPapers {
                let key = paper.item.key
                guard existingItemKeys.contains(key) else { continue }
                let hasHydratedCandidate = passageCap > 0
                    && (candidatePassagesByItem[key]?.contains { hydratedChunks[$0.chunkID] != nil } ?? false)
                let hasFallbackChunk = !(fallbackChunkCandidates[key]?.isEmpty ?? true)
                if !hasHydratedCandidate && !hasFallbackChunk {
                    itemsNeedingAbstract.append(key)
                }
            }
            let abstractsByKey: [String: String] = itemsNeedingAbstract.isEmpty
                ? [:]
                : try fetchAbstracts(database, itemKeys: itemsNeedingAbstract)
            return HydrationSnapshot(
                existingItemKeys: existingItemKeys,
                hydratedChunks: hydratedChunks,
                fallbackChunkCandidates: fallbackChunkCandidates,
                abstractsByKey: abstractsByKey
            )
        }

        let hydratedChunks = hydrationSnapshot.hydratedChunks
        var fallbackChunks: [String: HydratedChunk] = [:]
        fallbackChunks.reserveCapacity(hydrationSnapshot.fallbackChunkCandidates.count)
        for (itemKey, chunks) in hydrationSnapshot.fallbackChunkCandidates {
            if let best = Self.selectBestFallbackChunk(from: chunks, keywords: fallbackKeywords) {
                fallbackChunks[itemKey] = best
            }
        }

        let hits: [SearchHit] = topPapers.compactMap { paper in
            let key = paper.item.key
            guard hydrationSnapshot.existingItemKeys.contains(key) else { return nil }
            let folder = store.absolutePath(paper.item.folderRelative) ?? store.vaultRoot.storagePath
            var passages: [SearchPassage] = []
            let cap = max(0, config.maxPassagesPerPaper)
            if let candidates = candidatePassagesByItem[key], cap > 0 {
                let reranked = candidates.compactMap { entry -> (chunk: HydratedChunk, baseScore: Double, effectiveScore: Double)? in
                    guard let hydrated = hydratedChunks[entry.chunkID] else { return nil }
                    let quality = Self.passageQualityMultiplier(text: hydrated.text, pageNumber: hydrated.pageNumber)
                    return (hydrated, entry.score, entry.score * quality)
                }.sorted { lhs, rhs in
                    let lEff = (lhs.effectiveScore * 1_000_000_000).rounded()
                    let rEff = (rhs.effectiveScore * 1_000_000_000).rounded()
                    if lEff != rEff { return lEff > rEff }
                    let lBase = (lhs.baseScore * 1_000_000_000).rounded()
                    let rBase = (rhs.baseScore * 1_000_000_000).rounded()
                    if lBase != rBase { return lBase > rBase }
                    return lhs.chunk.chunkID < rhs.chunk.chunkID
                }
                passages.reserveCapacity(min(cap, reranked.count))
                for item in reranked.prefix(cap) {
                    passages.append(SearchPassage(
                        pageNum: item.chunk.pageNumber,
                        text: EmbeddingContract.sanitizePassage(item.chunk.text),
                        score: Self.round4(item.baseScore)
                    ))
                }
            } else if let fallback = fallbackChunks[key] {
                passages.append(SearchPassage(
                    pageNum: fallback.pageNumber,
                    text: EmbeddingContract.sanitizePassage(fallback.text),
                    score: Self.round4(paper.score)
                ))
            }

            let topPage = passages.first?.pageNum
            let topText = passages.first?.text ?? EmbeddingContract.sanitizePassage(
                metadataText(paper.item, abstractText: hydrationSnapshot.abstractsByKey[key] ?? "")
            )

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

        let took = Int(Date().timeIntervalSince(started) * 1000)
        return SearchResponse(query: cleaned, mode: mode.rawValue, tookMs: max(took, 0), results: hits)
    }

    // MARK: - Internal Models

    private struct ItemRow {
        var key: String
        var title: String
        var year: Int?
        var citeKey: String?
        var arxivID: String
        var folderRelative: String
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

    private struct InitialSearchSnapshot {
        var items: [ItemRow]
        var hasDenseChunksInDB: Bool
        var bodyChunks: [BodyChunkMatch]
        var metaHits: [MetaItemMatch]
    }

    private struct HydrationSnapshot {
        var existingItemKeys: Set<String>
        var hydratedChunks: [String: HydratedChunk]
        var fallbackChunkCandidates: [String: [HydratedChunk]]
        var abstractsByKey: [String: String]
    }

    // MARK: - Filtering & SQL Queries

    private func fetchFilteredItems(
        _ database: Database,
        collection: String?,
        tag: String?,
        year: YearRange?
    ) throws -> [ItemRow] {
        var allowedByCollection: Set<String>?
        if let collection {
            let root = try LibraryStore.resolveCollectionKey(collection, db: database)
            let subtree = try collectionSubtree(root, database: database)
            let members = try fetchCollectionItemKeys(database, collectionKeys: subtree)
            if members.isEmpty {
                return []
            }
            allowedByCollection = members
        }

        var allowedByTag: Set<String>?
        if let tag {
            let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            let keys = try String.fetchAll(
                database,
                sql: "SELECT item_key FROM item_tags WHERE tag_name = ? COLLATE NOCASE",
                arguments: [trimmed]
            )
            let members = Set(keys)
            if members.isEmpty {
                return []
            }
            allowedByTag = members
        }

        let allowedItemKeys: Set<String>?
        if let allowedByCollection, let allowedByTag {
            let intersection = allowedByCollection.intersection(allowedByTag)
            if intersection.isEmpty {
                return []
            }
            allowedItemKeys = intersection
        } else {
            allowedItemKeys = allowedByCollection ?? allowedByTag
        }

        return try fetchItems(database, year: year, allowedItemKeys: allowedItemKeys)
    }

    private func fetchCollectionItemKeys(
        _ database: Database,
        collectionKeys: Set<String>
    ) throws -> Set<String> {
        guard !collectionKeys.isEmpty else { return [] }
        let sorted = collectionKeys.sorted()
        var members = Set<String>()
        let batchSize = 500
        var index = 0
        while index < sorted.count {
            let end = min(index + batchSize, sorted.count)
            let batch = Array(sorted[index..<end])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
            let keys = try String.fetchAll(
                database,
                sql: """
                SELECT DISTINCT item_key
                FROM collection_items
                WHERE collection_key IN (\(placeholders))
                """,
                arguments: StatementArguments(batch)
            )
            members.formUnion(keys)
            index = end
        }
        return members
    }

    private func fetchItems(
        _ database: Database,
        year: YearRange?,
        allowedItemKeys: Set<String>?
    ) throws -> [ItemRow] {
        if let allowedItemKeys, allowedItemKeys.isEmpty {
            return []
        }
        var sql = """
        SELECT zotero_key, title, year, cite_key, IFNULL(arxiv_id, '') AS arxiv_id, folder_rel_path
        FROM items
        WHERE trashed_at IS NULL
        """
        var arguments = StatementArguments()
        if let year {
            sql += " AND year >= ? AND year <= ?"
            arguments = [year.range.lowerBound, year.range.upperBound]
        }
        sql += " ORDER BY zotero_key"
        let cursor = try Row.fetchCursor(database, sql: sql, arguments: arguments)
        var items: [ItemRow] = []
        if let allowedItemKeys {
            items.reserveCapacity(allowedItemKeys.count)
        }
        while let row = try cursor.next() {
            let key: String = row["zotero_key"]
            if let allowedItemKeys, !allowedItemKeys.contains(key) {
                continue
            }
            let yearValue: Int? = row["year"]
            let cite: String? = row["cite_key"]
            items.append(ItemRow(
                key: key,
                title: row["title"],
                year: yearValue,
                citeKey: cite,
                arxivID: row["arxiv_id"],
                folderRelative: row["folder_rel_path"]
            ))
        }
        return items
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
        paperLimit: Int,
        maxPassagesPerPaper: Int
    ) throws -> [BodyChunkMatch] {
        guard paperLimit > 0, maxPassagesPerPaper > 0 else { return [] }
        if let allowedItemKeys, allowedItemKeys.isEmpty {
            return []
        }

        let sql: String
        let args: StatementArguments
        let filterInSwift: Bool
        if let allowedItemKeys, allowedItemKeys.count <= 500 {
            let sorted = allowedItemKeys.sorted()
            let placeholders = Array(repeating: "?", count: sorted.count).joined(separator: ", ")
            var rawArgs: [any DatabaseValueConvertible] = [match]
            rawArgs.append(contentsOf: sorted)
            sql = """
            SELECT chunk_id, item_key, bm25(fts_chunks) AS rank
            FROM fts_chunks
            WHERE fts_chunks MATCH ? AND item_key IN (\(placeholders))
            ORDER BY rank, chunk_id
            """
            args = StatementArguments(rawArgs)
            filterInSwift = false
        } else {
            sql = """
            SELECT chunk_id, item_key, bm25(fts_chunks) AS rank
            FROM fts_chunks
            WHERE fts_chunks MATCH ?
            ORDER BY rank, chunk_id
            """
            args = [match]
            filterInSwift = allowedItemKeys != nil
        }

        let cursor = try Row.fetchCursor(database, sql: sql, arguments: args)
        var results: [BodyChunkMatch] = []
        var seenCountByItem: [String: Int] = [:]
        var fullItemsCount = 0
        var scannedRows = 0
        let maxScanRows = max(paperLimit * maxPassagesPerPaper * 40, 10_000)

        while let row = try cursor.next() {
            scannedRows += 1
            if scannedRows > maxScanRows {
                break
            }
            let itemKey: String = row["item_key"]
            if filterInSwift, let allowedItemKeys, !allowedItemKeys.contains(itemKey) {
                continue
            }
            let existingCount = seenCountByItem[itemKey] ?? 0
            if existingCount == 0 && seenCountByItem.count >= paperLimit {
                continue
            }
            if existingCount >= maxPassagesPerPaper {
                continue
            }
            results.append(BodyChunkMatch(
                chunkID: row["chunk_id"],
                itemKey: itemKey,
                bm25: row["rank"]
            ))
            let updatedCount = existingCount + 1
            seenCountByItem[itemKey] = updatedCount
            if updatedCount == maxPassagesPerPaper {
                fullItemsCount += 1
                if seenCountByItem.count >= paperLimit && fullItemsCount >= paperLimit {
                    break
                }
            }
        }
        return results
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

    /// Returns the subset of `itemKeys` that still exist and are not trashed in `items`.
    private func fetchExistingItemKeys(
        _ database: Database,
        itemKeys: [String]
    ) throws -> Set<String> {
        guard !itemKeys.isEmpty else { return [] }
        let sorted = Array(Set(itemKeys)).sorted()
        var existing = Set<String>()
        existing.reserveCapacity(sorted.count)
        let batchSize = 500
        var index = 0
        while index < sorted.count {
            let end = min(index + batchSize, sorted.count)
            let batch = Array(sorted[index..<end])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
            let found = try String.fetchAll(
                database,
                sql: """
                SELECT zotero_key
                FROM items
                WHERE trashed_at IS NULL AND zotero_key IN (\(placeholders))
                """,
                arguments: StatementArguments(batch)
            )
            existing.formUnion(found)
            index = end
        }
        return existing
    }

    /// Fallback chunk hydration for papers matched solely via `fts_items` (e.g. legacy vaults without `fts_chunks`).
    private func fetchFallbackChunkCandidates(
        _ database: Database,
        itemKeys: [String]
    ) throws -> [String: [HydratedChunk]] {
        guard !itemKeys.isEmpty else { return [:] }
        let uniqueKeys = Array(Set(itemKeys)).sorted()
        var result: [String: [HydratedChunk]] = [:]
        result.reserveCapacity(uniqueKeys.count)
        let batchSize = 500
        var index = 0
        while index < uniqueKeys.count {
            let end = min(index + batchSize, uniqueKeys.count)
            let batch = Array(uniqueKeys[index..<end])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
            let rows = try Row.fetchAll(
                database,
                sql: """
                SELECT item_key, chunk_id, page_num, chunk_index, text_content
                FROM (
                    SELECT
                        item_key,
                        chunk_id,
                        page_num,
                        chunk_index,
                        text_content,
                        ROW_NUMBER() OVER (
                            PARTITION BY item_key
                            ORDER BY page_num, chunk_index, chunk_id
                        ) AS rn
                    FROM chunks
                    WHERE item_key IN (\(placeholders))
                )
                WHERE rn <= 20
                ORDER BY item_key, rn
                """,
                arguments: StatementArguments(batch)
            )
            for row in rows {
                let itemKey: String = row["item_key"]
                result[itemKey, default: []].append(
                    HydratedChunk(
                        chunkID: row["chunk_id"],
                        pageNumber: row["page_num"],
                        chunkIndex: row["chunk_index"],
                        text: row["text_content"]
                    )
                )
            }
            index = end
        }
        return result
    }

    private static func selectBestFallbackChunk(
        from chunks: [HydratedChunk],
        keywords: [String]
    ) -> HydratedChunk? {
        guard !chunks.isEmpty else { return nil }
        return chunks.max { lhs, rhs in
            let lHits = keywords.isEmpty ? 0 : keywordHits(keywords, in: lhs.text)
            let rHits = keywords.isEmpty ? 0 : keywordHits(keywords, in: rhs.text)
            if lHits != rHits { return lHits < rHits }
            let lQuality = passageQualityMultiplier(text: lhs.text, pageNumber: lhs.pageNumber)
            let rQuality = passageQualityMultiplier(text: rhs.text, pageNumber: rhs.pageNumber)
            if lQuality != rQuality { return lQuality < rQuality }
            if lhs.pageNumber != rhs.pageNumber { return lhs.pageNumber > rhs.pageNumber }
            if lhs.chunkIndex != rhs.chunkIndex { return lhs.chunkIndex > rhs.chunkIndex }
            return lhs.chunkID > rhs.chunkID
        } ?? chunks[0]
    }

    private func fetchAbstracts(
        _ database: Database,
        itemKeys: [String]
    ) throws -> [String: String] {
        guard !itemKeys.isEmpty else { return [:] }
        let distinctKeys = Array(Set(itemKeys)).sorted()
        var result: [String: String] = [:]
        result.reserveCapacity(distinctKeys.count)
        let batchSize = 500
        var index = 0
        while index < distinctKeys.count {
            let end = min(index + batchSize, distinctKeys.count)
            let batch = Array(distinctKeys[index..<end])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
            let rows = try Row.fetchAll(
                database,
                sql: """
                SELECT zotero_key, IFNULL(abstract, '') AS abstract
                FROM items
                WHERE zotero_key IN (\(placeholders))
                """,
                arguments: StatementArguments(batch)
            )
            for row in rows {
                let key: String = row["zotero_key"]
                let abstractText: String = row["abstract"]
                result[key] = abstractText
            }
            index = end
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

    private func selectPassageCandidates(
        mode: SearchMode,
        dense: [DensePassageCandidate],
        body: [BodyPassageCandidate],
        config: RRFConfig,
        poolLimit: Int
    ) -> [(chunkID: String, score: Double)] {
        let cap = max(0, config.maxPassagesPerPaper)
        guard cap > 0 else { return [] }
        let limit = max(cap, poolLimit)

        switch mode {
        case .semantic:
            return dense.prefix(limit).map { ($0.chunkID, Double($0.denseScore)) }

        case .lexical:
            return body.prefix(limit).map { ($0.chunkID, config.bodyBM25Weight / (config.k + Double($0.rank))) }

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
            return sorted.prefix(limit).map { ($0.key, $0.value.rrf) }
        }
    }

    static func passageQualityMultiplier(text: String, pageNumber: Int) -> Double {
        if EmbeddingContract.isGarbledControlText(text) || text.contains("\u{0000}") || EmbeddingContract.containsPDFNoise(text) {
            return 0.05
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0.1 }

        if looksLikeSpacedArtifact(trimmed) {
            return 0.25
        }
        if looksLikeBibliography(trimmed) {
            return 0.25
        }
        if pageNumber == 1 && looksLikeAuthorHeader(trimmed) {
            return 0.30
        }
        if looksLikeNumericTable(trimmed) {
            return 0.35
        }
        if looksLikeAcknowledgment(trimmed) {
            return 0.40
        }
        return 1.0
    }

    private static func looksLikeSpacedArtifact(_ text: String) -> Bool {
        let tokens = text.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 10 else { return false }
        let singleLetters = tokens.filter { token in
            guard token.count == 1, let ch = token.first, ch.isLetter else { return false }
            let lower = ch.lowercased()
            return lower != "a" && lower != "i"
        }.count
        return singleLetters >= 6 && Double(singleLetters) / Double(tokens.count) >= 0.30
    }

    private static func looksLikeBibliography(_ text: String) -> Bool {
        let lower = text.lowercased()
        let hasURLCue = lower.contains("http://arxiv.org")
            || lower.contains("https://arxiv.org")
            || lower.contains("openreview.net/forum")
            || lower.contains("doi.org/")
            || lower.contains("arxiv:")
        let hasBibCue = lower.contains("in proceedings of")
            || lower.contains("ieee transactions")
            || lower.contains("neural information processing systems")
            || lower.contains("international conference on learning representations")
            || lower.contains("international conference on machine learning")
        if (hasURLCue || hasBibCue) && text.range(of: #"\b(?:19|20)\d{2}\b"#, options: .regularExpression) != nil {
            return true
        }
        // Long comma-separated author list (e.g., LLaMA/Gemini team citation blocks)
        let commaParts = text.split(separator: ",")
        if commaParts.count >= 6 {
            let shortNamePairs = commaParts.filter { part in
                let words = part.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isWhitespace)
                return words.count >= 2 && words.count <= 4 && words.allSatisfy { $0.first?.isUppercase == true || $0.lowercased() == "and" || $0.lowercased() == "van" || $0.lowercased() == "de" }
            }
            if shortNamePairs.count >= 5 {
                return true
            }
        }
        return false
    }

    private static func looksLikeAuthorHeader(_ text: String) -> Bool {
        let lower = text.lowercased()
        if text.contains("@") && (lower.contains(".edu") || lower.contains(".com") || lower.contains(".org") || lower.contains(".cn") || lower.contains(".ac.")) {
            return true
        }
        if lower.contains("abstract") || lower.contains("1 introduction") || lower.contains("1. introduction") {
            return false
        }
        let affiliationCue = lower.contains("university") || lower.contains("institute") || lower.contains("laboratory") || lower.contains("correspondence")
        let markerCount = text.filter { $0 == "∗" || $0 == "†" || $0 == "‡" }.count
        let sentenceEnds = text.filter { $0 == "." }.count
        return affiliationCue && markerCount >= 1 && sentenceEnds <= 2
    }

    private static func looksLikeNumericTable(_ text: String) -> Bool {
        let tokens = text.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 8 else { return false }
        var numericLike = 0
        var uniqueRealWords = Set<String>()
        for token in tokens {
            let clean = token.trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}.,;:%±−-+×/•"))
            if clean.isEmpty || clean.allSatisfy({ $0.isNumber || $0 == "." || $0 == "," || $0 == "-" || $0 == "−" || $0 == "×" || $0 == "%" }) {
                numericLike += 1
            } else if clean.count >= 4, clean.allSatisfy(\.isLetter) {
                uniqueRealWords.insert(clean.lowercased())
            }
        }
        return Double(numericLike) / Double(tokens.count) >= 0.50 && uniqueRealWords.count < 5
    }

    private static func looksLikeAcknowledgment(_ text: String) -> Bool {
        let lower = text.lowercased()
        let hasCue = lower.contains("acknowledgment")
            || lower.contains("acknowledgement")
            || lower.contains("thank the reviewers")
            || lower.contains("thank the area chairs")
            || lower.contains("supported by grant")
            || lower.contains("funded by")
            || lower.contains("program for ")
            || lower.contains("natural science foundation")
            || lower.contains("research fund")
        return hasCue && text.count < 550
    }

    private static func identifierMatchScore(
        for item: ItemRow,
        query: String,
        keywords: [String]
    ) -> Double {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmedQuery.isEmpty else { return 0 }
        let normalizedArxivQuery = trimmedQuery.hasPrefix("arxiv:") ? String(trimmedQuery.dropFirst(6)) : trimmedQuery

        let candidates = [
            item.citeKey?.lowercased() ?? "",
            item.key.lowercased(),
            item.arxivID.lowercased(),
        ].filter { !$0.isEmpty }

        for value in candidates {
            if value == trimmedQuery || (!normalizedArxivQuery.isEmpty && value == normalizedArxivQuery) {
                return 3.0
            }
        }
        for keyword in keywords {
            let normKw = keyword.hasPrefix("arxiv:") ? String(keyword.dropFirst(6)) : keyword
            for value in candidates {
                if value == keyword || (!normKw.isEmpty && value == normKw) {
                    return 2.0
                }
            }
        }
        if trimmedQuery.count >= 4 {
            for value in candidates {
                if value.hasPrefix(trimmedQuery) || value.contains(trimmedQuery) {
                    return 1.0
                }
            }
        }
        return 0
    }

    private func metadataText(_ item: ItemRow, abstractText: String) -> String {
        let trimmed = abstractText.trimmingCharacters(in: .whitespacesAndNewlines)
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
