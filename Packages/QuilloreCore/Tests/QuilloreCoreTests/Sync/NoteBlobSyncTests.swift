import Foundation
import GRDB
import Testing
@testable import QuilloreCore

@Suite("Markdown note BlobStore sync")
struct NoteBlobSyncTests {
    @Test func parseNotesFileRoundTripsLosslessly() {
        let samples: [[(key: String, markdown: String)]] = [
            [],
            [("NOTE0001", "# Title\n\nBody with **bold** and `code`.")],
            [("NOTE0001", "Trailing newline preserved\n")],
            [("NOTE0001", "")],
            [
                ("ZZZZ0001", "# Card 1\n\n```swift\nlet x = 1\n```\n\n$$E = mc^2$$"),
                ("AAAA0002", "<!-- regular comment -->\nSecond note\n\nLine two"),
                ("MMMM0003", ""),
            ],
            [
                ("NOTE0001", "With trailing newline\n"),
                ("NOTE0002", "Next note"),
            ],
        ]
        for expected in samples {
            let encoded = NoteText.notesFile(notes: expected)
            let decoded = NoteText.parseNotesFile(encoded)
            #expect(decoded.count == expected.count)
            for (lhs, rhs) in zip(decoded, expected) {
                #expect(lhs.key == rhs.key)
                #expect(lhs.markdown == rhs.markdown)
            }
        }
        #expect(NoteText.parseNotesFile("   \n\n").isEmpty)
        let markerless = NoteText.parseNotesFile("# Loose note\nBody\n")
        #expect(markerless.count == 1)
        #expect(markerless[0].key == "")
        #expect(markerless[0].markdown == "# Loose note\nBody")
    }

