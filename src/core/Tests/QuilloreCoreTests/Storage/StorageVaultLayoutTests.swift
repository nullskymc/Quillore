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

    func testValidateVaultRelativePathRejectsNulBytes() throws {
        let root = try makeRoot()
        let layout = VaultLayout(root: root)
        try layout.prepare()

        XCTAssertThrowsError(try VaultPath.validateVaultRelativePath("library/paper\0.pdf")) { error in
            XCTAssertEqual(error as? VaultLayoutError, .pathEscapesVault("library/paper\0.pdf"))
        }
        XCTAssertThrowsError(try layout.url(relativePath: "library/paper\0.pdf")) { error in
            XCTAssertEqual(error as? VaultLayoutError, .pathEscapesVault("library/paper\0.pdf"))
        }
    }

    func testURLRejectsSymlinksUnderLibrary() throws {
        let root = try makeRoot()
        let outside = try makeRoot()
        let layout = VaultLayout(root: root)
        try layout.prepare()

        let outsideSecret = outside.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: outsideSecret)

        let folder = try layout.createItemFolder(
            year: 2021,
            firstAuthorLastName: "Wang",
            title: "Tent",
            zoteroKey: "8WZPBSM7"
        )
        let folderURL = try layout.url(relativePath: folder)
        let normalFile = folderURL.appendingPathComponent("paper.pdf")
        try Data("paper".utf8).write(to: normalFile)

        // Normal existing and non-existent paths under library/ remain allowed.
        XCTAssertEqual(
            try layout.url(relativePath: "\(folder)/paper.pdf").standardizedFileURL,
            normalFile.standardizedFileURL
        )
        XCTAssertEqual(
            try layout.url(relativePath: "\(folder)/future.pdf").standardizedFileURL,
            folderURL.appendingPathComponent("future.pdf").standardizedFileURL
        )

        // Existing file symlink pointing outside the vault is rejected.
        let escapedFileLink = folderURL.appendingPathComponent("escape.pdf")
        try FileManager.default.createSymbolicLink(
            atPath: escapedFileLink.storagePath,
            withDestinationPath: outsideSecret.storagePath
        )
        XCTAssertThrowsError(try layout.url(relativePath: "\(folder)/escape.pdf")) { error in
            XCTAssertEqual(error as? VaultLayoutError, .pathEscapesVault("\(folder)/escape.pdf"))
        }

        // Internal symlink inside library/ is also rejected.
        let internalLink = folderURL.appendingPathComponent("alias.pdf")
        try FileManager.default.createSymbolicLink(
            atPath: internalLink.storagePath,
            withDestinationPath: "paper.pdf"
        )
        XCTAssertThrowsError(try layout.url(relativePath: "\(folder)/alias.pdf")) { error in
            XCTAssertEqual(error as? VaultLayoutError, .pathEscapesVault("\(folder)/alias.pdf"))
        }

        // Broken symlink inside library/ pointing outside the vault is rejected.
        let brokenLink = folderURL.appendingPathComponent("broken.pdf")
        try FileManager.default.createSymbolicLink(
            atPath: brokenLink.storagePath,
            withDestinationPath: outside.appendingPathComponent("nonexistent.txt").storagePath
        )
        XCTAssertThrowsError(try layout.url(relativePath: "\(folder)/broken.pdf")) { error in
            XCTAssertEqual(error as? VaultLayoutError, .pathEscapesVault("\(folder)/broken.pdf"))
        }

        // Non-existent child under a symlinked directory inside library/ is rejected.
        let symlinkedDir = layout.libraryDirectoryURL.appendingPathComponent("escaped_dir")
        try FileManager.default.createSymbolicLink(
            atPath: symlinkedDir.storagePath,
            withDestinationPath: outside.storagePath
        )
        XCTAssertThrowsError(try layout.url(relativePath: "library/escaped_dir/new-file.pdf")) { error in
            XCTAssertEqual(error as? VaultLayoutError, .pathEscapesVault("library/escaped_dir/new-file.pdf"))
        }

        // Multi-hop symlink chain inside library/ pointing outside the vault is rejected.
        let hop2 = layout.libraryDirectoryURL.appendingPathComponent("hop2")
        let hop1 = layout.libraryDirectoryURL.appendingPathComponent("hop1")
        try FileManager.default.createSymbolicLink(
            atPath: hop2.storagePath,
            withDestinationPath: outside.storagePath
        )
        try FileManager.default.createSymbolicLink(
            atPath: hop1.storagePath,
            withDestinationPath: "hop2"
        )
        XCTAssertThrowsError(try layout.url(relativePath: "library/hop1/secret.txt")) { error in
            XCTAssertEqual(error as? VaultLayoutError, .pathEscapesVault("library/hop1/secret.txt"))
        }
    }

    func testURLAllowsSymlinkedVaultRootAndConfinedCollectionSymlinks() throws {
        let realRoot = try makeRoot()
        let aliasParent = try makeRoot()
        let outside = try makeRoot()

        let outsideSecret = outside.appendingPathComponent("secret.txt")
        try Data("keep-me".utf8).write(to: outsideSecret)

        let symlinkedRoot = aliasParent.appendingPathComponent("vault-link")
        try FileManager.default.createSymbolicLink(
            atPath: symlinkedRoot.storagePath,
            withDestinationPath: realRoot.storagePath
        )

        let layout = VaultLayout(root: symlinkedRoot)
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
                collectionNames: ["Vision"],
                linkFileName: "2021_Wang_Tent [8WZPBSM7].pdf",
                targetRelativePath: paperRelative
            ),
        ])

        let validLinkRelative = "collections/Vision/2021_Wang_Tent [8WZPBSM7].pdf"
        let resolvedLinkURL = try layout.url(relativePath: validLinkRelative)
        try assertSymlink(at: resolvedLinkURL, resolvesToSameInodeAs: paperURL, byteCount: 5)

        // A rogue escaping symlink under collections/ is rejected by url(relativePath:)
        // but safely removed (without deleting its external target) during reconciliation.
        let rogueDir = layout.collectionsDirectoryURL.appendingPathComponent("Rogue", isDirectory: true)
        try FileManager.default.createDirectory(at: rogueDir, withIntermediateDirectories: true)
        let rogueLink = rogueDir.appendingPathComponent("escape.pdf")
        try FileManager.default.createSymbolicLink(
            atPath: rogueLink.storagePath,
            withDestinationPath: outsideSecret.storagePath
        )
        XCTAssertThrowsError(try layout.url(relativePath: "collections/Rogue/escape.pdf")) { error in
            XCTAssertEqual(error as? VaultLayoutError, .pathEscapesVault("collections/Rogue/escape.pdf"))
        }

        // Reprojecting with an escaping desired target fails without mutating disk.
        XCTAssertThrowsError(
            try layout.reconcileCollectionSymlinks(desired: [
                validLinkRelative: "../../\(paperRelative)",
                "collections/Bad/escape.pdf": "../../../../outside/secret.txt",
            ])
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: resolvedLinkURL.storagePath))

        // Valid reprojection removes the rogue symlink while leaving the external target intact.
        try layout.reprojectCollections([
            CollectionProjectionLink(
                collectionNames: ["Vision"],
                linkFileName: "2021_Wang_Tent [8WZPBSM7].pdf",
                targetRelativePath: paperRelative
            ),
        ])
        XCTAssertEqual(try? FileManager.default.destinationOfSymbolicLink(atPath: rogueLink.storagePath), nil)
        XCTAssertEqual(try Data(contentsOf: outsideSecret), Data("keep-me".utf8))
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
