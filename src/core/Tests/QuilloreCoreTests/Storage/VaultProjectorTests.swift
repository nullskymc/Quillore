import Foundation
import GRDB
import XCTest
@testable import QuilloreCore

final class VaultProjectorTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    func testItemKeyParsingHandlesValidAndInvalidFolderNames() {
        XCTAssertEqual(VaultProjector.itemKey(fromFolderName: "2024_Smith_Paper [ABCD1234]"), "ABCD1234")
        XCTAssertEqual(VaultProjector.itemKey(fromFolderName: "2024_Smith_Title [v2] [ABCD1234]"), "ABCD1234")
        XCTAssertNil(VaultProjector.itemKey(fromFolderName: "2024_Smith_Paper []"))
        XCTAssertNil(VaultProjector.itemKey(fromFolderName: "2024_Smith_Paper [v2] trailing]"))
        XCTAssertNil(VaultProjector.itemKey(fromFolderName: "2024_Smith_Paper [bad[key]"))
        XCTAssertNil(VaultProjector.itemKey(fromFolderName: "NotInDatabase"))
        XCTAssertNil(VaultProjector.itemKey(fromFolderName: ".DS_Store"))
    }

    func testDuplicateKeyFolderTieBreakingAndNonMatchingEntries() throws {
        let (root, store) = try makeVault()
        let layout = VaultLayout(root: root)
        try FileManager.default.createDirectory(at: layout.libraryDirectoryURL, withIntermediateDirectories: true)

        // Create two folders with the same item key suffix plus non-matching entries.
        let alphaFolder = layout.libraryDirectoryURL.appendingPathComponent("2020_Alpha_First [DUPKEY01]", isDirectory: true)
        let betaFolder = layout.libraryDirectoryURL.appendingPathComponent("2020_Beta_Second [DUPKEY01]", isDirectory: true)
        let strayFolder = layout.libraryDirectoryURL.appendingPathComponent("UnrelatedFolder", isDirectory: true)
        let strayFile = layout.libraryDirectoryURL.appendingPathComponent("README.txt")
        let emptyBracketFolder = layout.libraryDirectoryURL.appendingPathComponent("2020_Empty []", isDirectory: true)

        try FileManager.default.createDirectory(at: alphaFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: betaFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: strayFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: emptyBracketFolder, withIntermediateDirectories: true)
        try Data("alpha-marker".utf8).write(to: alphaFolder.appendingPathComponent("marker.txt"))
        try Data("beta-marker".utf8).write(to: betaFolder.appendingPathComponent("marker.txt"))
        try Data("stray".utf8).write(to: strayFile)

        let desiredRelative = VaultPath.libraryFolderRelativePath(
            year: 2024,
            firstAuthorLastName: "Turing",
            title: "Computing Machinery",
            zoteroKey: "DUPKEY01"
        )
        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year,
                    folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES ('DUPKEY01', 'journalArticle', 'Computing Machinery', '[{"creatorType":"author","lastName":"Turing"}]', 2024, ?, '{}', 1, 1)
                """,
                arguments: ["library/2020_Alpha_First [DUPKEY01]"]
            )
        }

        let projector = VaultProjector(vaultRoot: root)
        let report = try projector.project(store: store)

        // Lexicographically first folder (Alpha) should have been selected and renamed.
        XCTAssertEqual(report.renamed, ["library/2020_Alpha_First [DUPKEY01] -> \(desiredRelative)"])
        let desiredURL = try layout.url(relativePath: desiredRelative)
        XCTAssertEqual(
            try String(contentsOf: desiredURL.appendingPathComponent("marker.txt"), encoding: .utf8),
            "alpha-marker"
        )
        // Second duplicate and unrelated entries remain untouched.
        XCTAssertTrue(FileManager.default.fileExists(atPath: betaFolder.storagePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: strayFolder.storagePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: strayFile.storagePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: emptyBracketFolder.storagePath))
    }

    func testUnfiledMultiCollectionAndIdempotentProjection() throws {
        let (root, store) = try makeVault()
        let unfiledFolder = VaultPath.libraryFolderRelativePath(
            year: 2023,
            firstAuthorLastName: "Hopper",
            title: "Compilers",
            zoteroKey: "UNFILED1"
        )
        let multiFolder = VaultPath.libraryFolderRelativePath(
            year: 2024,
            firstAuthorLastName: "Knuth",
            title: "Art of Programming",
            zoteroKey: "MULTI001"
        )

        try store.database.write { db in
            try db.execute(
                sql: "INSERT INTO collections (zotero_key, parent_key, name, updated_at) VALUES ('COL00001', NULL, 'Systems', 1)"
            )
            try db.execute(
                sql: "INSERT INTO collections (zotero_key, parent_key, name, updated_at) VALUES ('COL00002', 'COL00001', 'Algorithms', 1)"
            )
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year,
                    folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES
                    ('UNFILED1', 'journalArticle', 'Compilers', '[{"creatorType":"author","lastName":"Hopper"}]', 2023, ?, '{}', 1, 1),
                    ('MULTI001', 'book', 'Art of Programming', '[{"creatorType":"author","lastName":"Knuth"}]', 2024, ?, '{}', 1, 1)
                """,
                arguments: [unfiledFolder, multiFolder]
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, local_state, updated_at
                ) VALUES
                    ('ATT00001', 'UNFILED1', 'paper.pdf', 'application/pdf', ?, 'present', 1),
                    ('ATT00002', 'MULTI001', 'paper.pdf', 'application/pdf', ?, 'present', 1)
                """,
                arguments: [unfiledFolder + "/paper.pdf", multiFolder + "/paper.pdf"]
            )
            try db.execute(
                sql: """
                INSERT INTO collection_items (collection_key, item_key) VALUES
                    ('COL00001', 'MULTI001'),
                    ('COL00002', 'MULTI001')
                """
            )
        }

        let projector = VaultProjector(vaultRoot: root)
        let first = try projector.project(store: store)
        XCTAssertEqual(first.symlinksAdded, 3)
        XCTAssertEqual(first.symlinksRemoved, 0)
        XCTAssertEqual(first.filesWritten.count, 6)

        let links = try store.database.read { db in
            try projector.collectionLinks(db)
        }
        XCTAssertEqual(links.count, 3)
        XCTAssertTrue(links.keys.contains { $0.hasPrefix("collections/_Unfiled/") })
        XCTAssertTrue(links.keys.contains { $0.hasPrefix("collections/Systems/") && !$0.hasPrefix("collections/Systems/Algorithms/") })
        XCTAssertTrue(links.keys.contains { $0.hasPrefix("collections/Systems/Algorithms/") })

        // Re-running projection with no changes must be completely idempotent.
        let second = try projector.project(store: store)
        XCTAssertTrue(second.isEmpty, "Expected empty report on idempotent re-run, got: \(second)")
    }

    func testLargeLibraryProjectionWith1000ItemsAnd2000Memberships() throws {
        let (root, store) = try makeVault()
        let itemCount = 1_000
        let collectionCount = 10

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
                // Assign each item to 2 distinct collections -> 2,000 collection_items rows.
                let colA = String(format: "COL%05d", i % collectionCount)
                let colB = String(format: "COL%05d", (i + 1) % collectionCount)
                try db.execute(
                    sql: "INSERT INTO collection_items (collection_key, item_key) VALUES (?, ?), (?, ?)",
                    arguments: [colA, itemKey, colB, itemKey]
                )
            }
        }

        let projector = VaultProjector(vaultRoot: root)
        let clock = ContinuousClock()

        var firstReport = VaultProjectionReport()
        let firstElapsed = try clock.measure {
            firstReport = try projector.project(store: store)
        }
        XCTAssertEqual(firstReport.symlinksAdded, 2_000)
        XCTAssertEqual(firstReport.symlinksRemoved, 0)
        XCTAssertEqual(firstReport.filesWritten.count, itemCount * 3)

        var secondReport = VaultProjectionReport()
        let secondElapsed = try clock.measure {
            secondReport = try projector.project(store: store)
        }
        XCTAssertTrue(secondReport.isEmpty, "Expected empty report on idempotent re-run, got: \(secondReport)")
        print("VaultProjector 1000-item benchmark: initial=\(firstElapsed), idempotent=\(secondElapsed)")
    }

    func testScopedProjectionSkipsLibraryScanWhenFolderExistsAndFallsBackWhenRenamed() throws {
        let (root, store) = try makeVault()
        let layout = VaultLayout(root: root)
        let folder = VaultPath.libraryFolderRelativePath(
            year: 2024,
            firstAuthorLastName: "Turing",
            title: "Computing",
            zoteroKey: "SCOPED01"
        )
        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year,
                    folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES ('SCOPED01', 'journalArticle', 'Computing', '[{"creatorType":"author","lastName":"Turing"}]', 2024, ?, '{}', 1, 1)
                """,
                arguments: [folder]
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, local_state, updated_at
                ) VALUES ('ATT00001', 'SCOPED01', 'paper.pdf', 'application/pdf', ?, 'present', 1)
                """,
                arguments: [folder + "/paper.pdf"]
            )
        }

        let projector = VaultProjector(vaultRoot: root)
        _ = try projector.project(store: store, itemKeys: ["SCOPED01"], reconcileSymlinks: false)

        // Make library/ execute-only so contentsOfDirectory() throws if indexItemDirectories() runs.
        let libraryPath = layout.libraryDirectoryURL.storagePath
        XCTAssertEqual(chmod(libraryPath, 0o111), 0)
        defer { _ = chmod(libraryPath, 0o755) }

        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO annotations (
                    zotero_key, attachment_key, parent_item_key, annotation_type, color, page_index,
                    text, comment, position_json, sort_index, updated_at
                ) VALUES ('ANN00001', 'ATT00001', 'SCOPED01', 'highlight', '#ffd400', 0, 'hello', NULL, '{}', '00000|000000|00000', 1)
                """
            )
        }
        let scopedReport = try projector.project(store: store, itemKeys: ["SCOPED01"], reconcileSymlinks: false)
        XCTAssertEqual(scopedReport.filesWritten, [folder + "/annotations.json"])
        XCTAssertEqual(scopedReport.symlinksAdded, 0)
        XCTAssertEqual(scopedReport.symlinksRemoved, 0)

        // Restore readable permission, simulate external rename on disk, and verify fallback scan recovers it.
        XCTAssertEqual(chmod(libraryPath, 0o755), 0)
        let originalURL = try layout.url(relativePath: folder)
        let externallyRenamed = layout.libraryDirectoryURL.appendingPathComponent("2024_External_Name [SCOPED01]", isDirectory: true)
        try FileManager.default.moveItem(at: originalURL, to: externallyRenamed)

        let recovered = try projector.project(store: store, itemKeys: ["SCOPED01"], reconcileSymlinks: false)
        XCTAssertEqual(recovered.renamed, ["library/2024_External_Name [SCOPED01] -> \(folder)"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.storagePath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: externallyRenamed.storagePath))
    }

    func testIncrementalSymlinkDiffingPreservesUnchangedSymlinksAndMatchesCollectionLinks() throws {
        let (root, store) = try makeVault()
        let layout = VaultLayout(root: root)
        let unfiledFolder = VaultPath.libraryFolderRelativePath(
            year: 2023,
            firstAuthorLastName: "Hopper",
            title: "Compilers",
            zoteroKey: "UNFILED1"
        )
        let multiFolder = VaultPath.libraryFolderRelativePath(
            year: 2024,
            firstAuthorLastName: "Knuth",
            title: "Art",
            zoteroKey: "MULTI001"
        )
        // Two distinct items with the same folder basename in the same collection to exercise disambiguation.
        let dupAFolder = "library/2024_Shared_Title"
        let dupBFolder = "library/2024_Shared_Title"

        try store.database.write { db in
            try db.execute(sql: "INSERT INTO collections (zotero_key, parent_key, name, updated_at) VALUES ('COL00001', NULL, 'Systems', 1)")
            try db.execute(sql: "INSERT INTO collections (zotero_key, parent_key, name, updated_at) VALUES ('COL00002', 'COL00001', 'Algorithms', 1)")
            try db.execute(sql: "INSERT INTO collections (zotero_key, parent_key, name, updated_at) VALUES ('COL00003', NULL, 'Vision', 1)")
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year,
                    folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES
                    ('UNFILED1', 'journalArticle', 'Compilers', '[{"creatorType":"author","lastName":"Hopper"}]', 2023, ?, '{}', 1, 1),
                    ('MULTI001', 'book', 'Art', '[{"creatorType":"author","lastName":"Knuth"}]', 2024, ?, '{}', 1, 1),
                    ('DUP00001', 'preprint', 'Shared', '[]', 2024, ?, '{}', 1, 1),
                    ('DUP00002', 'preprint', 'Shared', '[]', 2024, ?, '{}', 1, 1)
                """,
                arguments: [unfiledFolder, multiFolder, dupAFolder, dupBFolder]
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, local_state, updated_at
                ) VALUES
                    ('ATT00001', 'UNFILED1', 'paper.pdf', 'application/pdf', ?, 'present', 1),
                    ('ATT00002', 'MULTI001', 'paper.pdf', 'application/pdf', ?, 'present', 1),
                    ('ATT00003', 'DUP00001', 'paper.pdf', 'application/pdf', 'library/dup-a/paper.pdf', 'present', 1),
                    ('ATT00004', 'DUP00002', 'paper.pdf', 'application/pdf', 'library/dup-b/paper.pdf', 'dirty', 1)
                """,
                arguments: [unfiledFolder + "/paper.pdf", multiFolder + "/paper.pdf"]
            )
            try db.execute(
                sql: """
                INSERT INTO collection_items (collection_key, item_key) VALUES
                    ('COL00001', 'MULTI001'),
                    ('COL00002', 'MULTI001'),
                    ('COL00001', 'DUP00001'),
                    ('COL00001', 'DUP00002')
                """
            )
        }

        try store.reproject()

        let projector = VaultProjector(vaultRoot: root)
        let expectedInitial = try store.database.read { db in
            try projector.collectionLinks(db)
        }
        let actualInitial = try collectSymlinksOnDisk(under: layout.collectionsDirectoryURL)
        XCTAssertEqual(actualInitial, expectedInitial)
        XCTAssertTrue(actualInitial.keys.contains("collections/Systems/2024_Shared_Title.pdf"))
        XCTAssertTrue(actualInitial.keys.contains("collections/Systems/2024_Shared_Title-2.pdf"))

        let unfiledPath = try XCTUnwrap(actualInitial.keys.first { $0.hasPrefix("collections/_Unfiled/") })
        let systemsPath = try XCTUnwrap(actualInitial.keys.first {
            ($0 as NSString).deletingLastPathComponent == "collections/Systems" && $0.contains("MULTI001")
        })
        let algorithmsPath = try XCTUnwrap(actualInitial.keys.first {
            ($0 as NSString).deletingLastPathComponent == "collections/Systems/Algorithms" && $0.contains("MULTI001")
        })
        let unfiledInodeBefore = try symlinkInode(at: try layout.url(relativePath: unfiledPath))
        let systemsInodeBefore = try symlinkInode(at: try layout.url(relativePath: systemsPath))

        // Move MULTI001 from Systems/Algorithms to Vision; UNFILED1 and Systems links remain unchanged.
        try store.database.write { db in
            try db.execute(sql: "DELETE FROM collection_items WHERE collection_key = 'COL00002' AND item_key = 'MULTI001'")
            try db.execute(sql: "INSERT INTO collection_items (collection_key, item_key) VALUES ('COL00003', 'MULTI001')")
        }
        try store.reproject()

        let expectedAfter = try store.database.read { db in
            try projector.collectionLinks(db)
        }
        let actualAfter = try collectSymlinksOnDisk(under: layout.collectionsDirectoryURL)
        XCTAssertEqual(actualAfter, expectedAfter)
        XCTAssertEqual(try symlinkInode(at: try layout.url(relativePath: unfiledPath)), unfiledInodeBefore)
        XCTAssertEqual(try symlinkInode(at: try layout.url(relativePath: systemsPath)), systemsInodeBefore)
        XCTAssertNil(actualAfter[algorithmsPath])
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: layout.collectionsDirectoryURL.appendingPathComponent("Systems/Algorithms").storagePath
            )
        )
        XCTAssertTrue(actualAfter.keys.contains { $0.hasPrefix("collections/Vision/") && $0.contains("MULTI001") })
    }

    func testOrganizeSkipsReprojectOnTagOnlyChangesAndUpdatesLinksOnCollectionChanges() throws {
        let (root, store) = try makeVault()
        let layout = VaultLayout(root: root)
        let col = try store.createCollection(name: "Reading", parentKey: nil)
        let itemKey = try store.createItem(CreateItemInput(
            itemType: "preprint",
            title: "Organize Paper",
            authors: ["Ada Lovelace"],
            year: 2025
        ))
        let sourcePDF = root.appendingPathComponent("source.pdf")
        try Data("%PDF-1.4\n%%EOF\n".utf8).write(to: sourcePDF)
        _ = try store.attachLocalPDF(itemKey: itemKey, sourceURL: sourcePDF)

        // Place a sentinel symlink in collections/ that reproject() would remove if invoked.
        let sentinelDir = layout.collectionsDirectoryURL.appendingPathComponent("_Sentinel", isDirectory: true)
        try FileManager.default.createDirectory(at: sentinelDir, withIntermediateDirectories: true)
        let sentinelLink = sentinelDir.appendingPathComponent("keep.pdf")
        try FileManager.default.createSymbolicLink(atPath: sentinelLink.storagePath, withDestinationPath: "../../library/missing.pdf")

        // Tag-only organize must update meta.json and skip reproject().
        let tagResult = try store.organize(
            id: itemKey,
            addCollections: [],
            removeCollections: [],
            addTags: ["important"],
            removeTags: []
        )
        XCTAssertTrue(tagResult.changed)
        XCTAssertEqual(tagResult.tags, ["important"])
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: sentinelLink.storagePath))

        // Collection organize must incrementally move the item's symlink from _Unfiled to Reading
        // without touching unrelated directories like _Sentinel.
        let colResult = try store.organize(
            id: itemKey,
            addCollections: [col.key],
            removeCollections: [],
            addTags: [],
            removeTags: []
        )
        XCTAssertTrue(colResult.changed)
        XCTAssertEqual(colResult.collections, ["Reading"])
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: sentinelLink.storagePath))
        let links = try collectSymlinksOnDisk(under: layout.collectionsDirectoryURL)
        XCTAssertTrue(links.keys.contains { $0.hasPrefix("collections/Reading/") && $0.contains(itemKey) })
        XCTAssertFalse(links.keys.contains { $0.hasPrefix("collections/_Unfiled/") && $0.contains(itemKey) })
    }

    func testSingleItemProjectionBenchmarkOn1000ItemVault() throws {
        let (root, store) = try makeVault()
        let layout = VaultLayout(root: root)
        let itemCount = 1_000
        let collectionCount = 10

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

        let projector = VaultProjector(vaultRoot: root)
        let clock = ContinuousClock()

        _ = try projector.project(store: store)

        // Baseline ("before"): full-vault projection across all 1,000 items + 2,000 memberships.
        let fullElapsed = try clock.measure {
            _ = try projector.project(store: store)
        }

        // Plant a sentinel in an unrelated item's meta.json and make library/ non-listable.
        let untouchedFolder = VaultPath.libraryFolderRelativePath(
            year: 2024,
            firstAuthorLastName: "Author1",
            title: "Paper 1",
            zoteroKey: "IT000001"
        )
        let untouchedMetaURL = try layout.url(relativePath: untouchedFolder + "/meta.json")
        let sentinel = "SENTINEL_UNTOUCHED_META"
        try Data(sentinel.utf8).write(to: untouchedMetaURL)

        let existingLinks = try collectSymlinksOnDisk(under: layout.collectionsDirectoryURL)
        let preservedLinkPath = try XCTUnwrap(existingLinks.keys.first { $0.contains("IT000001") })
        let preservedInodeBefore = try symlinkInode(at: try layout.url(relativePath: preservedLinkPath))

        let libraryPath = layout.libraryDirectoryURL.storagePath
        XCTAssertEqual(chmod(libraryPath, 0o111), 0)
        defer { _ = chmod(libraryPath, 0o755) }

        // "After" 1: scoped single-item annotation edit (reconcileSymlinks: false, no library/ scan).
        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO annotations (
                    zotero_key, attachment_key, parent_item_key, annotation_type, color, page_index,
                    text, comment, position_json, sort_index, updated_at
                ) VALUES ('ANNBENCH', 'AT000000', 'IT000000', 'highlight', '#ffd400', 0, 'bench', NULL, '{}', '00000|000000|00000', 1)
                """
            )
        }
        var annotationReport = VaultProjectionReport()
        let scopedNoSymlinksElapsed = try clock.measure {
            annotationReport = try projector.project(store: store, itemKeys: ["IT000000"], reconcileSymlinks: false)
        }
        XCTAssertEqual(annotationReport.filesWritten.count, 1)
        XCTAssertTrue(annotationReport.filesWritten[0].hasSuffix("/annotations.json"))
        XCTAssertEqual(annotationReport.symlinksAdded, 0)
        XCTAssertEqual(annotationReport.symlinksRemoved, 0)
        XCTAssertEqual(try String(contentsOf: untouchedMetaURL, encoding: .utf8), sentinel)

        // "After" 2: scoped single-item projection with symlink diffing (no library/ scan, unchanged links preserved).
        var scopedReport = VaultProjectionReport()
        let scopedWithSymlinksElapsed = try clock.measure {
            scopedReport = try projector.project(store: store, itemKeys: ["IT000000"])
        }
        XCTAssertTrue(scopedReport.isEmpty)
        XCTAssertEqual(try String(contentsOf: untouchedMetaURL, encoding: .utf8), sentinel)
        XCTAssertEqual(try symlinkInode(at: try layout.url(relativePath: preservedLinkPath)), preservedInodeBefore)

        // Single-item scoped edit must be strictly faster than full-vault projection.
        XCTAssertLessThan(scopedNoSymlinksElapsed, fullElapsed)
        print(
            "VaultProjector 1000-item single-item benchmark: full=\(fullElapsed), " +
            "scopedNoSymlinks=\(scopedNoSymlinksElapsed), scopedWithSymlinks=\(scopedWithSymlinksElapsed)"
        )
    }

    func testProjectionBatchesSnapshotQueriesFor100Items() throws {
        let recorder = ProjectorSQLRecorder()
        let (root, store) = try makeVault(sqlObserver: { sql in
            recorder.record(sql)
        })
        let itemCount = 100
        let collectionCount = 10

        try store.database.write { db in
            for c in 0..<collectionCount {
                let colKey = String(format: "COL%05d", c)
                let parentKey: String? = c >= 5 ? String(format: "COL%05d", c - 5) : nil
                try db.execute(
                    sql: "INSERT INTO collections (zotero_key, parent_key, name, updated_at) VALUES (?, ?, ?, 1)",
                    arguments: [colKey, parentKey, "Collection \(c)"]
                )
            }
            try db.execute(sql: "INSERT INTO tags (name) VALUES ('ml'), ('systems')")
            for i in 0..<itemCount {
                let itemKey = String(format: "BT%06d", i)
                let attKey = String(format: "BA%06d", i)
                let noteKey = String(format: "BN%06d", i)
                let annKey = String(format: "AN%06d", i)
                let title = "Batch Paper \(i)"
                let folder = VaultPath.libraryFolderRelativePath(
                    year: 2024,
                    firstAuthorLastName: "Author\(i)",
                    title: title,
                    zoteroKey: itemKey
                )
                try db.execute(
                    sql: """
                    INSERT INTO items (
                        zotero_key, item_type, title, creators_json, year, cite_key,
                        folder_rel_path, raw_zotero_json, created_at, updated_at
                    ) VALUES (?, 'conferencePaper', ?, ?, 2024, ?, ?, '{}', 1, 1)
                    """,
                    arguments: [
                        itemKey,
                        title,
                        "[{\"creatorType\":\"author\",\"lastName\":\"Author\(i)\"}]",
                        "author\(i)2024",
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
                try db.execute(
                    sql: "INSERT INTO item_tags (item_key, tag_name) VALUES (?, 'ml'), (?, 'systems')",
                    arguments: [itemKey, itemKey]
                )
                try db.execute(
                    sql: """
                    INSERT INTO notes (zotero_key, parent_item_key, markdown, updated_at)
                    VALUES (?, ?, ?, 1)
                    """,
                    arguments: [noteKey, itemKey, "Note body \(i)"]
                )
                try db.execute(
                    sql: """
                    INSERT INTO annotations (
                        zotero_key, attachment_key, parent_item_key, annotation_type, color, page_index,
                        text, comment, position_json, sort_index, updated_at
                    ) VALUES (?, ?, ?, 'highlight', '#ffd400', 0, 'quote', NULL, '{}', '00000|000000|00000', 1)
                    """,
                    arguments: [annKey, attKey, itemKey]
                )
            }
        }

        let readCounter = ProjectorReadCounter()
        let targetDBPath = store.database.path.standardizedFileURL
        DatabaseStore.setReadObserver { url in
            if url.standardizedFileURL == targetDBPath {
                readCounter.increment()
            }
        }
        defer { DatabaseStore.setReadObserver(nil) }

        recorder.reset()
        let projector = VaultProjector(vaultRoot: root)
        let fullReport = try projector.project(store: store, reconcileSymlinks: true)
        XCTAssertEqual(fullReport.filesWritten.count, itemCount * 3)
        XCTAssertEqual(fullReport.symlinksAdded, itemCount * 2)

        let fullSelects = recorder.snapshot().filter {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().hasPrefix("SELECT ")
        }
        let fullCollectionsSelects = fullSelects.filter {
            $0.localizedCaseInsensitiveContains("FROM collections")
        }
        let fullPerItemSelects = fullSelects.filter {
            $0.localizedCaseInsensitiveContains("WHERE zotero_key =")
                || $0.localizedCaseInsensitiveContains("WHERE item_key =")
                || $0.localizedCaseInsensitiveContains("WHERE parent_item_key =")
        }

        XCTAssertEqual(readCounter.value, 2, "Expected 1 batched snapshot read + 1 symlink reconciliation read")
        XCTAssertLessThanOrEqual(fullCollectionsSelects.count, 1, "Expected at most 1 collections SELECT, got: \(fullCollectionsSelects)")
        XCTAssertEqual(fullSelects.count, 10, "Expected 7 bulk snapshot SELECTs + 3 symlink SELECTs, got: \(fullSelects)")
        XCTAssertTrue(fullPerItemSelects.isEmpty, "Expected zero per-item SELECT queries, got: \(fullPerItemSelects)")

        // Verify scoped projection with explicit itemKeys also runs in 1 read transaction with constant queries.
        let subsetKeys = Set((0..<50).map { String(format: "BT%06d", $0) })
        recorder.reset()
        readCounter.reset()
        let scopedReport = try projector.project(store: store, itemKeys: subsetKeys, reconcileSymlinks: false)
        XCTAssertTrue(scopedReport.isEmpty, "Expected idempotent scoped projection, got: \(scopedReport)")

        let scopedSelects = recorder.snapshot().filter {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().hasPrefix("SELECT ")
        }
        let scopedCollectionsSelects = scopedSelects.filter {
            $0.localizedCaseInsensitiveContains("FROM collections")
        }
        let scopedPerItemSelects = scopedSelects.filter {
            $0.localizedCaseInsensitiveContains("WHERE zotero_key =")
                || $0.localizedCaseInsensitiveContains("WHERE item_key =")
                || $0.localizedCaseInsensitiveContains("WHERE parent_item_key =")
        }
        XCTAssertEqual(readCounter.value, 1, "Expected 1 batched read transaction for scoped projection")
        XCTAssertEqual(scopedCollectionsSelects.count, 1, "Expected 1 collections SELECT for scoped projection")
        XCTAssertEqual(scopedSelects.count, 7, "Expected 7 bulk SELECT queries for 50 scoped items, got: \(scopedSelects)")
        XCTAssertTrue(scopedPerItemSelects.isEmpty, "Expected zero per-item SELECT queries, got: \(scopedPerItemSelects)")
    }

    func testBatchFolderRenamesUseSingleWriteTransactionAndZeroMetaRereads() throws {
        let recorder = ProjectorSQLRecorder()
        let (root, store) = try makeVault(sqlObserver: { sql in
            recorder.record(sql)
        })
        let layout = VaultLayout(root: root)

        var oldFolders: [String: String] = [:]
        try store.database.write { db in
            try db.execute(sql: "INSERT INTO collections (zotero_key, parent_key, name, updated_at) VALUES ('COL00001', NULL, 'Research', 1)")
            try db.execute(sql: "INSERT INTO collections (zotero_key, parent_key, name, updated_at) VALUES ('COL00002', 'COL00001', 'ML', 1)")
            try db.execute(sql: "INSERT INTO tags (name) VALUES ('verified')")

            for i in 0..<5 {
                let itemKey = String(format: "RN%06d", i)
                let attKey = String(format: "RA%06d", i)
                let folder = VaultPath.libraryFolderRelativePath(
                    year: 2023,
                    firstAuthorLastName: "Author\(i)",
                    title: "Original Title \(i)",
                    zoteroKey: itemKey
                )
                oldFolders[itemKey] = folder
                try db.execute(
                    sql: """
                    INSERT INTO items (
                        zotero_key, item_type, title, creators_json, year, cite_key,
                        folder_rel_path, raw_zotero_json, created_at, updated_at
                    ) VALUES (?, 'journalArticle', ?, ?, 2023, ?, ?, '{"title":"Original"}', 1, 1)
                    """,
                    arguments: [
                        itemKey,
                        "Original Title \(i)",
                        "[{\"creatorType\":\"author\",\"lastName\":\"Author\(i)\"}]",
                        "author\(i)2023",
                        folder,
                    ]
                )
                try db.execute(
                    sql: """
                    INSERT INTO attachments (
                        zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes, local_state, updated_at
                    ) VALUES (?, ?, 'paper.pdf', 'application/pdf', ?, 'abc123', 1024, 'present', 1)
                    """,
                    arguments: [attKey, itemKey, folder + "/paper.pdf"]
                )
                try db.execute(
                    sql: "INSERT INTO collection_items (collection_key, item_key) VALUES ('COL00002', ?)",
                    arguments: [itemKey]
                )
                try db.execute(
                    sql: "INSERT INTO item_tags (item_key, tag_name) VALUES (?, 'verified')",
                    arguments: [itemKey]
                )
            }
        }

        let projector = VaultProjector(vaultRoot: root)
        let initial = try projector.project(store: store)
        XCTAssertEqual(initial.symlinksAdded, 5)

        // Update titles and years for 3 items to trigger 3 folder renames.
        let renamedIndices = [0, 2, 4]
        var expectedNewFolders: [String: String] = [:]
        try store.database.write { db in
            for i in renamedIndices {
                let itemKey = String(format: "RN%06d", i)
                let newTitle = "Renamed Title \(i)"
                try db.execute(
                    sql: "UPDATE items SET title = ?, year = 2025 WHERE zotero_key = ?",
                    arguments: [newTitle, itemKey]
                )
                expectedNewFolders[itemKey] = VaultPath.libraryFolderRelativePath(
                    year: 2025,
                    firstAuthorLastName: "Author\(i)",
                    title: newTitle,
                    zoteroKey: itemKey
                )
            }
        }

        let readCounter = ProjectorReadCounter()
        let targetDBPath = store.database.path.standardizedFileURL
        DatabaseStore.setReadObserver { url in
            if url.standardizedFileURL == targetDBPath {
                readCounter.increment()
            }
        }
        defer { DatabaseStore.setReadObserver(nil) }

        recorder.reset()
        let writeGenBefore = store.database.writeGeneration
        let renameReport = try projector.project(store: store)

        XCTAssertEqual(renameReport.renamed.count, 3)
        XCTAssertEqual(
            store.database.writeGeneration,
            writeGenBefore + 1,
            "Expected all 3 folder path updates to commit in a single write transaction"
        )
        XCTAssertEqual(
            readCounter.value,
            2,
            "Expected only 1 snapshot read + 1 symlink read (zero follow-up metaObject read transactions)"
        )

        let statements = recorder.snapshot()
        let metaRereads = statements.filter {
            $0.localizedCaseInsensitiveContains("SELECT cite_key, raw_zotero_json FROM items WHERE zotero_key =")
        }
        let attachmentRereads = statements.filter {
            $0.localizedCaseInsensitiveContains("SELECT zotero_key, rel_path FROM attachments WHERE parent_item_key =")
        }
        XCTAssertTrue(metaRereads.isEmpty, "Expected zero metaObject re-reads, got: \(metaRereads)")
        XCTAssertTrue(attachmentRereads.isEmpty, "Expected zero per-item attachment re-reads during rename, got: \(attachmentRereads)")

        // Verify disk folders, meta.json, SQLite paths, and symlinks are all consistent.
        for i in renamedIndices {
            let itemKey = String(format: "RN%06d", i)
            let oldFolder = try XCTUnwrap(oldFolders[itemKey])
            let newFolder = try XCTUnwrap(expectedNewFolders[itemKey])
            let oldURL = try layout.url(relativePath: oldFolder)
            let newURL = try layout.url(relativePath: newFolder)
            XCTAssertFalse(FileManager.default.fileExists(atPath: oldURL.storagePath))
            XCTAssertTrue(FileManager.default.fileExists(atPath: newURL.storagePath))

            let metaData = try Data(contentsOf: newURL.appendingPathComponent("meta.json"))
            let metaJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: metaData) as? [String: Any])
            let metaAttachments = try XCTUnwrap(metaJSON["attachments"] as? [[String: Any]])
            XCTAssertEqual(metaAttachments.count, 1)
            XCTAssertEqual(metaAttachments[0]["rel_path"] as? String, newFolder + "/paper.pdf")
            XCTAssertEqual(metaJSON["collections"] as? [String], ["Research/ML"])
            XCTAssertEqual(metaJSON["tags"] as? [String], ["verified"])
            XCTAssertEqual(metaJSON["cite_key"] as? String, "author\(i)2023")

            try store.database.read { db in
                let dbFolder = try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [itemKey])
                let dbAttPath = try String.fetchOne(db, sql: "SELECT rel_path FROM attachments WHERE parent_item_key = ?", arguments: [itemKey])
                XCTAssertEqual(dbFolder, newFolder)
                XCTAssertEqual(dbAttPath, newFolder + "/paper.pdf")
            }
        }

        let expectedLinks = try store.database.read { db in
            try projector.collectionLinks(db)
        }
        let actualLinks = try collectSymlinksOnDisk(under: layout.collectionsDirectoryURL)
        XCTAssertEqual(actualLinks, expectedLinks)
        for i in renamedIndices {
            let itemKey = String(format: "RN%06d", i)
            let newFolder = try XCTUnwrap(expectedNewFolders[itemKey])
            XCTAssertTrue(
                actualLinks.values.contains { $0.hasSuffix(newFolder + "/paper.pdf") },
                "Expected symlink target ending with \(newFolder)/paper.pdf"
            )
        }

        let rerunReport = try projector.project(store: store)
        XCTAssertTrue(rerunReport.isEmpty, "Expected empty report on idempotent re-run after renames, got: \(rerunReport)")
    }

    func testChunkedScopedProjectionHandlesOver500ItemKeys() throws {
        let recorder = ProjectorSQLRecorder()
        let (root, store) = try makeVault(sqlObserver: { sql in
            recorder.record(sql)
        })
        let itemCount = 520
        var keys = Set<String>()

        try store.database.write { db in
            try db.execute(sql: "INSERT INTO collections (zotero_key, parent_key, name, updated_at) VALUES ('COL00001', NULL, 'Bulk', 1)")
            for i in 0..<itemCount {
                let itemKey = String(format: "CK%06d", i)
                keys.insert(itemKey)
                let folder = VaultPath.libraryFolderRelativePath(
                    year: 2024,
                    firstAuthorLastName: "Author\(i)",
                    title: "Chunk Paper \(i)",
                    zoteroKey: itemKey
                )
                try db.execute(
                    sql: """
                    INSERT INTO items (
                        zotero_key, item_type, title, creators_json, year,
                        folder_rel_path, raw_zotero_json, created_at, updated_at
                    ) VALUES (?, 'preprint', ?, ?, 2024, ?, '{}', 1, 1)
                    """,
                    arguments: [
                        itemKey,
                        "Chunk Paper \(i)",
                        "[{\"creatorType\":\"author\",\"lastName\":\"Author\(i)\"}]",
                        folder,
                    ]
                )
                try db.execute(
                    sql: "INSERT INTO collection_items (collection_key, item_key) VALUES ('COL00001', ?)",
                    arguments: [itemKey]
                )
            }
        }

        let readCounter = ProjectorReadCounter()
        let targetDBPath = store.database.path.standardizedFileURL
        DatabaseStore.setReadObserver { url in
            if url.standardizedFileURL == targetDBPath {
                readCounter.increment()
            }
        }
        defer { DatabaseStore.setReadObserver(nil) }

        recorder.reset()
        let projector = VaultProjector(vaultRoot: root)
        let report = try projector.project(store: store, itemKeys: keys, reconcileSymlinks: false)
        XCTAssertEqual(report.filesWritten.count, itemCount * 3)
        XCTAssertEqual(readCounter.value, 1, "Expected 1 read transaction even when chunking >500 keys")

        let selects = recorder.snapshot().filter {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().hasPrefix("SELECT ")
        }
        let collectionsSelects = selects.filter {
            $0.localizedCaseInsensitiveContains("FROM collections")
        }
        XCTAssertEqual(collectionsSelects.count, 1, "Expected 1 collections SELECT across all key chunks")
        // 2 chunks (500 + 20) x 6 per-item-keyed tables + 1 collections SELECT = 13 SELECTs.
        XCTAssertEqual(selects.count, 13, "Expected 2 chunked passes + 1 collections SELECT, got: \(selects.count)")
    }

    private func collectSymlinksOnDisk(under root: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        func walk(_ directory: URL, relative: String) throws {
            guard FileManager.default.fileExists(atPath: directory.storagePath) else { return }
            let children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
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

    private func symlinkInode(at url: URL) throws -> ino_t {
        var info = stat()
        XCTAssertEqual(lstat(url.storagePath, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFLNK)
        return info.st_ino
    }

    private func makeVault(sqlObserver: (@Sendable (String) -> Void)? = nil) throws -> (root: URL, store: LibraryStore) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuilloreProjector-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let store = try LibraryStore(vaultRoot: root, sqlObserver: sqlObserver)
        return (root, store)
    }
}

private final class ProjectorSQLRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var statements: [String] = []

    func record(_ sql: String) {
        lock.withLock {
            statements.append(sql)
        }
    }

    func reset() {
        lock.withLock {
            statements.removeAll(keepingCapacity: false)
        }
    }

    func snapshot() -> [String] {
        lock.withLock {
            statements
        }
    }
}

private final class ProjectorReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.withLock { count }
    }

    func increment() {
        lock.withLock {
            count += 1
        }
    }

    func reset() {
        lock.withLock {
            count = 0
        }
    }
}
