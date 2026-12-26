import Foundation
import GRDB
import Testing
@testable import QuilloreCore

@Suite("Single-item patching and deferred sync")
struct SingleItemPatchTests {
    @Test func singleItemEditsMatchFullSnapshotReload() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-single-item-patch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try LibraryStore(vaultRoot: root)
        let now: Int64 = 1_700_000_000
        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year, venue, doi, arxiv_id, abstract,
                    folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, NULL, NULL, ?, ?, '{}', ?, ?)
                """,
                arguments: [
                    "ITEM2024", "conferencePaper", "Alpha Paper", "[]",
                    2024, "NeurIPS", "Alpha abstract", "library/alpha", now, now,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year, venue, doi, arxiv_id, abstract,
                    folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, NULL, NULL, ?, ?, '{}', ?, ?)
                """,
                arguments: [
                    "ITEM2022", "journalArticle", "Beta Paper", "[]",
                    2022, "ICML", "Beta abstract", "library/beta", now, now,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year, venue, doi, arxiv_id, abstract,
                    folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES (?, ?, ?, ?, NULL, NULL, NULL, NULL, ?, ?, '{}', ?, ?)
                """,
                arguments: [
                    "ITEMNULL", "preprint", "Gamma Preprint", "[]",
                    "Gamma abstract", "library/gamma", now, now,
                ]
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, local_state,
                    zotero_link_mode, remote_backend, updated_at, size_bytes, page_count
                ) VALUES ('ATT20241', 'ITEM2024', 'alpha.pdf', 'application/pdf', 'library/alpha/alpha.pdf',
                          'missing', 'imported_file', 's3', ?, 1024, 12)
                """,
                arguments: [now]
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, local_state,
                    zotero_link_mode, remote_backend, updated_at, size_bytes, page_count
                ) VALUES ('ATT20221', 'ITEM2022', 'beta.pdf', 'application/pdf', 'library/beta/beta.pdf',
                          'present', 'imported_file', 's3', ?, 2048, 8)
                """,
                arguments: [now]
            )
        }

        func fullActiveItems() throws -> [AppLibraryItem] {
            try store.appSnapshot().items.filter { $0.trashedAt == nil }
        }

        var items = try fullActiveItems()
        #expect(items.map(\.key) == ["ITEM2024", "ITEM2022", "ITEMNULL"])

        for rel in ["library/alpha", "library/beta", "library/gamma"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(rel, isDirectory: true),
                withIntermediateDirectories: true
            )
        }

        // 1. Create note
        let saved = try store.saveNote(itemKey: "ITEM2024", noteKey: nil, markdown: "# First Note\nInitial body")
        AppLibraryItemPatcher.apply(try store.appItem(key: saved.itemKey), to: &items)
        #expect(items == (try fullActiveItems()))
        #expect(items.first(where: { $0.key == "ITEM2024" })?.notes.count == 1)

        // 2. Update note
        let updated = try store.saveNote(itemKey: "ITEM2024", noteKey: saved.noteKey, markdown: "# Edited Note\nRevised body")
        AppLibraryItemPatcher.apply(try store.appItem(key: updated.itemKey), to: &items)
        #expect(items == (try fullActiveItems()))
        #expect(items.first(where: { $0.key == "ITEM2024" })?.notes.first?.title == "Edited Note")

        // 3. Delete note (resolving parent itemKey before deletion)
        let noteParent = try store.database.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT parent_item_key FROM notes WHERE zotero_key = ?",
                arguments: [saved.noteKey]
            )
        }
        #expect(noteParent == "ITEM2024")
        try store.deleteNote(noteKey: saved.noteKey)
        AppLibraryItemPatcher.apply(try noteParent.flatMap { try store.appItem(key: $0) }, to: &items)
        #expect(items == (try fullActiveItems()))
        #expect(items.first(where: { $0.key == "ITEM2024" })?.notes.isEmpty == true)

        // 4. Create highlight
        let annStore = AnnotationStore(library: store)
        let createdAnn = try annStore.create(
            attachmentKey: "ATT20241",
            type: "highlight",
            color: "#ffd400",
            pageIndex: 0,
            rects: [[10, 20, 120, 40]],
            text: "highlighted passage",
            comment: nil,
            pageLabel: "1",
            pageHeight: 792
        )
        AppLibraryItemPatcher.apply(try store.appItem(key: createdAnn.parentItemKey), to: &items)
        #expect(items == (try fullActiveItems()))
        #expect(items.first(where: { $0.key == "ITEM2024" })?.attachments.first?.annotationCount == 1)

        // 5. Delete highlight (resolving parent itemKey before deletion)
        let annParent = try annStore.annotation(key: createdAnn.key)?.parentItemKey
        #expect(annParent == "ITEM2024")
        try annStore.delete(key: createdAnn.key)
        AppLibraryItemPatcher.apply(try annParent.flatMap { try store.appItem(key: $0) }, to: &items)
        #expect(items == (try fullActiveItems()))
        #expect(items.first(where: { $0.key == "ITEM2024" })?.attachments.first?.annotationCount == 0)

        // 6. Materialize PDF (local_state change)
        try store.database.write { db in
            try db.execute(
                sql: "UPDATE attachments SET local_state = 'present' WHERE zotero_key = ?",
                arguments: ["ATT20241"]
            )
        }
        let attParent = try store.database.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT parent_item_key FROM attachments WHERE zotero_key = ?",
                arguments: ["ATT20241"]
            )
        }
        #expect(attParent == "ITEM2024")
        AppLibraryItemPatcher.apply(try attParent.flatMap { try store.appItem(key: $0) }, to: &items)
        #expect(items == (try fullActiveItems()))
        #expect(items.first(where: { $0.key == "ITEM2024" })?.attachments.first?.localState == "present")

        // 7. Trashed item is removed on patch
        try store.database.write { db in
            try db.execute(
                sql: "UPDATE items SET trashed_at = ? WHERE zotero_key = ?",
                arguments: [now + 100, "ITEM2022"]
            )
        }
        AppLibraryItemPatcher.apply(try store.appItem(key: "ITEM2022"), to: &items)
        #expect(items.map(\.key) == ["ITEM2024", "ITEMNULL"])
        #expect(items == (try fullActiveItems()))

        // 8. Restored item is reinserted in exact snapshot order
        try store.database.write { db in
            try db.execute(
                sql: "UPDATE items SET trashed_at = NULL WHERE zotero_key = ?",
                arguments: ["ITEM2022"]
            )
        }
        AppLibraryItemPatcher.apply(try store.appItem(key: "ITEM2022"), to: &items)
        #expect(items.map(\.key) == ["ITEM2024", "ITEM2022", "ITEMNULL"])
        #expect(items == (try fullActiveItems()))
    }

    @MainActor
    private final class SyncProbe {
        var passes = 0
        var firstPassStarted = false
        var firstPassContinuation: CheckedContinuation<Void, Never>?
    }

    @Test @MainActor func deferredSyncSchedulerCoalescesRapidEdits() async {
        let probe = SyncProbe()
        let scheduler = DeferredSyncScheduler(debounceNanoseconds: 30_000_000) {
            probe.passes += 1
            return true
        }

        scheduler.schedule()
        scheduler.schedule()
        scheduler.schedule()
        scheduler.schedule()

        for _ in 0..<40 where probe.passes == 0 {
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        try? await Task.sleep(nanoseconds: 60_000_000)

        #expect(probe.passes == 1)
        #expect(scheduler.isSyncing == false)
        #expect(scheduler.hasPendingSync == false)
    }

    @Test @MainActor func deferredSyncSchedulerRunsOneFollowUpPassForInFlightEdits() async {
        let probe = SyncProbe()
        let scheduler = DeferredSyncScheduler(debounceNanoseconds: 10_000_000) {
            probe.passes += 1
            if probe.passes == 1 {
                probe.firstPassStarted = true
                await withCheckedContinuation { continuation in
                    probe.firstPassContinuation = continuation
                }
            }
            return true
        }

        let syncTask = Task { @MainActor in
            await scheduler.runNow()
        }

        for _ in 0..<40 where !probe.firstPassStarted {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(probe.firstPassStarted == true)
        #expect(scheduler.isSyncing == true)

        scheduler.schedule()
        scheduler.schedule()
        scheduler.schedule()
        #expect(scheduler.hasPendingSync == true)

        probe.firstPassContinuation?.resume()
        probe.firstPassContinuation = nil
        await syncTask.value

        #expect(probe.passes == 2)
        #expect(scheduler.isSyncing == false)
        #expect(scheduler.hasPendingSync == false)
    }

    @Test @MainActor func deferredSyncSchedulerStopsLoopingOnFailure() async {
        let probe = SyncProbe()
        let scheduler = DeferredSyncScheduler(debounceNanoseconds: 10_000_000) {
            probe.passes += 1
            if probe.passes == 1 {
                await withCheckedContinuation { continuation in
                    probe.firstPassContinuation = continuation
                }
            }
            return false
        }

        let syncTask = Task { @MainActor in
            await scheduler.runNow()
        }

        for _ in 0..<40 where probe.firstPassContinuation == nil {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        scheduler.schedule()
        probe.firstPassContinuation?.resume()
        probe.firstPassContinuation = nil
        await syncTask.value

        #expect(probe.passes == 1)
        #expect(scheduler.isSyncing == false)
    }

    @Test func iosSingleItemEditsAndNoOpSyncDoNotCallFullSnapshotOrCacheScan() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // App
            .deletingLastPathComponent() // QuilloreCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // core
            .deletingLastPathComponent() // src
            .deletingLastPathComponent() // repo root

        let bgStoreURL = repoRoot.appendingPathComponent("src/ios/Sources/LibraryBackgroundStore.swift")
        let appModelURL = repoRoot.appendingPathComponent("src/ios/Sources/QuilloreiOSApp.swift")
        let bgStoreSource = try String(contentsOf: bgStoreURL, encoding: .utf8)
        let appModelSource = try String(contentsOf: appModelURL, encoding: .utf8)

        for methodName in ["loadConfig", "loadSnapshot"] {
            let body = try #require(extractMethodBody(named: methodName, in: bgStoreSource))
            #expect(!body.contains("computeCacheBytes("), "\(methodName) must not walk the PDF cache")
        }

        for methodName in ["materializePDF", "saveNote", "deleteNote", "createHighlight", "deleteAnnotation"] {
            let body = try #require(extractMethodBody(named: methodName, in: bgStoreSource))
            #expect(body.contains("store.appItem(key:"), "\(methodName) must fetch only the affected item")
            #expect(!body.contains("loadSnapshot("), "\(methodName) must not reload full snapshot")
            #expect(!body.contains("appSnapshot("), "\(methodName) must not call appSnapshot()")
            #expect(!body.contains("computeCacheBytes("), "\(methodName) must not walk the PDF cache")
        }

        let syncBody = try #require(extractMethodBody(named: "sync", in: bgStoreSource))
        #expect(syncBody.contains("pulled.pulled.total > 0"))

        for methodName in ["saveNote", "deleteNote", "createHighlight", "deleteAnnotation"] {
            let body = try #require(extractMethodBody(named: methodName, in: appModelSource))
            #expect(!body.contains("syncNow("), "LibraryModel.\(methodName) must not await inline syncNow()")
            #expect(!body.contains("applySnapshot("), "LibraryModel.\(methodName) must patch single item instead of applying full snapshot")
            #expect(body.contains("applyItemPatch("), "LibraryModel.\(methodName) must patch single item in place")
            #expect(body.contains("scheduleDeferredSync("), "LibraryModel.\(methodName) must schedule deferred sync")
        }

        let materializeBody = try #require(extractMethodBody(named: "materializePDF", in: appModelSource))
        #expect(!materializeBody.contains("applySnapshot("))
        #expect(materializeBody.contains("applyItemPatch("))
    }

    private func extractMethodBody(named name: String, in source: String) -> String? {
        let marker = "func \(name)("
        guard let startRange = source.range(of: marker) else { return nil }
        guard let openBrace = source[startRange.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var idx = openBrace
        while idx < source.endIndex {
            let ch = source[idx]
            if ch == "{" {
                depth += 1
            } else if ch == "}" {
                depth -= 1
                if depth == 0 {
                    return String(source[openBrace...idx])
                }
            }
            idx = source.index(after: idx)
        }
        return nil
    }
}
