#if os(macOS)
import Foundation
import GRDB

public struct AppSearchPassage: Codable, Equatable, Sendable {
    public var page: Int?
    public var text: String
    public var score: Double

    public init(page: Int?, text: String, score: Double) {
        self.page = page
        self.text = text
        self.score = score
    }
}

public struct AppSearchHit: Codable, Equatable, Sendable {
    public var itemKey: String
    public var score: Double
    public var page: Int?
    public var snippet: String
    public var attachmentKey: String?
    public var passages: [AppSearchPassage]
    public var source: String

    public init(
        itemKey: String,
        score: Double,
        page: Int?,
        snippet: String,
        attachmentKey: String?,
        passages: [AppSearchPassage] = [],
        source: String = "meta"
    ) {
        self.itemKey = itemKey
        self.score = score
        self.page = page
        self.snippet = snippet
        self.attachmentKey = attachmentKey
        self.passages = passages
        self.source = source
    }
}

public struct AppSearchResponse: Codable, Equatable, Sendable {
    public var results: [AppSearchHit]
    public var mode: String
    public var elapsedMs: Int
    public var warning: String?

    public init(results: [AppSearchHit], mode: String, elapsedMs: Int, warning: String?) {
        self.results = results
        self.mode = mode
        self.elapsedMs = elapsedMs
        self.warning = warning
    }
}

public enum AppSearchError: Error, Equatable, Sendable, CustomStringConvertible {
    case emptyQuery
    case noVault
    case invalidVault
    case failed

    public var category: String {
        switch self {
        case .emptyQuery: return "invalidFormat"
        case .noVault, .invalidVault: return "vault"
        case .failed: return "unexpected"
        }
    }

    public var description: String {
        switch self {
        case .emptyQuery: return "请输入要检索的内容"
        case .noVault: return "尚未连接文献库"
        case .invalidVault: return "文献库无效，找不到数据库"
        case .failed: return "检索失败"
        }
    }
}

public enum SearchExecutionSource: String, Codable, Equatable, Sendable {
    case local
    case remote
    case localLexicalFallback
}

public struct SearchServiceResult: Equatable, Sendable {
    public var response: SearchResponse
    public var warning: String?
    public var source: SearchExecutionSource

    public init(response: SearchResponse, warning: String?, source: SearchExecutionSource) {
        self.response = response
        self.warning = warning
        self.source = source
    }
}

public struct SearchServiceStatus: Equatable, Sendable {
    public var modelLoaded: Bool
    public var matrixLoaded: Bool
    public var idleSeconds: Int

    public init(modelLoaded: Bool, matrixLoaded: Bool, idleSeconds: Int) {
        self.modelLoaded = modelLoaded
        self.matrixLoaded = matrixLoaded
        self.idleSeconds = idleSeconds
    }
}

