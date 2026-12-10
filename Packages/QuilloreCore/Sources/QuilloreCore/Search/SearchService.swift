import Foundation
import GRDB

public struct AppSearchHit: Codable, Equatable, Sendable {
    public var itemKey: String
    public var score: Double
    public var page: Int?
    public var snippet: String
    public var attachmentKey: String?

    public init(itemKey: String, score: Double, page: Int?, snippet: String, attachmentKey: String?) {
        self.itemKey = itemKey
        self.score = score
        self.page = page
        self.snippet = snippet
        self.attachmentKey = attachmentKey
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

/// Loads the embedding model on the first semantic or hybrid query, reuses it
/// across later queries, and drops it after `idle` with no queries.
public actor QuilloreSearchService {
    public static let shared = QuilloreSearchService()

    private let loadEmbedder: @Sendable () async throws -> CoreMLEmbedder
    private let idle: Duration
    private var embedder: CoreMLEmbedder?
    private var epoch = 0
    private var releaseTask: Task<Void, Never>?

    public init(
        loadEmbedder: @escaping @Sendable () async throws -> CoreMLEmbedder = {
            let location = EmbeddingContract.modelLocation()
            return try await CoreMLEmbedder.load(modelURL: location.model, tokenizerURL: location.tokenizer)
        },
        idle: Duration = .seconds(60)
    ) {
        self.loadEmbedder = loadEmbedder
        self.idle = idle
    }

    public func query(
        vaultRoot: URL,
        query: String,
        mode: SearchMode = .hybrid,
        top: Int = 8,
        collectionKey: String? = nil,
        tag: String? = nil,
        year: Int? = nil
    ) async throws -> AppSearchResponse {
        let cleaned = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw AppSearchError.emptyQuery }
        let started = Date()
        epoch += 1
        releaseTask?.cancel()
        releaseTask = nil

        let store: LibraryStore
        do {
            store = try LibraryStore(vaultRoot: vaultRoot)
        } catch {
            throw AppSearchError.invalidVault
        }
        let chunkCount = try store.database.read { database in
            try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM chunks") ?? 0
        }
        let limit = min(50, max(1, top))
        let collection = collectionKey.flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == "all" || trimmed == "recent" || trimmed == "unfiled" { return nil }
            return trimmed
        }
        let yearSpec = year.map(String.init)
        var warning: String?
        var used = mode
        let embedder: any TextEmbedder
        if mode == .lexical || chunkCount == 0 {
            embedder = IdleEmbedder()
        } else {
            do {
                embedder = try await borrowEmbedder()
            } catch let error as EmbedderError {
                used = .lexical
                embedder = IdleEmbedder()
                warning = Self.fallbackWarning(error)
            }
        }
        let response: SearchResponse
        do {
            response = try QuilloreSearch.search(
                query: cleaned,
                in: store,
                embedder: embedder,
                mode: used,
                top: limit,
                collection: collection,
                tag: tag,
                year: yearSpec
            )
        } catch is SearchError {
            throw AppSearchError.failed
        } catch {
            throw AppSearchError.failed
        }
        let attachments = try pdfKeys(store: store, itemKeys: response.results.map(\.itemKey))
        let hits = response.results.map { hit in
            AppSearchHit(
                itemKey: hit.itemKey,
                score: hit.score,
                page: hit.pageNum,
                snippet: Self.clip(hit.text),
                attachmentKey: attachments[hit.itemKey]
            )
        }
        if self.embedder != nil {
            scheduleRelease()
        }
        let elapsed = Int(Date().timeIntervalSince(started) * 1000)
        return AppSearchResponse(results: hits, mode: used.rawValue, elapsedMs: max(elapsed, 0), warning: warning)
    }

    public func invalidateEmbedder() {
        releaseTask?.cancel()
        releaseTask = nil
        embedder?.release()
        embedder = nil
    }

    private func borrowEmbedder() async throws -> CoreMLEmbedder {
        if let embedder { return embedder }
        let created = try await loadEmbedder()
        embedder = created
        return created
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
        guard stamp == epoch else { return }
        embedder?.release()
        embedder = nil
        releaseTask = nil
    }

    private func pdfKeys(store: LibraryStore, itemKeys: [String]) throws -> [String: String] {
        guard !itemKeys.isEmpty else { return [:] }
        return try store.database.read { database in
            var found: [String: String] = [:]
            for key in itemKeys where found[key] == nil {
                if let attachment = try String.fetchOne(
                    database,
                    sql: """
                    SELECT zotero_key FROM attachments
                    WHERE parent_item_key = ? AND content_type = 'application/pdf'
                    ORDER BY CASE local_state WHEN 'present' THEN 0 WHEN 'dirty' THEN 1 ELSE 2 END, zotero_key
                    LIMIT 1
                    """,
                    arguments: [key]
                ) {
                    found[key] = attachment
                }
            }
            return found
        }
    }

    private static func clip(_ text: String) -> String {
        let collapsed = text.split { $0.isNewline }.joined(separator: " ")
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
}

private struct IdleEmbedder: TextEmbedder {
    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        throw EmbedderError.predictionFailed("no embedding model was loaded")
    }
}
