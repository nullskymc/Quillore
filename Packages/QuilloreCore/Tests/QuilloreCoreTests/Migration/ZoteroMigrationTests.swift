import CryptoKit
import Foundation
import Testing
@testable import QuilloreCore

@Suite("Migration")
struct MigrationTests {
    @Test func dryRunReportsCountsRemapsEntitiesDuplicatesAndOrphans() throws {
        let fixture = try MigrationFixture()
        defer { fixture.cleanup() }

        let beforeFiles = try fixture.relativePaths()
        let beforeBytes = try Data(contentsOf: fixture.databaseURL)
        let beforeMtime = try fixture.databaseMtime()
        let vault = "/Volumes/Data/QuilloreVault"
        let vaultExisted = FileManager.default.fileExists(atPath: vault)

        let report = try ZoteroMigrator.dryRun(
            zoteroDirectory: fixture.zoteroURL,
            extraPDFDirectory: fixture.extraURL
        )

        #expect(report.topLevelItemCount == 2)
        #expect(report.collectionCount == 2)
        #expect(report.attachmentCount == 8)

        #expect(report.missingImportedFiles.map(\.key) == ["ATTHTML", "ATTMISS"])
        #expect(report.missingImportedFiles.map(\.relativePath) == [
            "storage/ATTHTML/page.html",
            "storage/ATTMISS/missing.pdf",
        ])
        #expect(report.missingImportedFiles.allSatisfy { $0.parentKey == "PARENT1" })
        #expect(!report.missingImportedFiles.contains { $0.key == "ATTSTOR" })

        #expect(report.remappedPaths.map(\.key) == ["ATTDUP", "ATTENT", "ATTGONE", "ATTLINK", "ATTREV"])
        #expect(!report.remappedPaths.contains { $0.key == "ATTOTHER" })
        #expect(report.remappedPaths.allSatisfy { $0.originalPath.contains("/OneDrive-个人/论文/") })

        let existing = report.remappedPaths.filter(\.fileExists).map(\.key)
        #expect(existing == ["ATTDUP", "ATTENT", "ATTLINK", "ATTREV"])
        let gone = try #require(report.remappedPaths.first { $0.key == "ATTGONE" })
        #expect(!gone.fileExists)
        #expect(gone.remappedPath.hasSuffix("/gone.pdf"))

        #expect(report.htmlEntityFilenames == ["Hello&#x3f;World.pdf", "Rev&#x3f;Name.pdf"])
        #expect(report.remappedPaths.first { $0.key == "ATTENT" }?.remappedPath.hasSuffix("/Hello&#x3f;World.pdf") == true)
        #expect(report.remappedPaths.first { $0.key == "ATTREV" }?.remappedPath.hasSuffix("/Rev?Name.pdf") == true)

        #expect(report.duplicateGroups.count == 1)
        let group = try #require(report.duplicateGroups.first)
        #expect(group.sha256 == SHA256Hex.digest(fixture.duplicateBytes))
        #expect(group.paths.count == 2)
        #expect(group.paths.contains { $0.hasSuffix("/dup-a.pdf") })
        #expect(group.paths.contains { $0.hasSuffix("/dup-b.pdf") })

        #expect(report.orphanPDFs.count == 2)
        #expect(report.orphanPDFs.contains { $0.hasSuffix("/dup-b.pdf") })
        #expect(report.orphanPDFs.contains { $0.hasSuffix("/orphan.pdf") })
        #expect(!report.orphanPDFs.contains { $0.hasSuffix("/linked.pdf") })
        #expect(!report.orphanPDFs.contains { $0.hasSuffix("/Hello&#x3f;World.pdf") })
        #expect(!report.orphanPDFs.contains { $0.hasSuffix("/notes.txt") })

        #expect(try fixture.relativePaths() == beforeFiles)
        #expect(try Data(contentsOf: fixture.databaseURL) == beforeBytes)
        #expect(try fixture.databaseMtime() == beforeMtime)
        #expect(FileManager.default.fileExists(atPath: vault) == vaultExisted)
        #expect(!FileManager.default.fileExists(atPath: fixture.databaseURL.path + "-wal"))
        #expect(!FileManager.default.fileExists(atPath: fixture.databaseURL.path + "-shm"))
    }

    @Test func dryRunWithoutExtraPDFDirectorySkipsRemapAndOrphans() throws {
        let fixture = try MigrationFixture()
        defer { fixture.cleanup() }
        let beforeBytes = try Data(contentsOf: fixture.databaseURL)

        let report = try ZoteroMigrator.dryRun(
            zoteroDirectory: fixture.zoteroURL,
            extraPDFDirectory: nil
        )

        #expect(report.topLevelItemCount == 2)
        #expect(report.collectionCount == 2)
        #expect(report.attachmentCount == 8)
        #expect(report.missingImportedFiles.map(\.key) == ["ATTHTML", "ATTMISS"])
        #expect(report.remappedPaths.isEmpty)
        #expect(report.orphanPDFs.isEmpty)
        #expect(report.htmlEntityFilenames.isEmpty)
        #expect(report.duplicateGroups.isEmpty)
        #expect(try Data(contentsOf: fixture.databaseURL) == beforeBytes)
    }

    @Test func dryRunThrowsWhenDatabaseOrExtraDirectoryIsMissing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "quillore-migration-empty-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(throws: ZoteroMigrationError.self) {
            try ZoteroMigrator.dryRun(zoteroDirectory: root, extraPDFDirectory: nil)
        }

        let zotero = root.appendingPathComponent("zotero", isDirectory: true)
        try FileManager.default.createDirectory(at: zotero, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: zotero.appendingPathComponent("zotero.sqlite").path, contents: Data())
        let missingExtra = root.appendingPathComponent("no-such-pdfs", isDirectory: true)
        #expect(throws: ZoteroMigrationError.self) {
            try ZoteroMigrator.dryRun(zoteroDirectory: zotero, extraPDFDirectory: missingExtra)
        }
    }

    @Test func smokeRealLibraryWhenRequested() throws {
        guard ProcessInfo.processInfo.environment["QUILLORE_MIGRATION_SMOKE"] == "1" else { return }
        let zotero = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Zotero", isDirectory: true)
        let database = zotero.appendingPathComponent("zotero.sqlite")
        guard FileManager.default.fileExists(atPath: database.path) else { return }

        let extra = URL(fileURLWithPath: "/Volumes/Data/AcademicService/papers_storage", isDirectory: true)
        guard FileManager.default.fileExists(atPath: extra.path) else {
            print("SMOKE skipped: extra PDF directory is missing")
            return
        }

        let vault = "/Volumes/Data/QuilloreVault"
        let vaultExisted = FileManager.default.fileExists(atPath: vault)
        let beforeBytes = try Data(contentsOf: database)
        let beforeMtime = try FileManager.default.attributesOfItem(atPath: database.path)[.modificationDate] as? Date

        let report = try ZoteroMigrator.dryRun(zoteroDirectory: zotero, extraPDFDirectory: extra)

        #expect(try Data(contentsOf: database) == beforeBytes)
        #expect((try FileManager.default.attributesOfItem(atPath: database.path)[.modificationDate] as? Date) == beforeMtime)
        #expect(FileManager.default.fileExists(atPath: vault) == vaultExisted)

        let entities = report.htmlEntityFilenames.joined(separator: "|")
        let duplicateSizes = report.duplicateGroups.map { "\($0.paths.count)" }.joined(separator: ",")
        print(
            "SMOKE top=\(report.topLevelItemCount) collections=\(report.collectionCount) attachments=\(report.attachmentCount) missingImported=\(report.missingImportedFiles.count) remapped=\(report.remappedPaths.count) remappedExisting=\(report.remappedPaths.filter(\.fileExists).count) duplicateGroups=\(report.duplicateGroups.count) duplicateSizes=\(duplicateSizes) orphans=\(report.orphanPDFs.count) htmlEntities=\(report.htmlEntityFilenames.count) entityNames=\(entities)"
        )
    }

    @Test func applyProgressPhasesStayInOrder() throws {
        let fixture = try MigrationFixture()
        defer { fixture.cleanup() }
        let vault = fixture.root.appendingPathComponent("vault-\(UUID().uuidString)", isDirectory: true)
        final class Record: @unchecked Sendable {
            var phases: [ZoteroMigrationProgress.Phase] = []
            var copying: [(Int, Int)] = []
        }
        let record = Record()
        _ = try ZoteroMigrator.apply(
            zoteroDirectory: fixture.zoteroURL,
            extraPDFDirectory: fixture.extraURL,
            vault: vault
        ) { progress in
            record.phases.append(progress.phase)
            if progress.phase == .copying {
                record.copying.append((progress.completed, progress.total))
            }
        }
        var collapsed: [ZoteroMigrationProgress.Phase] = []
        for phase in record.phases where collapsed.last != phase {
            collapsed.append(phase)
        }
        #expect(collapsed == [.reading, .copying, .catalog, .done])
        #expect(record.copying.first?.0 == 0)
        let total = try #require(record.copying.first?.1)
        #expect(total > 0)
        #expect(record.copying.last?.0 == total)
        #expect(record.copying.last?.1 == total)
        let completed = record.copying.map(\.0)
        #expect(completed == completed.sorted())
        let snapshot = VaultInspector.inspect(vault.path)
        #expect(snapshot.isVault)
        _ = try LibraryStore(vaultRoot: vault)
    }
}

