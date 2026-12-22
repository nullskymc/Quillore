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

    private func makeVault() throws -> (root: URL, store: LibraryStore) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuilloreProjector-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let store = try LibraryStore(vaultRoot: root)
        return (root, store)
    }
}
