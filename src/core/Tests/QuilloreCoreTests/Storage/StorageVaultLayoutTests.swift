import Darwin
import XCTest
@testable import QuilloreCore

final class StorageVaultLayoutTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    func testPrepareCreatesVaultSkeletonAndIsIdempotent() throws {
        let root = try makeRoot()
        let layout = VaultLayout(root: root)
        try layout.prepare()
        try layout.prepare()

        let fileManager = FileManager.default
        XCTAssertTrue(fileManager.fileExists(atPath: layout.quilloreDirectoryURL.storagePath))
        XCTAssertTrue(fileManager.fileExists(atPath: layout.libraryDirectoryURL.storagePath))
        XCTAssertTrue(fileManager.fileExists(atPath: layout.collectionsDirectoryURL.storagePath))
        XCTAssertTrue(fileManager.fileExists(atPath: layout.cacheThumbsDirectoryURL.storagePath))
        XCTAssertTrue(fileManager.fileExists(atPath: layout.databaseURL.storagePath))
        XCTAssertEqual(
            layout.databaseURL.standardizedFileURL,
            root.appendingPathComponent(".quillore").appendingPathComponent("library.sqlite").standardizedFileURL
        )

        var isDirectory: ObjCBool = false
        XCTAssertTrue(fileManager.fileExists(atPath: layout.libraryDirectoryURL.storagePath, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    func testIllegalCharactersAreSanitizedDeterministically() {
        XCTAssertEqual(VaultPath.yearToken(nil), "0000")
        XCTAssertEqual(VaultPath.yearToken(2021), "2021")
        XCTAssertEqual(VaultPath.authorToken(nil), "Unknown")
        XCTAssertEqual(VaultPath.authorToken("José"), "Jose")
        XCTAssertEqual(
            VaultPath.itemFolderName(year: 2021, firstAuthorLastName: "Wang", title: "Tent", zoteroKey: "8WZPBSM7"),
            "2021_Wang_Tent [8WZPBSM7]"
        )
        XCTAssertEqual(
            VaultPath.libraryFolderRelativePath(year: 2021, firstAuthorLastName: "Wang", title: "Tent", zoteroKey: "8WZPBSM7"),
            "library/2021_Wang_Tent [8WZPBSM7]"
        )

        XCTAssertEqual(
            VaultPath.sanitizeCollectionName("Test-Time Intelligence (TTI / TTA / TTT)"),
            "Test-Time Intelligence (TTI \u{00B7} TTA \u{00B7} TTT)"
        )
        XCTAssertEqual(
            VaultPath.sanitizeCollectionName("04 Contrastive / Neighbor Learning"),
            "04 Contrastive \u{00B7} Neighbor Learning"
        )
        XCTAssertEqual(VaultPath.sanitizeCollectionName("Foo: Bar"), "Foo- Bar")
        XCTAssertFalse(VaultPath.sanitizeCollectionName("a/b").contains("/"))
        XCTAssertEqual(VaultPath.sanitizeCollectionName(".."), "_")

        XCTAssertEqual(VaultPath.shortTitle("Hello &#x3f; World"), "Hello World")
        XCTAssertEqual(VaultPath.shortTitle("A / B"), "A \u{00B7} B")
        let stripped = VaultPath.shortTitle("a:b*c?d\"e<f>g|h")
        XCTAssertFalse(stripped.contains(":"))
        XCTAssertFalse(stripped.contains("*"))
        XCTAssertFalse(stripped.contains("?"))
        XCTAssertFalse(stripped.contains("\""))
        XCTAssertFalse(stripped.contains("<"))
        XCTAssertFalse(stripped.contains(">"))
        XCTAssertFalse(stripped.contains("|"))
        XCTAssertEqual(VaultPath.shortTitle(String(repeating: "a", count: 80)).count, 48)
        XCTAssertEqual(VaultPath.shortTitle("&#x3f;"), "Untitled")

        let folder = VaultPath.itemFolderName(
            year: 2021,
            firstAuthorLastName: "Wang",
            title: "Tent / TTA: Extra",
            zoteroKey: "8WZPBSM7"
        )
        XCTAssertFalse(folder.contains("/"))
        XCTAssertTrue(folder.contains("\u{00B7}"))
        XCTAssertEqual(VaultPath.sanitizeFileName("a/b:c*.pdf"), "a\u{00B7}b-c.pdf")
    }

    func testMultipleAttachmentsDoNotCollide() {
        let folder = "library/2021_Wang_Tent [8WZPBSM7]"
        let forward = VaultPath.attachmentLocations(
            itemFolderRelativePath: folder,
            attachments: [
                .init(key: "BBBBBBB2", filename: "paper.pdf"),
                .init(key: "AAAAAAA1", filename: "paper.pdf"),
                .init(key: "CCCCCCC3", filename: "appendix.pdf"),
                .init(key: "DDDDDDD4", filename: "notes.md"),
                .init(key: "EEEEEEE5", filename: "a/b:c*.pdf"),
            ]
        )
        let reversed = VaultPath.attachmentLocations(
            itemFolderRelativePath: folder,
            attachments: [
                .init(key: "EEEEEEE5", filename: "a/b:c*.pdf"),
                .init(key: "DDDDDDD4", filename: "notes.md"),
                .init(key: "CCCCCCC3", filename: "appendix.pdf"),
                .init(key: "AAAAAAA1", filename: "paper.pdf"),
                .init(key: "BBBBBBB2", filename: "paper.pdf"),
            ]
        )

        XCTAssertEqual(Set(forward.map(\.relativePath)), Set(reversed.map(\.relativePath)))
        XCTAssertEqual(Set(forward.map(\.fileName)).count, forward.count)
        XCTAssertTrue(forward.allSatisfy { !$0.relativePath.hasPrefix("/") && !$0.fileName.contains("/") })

        let byKey = Dictionary(uniqueKeysWithValues: forward.map { ($0.key, $0) })
        XCTAssertEqual(byKey["AAAAAAA1"]?.fileName, "paper.pdf")
        XCTAssertEqual(byKey["BBBBBBB2"]?.fileName, "paper-BBBBBBB2.pdf")
        XCTAssertEqual(byKey["CCCCCCC3"]?.fileName, "appendix.pdf")
        XCTAssertNotEqual(byKey["DDDDDDD4"]?.fileName, "notes.md")
        XCTAssertEqual(byKey["EEEEEEE5"]?.fileName, "a\u{00B7}b-c.pdf")
        XCTAssertNotEqual(byKey["AAAAAAA1"]?.relativePath, byKey["BBBBBBB2"]?.relativePath)
        XCTAssertEqual(byKey["AAAAAAA1"]?.relativePath, "\(folder)/paper.pdf")
        XCTAssertEqual(byKey["CCCCCCC3"]?.relativePath, "\(folder)/appendix.pdf")
    }

    func testCollectionProjectionUsesRelativeSymlinksWithoutCopyingBytes() throws {
        let root = try makeRoot()
        let layout = VaultLayout(root: root)
        try layout.prepare()

        let folder = try layout.createItemFolder(
            year: 2021,
            firstAuthorLastName: "Wang",
            title: "Tent",
            zoteroKey: "8WZPBSM7"
        )
        XCTAssertEqual(folder, "library/2021_Wang_Tent [8WZPBSM7]")
        XCTAssertFalse(folder.hasPrefix("/"))

        let paperRelative = "\(folder)/paper.pdf"
        let appendixRelative = "\(folder)/appendix.pdf"
        let paperURL = try layout.url(relativePath: paperRelative)
        let appendixURL = try layout.url(relativePath: appendixRelative)
        let paperBytes = Data(repeating: 0x41, count: 128 * 1024)
        let appendixBytes = Data(repeating: 0x42, count: 32 * 1024)
        try paperBytes.write(to: paperURL)
        try appendixBytes.write(to: appendixURL)

        let itemFolder = "2021_Wang_Tent [8WZPBSM7]"
        let primaryName = VaultPath.collectionLinkFileName(
            itemFolderName: itemFolder,
            attachmentFileName: "paper.pdf",
            role: .primary
        )
        XCTAssertEqual(primaryName, "\(itemFolder).pdf")

        let collection = ["Test-Time Intelligence (TTI / TTA / TTT)", "01 Vision TTA"]
        try layout.reprojectCollections([
            CollectionProjectionLink(
                collectionNames: collection,
                linkFileName: primaryName,
                targetRelativePath: paperRelative
            ),
            CollectionProjectionLink(
                collectionNames: ["04 Contrastive / Neighbor Learning"],
                linkFileName: primaryName,
                targetRelativePath: paperRelative
            ),
        ])

        let nested = layout.collectionsDirectoryURL
            .appendingPathComponent("Test-Time Intelligence (TTI \u{00B7} TTA \u{00B7} TTT)", isDirectory: true)
            .appendingPathComponent("01 Vision TTA", isDirectory: true)
            .appendingPathComponent(primaryName)
        let flat = layout.collectionsDirectoryURL
            .appendingPathComponent("04 Contrastive \u{00B7} Neighbor Learning", isDirectory: true)
            .appendingPathComponent(primaryName)

        let nestedTarget = try FileManager.default.destinationOfSymbolicLink(atPath: nested.storagePath)
        XCTAssertEqual(
            nestedTarget,
            "../../../library/2021_Wang_Tent [8WZPBSM7]/paper.pdf"
        )
        XCTAssertFalse(nestedTarget.hasPrefix("/"))
        try assertSymlink(at: nested, resolvesToSameInodeAs: paperURL, byteCount: paperBytes.count)
        try assertSymlink(at: flat, resolvesToSameInodeAs: paperURL, byteCount: paperBytes.count)

        let slashSplit = layout.collectionsDirectoryURL.appendingPathComponent("04 Contrastive", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: slashSplit.storagePath))
        XCTAssertEqual(try Data(contentsOf: nested), paperBytes)
        XCTAssertNotEqual(try Data(contentsOf: paperURL), appendixBytes)
        XCTAssertNoStagingDirectories(in: root)
    }

    func testReprojectionReplacesCollectionLinks() throws {
        let root = try makeRoot()
        let layout = VaultLayout(root: root)
        try layout.prepare()
        let folder = try layout.createItemFolder(
            year: 2021,
            firstAuthorLastName: "Wang",
            title: "Tent",
            zoteroKey: "8WZPBSM7"
        )
        let paperRelative = "\(folder)/paper.pdf"
        let paperURL = try layout.url(relativePath: paperRelative)
        try Data("paper".utf8).write(to: paperURL)

        try layout.reprojectCollections([
            CollectionProjectionLink(
                collectionNames: ["Domain Adaptation", "02 SFDA"],
                linkFileName: "2021_Wang_Tent [8WZPBSM7].pdf",
                targetRelativePath: paperRelative
            ),
        ])
        let oldLink = layout.collectionsDirectoryURL
            .appendingPathComponent("Domain Adaptation", isDirectory: true)
            .appendingPathComponent("02 SFDA", isDirectory: true)
            .appendingPathComponent("2021_Wang_Tent [8WZPBSM7].pdf")
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldLink.storagePath))