private struct MigrationFixture {
    let root: URL
    let zoteroURL: URL
    let extraURL: URL
    let databaseURL: URL
    let duplicateBytes: Data

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "quillore-migration-\(UUID().uuidString)",
            isDirectory: true
        )
        zoteroURL = root.appendingPathComponent("Zotero", isDirectory: true)
        extraURL = root.appendingPathComponent("papers", isDirectory: true)
        databaseURL = zoteroURL.appendingPathComponent("zotero.sqlite")
        duplicateBytes = Data("%PDF-1.4\nduplicate-bytes\n".utf8)

        try FileManager.default.createDirectory(at: zoteroURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: extraURL, withIntermediateDirectories: true)
        let storedPDF = zoteroURL
            .appendingPathComponent("storage", isDirectory: true)
            .appendingPathComponent("ATTSTOR", isDirectory: true)
        try FileManager.default.createDirectory(at: storedPDF, withIntermediateDirectories: true)

        try Data("%PDF-1.4\nkept\n".utf8).write(to: storedPDF.appendingPathComponent("kept.pdf"))
        try Data("%PDF-1.4\nlinked\n".utf8).write(to: extraURL.appendingPathComponent("linked.pdf"))
        try Data("%PDF-1.4\nentity\n".utf8).write(to: URL(fileURLWithPath: extraURL.path + "/Hello&#x3f;World.pdf"))
        try duplicateBytes.write(to: extraURL.appendingPathComponent("dup-a.pdf"))
        try duplicateBytes.write(to: extraURL.appendingPathComponent("dup-b.pdf"))
        try Data("%PDF-1.4\norphan\n".utf8).write(to: extraURL.appendingPathComponent("orphan.pdf"))
        try Data("%PDF-1.4\nrev\n".utf8).write(to: URL(fileURLWithPath: extraURL.path + "/Rev?Name.pdf"))
        try Data("not a pdf\n".utf8).write(to: extraURL.appendingPathComponent("notes.txt"))

        try Self.createDatabase(at: databaseURL, sql: Self.schemaSQL)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }

    func databaseMtime() throws -> Date? {
        try FileManager.default.attributesOfItem(atPath: databaseURL.path)[.modificationDate] as? Date
    }

    func relativePaths() throws -> [String] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var paths: [String] = []
        for case let url as URL in enumerator {
            paths.append(url.path.replacingOccurrences(of: root.path, with: ""))
        }
        return paths.sorted()
    }

    private static func createDatabase(at url: URL, sql: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [url.path]
        let input = Pipe()
        let error = Pipe()
        process.standardInput = input
        process.standardOutput = Pipe()
        process.standardError = error
        try process.run()
        input.fileHandleForWriting.write(Data(sql.utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let message = String(data: error.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw ZoteroMigrationError.sqlite(message)
        }
    }

    private static let schemaSQL = """
    PRAGMA journal_mode = DELETE;
    CREATE TABLE libraries (
      libraryID INTEGER PRIMARY KEY,
      type TEXT NOT NULL
    );
    CREATE TABLE itemTypes (
      itemTypeID INTEGER PRIMARY KEY,
      typeName TEXT NOT NULL
    );
    CREATE TABLE items (
      itemID INTEGER PRIMARY KEY,
      itemTypeID INT NOT NULL,
      libraryID INT NOT NULL,
      key TEXT NOT NULL
    );
    CREATE TABLE itemAttachments (
      itemID INTEGER PRIMARY KEY,
      parentItemID INT,
      linkMode INT,
      contentType TEXT,
      path TEXT
    );
    CREATE TABLE collections (
      collectionID INTEGER PRIMARY KEY,
      libraryID INT NOT NULL,
      collectionName TEXT NOT NULL
    );
    CREATE TABLE deletedItems (itemID INTEGER PRIMARY KEY);
    CREATE TABLE deletedCollections (collectionID INTEGER PRIMARY KEY);

    INSERT INTO libraries VALUES (1, 'user'), (2, 'group');
    INSERT INTO itemTypes VALUES
      (1, 'journalArticle'),
      (2, 'attachment'),
      (3, 'note'),
      (4, 'conferencePaper'),
      (5, 'annotation');
    INSERT INTO items VALUES
      (1, 1, 1, 'PARENT1'),
      (2, 4, 1, 'PARENT2'),
      (3, 3, 1, 'NOTE1'),
      (4, 2, 1, 'ATTMISS'),
      (5, 2, 1, 'ATTSTOR'),
      (6, 2, 1, 'ATTLINK'),
      (7, 2, 1, 'ATTENT'),
      (8, 2, 1, 'ATTDUP'),
      (9, 2, 1, 'ATTHTML'),
      (10, 1, 1, 'DELETED1'),
      (11, 1, 2, 'GROUP1'),
      (12, 5, 1, 'ANN1'),
      (13, 2, 1, 'ATTREV'),
      (14, 2, 1, 'ATTOTHER'),
      (15, 2, 1, 'ATTGONE');
    INSERT INTO deletedItems VALUES (10);
    INSERT INTO itemAttachments VALUES
      (4, 1, 0, 'application/pdf', 'storage:missing.pdf'),
      (5, 1, 0, 'application/pdf', 'storage:kept.pdf'),
      (6, 2, 2, 'application/pdf', '/Users/someone/Library/CloudStorage/OneDrive-个人/论文/linked.pdf'),
      (7, 2, 2, 'application/pdf', '/Volumes/app/.CloudStorage/Data/OneDrive-个人/论文/Hello?World.pdf'),
      (8, 1, 2, 'application/pdf', '/Users/someone/Library/CloudStorage/OneDrive-个人/论文/dup-a.pdf'),
      (9, 1, 0, 'text/html', 'storage:page.html'),
      (13, 2, 2, 'application/pdf', '/Users/someone/Library/CloudStorage/OneDrive-个人/论文/Rev&#x3f;Name.pdf'),
      (14, 2, 2, 'application/pdf', '/tmp/not-onedrive/other.pdf'),
      (15, 2, 2, 'application/pdf', '/Volumes/app/.CloudStorage/Data/OneDrive-个人/论文/gone.pdf');
    INSERT INTO collections VALUES
      (1, 1, 'Root'),
      (2, 1, 'Child'),
      (3, 1, 'Gone'),
      (4, 2, 'GroupCol');
    INSERT INTO deletedCollections VALUES (3);
    """
}

private enum SHA256Hex {
    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