/// Loads the embedding model and chunk `VectorMatrix` on the first semantic or hybrid query,
/// reuses them across later queries (invalidating the matrix automatically via SQLite
/// `cache_versions` chunk generation on chunk or trash changes), and drops both after `idle` with no queries.
/// When a remote search host is configured, hybrid/semantic searches route to `RemoteSearchClient`
/// and automatically fall back to local lexical (FTS5) search on timeout or host failure.
public actor QuilloreSearchService {
    public static let shared = QuilloreSearchService(
        remoteConfigurationProvider: { RemoteSearchConfiguration.load() }
    )

    private let loadEmbedder: @Sendable () async throws -> LoadedEmbedder
    private let matrixDimension: Int
    private let onMatrixLoad: (@Sendable () async -> Void)?
    private let idle: Duration
    private let remoteConfigurationProvider: @Sendable () -> RemoteSearchConfiguration?
    private let remoteTransportFactory: @Sendable (TimeInterval) -> any HTTPTransport

    private var embedder: LoadedEmbedder?
    private var embedderLoadTask: Task<LoadedEmbedder, Error>?
    private var cachedStore: (vaultRoot: URL, fileNumber: UInt64?, store: LibraryStore)?
    private var cachedMatrix: (vaultRoot: URL, chunkGeneration: Int64, matrix: VectorMatrix)?
    private var cachedRemoteTransport: (timeout: TimeInterval, transport: any HTTPTransport)?
    private var epoch = 0
    private var releaseTask: Task<Void, Never>?

    private struct LoadedEmbedder: Sendable {
        var instance: any TextEmbedder
        var release: @Sendable () -> Void
    }

    public init(
        loadEmbedder: @escaping @Sendable () async throws -> CoreMLEmbedder = {
            let location = EmbeddingContract.modelLocation()
            return try await CoreMLEmbedder.load(modelURL: location.model, tokenizerURL: location.tokenizer)
        },
        idle: Duration = .seconds(60),
        remoteConfigurationProvider: (@Sendable () -> RemoteSearchConfiguration?)? = nil,
        remoteTransportFactory: (@Sendable (TimeInterval) -> any HTTPTransport)? = nil
    ) {
        self.loadEmbedder = {
            let created = try await loadEmbedder()
            return LoadedEmbedder(instance: created, release: { created.release() })
        }
        self.matrixDimension = EmbeddingContract.vectorDimension
        self.onMatrixLoad = nil
        self.idle = idle
        self.remoteConfigurationProvider = remoteConfigurationProvider ?? { nil }
        self.remoteTransportFactory = remoteTransportFactory ?? { timeout in
            URLSessionHTTPTransport(timeout: timeout, resourceTimeout: timeout)
        }
    }

    internal init(
        loadTextEmbedder: @escaping @Sendable () async throws -> any TextEmbedder,
        releaseTextEmbedder: (@Sendable (any TextEmbedder) -> Void)? = nil,
        matrixDimension: Int = EmbeddingContract.vectorDimension,
        onMatrixLoad: (@Sendable () async -> Void)? = nil,
        idle: Duration = .seconds(60),
        remoteConfigurationProvider: (@Sendable () -> RemoteSearchConfiguration?)? = nil,
        remoteTransportFactory: (@Sendable (TimeInterval) -> any HTTPTransport)? = nil
    ) {
        self.loadEmbedder = {
            let created = try await loadTextEmbedder()
            return LoadedEmbedder(instance: created, release: { releaseTextEmbedder?(created) })
        }
        self.matrixDimension = matrixDimension
        self.onMatrixLoad = onMatrixLoad
        self.idle = idle
        self.remoteConfigurationProvider = remoteConfigurationProvider ?? { nil }
        self.remoteTransportFactory = remoteTransportFactory ?? { timeout in
            URLSessionHTTPTransport(timeout: timeout, resourceTimeout: timeout)
        }
    }

    public var status: SearchServiceStatus {
        SearchServiceStatus(
            modelLoaded: embedder != nil,
            matrixLoaded: cachedMatrix != nil,
            idleSeconds: max(0, Int(idle.components.seconds))
        )
    }

    public func search(
        vaultRoot: URL,
        query: String,
        mode: SearchMode = .hybrid,
        top: Int = 8,
        collection: String? = nil,
        tag: String? = nil,
        year: String? = nil,
        fallbackToLocalLexicalOnEmbedderError: Bool = true
    ) async throws -> SearchServiceResult {
        let cleaned = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw SearchError.emptyQuery }

        let limit = max(1, top)
        let yearRange = try year.map { try YearRange.parse($0) }
        let normalizedRoot = vaultRoot.standardizedFileURL

        if let remoteConfig = remoteConfigurationProvider(), remoteConfig.isEnabled, mode != .lexical {
            let started = Date()
            let transport = borrowRemoteTransport(timeout: remoteConfig.timeout)
            let client = RemoteSearchClient(configuration: remoteConfig, transport: transport)
            let params = RemoteSearchParams(
                query: cleaned,
                mode: mode,
                top: limit,
                collection: collection,
                tag: tag,
                year: year
            )
            do {
                let remoteResult = try await client.search(params)
                let localized = localizeFolderPaths(remoteResult.searchResponse, vaultRoot: normalizedRoot)
                return SearchServiceResult(
                    response: localized,
                    warning: remoteResult.warning,
                    source: .remote
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as RemoteSearchError {
                let store = try borrowStore(vaultRoot: normalizedRoot)
                let fallback = try VaultSearch(store: store).search(
                    query: cleaned,
                    embedder: IdleEmbedder(),
                    mode: .lexical,
                    top: limit,
                    collection: collection,
                    tag: tag,
                    year: yearRange,
                    matrix: nil
                )
                let elapsed = max(0, Int(Date().timeIntervalSince(started) * 1000))
                let timedFallback = SearchResponse(
                    query: fallback.query,
                    mode: fallback.mode,
                    tookMs: max(elapsed, fallback.tookMs),
                    results: fallback.results
                )
                return SearchServiceResult(
                    response: timedFallback,
                    warning: Self.remoteFallbackWarning(error),
                    source: .localLexicalFallback
                )
            } catch {
                let store = try borrowStore(vaultRoot: normalizedRoot)
                let fallback = try VaultSearch(store: store).search(
                    query: cleaned,
                    embedder: IdleEmbedder(),
                    mode: .lexical,
                    top: limit,
                    collection: collection,
                    tag: tag,
                    year: yearRange,
                    matrix: nil
                )
                let elapsed = max(0, Int(Date().timeIntervalSince(started) * 1000))
                let timedFallback = SearchResponse(
                    query: fallback.query,
                    mode: fallback.mode,
                    tookMs: max(elapsed, fallback.tookMs),
                    results: fallback.results
                )
                return SearchServiceResult(
                    response: timedFallback,
                    warning: Self.remoteFallbackWarning(error),
                    source: .localLexicalFallback
                )
            }
        }

        epoch += 1
        releaseTask?.cancel()
        releaseTask = nil

        let store = try borrowStore(vaultRoot: normalizedRoot)
        let chunkCount = try store.database.read { database in
            try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM chunks") ?? 0
        }

        var warning: String?
        var used = mode
        let activeEmbedder: any TextEmbedder
        if mode == .lexical || chunkCount == 0 {
            activeEmbedder = IdleEmbedder()
        } else {
            do {
                activeEmbedder = try await borrowEmbedder()
            } catch let error as EmbedderError {
                guard fallbackToLocalLexicalOnEmbedderError else {
                    throw error
                }
                used = .lexical
                activeEmbedder = IdleEmbedder()
                warning = Self.fallbackWarning(error)
            }
        }

        let matrix: VectorMatrix?
        if used != .lexical && chunkCount > 0 {
            matrix = try await borrowMatrix(vaultRoot: normalizedRoot, store: store)
        } else {
            matrix = nil
        }

        let response = try VaultSearch(store: store).search(
            query: cleaned,
            embedder: activeEmbedder,
            mode: used,
            top: limit,
            collection: collection,
            tag: tag,
            year: yearRange,
            matrix: matrix
        )
        if self.embedder != nil || self.cachedMatrix != nil || self.cachedStore != nil {
            scheduleRelease()
        }
        return SearchServiceResult(response: response, warning: warning, source: .local)
    }

    public func query(
        vaultRoot: URL,
        query: String,
        mode: SearchMode = .hybrid,
        top: Int = 8,
        collectionKey: String? = nil,
        tag: String? = nil,
        year: Int? = nil,
        yearSpec: String? = nil
    ) async throws -> AppSearchResponse {
        let cleaned = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw AppSearchError.emptyQuery }
        let started = Date()

        let limit = min(50, max(1, top))
        let virtualCollections: Set<String> = ["all", "recent", "unfiled", "reading", "inbox", "starred", "trash"]
        let collection = collectionKey.flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || virtualCollections.contains(trimmed) { return nil }
            return trimmed
        }
        let resolvedYear = yearSpec.flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } ?? year.map(String.init)

        let result: SearchServiceResult
        do {
            result = try await search(
                vaultRoot: vaultRoot,
                query: cleaned,
                mode: mode,
                top: limit,
                collection: collection,
                tag: tag,
                year: resolvedYear,
                fallbackToLocalLexicalOnEmbedderError: true
            )
        } catch let error as AppSearchError {
            throw error
        } catch let error as LibraryError {
            switch error {
            case .vaultNotFound, .databaseNotFound:
                throw AppSearchError.invalidVault
            default:
                throw AppSearchError.failed
            }
        } catch is SearchError {
            throw AppSearchError.failed
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AppSearchError.failed
        }

        let normalizedRoot = vaultRoot.standardizedFileURL
        let attachments: [String: String]
        let matchedSources: [String: String]
        let searchHits = result.response.results
        if !searchHits.isEmpty,
           let store = try? borrowStore(vaultRoot: normalizedRoot),
           let hydrated = try? store.database.read({ database -> ([String: String], [String: String]) in
               let keys = searchHits.map(\.itemKey)
               let pdfMap = (try? Self.pdfKeys(database: database, itemKeys: keys)) ?? [:]
               let sourceMap = (try? Self.inferHitSources(database: database, hits: searchHits, query: cleaned)) ?? [:]
               return (pdfMap, sourceMap)
           }) {
            attachments = hydrated.0
            matchedSources = hydrated.1
        } else {
            attachments = [:]
            matchedSources = [:]
        }

        let hits = result.response.results.map { hit in
            let passages = hit.passages.map { passage in
                AppSearchPassage(
                    page: passage.pageNum,
                    text: Self.clip(passage.text),
                    score: passage.score
                )
            }
            let source = matchedSources[hit.itemKey] ?? (hit.pageNum != nil || !passages.isEmpty ? "pdf" : "meta")
            return AppSearchHit(
                itemKey: hit.itemKey,
                score: hit.score,
                page: hit.pageNum,
                snippet: Self.clip(hit.text),
                attachmentKey: attachments[hit.itemKey],
                passages: passages,
                source: source
            )
        }
        let elapsed = Int(Date().timeIntervalSince(started) * 1000)
        return AppSearchResponse(
            results: hits,
            mode: result.response.mode,
            elapsedMs: max(elapsed, 0),
            warning: result.warning
        )
    }

    public func invalidateEmbedder() {
        releaseTask?.cancel()
        releaseTask = nil
        embedderLoadTask?.cancel()
        embedderLoadTask = nil
        embedder?.release()
        embedder = nil
        cachedMatrix = nil
        cachedStore = nil
    }

    internal var hasCachedMatrix: Bool {
        cachedMatrix != nil
    }

    private func borrowRemoteTransport(timeout: TimeInterval) -> any HTTPTransport {
        if let cachedRemoteTransport, cachedRemoteTransport.timeout == timeout {
            return cachedRemoteTransport.transport
        }
        let transport = remoteTransportFactory(timeout)
        cachedRemoteTransport = (timeout, transport)
        return transport
    }

    private func localizeFolderPaths(_ response: SearchResponse, vaultRoot: URL) -> SearchResponse {
        guard !response.results.isEmpty, let store = try? borrowStore(vaultRoot: vaultRoot) else {
            return response
        }
        let keys = Array(Set(response.results.map(\.itemKey)))
        guard let relativeByItem = try? store.database.read({ database -> [String: String] in
            var map: [String: String] = [:]
            let batchSize = 500
            var index = 0
            while index < keys.count {
                let end = min(index + batchSize, keys.count)
                let batch = Array(keys[index..<end])
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
                let rows = try Row.fetchAll(
                    database,
                    sql: "SELECT zotero_key, folder_rel_path FROM items WHERE zotero_key IN (\(placeholders))",
                    arguments: StatementArguments(batch)
                )
                for row in rows {
                    let key: String = row["zotero_key"]
                    let relPath: String = row["folder_rel_path"]
                    map[key] = relPath
                }
                index = end
            }
            return map
        }) else {
            return response
        }
        var localized = response
        localized.results = response.results.map { hit in
            var copy = hit
            if let rel = relativeByItem[hit.itemKey] {
                copy.folderPath = store.absolutePath(rel) ?? store.vaultRoot.storagePath
            }
            return copy
        }
        return localized
    }

    private func borrowStore(vaultRoot: URL) throws -> LibraryStore {
        let dbURL = vaultRoot
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        let fileNumber = Self.systemFileNumber(at: dbURL)
        if let existing = cachedStore,
           existing.vaultRoot == vaultRoot,
           fileNumber != nil,
           existing.fileNumber == fileNumber {
            return existing.store
        }
        do {
            let opened = try LibraryStore.shared(vaultRoot: vaultRoot)
            let openedNumber = Self.systemFileNumber(at: dbURL)
            cachedStore = (vaultRoot, openedNumber, opened)
            cachedMatrix = nil
            return opened
        } catch {
            cachedStore = nil
            cachedMatrix = nil
            throw AppSearchError.invalidVault
        }
    }

    private static func systemFileNumber(at url: URL) -> UInt64? {
        guard let value = try? FileManager.default.attributesOfItem(atPath: url.storagePath)[.systemFileNumber] else {
            return nil
        }
        if let number = value as? NSNumber {
            return number.uint64Value
        }
        return value as? UInt64
    }

    private func borrowMatrix(vaultRoot: URL, store: LibraryStore) async throws -> VectorMatrix {
        let chunkGeneration = try store.database.chunkGeneration()
        if let cached = cachedMatrix,
           cached.vaultRoot == vaultRoot,
           cached.chunkGeneration == chunkGeneration {
            return cached.matrix
        }
        let (loaded, generationAfterLoad): (VectorMatrix, Int64) = try store.database.read { database in
            let generation = try DatabaseStore.chunkGeneration(in: database)
            let matrix = try VectorMatrix.load(from: database, dimension: matrixDimension)
            return (matrix, generation)
        }
        cachedMatrix = (vaultRoot, generationAfterLoad, loaded)
        if let onMatrixLoad {
            await onMatrixLoad()
        }
        return loaded
    }

    private func borrowEmbedder() async throws -> any TextEmbedder {
        if let embedder { return embedder.instance }
        if let existing = embedderLoadTask {
            let created = try await existing.value
            return self.embedder?.instance ?? created.instance
        }
        let loader = loadEmbedder
        let task = Task<LoadedEmbedder, Error> {
            try await loader()
        }
        embedderLoadTask = task
        do {
            let created = try await task.value
            if embedderLoadTask == task {
                embedderLoadTask = nil
            }
            if task.isCancelled {
                created.release()
                throw CancellationError()
            }
            self.embedder = created
            return created.instance
        } catch {
            if embedderLoadTask == task {
                embedderLoadTask = nil
            }
            throw error
        }
    }

    private func scheduleRelease() {
        releaseTask?.cancel()
        let stamp = epoch
        let idle = idle
        releaseTask = Task {
            do {
                try await Task.sleep(for: idle)
            } catch {
                return
            }
            self.release(ifEpoch: stamp)
        }
    }

    private func release(ifEpoch stamp: Int) {
        guard stamp == epoch, embedderLoadTask == nil else { return }
        embedder?.release()
        embedder = nil
        cachedMatrix = nil
        cachedStore = nil
        releaseTask = nil
    }

    private static func pdfKeys(database: Database, itemKeys: [String]) throws -> [String: String] {
        guard !itemKeys.isEmpty else { return [:] }
        let uniqueKeys = Array(Set(itemKeys)).sorted()
        var found: [String: String] = [:]
        found.reserveCapacity(uniqueKeys.count)
        let batchSize = 500
        var index = 0
        while index < uniqueKeys.count {
            let end = min(index + batchSize, uniqueKeys.count)
            let batch = Array(uniqueKeys[index..<end])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
            let rows = try Row.fetchAll(
                database,
                sql: """
                SELECT parent_item_key, zotero_key
                FROM (
                    SELECT
                        parent_item_key,
                        zotero_key,
                        ROW_NUMBER() OVER (
                            PARTITION BY parent_item_key
                            ORDER BY CASE local_state WHEN 'present' THEN 0 WHEN 'dirty' THEN 1 ELSE 2 END, zotero_key
                        ) AS rn
                    FROM attachments
                    WHERE parent_item_key IN (\(placeholders))
                      AND content_type = 'application/pdf'
                )
                WHERE rn = 1
                """,
                arguments: StatementArguments(batch)
            )
            for row in rows {
                let parentKey: String = row["parent_item_key"]
                let attachmentKey: String = row["zotero_key"]
                found[parentKey] = attachmentKey
            }
            index = end
        }
        return found
    }

    private static func inferHitSources(database: Database, hits: [SearchHit], query: String) throws -> [String: String] {
        guard !hits.isEmpty else { return [:] }
        var sources: [String: String] = [:]
        sources.reserveCapacity(hits.count)

        var candidateKeySet: Set<String> = []
        for hit in hits {
            if hit.pageNum != nil || !hit.passages.isEmpty {
                sources[hit.itemKey] = "pdf"
            } else if sources[hit.itemKey] == nil {
                candidateKeySet.insert(hit.itemKey)
            }
        }
        candidateKeySet.subtract(sources.keys)
        let candidateKeys = candidateKeySet.sorted()
        guard !candidateKeys.isEmpty else { return sources }

        var seenKeywords: Set<String> = []
        var keywords: [String] = []
        for raw in SearchTextTokenizer.queryKeywords(from: query) {
            let lowered = raw.lowercased()
            if !lowered.isEmpty && seenKeywords.insert(lowered).inserted {
                keywords.append(lowered)
            }
        }

        if !keywords.isEmpty {
            let matchClauses = Array(repeating: "instr(lowered_content, ?) > 0", count: keywords.count)
                .joined(separator: " OR ")
            let batchSize = 500

            var annotationMatched: Set<String> = []
            var index = 0
            while index < candidateKeys.count {
                let end = min(index + batchSize, candidateKeys.count)
                let batch = Array(candidateKeys[index..<end])
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
                let matched = try String.fetchAll(
                    database,
                    sql: """
                    SELECT DISTINCT parent_item_key
                    FROM (
                        SELECT
                            parent_item_key,
                            quillore_lower(COALESCE(text, '') || ' ' || COALESCE(comment, '')) AS lowered_content
                        FROM annotations
                        WHERE parent_item_key IN (\(placeholders))
                    )
                    WHERE \(matchClauses)
                    """,
                    arguments: StatementArguments(batch + keywords)
                )
                for key in matched {
                    annotationMatched.insert(key)
                    sources[key] = "annotation"
                }
                index = end
            }

            let remainingKeys = candidateKeys.filter { !annotationMatched.contains($0) }
            index = 0
            while index < remainingKeys.count {
                let end = min(index + batchSize, remainingKeys.count)
                let batch = Array(remainingKeys[index..<end])
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
                let matched = try String.fetchAll(
                    database,
                    sql: """
                    SELECT DISTINCT parent_item_key
                    FROM (
                        SELECT
                            parent_item_key,
                            quillore_lower(markdown) AS lowered_content
                        FROM notes
                        WHERE parent_item_key IN (\(placeholders))
                    )
                    WHERE \(matchClauses)
                    """,
                    arguments: StatementArguments(batch + keywords)
                )
                for key in matched {
                    sources[key] = "note"
                }
                index = end
            }
        }

        for key in candidateKeys where sources[key] == nil {
            sources[key] = "meta"
        }
        return sources
    }

    private static func clip(_ text: String) -> String {
        let collapsed = EmbeddingContract.sanitizePassage(text)
        if collapsed.count <= 280 { return collapsed }
        return String(collapsed.prefix(280)) + "…"
    }

    private static func fallbackWarning(_ error: EmbedderError) -> String {
        switch error {
        case .neuralEngineUnavailable:
            return "这台 Mac 没有可用的神经网络引擎，已改为关键词检索。"
        case .modelNotFound, .tokenizerNotFound:
            return "未安装语义检索模型，已使用关键词检索（可在设置 → 语义检索中按需安装）。"
        default:
            return "嵌入模型无法加载，已改为关键词检索。"
        }
    }

    private static func remoteFallbackWarning(_ error: Error) -> String {
        if let remoteError = error as? RemoteSearchError {
            switch remoteError {
            case .timeout:
                return "远程语义检索主机响应超时，已自动降级为本地关键词检索。"
            case .unauthorized:
                return "远程语义检索鉴权失败，已自动降级为本地关键词检索。"
            case .unreachable:
                return "远程语义检索主机不可达，已自动降级为本地关键词检索。"
            case .httpError, .rpcError, .invalidResponse:
                return "远程语义检索服务异常，已自动降级为本地关键词检索。"
            }
        }
        return "远程语义检索不可用，已自动降级为本地关键词检索。"
    }
}

private struct IdleEmbedder: TextEmbedder {
    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        throw EmbedderError.predictionFailed("no embedding model was loaded")
    }
}
#endif