        XCTAssertThrowsError(
            try layout.reprojectCollections([
                CollectionProjectionLink(
                    collectionNames: ["Kept"],
                    linkFileName: "kept.pdf",
                    targetRelativePath: paperRelative
                ),
                CollectionProjectionLink(
                    collectionNames: ["Other"],
                    linkFileName: "bad.pdf",
                    targetRelativePath: "../outside.pdf"
                ),
            ])
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldLink.storagePath))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: layout.collectionsDirectoryURL.appendingPathComponent("Other").storagePath
            )
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: layout.collectionsDirectoryURL.appendingPathComponent("Kept").storagePath
            )
        )
        XCTAssertNoStagingDirectories(in: root)

        try layout.reprojectCollections([
            CollectionProjectionLink(
                collectionNames: [],
                linkFileName: "2021_Wang_Tent [8WZPBSM7].pdf",
                targetRelativePath: paperRelative
            ),
        ])
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldLink.deletingLastPathComponent().storagePath))
        let unfiled = layout.collectionsDirectoryURL
            .appendingPathComponent("_Unfiled", isDirectory: true)
            .appendingPathComponent("2021_Wang_Tent [8WZPBSM7].pdf")
        try assertSymlink(at: unfiled, resolvesToSameInodeAs: paperURL, byteCount: 5)
        XCTAssertEqual(try Data(contentsOf: paperURL), Data("paper".utf8))
        XCTAssertNoStagingDirectories(in: root)
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuilloreStorage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let resolved = root.resolvingSymlinksInPath().storagePath
        XCTAssertFalse(resolved.contains("QuilloreVault"))
        XCTAssertFalse(resolved.contains("/Zotero"))
        return root
    }

    private func assertSymlink(at link: URL, resolvesToSameInodeAs original: URL, byteCount: Int) throws {
        let destination = try FileManager.default.destinationOfSymbolicLink(atPath: link.storagePath)
        XCTAssertFalse(destination.hasPrefix("/"))
        XCTAssertTrue(destination.contains(".."))

        var linkStat = stat()
        XCTAssertEqual(lstat(link.storagePath, &linkStat), 0)
        XCTAssertEqual(linkStat.st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(Int(linkStat.st_size), destination.utf8.count)

        var followed = stat()
        var originalStat = stat()
        XCTAssertEqual(stat(link.storagePath, &followed), 0)
        XCTAssertEqual(stat(original.storagePath, &originalStat), 0)
        XCTAssertEqual(followed.st_dev, originalStat.st_dev)
        XCTAssertEqual(followed.st_ino, originalStat.st_ino)
        XCTAssertEqual(Int(followed.st_size), byteCount)
    }

    private func XCTAssertNoStagingDirectories(in root: URL, file: StaticString = #filePath, line: UInt = #line) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.storagePath)) ?? []
        XCTAssertFalse(
            names.contains { $0.hasPrefix("collections.reproject") || $0.hasPrefix("collections.backup") },
            "leftover swap directories: \(names)",
            file: file,
            line: line
        )
        let staging = root
            .appendingPathComponent(".quillore")
            .appendingPathComponent("collections-staging")
        let previous = root
            .appendingPathComponent(".quillore")
            .appendingPathComponent("collections-previous")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.storagePath), file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previous.storagePath), file: file, line: line)
    }
}