    @Test func uploadDownloadOrderEditsDeletesMoveMergeAndConflict() async throws {
        let blobDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-note-blobs-\(UUID().uuidString)", isDirectory: true)
        let vaultA = try makeVault()
        let vaultB = try makeVault()
        defer {
            try? FileManager.default.removeItem(at: blobDir)
            try? FileManager.default.removeItem(at: vaultA)
            try? FileManager.default.removeItem(at: vaultB)
        }
        let blobStore = try LocalBlobStore(directory: blobDir)
        let storeA = try LibraryStore(vaultRoot: vaultA)
        let storeB = try LibraryStore(vaultRoot: vaultB)

        try insertItem(storeA, key: "ITEM0001", title: "Paper One")
        try insertItem(storeB, key: "ITEM0001", title: "Paper One")

        // 1. Create two notes in reverse alphabetical key order on Vault A (ensure order preservation)
        try insertNote(storeA, itemKey: "ITEM0001", noteKey: "ZZZZ0001", markdown: "# First\n\n**Bold** $x^2$", updatedAt: 10)
        try insertNote(storeA, itemKey: "ITEM0001", noteKey: "AAAA0002", markdown: "# Second\n\n- bullet", updatedAt: 20)

        // Dry run should not touch BlobStore
        let dry = try await NoteBlobSync.run(vaultRoot: vaultA, store: blobStore, dryRun: true)
        #expect(dry.uploaded == 1)
        #expect(try await blobStore.list(prefix: "library/").isEmpty)

        // Upload from A
        let up = try await NoteBlobSync.run(vaultRoot: vaultA, store: blobStore, dryRun: false)
        #expect(up.uploaded == 1)
        #expect(up.failed.isEmpty)

        // Idempotent second run on A
        let noopA = try await NoteBlobSync.run(vaultRoot: vaultA, store: blobStore, dryRun: false)
        #expect(!noopA.didMutate)

        // 2. Download on B -> restores notes, notes.md, FTS, and exact order
        let down = try await NoteBlobSync.run(vaultRoot: vaultB, store: blobStore, dryRun: false)
        #expect(down.downloaded == 1)
        #expect(down.changedItemKeys == ["ITEM0001"])
        let bNotes = try storeB.storedNotes(itemKey: "ITEM0001")
        #expect(bNotes.map(\.key) == ["ZZZZ0001", "AAAA0002"])
        #expect(bNotes[0].markdown == "# First\n\n**Bold** $x^2$")
        let hitsB = try storeB.database.read { db in
            try String.fetchAll(db, sql: "SELECT item_key FROM fts_items WHERE fts_items MATCH 'Bold'")
        }
        #expect(hitsB == ["ITEM0001"])
        let noopB = try await NoteBlobSync.run(vaultRoot: vaultB, store: blobStore, dryRun: false)
        #expect(!noopB.didMutate)

        // 3. Edit on B -> uploads; sync A -> downloads edit
        _ = try storeB.saveNote(itemKey: "ITEM0001", noteKey: "AAAA0002", markdown: "# Second\n\nEditedOnBToken")
        let pushB = try await NoteBlobSync.run(vaultRoot: vaultB, store: blobStore, dryRun: false)
        #expect(pushB.uploaded == 1)
        let pullA = try await NoteBlobSync.run(vaultRoot: vaultA, store: blobStore, dryRun: false)
        #expect(pullA.downloaded == 1)
        let aNotes = try storeA.storedNotes(itemKey: "ITEM0001")
        #expect(aNotes.first { $0.key == "AAAA0002" }?.markdown.contains("EditedOnBToken") == true)

        // 4. Folder rename on A moves remote blob cleanly
        let oldFolder = VaultPath.libraryFolderRelativePath(year: 2024, firstAuthorLastName: nil, title: "Paper One", zoteroKey: "ITEM0001")
        let newFolder = VaultPath.libraryFolderRelativePath(year: 2024, firstAuthorLastName: nil, title: "Renamed Paper", zoteroKey: "ITEM0001")
        try moveFolder(vaultA, store: storeA, itemKey: "ITEM0001", from: oldFolder, to: newFolder)
        let moved = try await NoteBlobSync.run(vaultRoot: vaultA, store: blobStore, dryRun: false)
        #expect(moved.moved == 1)
        #expect(try await blobStore.stat(objectKey: "\(newFolder)/notes.md", providerId: nil) != nil)
        #expect(try await blobStore.stat(objectKey: "\(oldFolder)/notes.md", providerId: nil) == nil)
        // Update B folder to match before concurrent edit tests
        try moveFolder(vaultB, store: storeB, itemKey: "ITEM0001", from: oldFolder, to: newFolder)
        _ = try await NoteBlobSync.run(vaultRoot: vaultB, store: blobStore, dryRun: false)

        // 5. Concurrent edits to DIFFERENT note keys auto-merge cleanly
        _ = try storeA.saveNote(itemKey: "ITEM0001", noteKey: "ZZZZ0001", markdown: "# First\n\nEditedOnA")
        _ = try storeB.saveNote(itemKey: "ITEM0001", noteKey: "AAAA0002", markdown: "# Second\n\nEditedBothDiffKeys")
        _ = try await NoteBlobSync.run(vaultRoot: vaultA, store: blobStore, dryRun: false)
        let mergedB = try await NoteBlobSync.run(vaultRoot: vaultB, store: blobStore, dryRun: false)
        #expect(mergedB.merged == 1)
        #expect(mergedB.uploaded == 1)
        #expect(mergedB.conflicts.isEmpty)
        let pullMergedA = try await NoteBlobSync.run(vaultRoot: vaultA, store: blobStore, dryRun: false)
        #expect(pullMergedA.downloaded == 1)
        let afterMergeA = try storeA.storedNotes(itemKey: "ITEM0001")
        #expect(afterMergeA.first { $0.key == "ZZZZ0001" }?.markdown.contains("EditedOnA") == true)
        #expect(afterMergeA.first { $0.key == "AAAA0002" }?.markdown.contains("EditedBothDiffKeys") == true)

        // 6. Concurrent edits to the SAME note key write conflict file and keep local
        _ = try storeA.saveNote(itemKey: "ITEM0001", noteKey: "ZZZZ0001", markdown: "# First\n\nRemoteWinnerText")
        _ = try storeB.saveNote(itemKey: "ITEM0001", noteKey: "ZZZZ0001", markdown: "# First\n\nLocalKeptText")
        _ = try await NoteBlobSync.run(vaultRoot: vaultA, store: blobStore, dryRun: false)
        let conflictB = try await NoteBlobSync.run(
            vaultRoot: vaultB,
            store: blobStore,
            dryRun: false,
            clock: FixedSyncClock(instant: syncFixedDate())
        )
        #expect(conflictB.conflicts.count == 1)
        #expect(conflictB.conflicts[0].conflictFileName == "notes.conflict-20150830T123600Z.md")
        let conflictURL = vaultB.appendingPathComponent(newFolder).appendingPathComponent("notes.conflict-20150830T123600Z.md")
        let conflictBody = try String(contentsOf: conflictURL, encoding: .utf8)
        #expect(conflictBody.contains("RemoteWinnerText"))
        let keptB = try storeB.storedNotes(itemKey: "ITEM0001")
        #expect(keptB.first { $0.key == "ZZZZ0001" }?.markdown.contains("LocalKeptText") == true)
        #expect(keptB.first { $0.key == "ZZZZ0001" }?.syncState == "conflict")

        // 7. Local delete deletes remote; remote delete propagates to B
        try insertItem(storeA, key: "ITEM0002", title: "Delete Test")
        try insertItem(storeB, key: "ITEM0002", title: "Delete Test")
        let created2 = try storeA.saveNote(itemKey: "ITEM0002", noteKey: nil, markdown: "DeleteMe")
        _ = try await NoteBlobSync.run(vaultRoot: vaultA, store: blobStore, dryRun: false)
        _ = try await NoteBlobSync.run(vaultRoot: vaultB, store: blobStore, dryRun: false)
        try storeA.deleteNote(noteKey: created2.noteKey)
        let delA = try await NoteBlobSync.run(vaultRoot: vaultA, store: blobStore, dryRun: false)
        #expect(delA.deleted == 1)
        let delB = try await NoteBlobSync.run(vaultRoot: vaultB, store: blobStore, dryRun: false)
        #expect(delB.deleted == 1)
        #expect(try storeB.storedNotes(itemKey: "ITEM0002").isEmpty)
    }

