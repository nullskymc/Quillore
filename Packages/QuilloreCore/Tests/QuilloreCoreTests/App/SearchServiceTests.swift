import Foundation
import Testing
@testable import QuilloreCore

@Suite("App search service")
struct SearchServiceTests {
    @Test func missingModelFallsBackToLexicalAndReusesALoadedModel() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-search-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(vaultRoot: root)
        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES ('AAAAAAAA', 'preprint', 'entropy minimization', 'library/AAAAAAAA', '{}', 1, 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, updated_at
                ) VALUES ('CCCCCCCC', 'AAAAAAAA', 'paper.pdf', 'application/pdf', 'library/AAAAAAAA/paper.pdf', 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO chunks (
                    chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
                ) VALUES ('c1', 'AAAAAAAA', 'CCCCCCCC', 'abc', 2, 0, 'entropy minimization', X'00')
                """
            )
            try db.execute(
                sql: """
                INSERT INTO fts_items (item_key, title, creators, abstract, notes, tags)
                VALUES ('AAAAAAAA', 'entropy minimization', '', '', '', '')
                """
            )
        }

        let loads = LoadCounter()
        let service = QuilloreSearchService(loadEmbedder: {
            await loads.add()
            throw EmbedderError.modelNotFound("/missing")
        }, idle: .milliseconds(20))
        let fallback = try await service.query(vaultRoot: root, query: "entropy", mode: .hybrid, top: 5)
        #expect(fallback.mode == "lexical")
        #expect(fallback.warning == "未安装语义检索模型，已使用关键词检索（可在设置 → 语义检索中按需安装）。")
        #expect(fallback.results.first?.itemKey == "AAAAAAAA")
        #expect(fallback.results.first?.page == 2)
        #expect(fallback.results.first?.attachmentKey == "CCCCCCCC")
        #expect(await loads.count == 1)

        let lexical = QuilloreSearchService(loadEmbedder: {
            await loads.add()
            throw EmbedderError.modelNotFound("/missing")
        })
        let keyword = try await lexical.query(vaultRoot: root, query: "entropy", mode: .lexical)
        #expect(keyword.mode == "lexical")
        #expect(keyword.warning == nil)
        #expect(await loads.count == 1)
    }
}

private actor LoadCounter {
    private(set) var count = 0

    func add() {
        count += 1
    }
}
