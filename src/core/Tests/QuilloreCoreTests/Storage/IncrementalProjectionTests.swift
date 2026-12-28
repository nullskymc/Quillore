import Darwin
import Foundation
import GRDB
import XCTest
@testable import QuilloreCore

private final class IncrementalSQLRecorder: @unchecked Sendable {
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
        let copy = statements
        lock.unlock()
        return copy
    }
}

final class IncrementalProjectionTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            let collections = root.appendingPathComponent("collections", isDirectory: true)
            _ = chmod(collections.storagePath, 0o755)
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    func testNoOpMutationsPerformZeroCollectionScansAndZeroFilesystemOps() throws {
        let (root, store, recorder) = try makeRecordedVault()
        let layout = VaultLayout(root: root)
        try FileManager.default.createDirectory(at: layout.collectionsDirectoryURL, withIntermediateDirectories: true)

        // Make collections/ completely inaccessible so any filesystem touch inside collections/ fails.
        let collectionsPath = layout.collectionsDirectoryURL.storagePath
        XCTAssertEqual(chmod(collectionsPath, 0o000), 0)
        defer { _ = chmod(collectionsPath, 0o755) }

        // 1. createCollection: zero collection_items reads, zero collections/ FS ops.
        recorder.reset()
        let col = try store.createCollection(name: "EmptyCollection", parentKey: nil)
        let createColSQL = recorder.snapshot()
        XCTAssertTrue(
            createColSQL.filter { $0.localizedCaseInsensitiveContains("collection_items") }.isEmpty,
            "createCollection should not touch collection_items: \(createColSQL)"
        )

        // 2. createItem: zero SELECTs on collection_items, zero collections/ FS ops.
        recorder.reset()
        let itemKey = try store.createItem(CreateItemInput(
            itemType: "preprint",
            title: "No-Op Projection Paper",
            authors: ["Grace Hopper"],
            year: 2025,
            collectionKeys: [col.key],
            tags: ["initial"]
        ))
        let createItemSQL = recorder.snapshot()
        XCTAssertTrue(
            createItemSQL.filter {
                $0.localizedCaseInsensitiveContains("SELECT")
                    && $0.localizedCaseInsensitiveContains("collection_items")
                    && !$0.localizedCaseInsensitiveContains("WHERE item_key =")
            }.isEmpty,
            "createItem should not scan collection_items: \(createItemSQL)"
        )

        // 3. Tag-only batchOrganize: zero collection_items queries, zero collections/ FS ops.
        recorder.reset()
        try store.batchOrganize(
            itemKeys: [itemKey],
            addCollections: [],
            removeCollections: [],
            addTags: ["batch-tag"],
            removeTags: ["initial"]
        )
        let batchTagSQL = recorder.snapshot()
        XCTAssertTrue(
            batchTagSQL.filter {
                $0.localizedCaseInsensitiveContains("SELECT")
                    && $0.localizedCaseInsensitiveContains("collection_items")
                    && !$0.localizedCaseInsensitiveContains("WHERE item_key =")
            }.isEmpty,
            "Tag-only batchOrganize should not scan collection_items: \(batchTagSQL)"
        )
    }

    func testIncrementalCRUDMutationsTouchOnlyAffectedItemsAndMatchFullReproject() throws {
        let (root, store, recorder) = try makeRecordedVault()
        let layout = VaultLayout(root: root)
        let scratch = try makeTempDir(prefix: "QuilloreScratch")

        let pdf1 = scratch.appendingPathComponent("paper.pdf")
        let pdf2 = scratch.appendingPathComponent("supplement.pdf")
        let txt = scratch.appendingPathComponent("readme.txt")
        try Data("%PDF-1.4\n1\n%%EOF\n".utf8).write(to: pdf1)
        try Data("%PDF-1.4\n2\n%%EOF\n".utf8).write(to: pdf2)
        try Data("plain text".utf8).write(to: txt)

        let colAlpha = try store.createCollection(name: "Alpha", parentKey: nil)
        let colBeta = try store.createCollection(name: "Beta", parentKey: nil)
        let colParent = try store.createCollection(name: "Parent", parentKey: nil)
        let colChild = try store.createCollection(name: "Child", parentKey: colParent.key)
        let colGrandchild = try store.createCollection(name: "Grandchild", parentKey: colChild.key)
        let colUnrelated = try store.createCollection(name: "Unrelated", parentKey: nil)

        let unrelatedKey = try store.createItem(CreateItemInput(
            title: "Unrelated Paper",
            authors: ["Alan Turing"],
            year: 2024,
            collectionKeys: [colUnrelated.key]
        ))
        _ = try store.attachLocalFile(itemKey: unrelatedKey, sourceURL: pdf1)

        // Plant a sentinel in an unrelated collection directory. Full reproject() would remove it;
        // incremental operations must leave it untouched.
        let sentinelDir = layout.collectionsDirectoryURL.appendingPathComponent("_Sentinel", isDirectory: true)
        try FileManager.default.createDirectory(at: sentinelDir, withIntermediateDirectories: true)
        let sentinelLink = sentinelDir.appendingPathComponent("keep.pdf")
        try FileManager.default.createSymbolicLink(
            atPath: sentinelLink.storagePath,
            withDestinationPath: "../../library/missing.pdf"
        )

        // Make Unrelated collection directory execute-only during each mutation so listing it fails if scanned.
        let unrelatedDir = layout.collectionsDirectoryURL.appendingPathComponent("Unrelated", isDirectory: true)
        XCTAssertEqual(chmod(unrelatedDir.storagePath, 0o111), 0)
        defer { _ = chmod(unrelatedDir.storagePath, 0o755) }

        func verifyMatchesExpected(file: StaticString = #filePath, line: UInt = #line) throws {
            XCTAssertEqual(chmod(unrelatedDir.storagePath, 0o755), 0, file: file, line: line)
            defer { _ = chmod(unrelatedDir.storagePath, 0o111) }
            try assertOnDiskMatchesExpected(store: store, layout: layout, ignoringPrefix: "collections/_Sentinel/", file: file, line: line)
        }

        // Create target item and attach first PDF -> creates _Unfiled symlink.
        let itemKey = try store.createItem(CreateItemInput(
            title: "Target Paper",
            authors: ["Ada Lovelace"],
            year: 2025
        ))
        recorder.reset()
        let att1 = try store.attachLocalFile(itemKey: itemKey, sourceURL: pdf1)
        assertNoFullTableScans(in: recorder.snapshot(), context: "attachLocalFile(first PDF)")
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: sentinelLink.storagePath))
        try verifyMatchesExpected()

        // Attach second PDF (non-primary) and a non-PDF file -> symlinks unchanged.
        recorder.reset()
        let att2 = try store.attachLocalFile(itemKey: itemKey, sourceURL: pdf2)
        _ = try store.attachLocalFile(itemKey: itemKey, sourceURL: txt)
        assertNoFullTableScans(in: recorder.snapshot(), context: "attachLocalFile(additional files)")
        try verifyMatchesExpected()

        // setPrimaryAttachment -> updates symlink target to supplement.pdf.
        recorder.reset()
        try store.setPrimaryAttachment(itemKey: itemKey, attachmentKey: att2)
        assertNoFullTableScans(in: recorder.snapshot(), context: "setPrimaryAttachment")
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: sentinelLink.storagePath))
        try verifyMatchesExpected()

        // organize: move from _Unfiled to Alpha + Grandchild.
        recorder.reset()
        _ = try store.organize(
            id: itemKey,
            addCollections: [colAlpha.key, colGrandchild.key],
            removeCollections: [],
            addTags: [],
            removeTags: []
        )
        assertNoFullTableScans(in: recorder.snapshot(), context: "organize(add collections)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.collectionsDirectoryURL.appendingPathComponent("_Unfiled").storagePath))
        try verifyMatchesExpected()

        // batchOrganize: move from Alpha to Beta.
        recorder.reset()
        try store.batchOrganize(
            itemKeys: [itemKey],
            addCollections: [colBeta.key],
            removeCollections: [colAlpha.key]
        )
        assertNoFullTableScans(in: recorder.snapshot(), context: "batchOrganize(collections)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.collectionsDirectoryURL.appendingPathComponent("Alpha").storagePath))
        try verifyMatchesExpected()

        // renameCollection: Parent/Child -> Parent/RenamedChild.
        recorder.reset()
        try store.renameCollection(key: colChild.key, name: "RenamedChild")
        assertNoFullTableScans(in: recorder.snapshot(), context: "renameCollection")
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.collectionsDirectoryURL.appendingPathComponent("Parent/Child").storagePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: layout.collectionsDirectoryURL.appendingPathComponent("Parent/RenamedChild/Grandchild").storagePath))
        try verifyMatchesExpected()

        // deleteCollection: delete Beta (item stays in Parent/RenamedChild/Grandchild).
        recorder.reset()
        try store.deleteCollection(key: colBeta.key)
        assertNoFullTableScans(in: recorder.snapshot(), context: "deleteCollection(Beta)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.collectionsDirectoryURL.appendingPathComponent("Beta").storagePath))
        try verifyMatchesExpected()

        // deleteCollection: delete Parent subtree (item becomes _Unfiled).
        recorder.reset()
        try store.deleteCollection(key: colParent.key)
        assertNoFullTableScans(in: recorder.snapshot(), context: "deleteCollection(Parent)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.collectionsDirectoryURL.appendingPathComponent("Parent").storagePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: layout.collectionsDirectoryURL.appendingPathComponent("_Unfiled").storagePath))
        try verifyMatchesExpected()

        // trashItems -> removes _Unfiled symlink and prunes _Unfiled.
        recorder.reset()
        try store.trashItems(keys: [itemKey])
        assertNoFullTableScans(in: recorder.snapshot(), context: "trashItems")
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.collectionsDirectoryURL.appendingPathComponent("_Unfiled").storagePath))
        try verifyMatchesExpected()

        // restoreItems -> restores _Unfiled symlink.
        recorder.reset()
        try store.restoreItems(keys: [itemKey])
        assertNoFullTableScans(in: recorder.snapshot(), context: "restoreItems")
        try verifyMatchesExpected()

        // deleteAttachment: delete primary PDF (att2) -> falls back to att1 (paper.pdf).
        recorder.reset()
        try store.deleteAttachment(attachmentKey: att2)
        assertNoFullTableScans(in: recorder.snapshot(), context: "deleteAttachment(primary)")
        try verifyMatchesExpected()

        // purgeItems -> removes symlink and prunes _Unfiled.
        recorder.reset()
        try store.purgeItems(keys: [itemKey])
        assertNoFullTableScans(in: recorder.snapshot(), context: "purgeItems")
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.collectionsDirectoryURL.appendingPathComponent("_Unfiled").storagePath))
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: sentinelLink.storagePath))
        _ = att1
    }

    func testBatchedMultiFileAttachProjectsSymlinksAtMostOnce() throws {
        let (root, store, recorder) = try makeRecordedVault()
        let layout = VaultLayout(root: root)
        let scratch = try makeTempDir(prefix: "QuilloreAttachBatch")

        let col = try store.createCollection(name: "BatchAttach", parentKey: nil)
        let itemKey = try store.createItem(CreateItemInput(
            title: "Multi PDF Paper",
            authors: ["Donald Knuth"],
            year: 2025,
            collectionKeys: [col.key]
        ))

        var pdfURLs: [URL] = []
        for idx in 1...4 {
            let url = scratch.appendingPathComponent("file\(idx).pdf")
            try Data("%PDF-1.4\n\(idx)\n%%EOF\n".utf8).write(to: url)
            pdfURLs.append(url)
        }

        // Mirror EditBridge.attachFiles: capture beforeLinks, attach all with projectSymlinks: false, reconcile once.
        let beforeLinks = try store.projectionLinks(forItemKeys: [itemKey])
        recorder.reset()
        for url in pdfURLs {
            _ = try store.attachLocalFile(itemKey: itemKey, sourceURL: url, title: nil, projectSymlinks: false)
        }
        let loopSQL = recorder.snapshot()
        XCTAssertTrue(
            loopSQL.filter {
                $0.localizedCaseInsensitiveContains("FROM collection_items")
                    && $0.localizedCaseInsensitiveContains("WHERE item_key IN (")
            }.isEmpty,
            "Deferred attachLocalFile loop should not run symlink projection queries"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: layout.collectionsDirectoryURL.appendingPathComponent("BatchAttach").storagePath),
            "Symlinks should not be projected until after the batch loop"
        )

        recorder.reset()
        try store.reconcileIncrementalProjection(before: beforeLinks, forItemKeys: [itemKey])
        let reconcileSQL = recorder.snapshot()
        assertNoFullTableScans(in: reconcileSQL, context: "reconcileIncrementalProjection(after attachFiles)")
        let scopedReads = reconcileSQL.filter {
            $0.localizedCaseInsensitiveContains("FROM collection_items")
                && $0.localizedCaseInsensitiveContains("WHERE item_key IN (")
        }
        XCTAssertEqual(scopedReads.count, 1)
        try assertOnDiskMatchesExpected(store: store, layout: layout)
    }

    func testScopedVaultProjectorDoesNotScanAllTables() throws {
        let (root, store, recorder) = try makeRecordedVault()
        let layout = VaultLayout(root: root)
        let scratch = try makeTempDir(prefix: "QuilloreProjectorScoped")

        let pdf = scratch.appendingPathComponent("paper.pdf")
        try Data("%PDF-1.4\n%%EOF\n".utf8).write(to: pdf)

        let colA = try store.createCollection(name: "Systems", parentKey: nil)
        let colB = try store.createCollection(name: "Vision", parentKey: nil)
        let itemA = try store.createItem(CreateItemInput(title: "Item A", authors: ["Author A"], year: 2024, collectionKeys: [colA.key]))
        let itemB = try store.createItem(CreateItemInput(title: "Item B", authors: ["Author B"], year: 2024, collectionKeys: [colB.key]))
        _ = try store.attachLocalFile(itemKey: itemA, sourceURL: pdf)
        _ = try store.attachLocalFile(itemKey: itemB, sourceURL: pdf)

        // Rename Item A's title in SQLite so VaultProjector renames its folder and updates its symlink.
        try store.database.write { db in
            try db.execute(sql: "UPDATE items SET title = 'Item A Renamed' WHERE zotero_key = ?", arguments: [itemA])
        }

        // Plant a sentinel in collections/ that a full reproject would prune.
        let sentinelDir = layout.collectionsDirectoryURL.appendingPathComponent("_Sentinel", isDirectory: true)
        try FileManager.default.createDirectory(at: sentinelDir, withIntermediateDirectories: true)
        let sentinelLink = sentinelDir.appendingPathComponent("keep.pdf")
        try FileManager.default.createSymbolicLink(atPath: sentinelLink.storagePath, withDestinationPath: "../../library/missing.pdf")

        recorder.reset()
        let report = try VaultProjector(vaultRoot: root).project(store: store, itemKeys: [itemA])
        let sql = recorder.snapshot()

        assertNoFullTableScans(in: sql, context: "VaultProjector.project(itemKeys:)")
        XCTAssertEqual(report.renamed.count, 1)
        XCTAssertEqual(report.symlinksAdded, 1)
        XCTAssertEqual(report.symlinksRemoved, 1)
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: sentinelLink.storagePath))
        try assertOnDiskMatchesExpected(store: store, layout: layout, ignoringPrefix: "collections/_Sentinel/")
    }

    func test2000ItemScalingBenchmarkComparesFullReprojectVsIncrementalEdit() throws {
        let (root, store, recorder) = try makeRecordedVault()
        let layout = VaultLayout(root: root)
        let itemCount = 2_000
        let collectionCount = 20

        try store.database.write { db in
            for c in 0..<collectionCount {
                let colKey = String(format: "COL%05d", c)
                try db.execute(
                    sql: "INSERT INTO collections (zotero_key, parent_key, name, updated_at) VALUES (?, NULL, ?, 1)",
                    arguments: [colKey, "Collection \(c)"]
                )
            }
            for i in 0..<itemCount {
                let itemKey = String(format: "IT%06d", i)
                let attKey = String(format: "AT%06d", i)
                let title = "Paper \(i)"
                let folder = VaultPath.libraryFolderRelativePath(
                    year: 2024,
                    firstAuthorLastName: "Author\(i)",
                    title: title,
                    zoteroKey: itemKey
                )
                try db.execute(
                    sql: """
                    INSERT INTO items (
                        zotero_key, item_type, title, creators_json, year,
                        folder_rel_path, raw_zotero_json, created_at, updated_at
                    ) VALUES (?, 'conferencePaper', ?, ?, 2024, ?, '{}', 1, 1)
                    """,
                    arguments: [
                        itemKey,
                        title,
                        "[{\"creatorType\":\"author\",\"lastName\":\"Author\(i)\"}]",
                        folder,
                    ]
                )
                try db.execute(
                    sql: """
                    INSERT INTO attachments (
                        zotero_key, parent_item_key, filename, content_type, rel_path, local_state, updated_at
                    ) VALUES (?, ?, 'paper.pdf', 'application/pdf', ?, 'present', 1)
                    """,
                    arguments: [attKey, itemKey, folder + "/paper.pdf"]
                )
                let colA = String(format: "COL%05d", i % collectionCount)
                let colB = String(format: "COL%05d", (i + 1) % collectionCount)
                try db.execute(
                    sql: "INSERT INTO collection_items (collection_key, item_key) VALUES (?, ?), (?, ?)",
                    arguments: [colA, itemKey, colB, itemKey]
                )
            }
        }

        // Create item folder for IT000000 so writeMeta succeeds during organize.
        let targetFolder = VaultPath.libraryFolderRelativePath(
            year: 2024,
            firstAuthorLastName: "Author0",
            title: "Paper 0",
            zoteroKey: "IT000000"
        )
        try FileManager.default.createDirectory(
            at: try layout.url(relativePath: targetFolder),
            withIntermediateDirectories: true
        )

        // Materialize all 4,000 symlinks.
        try store.reproject()

        let clock = ContinuousClock()

        // Baseline: full reproject() across 2,000 items / 4,000 symlinks.
        recorder.reset()
        let fullReprojectElapsed = try clock.measure {
            try store.reproject()
        }
        let fullReprojectSQLCount = recorder.snapshot().count

        // Post-fix: single-item organize (moves IT000000 from COL00001 to COL00005).
        recorder.reset()
        let incrementalOrganizeElapsed = try clock.measure {
            _ = try store.organize(
                id: "IT000000",
                addCollections: ["COL00005"],
                removeCollections: ["COL00001"],
                addTags: [],
                removeTags: []
            )
        }
        let organizeSQL = recorder.snapshot()
        assertNoFullTableScans(in: organizeSQL, context: "2000-item organize benchmark")

        // Post-fix: scoped VaultProjector.project(store:itemKeys:).
        let projector = VaultProjector(vaultRoot: root)
        recorder.reset()
        let scopedProjectElapsed = try clock.measure {
            _ = try projector.project(store: store, itemKeys: ["IT000000"])
        }
        let scopedSQL = recorder.snapshot()
        assertNoFullTableScans(in: scopedSQL, context: "2000-item scoped VaultProjector benchmark")

        // Confirm on-disk collections/ state is 100% identical to full projectionLinks.
        try assertOnDiskMatchesExpected(store: store, layout: layout)

        XCTAssertLessThan(incrementalOrganizeElapsed, fullReprojectElapsed)
        XCTAssertLessThan(scopedProjectElapsed, fullReprojectElapsed)

        let fullMs = durationMilliseconds(fullReprojectElapsed)
        let organizeMs = durationMilliseconds(incrementalOrganizeElapsed)
        let scopedMs = durationMilliseconds(scopedProjectElapsed)
        let speedup = organizeMs > 0 ? fullMs / organizeMs : 0
        print(
            String(
                format: "2000-item / 4000-symlink benchmark: fullReproject=%.2fms (sql=%d), incrementalOrganize=%.2fms (sql=%d, speedup=%.1fx), scopedProject=%.2fms (sql=%d)",
                fullMs,
                fullReprojectSQLCount,
                organizeMs,
                organizeSQL.count,
                speedup,
                scopedMs,
                scopedSQL.count
            )
        )
    }

    // MARK: - Helpers

    private func makeRecordedVault() throws -> (root: URL, store: LibraryStore, recorder: IncrementalSQLRecorder) {
        let root = try makeTempDir(prefix: "QuilloreIncProj")
        try EmptyLibrary.create(at: root)
        let recorder = IncrementalSQLRecorder()
        let store = try LibraryStore(vaultRoot: root, sqlObserver: { sql in
            recorder.record(sql)
        })
        return (root, store, recorder)
    }

    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        roots.append(dir)
        return dir
    }

    private func assertNoFullTableScans(
        in statements: [String],
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let forbidden = [
            "SELECT item_key, collection_key FROM collection_items ORDER BY item_key, collection_key",
            "FROM items WHERE trashed_at IS NULL ORDER BY zotero_key",
            "FROM attachments\nWHERE rel_path != '' AND local_state IN ('present', 'dirty')\nORDER BY parent_item_key, zotero_key",
            "FROM attachments WHERE rel_path != '' AND local_state IN ('present', 'dirty') ORDER BY parent_item_key, zotero_key",
        ]
        for sql in statements {
            let normalized = sql.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            for pattern in forbidden {
                let normalizedPattern = pattern.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                XCTAssertFalse(
                    normalized.localizedCaseInsensitiveContains(normalizedPattern),
                    "\(context) executed full-table scan: \(sql)",
                    file: file,
                    line: line
                )
            }
        }
    }

    private func assertOnDiskMatchesExpected(
        store: LibraryStore,
        layout: VaultLayout,
        ignoringPrefix: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let expected = try store.database.read { db in
            try VaultProjector(vaultRoot: layout.root).collectionLinks(db)
        }
        var actual = try collectSymlinksOnDisk(under: layout.collectionsDirectoryURL)
        if let ignoringPrefix {
            actual = actual.filter { !$0.key.hasPrefix(ignoringPrefix) }
        }
        XCTAssertEqual(actual, expected, file: file, line: line)
    }

    private func collectSymlinksOnDisk(under root: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        func walk(_ directory: URL, relative: String) throws {
            guard FileManager.default.fileExists(atPath: directory.storagePath) else { return }
            let children = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
            for child in children {
                let rel = relative + "/" + child.lastPathComponent
                if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: child.storagePath) {
                    result[rel] = target
                    continue
                }
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: child.storagePath, isDirectory: &isDir), isDir.boolValue {
                    try walk(child, relative: rel)
                }
            }
        }
        try walk(root, relative: "collections")
        return result
    }

    private func durationMilliseconds(_ duration: Duration) -> Double {
        let comps = duration.components
        return Double(comps.seconds) * 1_000.0 + Double(comps.attoseconds) / 1e15
    }
}
