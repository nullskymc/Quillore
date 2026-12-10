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

/// Loads the embedding model and chunk `VectorMatrix` on the first semantic or hybrid query,
/// reuses them across later queries (invalidating the matrix automatically via SQLite
/// `PRAGMA data_version` on external writes), and drops both after `idle` with no queries.
public actor QuilloreSearchService {
    public static let shared = QuilloreSearchService()

    private let loadEmbedder: @Sendable () async throws -> LoadedEmbedder
    private let matrixDimension: Int
    private let onMatrixLoad: (@Sendable () async -> Void)?
    private let idle: Duration

    private var embedder: LoadedEmbedder?
    private var cachedStore: (vaultRoot: URL, fileNumber: UInt64?, store: LibraryStore)?
    private var cachedMatrix: (vaultRoot: URL, dataVersion: Int64, matrix: VectorMatrix)?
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
        idle: Duration = .seconds(60)
    ) {
        self.loadEmbedder = {
            let created = try await loadEmbedder()
            return LoadedEmbedder(instance: created, release: { created.release() })
        }
        self.matrixDimension = EmbeddingContract.vectorDimension
        self.onMatrixLoad = nil
        self.idle = idle
    }

    internal init(
        loadTextEmbedder: @escaping @Sendable () async throws -> any TextEmbedder,
        matrixDimension: Int = EmbeddingContract.vectorDimension,
        onMatrixLoad: (@Sendable () async -> Void)? = nil,
        idle: Duration = .seconds(60)
    ) {
        self.loadEmbedder = {
            let created = try await loadTextEmbedder()
            return LoadedEmbedder(instance: created, release: {})
        }
        self.matrixDimension = matrixDimension
        self.onMatrixLoad = onMatrixLoad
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

        let normalizedRoot = vaultRoot.standardizedFileURL
        let store = try borrowStore(vaultRoot: normalizedRoot)
        let chunkCount: Int
        do {
            chunkCount = try store.database.read { database in
                try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM chunks") ?? 0
            }
        } catch {
            throw AppSearchError.failed
        }

        let limit = min(50, max(1, top))
        let collection = collectionKey.flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == "all" || trimmed == "recent" || trimmed == "unfiled" { return nil }
            return trimmed
        }
        let yearRange: YearRange?
        do {
            yearRange = try year.map { try YearRange.parse(String($0)) }
        } catch {
            throw AppSearchError.failed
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
                used = .lexical
                activeEmbedder = IdleEmbedder()
                warning = Self.fallbackWarning(error)
            }
        }

        let matrix: VectorMatrix?
        if used != .lexical && chunkCount > 0 {
            do {
                matrix = try await borrowMatrix(vaultRoot: normalizedRoot, store: store)
            } catch {
                throw AppSearchError.failed
            }
        } else {
            matrix = nil
        }

        let response: SearchResponse
        do {
            response = try VaultSearch(store: store).search(
                query: cleaned,
                embedder: activeEmbedder,
                mode: used,
                top: limit,
                collection: collection,
                tag: tag,
                year: yearRange,
                matrix: matrix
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
        if self.embedder != nil || self.cachedMatrix != nil || self.cachedStore != nil {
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
        cachedMatrix = nil
        cachedStore = nil
    }

    internal var hasCachedMatrix: Bool {
        cachedMatrix != nil
    }

    private func borrowStore(vaultRoot: URL) throws -> LibraryStore {
        let dbURL = vaultRoot
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("library.sqlite")
        let fileNumber = (try? FileManager.default.attributesOfItem(atPath: dbURL.path)[.systemFileNumber]) as? UInt64
        if let existing = cachedStore,
           existing.vaultRoot == vaultRoot,
           fileNumber != nil,
           existing.fileNumber == fileNumber {
            return existing.store
        }
        do {
            let opened = try LibraryStore(vaultRoot: vaultRoot)
            let openedNumber = (try? FileManager.default.attributesOfItem(atPath: dbURL.path)[.systemFileNumber]) as? UInt64
            cachedStore = (vaultRoot, openedNumber, opened)
            cachedMatrix = nil
            return opened
        } catch {
            cachedStore = nil
            cachedMatrix = nil
            throw AppSearchError.invalidVault
        }
    }

    private func borrowMatrix(vaultRoot: URL, store: LibraryStore) async throws -> VectorMatrix {
        let dataVersion: Int64 = try store.database.read { database in
            try Int64.fetchOne(database, sql: "PRAGMA data_version") ?? 0
        }
        if let cached = cachedMatrix,
           cached.vaultRoot == vaultRoot,
           cached.dataVersion == dataVersion {
            return cached.matrix
        }
        let (loaded, versionAfterLoad): (VectorMatrix, Int64) = try store.database.read { database in
            let version = try Int64.fetchOne(database, sql: "PRAGMA data_version") ?? dataVersion
            let matrix = try VectorMatrix.load(from: database, dimension: matrixDimension)
            return (matrix, version)
        }
        cachedMatrix = (vaultRoot, versionAfterLoad, loaded)
        if let onMatrixLoad {
            await onMatrixLoad()
        }
        return loaded
    }

    private func borrowEmbedder() async throws -> any TextEmbedder {
        if let embedder { return embedder.instance }
        let created = try await loadEmbedder()
        embedder = created
        return created.instance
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
        cachedMatrix = nil
        cachedStore = nil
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
