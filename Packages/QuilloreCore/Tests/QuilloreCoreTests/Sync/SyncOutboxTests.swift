import GRDB
import XCTest
@testable import QuilloreCore

final class SyncOutboxTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots.removeAll()
        super.tearDown()
    }

    func testEnqueueMarkSentAndConflictUsesTheLibraryOutbox() throws {
        let databaseURL = try makeDatabaseURL()
        let outbox = try SyncOutbox(databaseURL: databaseURL)
        let names = try outbox.tableNames()
        XCTAssertTrue(names.contains("sync_outbox"))
        XCTAssertTrue(names.contains("items"))
        XCTAssertTrue(names.contains("fts_items"))

        let entry = try outbox.enqueue(
            entityType: "note",
            entityKey: "NOTE1234",
            operation: "upsert",
            payloadJSON: #"{"version":1}"#,
            createdAt: 1_700_000_000
        )
        XCTAssertTrue(ZoteroWriteToken.isValid(entry.writeToken))
        XCTAssertEqual(try outbox.pending().map(\.id), [entry.id])

        let reopened = try SyncOutbox(databaseURL: databaseURL)
        XCTAssertEqual(try reopened.pending().count, 1)

        try reopened.markConflict(id: entry.id, detail: #"{"statusCode":412}"#)
        let conflict = try XCTUnwrap(try reopened.conflicts().first)
        XCTAssertEqual(conflict.mark, .conflict)
        XCTAssertTrue(conflict.lastError?.hasPrefix("conflict:") == true)
        XCTAssertEqual(conflict.attempts, 1)
        XCTAssertTrue(try reopened.pending().isEmpty)

        try reopened.markSent(id: entry.id)
        XCTAssertTrue(try reopened.pending().isEmpty)
        XCTAssertTrue(try reopened.conflicts().isEmpty)
        XCTAssertNil(try reopened.entry(id: entry.id))

        let reader = try DatabaseQueue(path: databaseURL.storagePath)
        let journal = try reader.read { database in
            try String.fetchOne(database, sql: "PRAGMA journal_mode")
        }
        XCTAssertEqual(journal?.lowercased(), "wal")
    }

    func testRecordFailureStaysPendingAndInvalidRowsAreRejected() throws {
        let outbox = try SyncOutbox(databaseURL: try makeDatabaseURL())
        let entry = try outbox.enqueue(entityType: "item", entityKey: "ABCD2345", operation: "delete", writeToken: String(repeating: "ab", count: 16))
        try outbox.recordFailure(id: entry.id, message: "bad request")
        let pending = try XCTUnwrap(try outbox.pending().first)
        XCTAssertEqual(pending.attempts, 1)
        XCTAssertEqual(pending.lastError, "bad request")
        XCTAssertEqual(pending.mark, .pending)

        XCTAssertThrowsError(try outbox.enqueue(entityType: "widget", entityKey: "ABCD2345", operation: "upsert")) { error in
            XCTAssertEqual(error as? SyncOutboxError, .invalidEntityType("widget"))
        }
        XCTAssertThrowsError(try outbox.markSent(id: 999)) { error in
            XCTAssertEqual(error as? SyncOutboxError, .notFound(999))
        }
    }

    func testRefusesProductionVaultDatabase() throws {
        let path = VaultGuard.productionVaultPath + "/.quillore/sync_outbox.sqlite"
        let existed = FileManager.default.fileExists(atPath: VaultGuard.productionVaultPath)
        try VaultGuard.withEnabled(true) {
            XCTAssertThrowsError(try SyncOutbox(databaseURL: URL(fileURLWithPath: path))) { error in
                XCTAssertEqual(error as? SyncOutboxError, .refusedProductionVault(VaultGuard.productionVaultPath))
            }
        }
        if !existed {
            XCTAssertFalse(FileManager.default.fileExists(atPath: VaultGuard.productionVaultPath))
        }
    }

    private func makeDatabaseURL() throws -> URL {
        let root = try SyncTestDirectory.make()
        roots.append(root)
        return root.appendingPathComponent("sync_outbox.sqlite")
    }
}
