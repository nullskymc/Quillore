import Foundation
import GRDB
import Testing
@testable import QuilloreCore

@Suite("Workspace redesign M4")
struct WorkspaceRedesignM4Tests {
    private func makeTempVault() throws -> (root: URL, store: LibraryStore) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-m4-\(UUID().uuidString)", isDirectory: true)
        try EmptyLibrary.create(at: root)
        let store = try LibraryStore(vaultRoot: root)
        return (root, store)
    }

    @Test func bibTeXImporterParsesNestedBracesEscapesAndMultipleEntries() throws {
        let sample = #"""
        @comment{Should be skipped cleanly}

        @article{Vaswani2017Attention,
          title = {{Attention Is All You Need}: {A} Study of Transformers \& Beyond},
          author = {Ashish Vaswani and Noam Shazeer and {Parmar, Niki}},
          journal = {Advances in Neural Information Processing Systems\_30},
          year = 2017,
          pages = {5998--6008},
          doi = {https://doi.org/10.5555/3295222.3295349}
        }

        @misc{Chen2024Arxiv,
          title = {Fast Speculative Decoding},
          author = {Charlie Chen},
          eprint = {2402.01234},
          archivePrefix = {arXiv},
          year = {2024}
        }
        """#

        let parsed = BibTeXImporter.parse(sample)
        #expect(parsed.count == 2)

        #expect(parsed[0].citeKey == "Vaswani2017Attention")
        #expect(parsed[0].itemType == "journalArticle")
        #expect(parsed[0].title == "Attention Is All You Need: A Study of Transformers & Beyond")
        #expect(parsed[0].authors == ["Ashish Vaswani", "Noam Shazeer", "Parmar, Niki"])
        #expect(parsed[0].venue == "Advances in Neural Information Processing Systems_30")
        #expect(parsed[0].year == 2017)
        #expect(parsed[0].pages == "5998-6008")
        #expect(parsed[0].doi == "10.5555/3295222.3295349")

        #expect(parsed[1].citeKey == "Chen2024Arxiv")
        #expect(parsed[1].itemType == "preprint")
        #expect(parsed[1].arxivID == "2402.01234")
        #expect(parsed[1].year == 2024)
    }

    @Test func bibTeXImportDeduplicatesByDOIArxivCiteKeyAndExportsAtomically() throws {
        let (root, store) = try makeTempVault()
        defer { try? FileManager.default.removeItem(at: root) }

        let topic = try store.createCollection(name: "Agents", parentKey: nil)
        let bib = #"""
        @inproceedings{Wu2026Beyond,
          title = {Beyond Static Tools},
          author = {Alice Wu and Bob Lin},
          booktitle = {ICML},
          year = {2026},
          doi = {10.1000/test.2026.1}
        }

        @misc{Lin2025Preprint,
          title = {Adaptive Rollouts},
          author = {Bob Lin},
          eprint = {2501.09999},
          archivePrefix = {arXiv},
          year = {2025}
        }
        """#

        let first = try store.importBibTeX(content: bib, collectionKeys: [topic.key], tags: ["v1"])
        #expect(first.importedCount == 2)
        #expect(first.duplicateCount == 0)
        #expect(first.itemKeys.count == 2)

        let topic2 = try store.createCollection(name: "Priority", parentKey: nil)
        let second = try store.importBibTeX(content: bib, collectionKeys: [topic2.key], tags: ["v2"])
        #expect(second.importedCount == 0)
        #expect(second.duplicateCount == 2)

        let snapshot = try store.appSnapshot()
        #expect(snapshot.items.count == 2)
        for item in snapshot.items {
            #expect(item.collectionKeys.contains(topic.key))
            #expect(item.collectionKeys.contains(topic2.key))
            #expect(item.tags.contains("v1"))
            #expect(item.tags.contains("v2"))
        }

        let outBibURL = root.appendingPathComponent("exports/refs.bib")
        let exportedCount = try BibTeXExporter.exportAtomic(store: store, collectionKey: topic.key, to: outBibURL)
        #expect(exportedCount == 2)
        let exportedText = try String(contentsOf: outBibURL, encoding: .utf8)
        #expect(exportedText.contains("Beyond Static Tools"))
        #expect(exportedText.contains("Adaptive Rollouts"))
    }

    @Test func autoExportBibConfigAndRunnerWriteValidRefsBib() throws {
        let (root, store) = try makeTempVault()
        defer { try? FileManager.default.removeItem(at: root) }

        let configDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-cfg-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: configDir) }

        let col = try store.createCollection(name: "Robotics", parentKey: nil)
        _ = try store.createItem(CreateItemInput(
            itemType: "conferencePaper",
            title: "Sim2Real Policy Transfer",
            authors: ["Jane Doe"],
            year: 2025,
            venue: "CoRL",
            collectionKeys: [col.key]
        ))

        let bibPath = root.appendingPathComponent("paper_draft/refs.bib").path
        let cfg = QuilloreUserConfigStore(directory: configDir)
        try cfg.setAutoExportBibRule(AutoExportBibRule(collectionKey: col.key, outputPath: bibPath, enabled: true))

        let loadedRules = try cfg.autoExportBibRules()
        #expect(loadedRules.count == 1)
        #expect(loadedRules[0].collectionKey == col.key)

        let total = AutoExportBibRunner.exportAll(vaultRoot: root, configDirectory: configDir)
        #expect(total == 1)
        let content = try String(contentsOfFile: bibPath, encoding: .utf8)
        #expect(content.contains("Sim2Real Policy Transfer"))

        try cfg.removeAutoExportBibRule(collectionKey: col.key)
        #expect(try cfg.autoExportBibRules().isEmpty)
    }

    @Test func proposeMetadataRefreshUpgradesPreprintToPublishedWithoutTouchingTags() async throws {
        let (root, store) = try makeTempVault()
        defer { try? FileManager.default.removeItem(at: root) }

        let key = try store.createItem(CreateItemInput(
            itemType: "preprint",
            title: "Learning World Models",
            authors: ["Ada Lovelace"],
            year: 2024,
            venue: "arXiv",
            doi: "10.1234/iclr.2025.42",
            tags: ["must-keep"]
        ))

        let crossrefJSON = #"""
        {
          "status": "ok",
          "message": {
            "DOI": "10.1234/iclr.2025.42",
            "type": "proceedings-article",
            "title": ["Learning World Models"],
            "author": [{"given": "Ada", "family": "Lovelace"}],
            "container-title": ["International Conference on Learning Representations (ICLR)"],
            "publisher": "OpenReview",
            "volume": "13",
            "page": "101-118",
            "published-print": {"date-parts": [[2025]]}
          }
        }
        """#

        let transport = MockBibCrossrefTransport(body: Data(crossrefJSON.utf8))
        let service = IngestService(transport: transport, sleeper: ImmediateRetrySleeper())
        let proposal = try await service.proposeMetadataRefresh(vaultRoot: root, itemKey: key)

        #expect(!proposal.changes.isEmpty)
        #expect(proposal.patch.venue == "International Conference on Learning Representations (ICLR)")
        #expect(proposal.patch.itemType == "conferencePaper")
        #expect(proposal.patch.year == 2025)
        #expect(proposal.patch.pages == "101-118")

        try store.updateItem(key: key, patch: proposal.patch)
        let after = try store.appSnapshot().items.first(where: { $0.key == key })
        #expect(after?.venue == "International Conference on Learning Representations (ICLR)")
        #expect(after?.tags == ["must-keep"])
    }

    @Test func proposeMetadataRefreshBackfillsAbstractFromArxivWhenCrossrefOmitsIt() async throws {
        let (root, store) = try makeTempVault()
        defer { try? FileManager.default.removeItem(at: root) }

        let key = try store.createItem(CreateItemInput(
            itemType: "conferencePaper",
            title: "Test Paper With Missing Abstract",
            authors: ["Grace Hopper"],
            year: 2025,
            venue: "ACL",
            doi: "10.18653/v1/2025.acl-long.1",
            arxivID: "2501.00001"
        ))

        let crossrefJSON = #"""
        {
          "status": "ok",
          "message": {
            "DOI": "10.18653/v1/2025.acl-long.1",
            "type": "proceedings-article",
            "title": ["Test Paper With Missing Abstract"],
            "author": [{"given": "Grace", "family": "Hopper"}],
            "container-title": ["Proceedings of ACL 2025"],
            "issued": {"date-parts": [[2025]]}
          }
        }
        """#
        let arxivAtom = #"""
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <id>http://arxiv.org/abs/2501.00001v1</id>
            <published>2025-01-01T00:00:00Z</published>
            <title>Test Paper With Missing Abstract</title>
            <summary>We introduce a method that fills missing abstracts reliably from arXiv when Crossref omits them.</summary>
            <author><name>Grace Hopper</name></author>
          </entry>
        </feed>
        """#

        let transport = IngestRouter([
            IngestRoute("api.crossref.org", text: crossrefJSON),
            IngestRoute("export.arxiv.org", text: arxivAtom),
        ])
        let service = IngestService(transport: transport, sleeper: ImmediateRetrySleeper())
        let proposal = try await service.proposeMetadataRefresh(vaultRoot: root, itemKey: key)

        #expect(proposal.source == "crossref+arxiv")
        #expect(proposal.patch.abstract == "We introduce a method that fills missing abstracts reliably from arXiv when Crossref omits them.")
        #expect(proposal.changes.contains { $0.field == "abstract" })

        try store.updateItem(key: key, patch: proposal.patch)
        let after = try store.appSnapshot().items.first(where: { $0.key == key })
        #expect(after?.abstract == "We introduce a method that fills missing abstracts reliably from arXiv when Crossref omits them.")
    }

    @Test func proposeMetadataRefreshDoesNotOverwriteExistingAbstract() async throws {
        let (root, store) = try makeTempVault()
        defer { try? FileManager.default.removeItem(at: root) }

        let key = try store.createItem(CreateItemInput(
            itemType: "conferencePaper",
            title: "Paper With Existing Abstract",
            authors: ["Alan Turing"],
            year: 2025,
            doi: "10.1000/existing",
            abstract: "User-curated abstract stays intact."
        ))

        let crossrefJSON = #"""
        {
          "status": "ok",
          "message": {
            "DOI": "10.1000/existing",
            "type": "proceedings-article",
            "title": ["Paper With Existing Abstract"],
            "abstract": "<jats:p>Remote abstract should not replace existing.</jats:p>",
            "issued": {"date-parts": [[2025]]}
          }
        }
        """#

        let transport = MockBibCrossrefTransport(body: Data(crossrefJSON.utf8))
        let service = IngestService(transport: transport, sleeper: ImmediateRetrySleeper())
        let proposal = try await service.proposeMetadataRefresh(vaultRoot: root, itemKey: key)

        #expect(proposal.patch.abstract == nil)
        #expect(!proposal.changes.contains { $0.field == "abstract" })
    }

    @Test func syncConflictResolverListsAndResolvesOutboxAndNoteConflicts() throws {
        let (root, store) = try makeTempVault()
        defer { try? FileManager.default.removeItem(at: root) }

        let col = try store.createCollection(name: "SyncTest", parentKey: nil)
        let itemKey = try store.createItem(CreateItemInput(
            itemType: "journalArticle",
            title: "Conflict Resolution Study",
            authors: ["Alan Turing"],
            year: 2025,
            collectionKeys: [col.key]
        ))

        let localNote = try store.saveNote(itemKey: itemKey, noteKey: nil, markdown: "# Local Heading\nLocal body text.")
        let noteKey = localNote.noteKey
        let folderRelPath: String = try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [itemKey]) ?? ""
        }
        let folderURL = try VaultLayout(root: root).url(relativePath: folderRelPath)
        let conflictFile = "notes.conflict-20261217T100000Z.md"
        let remoteRaw = """
        <!-- quillore-conflict: remote notes.md was kept because both sides edited -->
        <!-- quillore-note: \(noteKey) -->
        # Remote Heading
        Cloud body text.
        """
        try Data(remoteRaw.utf8).write(to: folderURL.appendingPathComponent(conflictFile), options: .atomic)
        try store.database.write { db in
            try db.execute(sql: "UPDATE notes SET sync_state = 'conflict' WHERE parent_item_key = ?", arguments: [itemKey])
        }

        // Also seed an outbox conflict
        let outbox = try SyncOutbox(database: store.database)
        let row = try outbox.enqueue(entityType: "item", entityKey: itemKey, operation: "upsert", payloadJSON: "{\"title\":\"Local\"}")
        try outbox.markConflict(id: row.id, detail: "version mismatch 412")

        let conflicts = try SyncConflictResolver.list(vaultRoot: root)
        #expect(conflicts.contains(where: { $0.kind == "outbox" && $0.entityKey == itemKey }))
        #expect(conflicts.contains(where: { $0.kind == "note" && $0.itemKey == itemKey && $0.remoteContent.contains("Cloud body text.") }))

        let noteConflictID = "note:\(itemKey):\(conflictFile)"
        try SyncConflictResolver.resolve(
            vaultRoot: root,
            id: noteConflictID,
            strategy: .merged,
            mergedContent: "<!-- quillore-note: \(noteKey) -->\n# Merged Heading\nBoth edits combined."
        )
        #expect(!FileManager.default.fileExists(atPath: folderURL.appendingPathComponent(conflictFile).path))
        let noteStates: [String] = try store.database.read { db in
            try String.fetchAll(db, sql: "SELECT sync_state FROM notes WHERE parent_item_key = ?", arguments: [itemKey])
        }
        #expect(noteStates == ["dirty"])

        try SyncConflictResolver.resolve(vaultRoot: root, id: "outbox:\(row.id)", strategy: .keepRemote)
        #expect(SyncConflictResolver.count(vaultRoot: root) == 0)
    }

    @Test func syncConflictResolverCountDoesNotScanUnindexedFoldersAndReconcilesLazily() throws {
        let (root, store) = try makeTempVault()
        defer {
            LibraryStore.evictCached(vaultRoot: root)
            try? FileManager.default.removeItem(at: root)
        }

        let itemKey = try store.createItem(CreateItemInput(
            itemType: "journalArticle",
            title: "Indexed Count Study",
            authors: ["Grace Hopper"],
            year: 2025,
            collectionKeys: []
        ))
        let folderRelPath: String = try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [itemKey]) ?? ""
        }
        let folderURL = try VaultLayout(root: root).url(relativePath: folderRelPath)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let conflictFile = "notes.conflict-20261218T100000Z.md"
        try Data("<!-- quillore-conflict: remote -->\nExternal body".utf8)
            .write(to: folderURL.appendingPathComponent(conflictFile), options: .atomic)

        // Because backfill already ran on vault creation and the file was added externally,
        // SQLite-only count() and non-reconciling list() must not scan the folder.
        #expect(SyncConflictResolver.count(vaultRoot: root) == 0)
        #expect(try SyncConflictResolver.list(vaultRoot: root, reconcile: false).isEmpty)

        // Lazy reconciliation discovers and indexes the externally created conflict file.
        let reconciled = try SyncConflictResolver.list(vaultRoot: root, reconcile: true)
        #expect(reconciled.count == 1)
        #expect(reconciled[0].id == "note:\(itemKey):\(conflictFile)")
        #expect(SyncConflictResolver.count(vaultRoot: root) == 1)

        // Deleting the file manually on disk prunes the stale note_conflicts row without crashing.
        try FileManager.default.removeItem(at: folderURL.appendingPathComponent(conflictFile))
        #expect(try SyncConflictResolver.list(vaultRoot: root, reconcile: false).isEmpty)
        #expect(SyncConflictResolver.count(vaultRoot: root) == 0)
    }

    @Test func syncConflictResolverBackfillsPreExistingConflictFilesOnUpgrade() throws {
        let (root, store) = try makeTempVault()
        defer {
            LibraryStore.evictCached(vaultRoot: root)
            try? FileManager.default.removeItem(at: root)
        }

        let itemKey = try store.createItem(CreateItemInput(
            itemType: "journalArticle",
            title: "Upgrade Backfill Study",
            authors: ["Ada Lovelace"],
            year: 2025,
            collectionKeys: []
        ))
        let folderRelPath: String = try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [itemKey]) ?? ""
        }
        let folderURL = try VaultLayout(root: root).url(relativePath: folderRelPath)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let conflictFile = "notes.conflict-20261219T100000Z.md"
        try Data("<!-- quillore-conflict: remote -->\nPre-upgrade body".utf8)
            .write(to: folderURL.appendingPathComponent(conflictFile), options: .atomic)

        // Simulate a pre-upgrade vault that has not run the one-time backfill yet.
        try store.database.write { db in
            try db.execute(sql: "DELETE FROM note_conflicts")
            try db.execute(sql: "DELETE FROM sync_state WHERE key = 'note_conflicts_backfilled'")
            try db.execute(sql: "PRAGMA user_version = 2")
        }
        LibraryStore.evictCached(vaultRoot: root)

        // Opening via SyncConflictResolver.count triggers LibraryStore.init -> applySchema -> backfillIfNeeded.
        #expect(SyncConflictResolver.count(vaultRoot: root) == 1)
        let conflicts = try SyncConflictResolver.list(vaultRoot: root)
        #expect(conflicts.count == 1)
        #expect(conflicts[0].id == "note:\(itemKey):\(conflictFile)")
        #expect(conflicts[0].remoteContent.contains("Pre-upgrade body"))
    }

    @Test func bibTeXImportBatchesWritesAndReprojectForNewAndDuplicateEntries() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-m4-batch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try EmptyLibrary.create(at: root)

        let recorder = M4SQLRecorder()
        let store = try LibraryStore(vaultRoot: root, sqlObserver: { sql in
            recorder.record(sql)
        })

        let colA = try store.createCollection(name: "BatchA", parentKey: nil)
        let colB = try store.createCollection(name: "BatchB", parentKey: nil)

        let entryCount = 20
        let firstBib = (1...entryCount).map { idx in
            """
            @inproceedings{Author\(idx)2026Paper,
              title = {Batched BibTeX Paper \(idx)},
              author = {Alice Author\(idx) and Bob Coauthor\(idx)},
              booktitle = {NeurIPS},
              year = {2026},
              doi = {10.1000/batch.\(idx)}
            }
            """
        }.joined(separator: "\n\n")

        recorder.reset()
        let writeGenBeforeFirst = store.database.writeGeneration
        let first = try store.importBibTeX(content: firstBib, collectionKeys: [colA.key], tags: ["batch-v1"])

        #expect(first.importedCount == entryCount)
        #expect(first.duplicateCount == 0)
        #expect(first.errors.isEmpty)
        #expect(first.itemKeys.count == entryCount)
        #expect(store.database.writeGeneration == writeGenBeforeFirst + 1)

        let firstStatements = recorder.snapshot()
        let firstBeginWrites = firstStatements.filter { $0.uppercased().contains("BEGIN IMMEDIATE") }
        let firstReprojects = firstStatements.filter {
            $0.localizedCaseInsensitiveContains("SELECT item_key, collection_key FROM collection_items ORDER BY item_key, collection_key")
        }
        #expect(firstBeginWrites.count == 1)
        #expect(firstReprojects.count == 1)

        // Verify sidecar files, FTS, and sync outbox for imported items
        let foldersByKey: [String: String] = try store.database.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT zotero_key, folder_rel_path FROM items")
            return Dictionary(uniqueKeysWithValues: rows.map { ($0["zotero_key"] as String, $0["folder_rel_path"] as String) })
        }
        for key in first.itemKeys {
            let folderRelPath = try #require(foldersByKey[key])
            let folderURL = root.appendingPathComponent(folderRelPath)
            #expect(FileManager.default.fileExists(atPath: folderURL.appendingPathComponent("meta.json").path))
            #expect(FileManager.default.fileExists(atPath: folderURL.appendingPathComponent("notes.md").path))
            #expect(FileManager.default.fileExists(atPath: folderURL.appendingPathComponent("annotations.json").path))
        }
        let ftsCount = try store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fts_items") ?? 0
        }
        #expect(ftsCount == entryCount)

        // Second import: all 20 duplicates + 10 brand new entries, applying colB + batch-v2
        let extraNewCount = 10
        let extraBib = ((entryCount + 1)...(entryCount + extraNewCount)).map { idx in
            """
            @article{Author\(idx)2026Paper,
              title = {Batched BibTeX Paper \(idx)},
              author = {Carol Author\(idx)},
              journal = {JMLR},
              year = {2026},
              doi = {10.1000/batch.\(idx)}
            }
            """
        }.joined(separator: "\n\n")
        let mixedBib = firstBib + "\n\n" + extraBib

        recorder.reset()
        let writeGenBeforeSecond = store.database.writeGeneration
        let second = try store.importBibTeX(content: mixedBib, collectionKeys: [colB.key], tags: ["batch-v2"])

        #expect(second.importedCount == extraNewCount)
        #expect(second.duplicateCount == entryCount)
        #expect(second.errors.isEmpty)
        #expect(second.itemKeys.count == entryCount + extraNewCount)
        #expect(store.database.writeGeneration == writeGenBeforeSecond + 1)

        let secondStatements = recorder.snapshot()
        let secondBeginWrites = secondStatements.filter { $0.uppercased().contains("BEGIN IMMEDIATE") }
        let secondReprojects = secondStatements.filter {
            $0.localizedCaseInsensitiveContains("SELECT item_key, collection_key FROM collection_items ORDER BY item_key, collection_key")
        }
        #expect(secondBeginWrites.count == 1)
        #expect(secondReprojects.count == 1)

        let snapshot = try store.appSnapshot()
        #expect(snapshot.items.count == entryCount + extraNewCount)
        let firstKeySet = Set(first.itemKeys)
        for item in snapshot.items {
            #expect(item.collectionKeys.contains(colB.key))
            #expect(item.tags.contains("batch-v2"))
            if firstKeySet.contains(item.key) {
                #expect(item.collectionKeys.contains(colA.key))
                #expect(item.tags.contains("batch-v1"))
            }
        }
    }

    @Test func bibTeXImportCapturesMalformedEntryErrorsWithoutAbortingValidEntries() throws {
        let (root, store) = try makeTempVault()
        defer { try? FileManager.default.removeItem(at: root) }

        let col = try store.createCollection(name: "MixedImport", parentKey: nil)
        let bib = #"""
        @article{ValidOne2026,
          title = {First Valid Paper},
          author = {Alice Smith},
          year = {2026},
          doi = {10.1000/valid.1}
        }

        @article{MissingTitle2026,
          author = {Bob Builder},
          year = {2026}
        }

        @article{BlankTitle2026,
          title = {   },
          author = {Eve Example},
          year = {2026}
        }

        @inproceedings{ValidTwo2026,
          title = {Second Valid Paper},
          author = {Carol Jones},
          booktitle = {ICML},
          year = {2026},
          doi = {10.1000/valid.2}
        }
        """#

        let summary = try store.importBibTeX(content: bib, collectionKeys: [col.key], tags: ["valid"])
        #expect(summary.importedCount == 2)
        #expect(summary.duplicateCount == 0)
        #expect(summary.itemKeys.count == 2)
        #expect(summary.errors.count == 2)
        #expect(summary.errors.contains { $0.contains("MissingTitle2026") })
        #expect(summary.errors.contains { $0.contains("BlankTitle2026") })

        let snapshot = try store.appSnapshot()
        #expect(snapshot.items.count == 2)
        #expect(Set(snapshot.items.map(\.title)) == Set(["First Valid Paper", "Second Valid Paper"]))
    }
}

private final class M4SQLRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var statements: [String] = []

    func record(_ sql: String) {
        lock.lock()
        statements.append(sql)
        lock.unlock()
    }

    func reset() {
        lock.lock()
        statements.removeAll()
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return statements
    }
}

private struct MockBibCrossrefTransport: HTTPTransport {
    let body: Data

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        HTTPResponse(
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            body: body
        )
    }
}
