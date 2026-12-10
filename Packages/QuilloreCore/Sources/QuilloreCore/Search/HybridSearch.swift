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
        text: String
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
    }

    public func jsonObject() -> [String: Any] {
        [
            "cite_key": StableJSON.value(citeKey),
            "dense_score": denseScore,
            "folder_path": folderPath,
            "item_key": itemKey,
            "lexical_score": lexicalScore,
            "page_num": StableJSON.value(pageNum),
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

/// Hybrid search over vault `chunks` (cosine) and `fts_items` (BM25).
///
/// Docs describe the three signals but do not set RRF weights. Hybrid keeps the
/// previous numeric fusion: cosine plus `0.02` per distinct ASCII keyword, capped
/// at 4 keywords (`0.08`). Because `fts_items` indexes metadata rather than chunk
/// text, hybrid no longer drops a chunk-only hit when some other row matches FTS.
/// Lexical mode still ranks by negated BM25 and can return an item with no chunks.
public struct VaultSearch: Sendable {
    public let store: LibraryStore

    /// Added to cosine for each distinct query keyword found in the hit, max 4.
    public static let hybridKeywordWeight: Float = 0.02
    public static let hybridKeywordCap = 4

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
        year: YearRange?
    ) throws -> SearchResponse {
        let cleaned = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            throw SearchError.emptyQuery
        }
        let started = Date()
        let limit = max(1, top)
        let keywords = Self.keywords(in: cleaned)
        let snapshot = try load(collection: collection, tag: tag, year: year, ftsMatch: Self.ftsQuery(from: cleaned))
        let itemByKey = Dictionary(uniqueKeysWithValues: snapshot.items.map { ($0.key, $0) })
        let chunksByItem = Dictionary(grouping: snapshot.chunks, by: \.itemKey)

        var keys = Set<String>()
        switch mode {
        case .semantic:
            keys = Set(chunksByItem.keys)
        case .lexical:
            keys = Set(snapshot.fts.keys).intersection(itemByKey.keys)
        case .hybrid:
            keys = Set(chunksByItem.keys)
            keys.formUnion(snapshot.fts.keys.filter { itemByKey[$0] != nil })
        }

        let needsVector = mode != .lexical && keys.contains { key in
            !(chunksByItem[key] ?? []).isEmpty
        }
        let queryVector: [Float]?
        if needsVector {
            queryVector = VectorMath.l2Normalize(try embedder.embed(text: cleaned, purpose: .query))
        } else {
            queryVector = nil
        }

        var ranked: [RankedItem] = []
        for key in keys {
            guard let item = itemByKey[key] else { continue }
            let chunks = chunksByItem[key] ?? []
            if mode == .lexical {
                guard let bm25 = snapshot.fts[key] else { continue }
                let lexical = Float(-bm25)
                let snippet = lexicalSnippet(chunks, keywords: keywords, item: item)
                ranked.append(RankedItem(
                    item: item,
                    score: lexical,
                    dense: 0,
                    lexical: lexical,
                    pageNumber: snippet.page,
                    text: snippet.text
                ))
                continue
            }
            if chunks.isEmpty {
                let bonus = keywordBonus(keywords, text: item.abstractText, title: item.title)
                ranked.append(RankedItem(
                    item: item,
                    score: bonus,
                    dense: 0,
                    lexical: bonus,
                    pageNumber: nil,
                    text: metadataText(item)
                ))
                continue
            }
            guard let queryVector else {
                throw EmbedderError.predictionFailed("query embedding is missing")
            }
            guard let best = try bestChunk(chunks, item: item, queryVector: queryVector, keywords: keywords, mode: mode) else {
                continue
            }
            ranked.append(RankedItem(
                item: item,
                score: best.total,
                dense: best.dense,
                lexical: best.bonus,
                pageNumber: best.chunk.pageNumber,
                text: best.chunk.text
            ))
        }

        ranked.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.000001 {
                return lhs.score > rhs.score
            }
            return lhs.item.key < rhs.item.key
        }

        let hits = ranked.prefix(limit).map { item in
            let folder = store.absolutePath(item.item.folderRelative) ?? store.vaultRoot.storagePath
            return SearchHit(
                itemKey: item.item.key,
                citeKey: item.item.citeKey,
                title: item.item.title,
                year: item.item.year,
                score: Self.round4(item.score),
                denseScore: Self.round4(item.dense),
                lexicalScore: Self.round4(item.lexical),
                folderPath: folder,
                pageNum: item.pageNumber,
                text: item.text
            )
        }
        let took = Int(Date().timeIntervalSince(started) * 1000)
        return SearchResponse(query: cleaned, mode: mode.rawValue, tookMs: max(took, 0), results: Array(hits))
    }

    private struct ItemRow {
        var key: String
        var title: String
        var year: Int?
        var citeKey: String?
        var folderRelative: String
        var abstractText: String
    }

    private struct ChunkRow {
        var chunkID: String
        var itemKey: String
        var pageNumber: Int
        var chunkIndex: Int
        var text: String
        var embedding: Data
    }

    private struct Snapshot {
        var items: [ItemRow]
        var chunks: [ChunkRow]
        var fts: [String: Double]
    }

    private struct RankedItem {
        var item: ItemRow
        var score: Float
        var dense: Float
        var lexical: Float
        var pageNumber: Int?
        var text: String
    }

    private struct ScoredChunk {
        var chunk: ChunkRow
        var dense: Float
        var total: Float
        var bonus: Float
    }

    private func load(collection: String?, tag: String?, year: YearRange?, ftsMatch: String?) throws -> Snapshot {
        try store.database.read { database in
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
            let itemKeys = Set(items.map(\.key))
            let chunks = try fetchChunks(database, itemKeys: itemKeys)
            let fts = try ftsRanks(database, match: ftsMatch).filter { itemKeys.contains($0.key) }
            return Snapshot(items: items, chunks: chunks, fts: fts)
        }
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

    private func fetchChunks(_ database: Database, itemKeys: Set<String>) throws -> [ChunkRow] {
        guard !itemKeys.isEmpty else { return [] }
        let keys = itemKeys.sorted()
        let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ", ")
        let rows = try Row.fetchAll(
            database,
            sql: """
            SELECT chunk_id, item_key, page_num, chunk_index, text_content, embedding
            FROM chunks
            WHERE item_key IN (\(placeholders))
            """,
            arguments: StatementArguments(keys)
        )
        return rows.map { row in
            ChunkRow(
                chunkID: row["chunk_id"],
                itemKey: row["item_key"],
                pageNumber: row["page_num"],
                chunkIndex: row["chunk_index"],
                text: row["text_content"],
                embedding: row["embedding"]
            )
        }
    }

    private func ftsRanks(_ database: Database, match: String?) throws -> [String: Double] {
        guard let match else { return [:] }
        do {
            let rows = try Row.fetchAll(
                database,
                sql: """
                SELECT item_key, bm25(fts_items) AS rank
                FROM fts_items
                WHERE fts_items MATCH ?
                """,
                arguments: [match]
            )
            var ranks: [String: Double] = [:]
            for row in rows {
                let itemKey: String = row["item_key"]
                let rank: Double = row["rank"]
                if let existing = ranks[itemKey] {
                    ranks[itemKey] = min(existing, rank)
                } else {
                    ranks[itemKey] = rank
                }
            }
            return ranks
        } catch {
            return [:]
        }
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

    private func bestChunk(
        _ chunks: [ChunkRow],
        item: ItemRow,
        queryVector: [Float],
        keywords: [String],
        mode: SearchMode
    ) throws -> ScoredChunk? {
        var best: ScoredChunk?
        for chunk in chunks {
            let document = VectorMath.floats(from: chunk.embedding)
            if document.count != queryVector.count {
                throw SearchError.dimensionMismatch(expected: queryVector.count, actual: document.count)
            }
            let dense = VectorMath.dot(queryVector, document)
            let bonus = mode == .hybrid
                ? keywordBonus(keywords, text: chunk.text + " " + item.abstractText, title: item.title)
                : 0
            let scored = ScoredChunk(chunk: chunk, dense: dense, total: dense + bonus, bonus: bonus)
            if let current = best {
                if prefers(scored, over: current) {
                    best = scored
                }
            } else {
                best = scored
            }
        }
        return best
    }

    private func prefers(_ lhs: ScoredChunk, over rhs: ScoredChunk) -> Bool {
        if abs(lhs.total - rhs.total) > 0.000001 {
            return lhs.total > rhs.total
        }
        if lhs.chunk.pageNumber != rhs.chunk.pageNumber {
            return lhs.chunk.pageNumber < rhs.chunk.pageNumber
        }
        if lhs.chunk.chunkIndex != rhs.chunk.chunkIndex {
            return lhs.chunk.chunkIndex < rhs.chunk.chunkIndex
        }
        return lhs.chunk.chunkID < rhs.chunk.chunkID
    }

    private func lexicalSnippet(_ chunks: [ChunkRow], keywords: [String], item: ItemRow) -> (page: Int?, text: String) {
        guard !chunks.isEmpty else {
            return (nil, metadataText(item))
        }
        let sorted = chunks.sorted { lhs, rhs in
            let leftHits = Self.keywordHits(keywords, text: lhs.text, title: item.title)
            let rightHits = Self.keywordHits(keywords, text: rhs.text, title: item.title)
            if leftHits != rightHits { return leftHits > rightHits }
            if lhs.pageNumber != rhs.pageNumber { return lhs.pageNumber < rhs.pageNumber }
            if lhs.chunkIndex != rhs.chunkIndex { return lhs.chunkIndex < rhs.chunkIndex }
            return lhs.chunkID < rhs.chunkID
        }
        return (sorted[0].pageNumber, sorted[0].text)
    }

    private func metadataText(_ item: ItemRow) -> String {
        let trimmed = item.abstractText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return item.title
    }

    private func keywordBonus(_ keywords: [String], text: String, title: String) -> Float {
        let hits = Self.keywordHits(keywords, text: text, title: title)
        return Self.hybridKeywordWeight * Float(min(hits, Self.hybridKeywordCap))
    }

    /// ASCII tokens longer than 2 characters, minus stopwords. Same rule as the previous index.
    private static func keywords(in query: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"[A-Za-z0-9_\-]+"#) else { return [] }
        let range = NSRange(query.startIndex..., in: query)
        return regex.matches(in: query, range: range).compactMap { match in
            guard let slice = Range(match.range, in: query) else { return nil }
            let token = query[slice].lowercased()
            guard token.count > 2, !stopwords.contains(token) else { return nil }
            return token
        }
    }

    private static func keywordHits(_ keywords: [String], text: String, title: String) -> Int {
        guard !keywords.isEmpty else { return 0 }
        let haystack = (text + " " + title).lowercased()
        return keywords.reduce(into: 0) { count, keyword in
            if haystack.contains(keyword) {
                count += 1
            }
        }
    }

    private static func ftsQuery(from query: String) -> String? {
        var terms: [String] = []
        for token in keywords(in: query) {
            let escaped = token.replacingOccurrences(of: "\"", with: "")
            if !escaped.isEmpty {
                terms.append("\"\(escaped)\"")
            }
        }
        var extra = ""
        for scalar in query.unicodeScalars {
            if scalar.value >= 128 || scalar.value == 32 || scalar.value == 10 {
                extra.unicodeScalars.append(scalar)
            }
        }
        let phrase = extra.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\"", with: "")
        if phrase.count >= 2 {
            terms.append("\"\(phrase)\"")
        }
        guard !terms.isEmpty else { return nil }
        return terms.joined(separator: " OR ")
    }

    private static func round4(_ value: Float) -> Double {
        (Double(value) * 10_000).rounded() / 10_000
    }

    private static let stopwords: Set<String> = [
        "the", "and", "for", "with", "from", "that", "this", "using", "based",
        "into", "how", "can", "are", "what", "when", "where", "which", "without",
        "model", "models", "paper", "method", "approach", "via",
    ]
}