    private func makeVault() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-note-sync-\(UUID().uuidString)", isDirectory: true)
        try VaultLayout(root: root).prepare()
        return root
    }

    private func insertItem(_ store: LibraryStore, key: String, title: String) throws {
        let folder = VaultPath.libraryFolderRelativePath(year: 2024, firstAuthorLastName: nil, title: title, zoteroKey: key)
        let url = try VaultLayout(root: store.vaultRoot).url(relativePath: folder)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year, folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES (?, 'conferencePaper', ?, '[]', 2024, ?, '{}', 1, 1)
                """,
                arguments: [key, title, folder]
            )
        }
    }

    private func insertNote(_ store: LibraryStore, itemKey: String, noteKey: String, markdown: String, updatedAt: Int64) throws {
        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO notes (
                    zotero_key, parent_item_key, title, markdown, html_raw, version, sync_state, last_synced_json, updated_at
                ) VALUES (?, ?, ?, ?, ?, 0, 'dirty', NULL, ?)
                """,
                arguments: [noteKey, itemKey, NoteText.title(from: markdown), markdown, NoteText.html(from: markdown), updatedAt]
            )
            try LibraryStore.refreshSearchIndex(db, itemKey: itemKey)
        }
        try store.writeNotesFile(itemKey: itemKey)
    }

    private func moveFolder(_ root: URL, store: LibraryStore, itemKey: String, from: String, to: String) throws {
        let fromURL = try VaultLayout(root: root).url(relativePath: from)
        let toURL = try VaultLayout(root: root).url(relativePath: to)
        try FileManager.default.moveItem(at: fromURL, to: toURL)
        try store.database.write { db in
            try db.execute(sql: "UPDATE items SET folder_rel_path = ? WHERE zotero_key = ?", arguments: [to, itemKey])
        }
    }
}
