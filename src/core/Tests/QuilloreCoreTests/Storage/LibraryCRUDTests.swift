import AppKit
import CoreGraphics
import Foundation
import GRDB
import Testing
@testable import QuilloreCore

@Suite("LibraryStore CRUD operations")
struct LibraryCRUDTests {
    @Test func createItemPopulatesTablesSidecarsSymlinksAndOutbox() throws {
        let vault = try TempVault()
        defer { vault.cleanup() }

        let col = try vault.store.createCollection(name: "ML / Papers", parentKey: nil)
        let key = try vault.store.createItem(CreateItemInput(
            itemType: "conferencePaper",
            title: "  Attention Is All You Need  ",
            authors: ["Vaswani, Ashish", "Noam Shazeer", "van Rossum, Guido", "OpenAI"],
            year: nil,
            dateRaw: "2017-06-12",
            venue: "NeurIPS",
            publisher: "Curran Associates",
            pages: "5998-6008",
            volume: "30",
            issue: "1",
            place: "Long Beach, CA",
            doi: "https://doi.org/10.5555/3295222.3295349",
            arxivID: "arXiv:1706.03762v5",
            url: "https://arxiv.org/abs/1706.03762",
            abstract: "We propose a new simple network architecture.",
            collectionKeys: [col.key],
            tags: ["transformer", "attention", "transformer", "  "]
        ))

        #expect(ZoteroKey.isValid(key))

        let row = try vault.store.database.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM items WHERE zotero_key = ?", arguments: [key])
        }
        let item = try #require(row)
        #expect((item["item_type"] as String) == "conferencePaper")
        #expect((item["title"] as String) == "Attention Is All You Need")
        #expect((item["year"] as Int?) == 2017)
        #expect((item["date_raw"] as String?) == "2017-06-12")
        #expect((item["venue"] as String?) == "NeurIPS")
        #expect((item["doi"] as String?) == "10.5555/3295222.3295349")
        #expect((item["arxiv_id"] as String?) == "1706.03762")
        #expect((item["url"] as String?) == "https://arxiv.org/abs/1706.03762")
        #expect((item["abstract"] as String?) == "We propose a new simple network architecture.")
        #expect((item["sync_state"] as String) == "dirty")
        #expect((item["version"] as Int) == 0)

        let creators = LibraryCreator.parse(item["creators_json"])
        #expect(creators.count == 4)
        #expect(creators[0].firstName == "Ashish" && creators[0].lastName == "Vaswani")
        #expect(creators[1].firstName == "Noam" && creators[1].lastName == "Shazeer")
        #expect(creators[2].firstName == "Guido" && creators[2].lastName == "van Rossum")
        #expect(creators[3].lastName == "OpenAI")

        let rawJSONString: String = item["raw_zotero_json"]
        let rawObj = try #require(JSONSerialization.jsonObject(with: Data(rawJSONString.utf8)) as? [String: Any])
        #expect(rawObj["key"] as? String == key)
        #expect(rawObj["itemType"] as? String == "conferencePaper")
        #expect(rawObj["title"] as? String == "Attention Is All You Need")
        #expect(rawObj["proceedingsTitle"] as? String == "NeurIPS")
        #expect(rawObj["publisher"] as? String == "Curran Associates")
        #expect(rawObj["pages"] as? String == "5998-6008")
        #expect(rawObj["volume"] as? String == "30")
        #expect(rawObj["issue"] as? String == "1")
        #expect(rawObj["place"] as? String == "Long Beach, CA")
        #expect(rawObj["DOI"] as? String == "10.5555/3295222.3295349")
        #expect(rawObj["date"] as? String == "2017-06-12")
        #expect(rawObj["abstractNote"] as? String == "We propose a new simple network architecture.")
        #expect(rawObj["collections"] as? [String] == [col.key])
        #expect(rawObj["version"] as? Int == 0)
        let rawTags = try #require(rawObj["tags"] as? [[String: Any]])
        #expect(rawTags.compactMap { $0["tag"] as? String } == ["transformer", "attention"])

        // Sidecar files created
        let folderRelPath: String = item["folder_rel_path"]
        let folderURL = vault.root.appendingPathComponent(folderRelPath)
        #expect(FileManager.default.fileExists(atPath: folderURL.appendingPathComponent("meta.json").path))
        #expect(FileManager.default.fileExists(atPath: folderURL.appendingPathComponent("notes.md").path))
        #expect(FileManager.default.fileExists(atPath: folderURL.appendingPathComponent("annotations.json").path))

        // FTS indexed
        let ftsHits = try vault.store.database.read { db in
            try String.fetchAll(db, sql: "SELECT item_key FROM fts_items WHERE fts_items MATCH 'Shazeer'")
        }
        #expect(ftsHits == [key])

        // Outbox entry created
        let outbox = try vault.outbox(entityType: "item", entityKey: key)
        #expect(outbox.count == 1)
        #expect(outbox[0].operation == "upsert")
        #expect(outbox[0].payloadJSON == rawJSONString)

        // App snapshot sees everything
        let snap = try vault.store.appSnapshot()
        let snapItem = try #require(snap.items.first { $0.key == key })
        #expect(snapItem.publisher == "Curran Associates")
        #expect(snapItem.pages == "5998-6008")
        #expect(snapItem.volume == "30")
        #expect(snapItem.issue == "1")
        #expect(snapItem.place == "Long Beach, CA")
        #expect(snapItem.proceedingsTitle == "NeurIPS")
        #expect(snapItem.collectionKeys == [col.key])
        #expect(snapItem.tags == ["attention", "transformer"])
    }

    @Test func createItemDefaultsItemTypeAndValidatesTitleAndVenueMapping() throws {
        let vault = try TempVault()
        defer { vault.cleanup() }

        #expect(throws: LibraryError.self) {
            _ = try vault.store.createItem(CreateItemInput(title: "   \n  "))
        }

        let journalKey = try vault.store.createItem(CreateItemInput(
            itemType: "   ",
            title: "Journal Default",
            year: 2024,
            venue: "Nature"
        ))
        let preprintKey = try vault.store.createItem(CreateItemInput(
            itemType: "preprint",
            title: "Preprint Item",
            venue: "arXiv",
            arxivID: "2401.00001"
        ))

        let (journalRaw, preprintRaw) = try vault.store.database.read { db in
            let j = try String.fetchOne(db, sql: "SELECT raw_zotero_json FROM items WHERE zotero_key = ?", arguments: [journalKey]) ?? "{}"
            let p = try String.fetchOne(db, sql: "SELECT raw_zotero_json FROM items WHERE zotero_key = ?", arguments: [preprintKey]) ?? "{}"
            return (j, p)
        }
        let jObj = try #require(JSONSerialization.jsonObject(with: Data(journalRaw.utf8)) as? [String: Any])
        #expect(jObj["itemType"] as? String == "journalArticle")
        #expect(jObj["publicationTitle"] as? String == "Nature")
        #expect(jObj["date"] as? String == "2024")

        let pObj = try #require(JSONSerialization.jsonObject(with: Data(preprintRaw.utf8)) as? [String: Any])
        #expect(pObj["itemType"] as? String == "preprint")
        #expect(pObj["repository"] as? String == "arXiv")
        #expect(pObj["archiveID"] as? String == "arXiv:2401.00001")
    }

    @Test func updateItemMergesFieldsPreservesUnknownZoteroKeysAndUpdatesFTS() throws {
        let vault = try TempVault()
        defer { vault.cleanup() }

        let col = try vault.store.createCollection(name: "Core", parentKey: nil)
        let key = try vault.store.createItem(CreateItemInput(
            itemType: "journalArticle",
            title: "Original OldTitleToken",
            authors: ["Alice Smith"],
            dateRaw: "2022-04-01",
            venue: "JMLR",
            doi: "10.1000/orig",
            collectionKeys: [col.key],
            tags: ["seed"]
        ))

        // Simulate synced item at version 5 with unknown Zotero fields
        try vault.store.database.write { db in
            let existingRaw = try String.fetchOne(db, sql: "SELECT raw_zotero_json FROM items WHERE zotero_key = ?", arguments: [key]) ?? "{}"
            var obj = try #require(JSONSerialization.jsonObject(with: Data(existingRaw.utf8)) as? [String: Any])
            obj["ISSN"] = "1532-4435"
            obj["extra"] = "Citation Key: Smith2022"
            obj["version"] = 5
            let seeded = try StableJSON.string(from: obj, pretty: false)
            try db.execute(
                sql: "UPDATE items SET raw_zotero_json = ?, version = 5, sync_state = 'synced' WHERE zotero_key = ?",
                arguments: [seeded, key]
            )
            try db.execute(sql: "DELETE FROM sync_outbox")
        }

        try vault.store.updateItem(key: key, patch: UpdateItemInput(
            title: "Updated NewTitleToken",
            authors: ["Bob Jones", "Carol, Dana"],
            dateRaw: "2025-11-20",
            venue: "ICLR",
            publisher: "OpenReview",
            pages: "1-12",
            volume: "13",
            issue: "2",
            place: "Singapore",
            doi: "",
            arxivID: "2511.01234",
            url: "https://openreview.net/forum?id=abc",
            abstract: "Updated abstract text."
        ))

        let row = try #require(try vault.store.database.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM items WHERE zotero_key = ?", arguments: [key])
        })
        #expect((row["title"] as String) == "Updated NewTitleToken")
        #expect((row["year"] as Int?) == 2025)
        #expect((row["date_raw"] as String?) == "2025-11-20")
        #expect((row["venue"] as String?) == "ICLR")
        #expect((row["doi"] as String?) == nil)
        #expect((row["arxiv_id"] as String?) == "2511.01234")
        #expect((row["url"] as String?) == "https://openreview.net/forum?id=abc")
        #expect((row["abstract"] as String?) == "Updated abstract text.")
        #expect((row["sync_state"] as String) == "dirty")
        #expect((row["version"] as Int) == 5)

        let rawObj = try #require(JSONSerialization.jsonObject(with: Data((row["raw_zotero_json"] as String).utf8)) as? [String: Any])
        #expect(rawObj["ISSN"] as? String == "1532-4435")
        #expect(rawObj["extra"] as? String == "Citation Key: Smith2022")
        #expect(rawObj["version"] as? Int == 5)
        #expect(rawObj["collections"] as? [String] == [col.key])
        #expect((rawObj["tags"] as? [[String: Any]])?.compactMap { $0["tag"] as? String } == ["seed"])
        #expect(rawObj["DOI"] == nil)
        #expect(rawObj["publicationTitle"] as? String == "ICLR")
        #expect(rawObj["publisher"] as? String == "OpenReview")

        // FTS updated
        let oldHits = try vault.store.database.read { db in
            try String.fetchAll(db, sql: "SELECT item_key FROM fts_items WHERE fts_items MATCH 'OldTitleToken'")
        }
        let newHits = try vault.store.database.read { db in
            try String.fetchAll(db, sql: "SELECT item_key FROM fts_items WHERE fts_items MATCH 'NewTitleToken'")
        }
        #expect(oldHits.isEmpty)
        #expect(newHits == [key])

        // Outbox enqueued with preserved version
        let outbox = try vault.outbox(entityType: "item", entityKey: key)
        #expect(outbox.count == 1)
        #expect(outbox[0].operation == "upsert")
        let outboxObj = try #require(JSONSerialization.jsonObject(with: Data((outbox[0].payloadJSON ?? "{}").utf8)) as? [String: Any])
        #expect(outboxObj["version"] as? Int == 5)
        #expect(outboxObj["ISSN"] as? String == "1532-4435")

        // Blank title rejected
        #expect(throws: LibraryError.self) {
            try vault.store.updateItem(key: key, patch: UpdateItemInput(title: "   "))
        }
    }

    @Test func updateItemTypeTransitionFiltersDisallowedFieldsAndMigratesArchiveIDToExtra() throws {
        let vault = try TempVault()
        defer { vault.cleanup() }

        // 1. Preprint with non-empty archiveID, repository, genre -> conferencePaper
        let preprintKey = try vault.store.createItem(CreateItemInput(
            itemType: "preprint",
            title: "Scaling Test Paper",
            authors: ["Alice Smith"],
            year: 2026,
            venue: "arXiv",
            arxivID: "2609.01679"
        ))
        try vault.store.database.write { db in
            let raw = try String.fetchOne(db, sql: "SELECT raw_zotero_json FROM items WHERE zotero_key = ?", arguments: [preprintKey]) ?? "{}"
            var obj = try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            obj["genre"] = "preprint"
            obj["extra"] = "Citation Key: Smith2026Scaling"
            obj["version"] = 7
            let seeded = try StableJSON.string(from: obj, pretty: false)
            try db.execute(
                sql: "UPDATE items SET extra = 'Citation Key: Smith2026Scaling', raw_zotero_json = ?, version = 7, sync_state = 'synced' WHERE zotero_key = ?",
                arguments: [seeded, preprintKey]
            )
            try db.execute(sql: "DELETE FROM sync_outbox")
        }

        try vault.store.updateItem(key: preprintKey, patch: UpdateItemInput(
            itemType: "conferencePaper",
            venue: "ICLR 2027",
            pages: "100-112"
        ))

        let confRow = try #require(try vault.store.database.read { db in
            try Row.fetchOne(db, sql: "SELECT item_type, venue, extra, raw_zotero_json FROM items WHERE zotero_key = ?", arguments: [preprintKey])
        })
        #expect((confRow["item_type"] as String) == "conferencePaper")
        #expect((confRow["venue"] as String?) == "ICLR 2027")
        let confExtra = try #require(confRow["extra"] as String?)
        #expect(confExtra.contains("Citation Key: Smith2026Scaling"))
        #expect(confExtra.contains("arXiv:2609.01679"))

        let confJSON = try #require(JSONSerialization.jsonObject(with: Data((confRow["raw_zotero_json"] as String).utf8)) as? [String: Any])
        #expect(confJSON["itemType"] as? String == "conferencePaper")
        #expect(confJSON["proceedingsTitle"] as? String == "ICLR 2027")
        #expect(confJSON["pages"] as? String == "100-112")
        #expect(confJSON["archiveID"] == nil)
        #expect(confJSON["repository"] == nil)
        #expect(confJSON["genre"] == nil)
        #expect(confJSON["extra"] as? String == confExtra)

        let confOutbox = try vault.outbox(entityType: "item", entityKey: preprintKey)
        #expect(confOutbox.count == 1)
        let confOutboxObj = try #require(JSONSerialization.jsonObject(with: Data((confOutbox[0].payloadJSON ?? "{}").utf8)) as? [String: Any])
        #expect(confOutboxObj["archiveID"] == nil)
        #expect(confOutboxObj["repository"] == nil)
        #expect(confOutboxObj["genre"] == nil)
        #expect((confOutboxObj["extra"] as? String)?.contains("arXiv:2609.01679") == true)

        // 2. Preprint with empty archiveID "" and arXiv already in extra -> journalArticle (no duplicate arXiv line)
        let journalKey = try vault.store.createItem(CreateItemInput(
            itemType: "preprint",
            title: "Already In Extra",
            venue: "arXiv"
        ))
        try vault.store.database.write { db in
            let raw = try String.fetchOne(db, sql: "SELECT raw_zotero_json FROM items WHERE zotero_key = ?", arguments: [journalKey]) ?? "{}"
            var obj = try #require(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            obj["archiveID"] = ""
            obj["extra"] = "arXiv:2501.02497"
            let seeded = try StableJSON.string(from: obj, pretty: false)
            try db.execute(
                sql: "UPDATE items SET extra = 'arXiv:2501.02497', raw_zotero_json = ?, sync_state = 'synced' WHERE zotero_key = ?",
                arguments: [seeded, journalKey]
            )
            try db.execute(sql: "DELETE FROM sync_outbox")
        }

        try vault.store.updateItem(key: journalKey, patch: UpdateItemInput(
            itemType: "journalArticle",
            venue: "TMLR"
        ))

        let jRow = try #require(try vault.store.database.read { db in
            try Row.fetchOne(db, sql: "SELECT extra, raw_zotero_json FROM items WHERE zotero_key = ?", arguments: [journalKey])
        })
        #expect((jRow["extra"] as String?) == "arXiv:2501.02497")
        let jObj = try #require(JSONSerialization.jsonObject(with: Data((jRow["raw_zotero_json"] as String).utf8)) as? [String: Any])
        #expect(jObj["archiveID"] == nil)
        #expect(jObj["repository"] == nil)
        #expect(jObj["publicationTitle"] as? String == "TMLR")
        #expect(jObj["extra"] as? String == "arXiv:2501.02497")

        // 3. createItem filters disallowed fields (e.g. pages/publisher on preprint) and stores arXiv in extra for non-preprint
        let filteredPreprintKey = try vault.store.createItem(CreateItemInput(
            itemType: "preprint",
            title: "Filtered Preprint",
            venue: "arXiv",
            publisher: "ShouldBeFiltered",
            pages: "1-5",
            arxivID: "2401.09999"
        ))
        let fpRaw = try #require(try vault.store.database.read { db in
            try String.fetchOne(db, sql: "SELECT raw_zotero_json FROM items WHERE zotero_key = ?", arguments: [filteredPreprintKey])
        })
        let fpObj = try #require(JSONSerialization.jsonObject(with: Data(fpRaw.utf8)) as? [String: Any])
        #expect(fpObj["publisher"] == nil)
        #expect(fpObj["pages"] == nil)
        #expect(fpObj["archiveID"] as? String == "arXiv:2401.09999")

        let nonPreprintArxivKey = try vault.store.createItem(CreateItemInput(
            itemType: "conferencePaper",
            title: "Conference With Arxiv",
            venue: "NeurIPS",
            arxivID: "2402.01234"
        ))
        let npRaw = try #require(try vault.store.database.read { db in
            try String.fetchOne(db, sql: "SELECT raw_zotero_json FROM items WHERE zotero_key = ?", arguments: [nonPreprintArxivKey])
        })
        let npObj = try #require(JSONSerialization.jsonObject(with: Data(npRaw.utf8)) as? [String: Any])
        #expect(npObj["archiveID"] == nil)
    }

    @Test func deleteItemHandlesLocalOnlyAndSyncedVersionsAndTrashesFolder() throws {
        let vault = try TempVault()
        defer { vault.cleanup() }

        let col = try vault.store.createCollection(name: "TrashTest", parentKey: nil)
        let pdfSource = try vault.writePDF(named: "sample.pdf", pages: ["hello pdf world"])

        // 1. Local-only item (version == 0)
        let localKey = try vault.store.createItem(CreateItemInput(
            title: "Local Only Item",
            collectionKeys: [col.key],
            tags: ["ephemeral"]
        ))
        let localAttKey = try vault.store.attachLocalPDF(itemKey: localKey, sourceURL: pdfSource)
        _ = try vault.store.saveNote(itemKey: localKey, noteKey: nil, markdown: "A child note")
        let localFolder = try #require(try vault.store.database.read { db in
            try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [localKey])
        })
        #expect(FileManager.default.fileExists(atPath: vault.root.appendingPathComponent(localFolder).path))

        try vault.store.deleteItem(key: localKey)
        #expect(!FileManager.default.fileExists(atPath: vault.root.appendingPathComponent(localFolder).path))
        #expect(try vault.outbox(entityType: "item", entityKey: localKey).isEmpty)
        #expect(try vault.outbox(entityType: "attachment", entityKey: localAttKey).isEmpty)
        let remainingItems = try vault.store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items WHERE zotero_key = ?", arguments: [localKey]) ?? -1
        }
        #expect(remainingItems == 0)
        let remainingFts = try vault.store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fts_items WHERE item_key = ?", arguments: [localKey]) ?? -1
        }
        #expect(remainingFts == 0)

        // 2. Synced item (version > 0)
        let syncedKey = try vault.store.createItem(CreateItemInput(
            title: "Synced Item",
            collectionKeys: [col.key]
        ))
        try vault.store.database.write { db in
            try db.execute(sql: "UPDATE items SET version = 12, sync_state = 'synced' WHERE zotero_key = ?", arguments: [syncedKey])
            try db.execute(sql: "DELETE FROM sync_outbox")
        }
        try vault.store.deleteItem(key: syncedKey)

        let syncedOutbox = try vault.outbox(entityType: "item", entityKey: syncedKey)
        #expect(syncedOutbox.count == 1)
        #expect(syncedOutbox[0].operation == "delete")
        let payload = try #require(syncedOutbox[0].payloadJSON)
        let payloadObj = try #require(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        #expect(payloadObj["version"] as? Int == 12)
        #expect(payloadObj["key"] as? String == syncedKey)
    }

    @Test func attachLocalPDFResolveURLAndDeleteAttachment() throws {
        let vault = try TempVault()
        defer { vault.cleanup() }

        let col = try vault.store.createCollection(name: "PDFs", parentKey: nil)
        let itemKey = try vault.store.createItem(CreateItemInput(
            title: "PDF Attachment Target",
            collectionKeys: [col.key]
        ))

        let firstPDF = try vault.writePDF(named: "first-paper.pdf", pages: ["Page one", "Page two"])
        let secondPDF = try vault.writePDF(named: "supplement.pdf", pages: ["Supplement"])
        let thirdPDF = try vault.writePDF(named: "supplement.pdf", pages: ["Second supplement"])
        let expectedSHA1 = try ContentHash.sha256Hex(file: firstPDF)

        let attKey1 = try vault.store.attachLocalPDF(itemKey: itemKey, sourceURL: firstPDF)
        let attKey2 = try vault.store.attachLocalPDF(itemKey: itemKey, sourceURL: secondPDF)
        let attKey3 = try vault.store.attachLocalPDF(itemKey: itemKey, sourceURL: thirdPDF)

        #expect(ZoteroKey.isValid(attKey1))
        #expect(ZoteroKey.isValid(attKey2))
        #expect(ZoteroKey.isValid(attKey3))

        let row1 = try #require(try vault.store.database.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM attachments WHERE zotero_key = ?", arguments: [attKey1])
        })
        #expect((row1["filename"] as String) == "paper.pdf")
        #expect((row1["content_type"] as String) == "application/pdf")
        #expect((row1["local_state"] as String) == "present")
        #expect((row1["zotero_link_mode"] as String) == "imported_file")
        #expect((row1["sync_state"] as String) == "dirty")
        #expect((row1["sha256"] as String?) == expectedSHA1)
        #expect((row1["page_count"] as Int?) == 2)
        #expect((row1["size_bytes"] as Int64?) ?? 0 > 0)

        let row2 = try #require(try vault.store.database.read { db in
            try Row.fetchOne(db, sql: "SELECT filename FROM attachments WHERE zotero_key = ?", arguments: [attKey2])
        })
        let row3 = try #require(try vault.store.database.read { db in
            try Row.fetchOne(db, sql: "SELECT filename FROM attachments WHERE zotero_key = ?", arguments: [attKey3])
        })
        #expect((row2["filename"] as String) == "supplement.pdf")
        #expect((row3["filename"] as String) == "supplement-\(attKey3).pdf")

        // Outbox payload check
        let attOutbox = try vault.outbox(entityType: "attachment", entityKey: attKey1)
        #expect(attOutbox.count == 1)
        #expect(attOutbox[0].operation == "upsert")
        let attObj = try #require(JSONSerialization.jsonObject(with: Data((attOutbox[0].payloadJSON ?? "{}").utf8)) as? [String: Any])
        #expect(attObj["key"] as? String == attKey1)
        #expect(attObj["parentItem"] as? String == itemKey)
        #expect(attObj["itemType"] as? String == "attachment")
        #expect(attObj["linkMode"] as? String == "imported_file")
        #expect(attObj["filename"] as? String == "paper.pdf")
        #expect(attObj["contentType"] as? String == "application/pdf")
        #expect(attObj["extra"] == nil)
        #expect(attObj["version"] as? Int == 0)

        // Collection symlink projected
        let collectionDir = vault.root.appendingPathComponent("collections/PDFs")
        let links = try FileManager.default.contentsOfDirectory(atPath: collectionDir.path)
        #expect(links.count == 1)

        // attachmentFileURL resolves safely
        let resolvedURL = try #require(try vault.store.attachmentFileURL(attachmentKey: attKey1))
        #expect(resolvedURL.lastPathComponent == "paper.pdf")
        #expect(try vault.store.attachmentFileURL(attachmentKey: "NOPE0000") == nil)

        // Delete local-only attachment (version == 0)
        try vault.store.deleteAttachment(attachmentKey: attKey2)
        #expect(try vault.store.attachmentFileURL(attachmentKey: attKey2) == nil)
        #expect(try vault.outbox(entityType: "attachment", entityKey: attKey2).isEmpty)

        // Delete synced attachment (version > 0)
        try vault.store.database.write { db in
            try db.execute(sql: "UPDATE attachments SET version = 8, sync_state = 'synced' WHERE zotero_key = ?", arguments: [attKey1])
            try db.execute(sql: "DELETE FROM sync_outbox WHERE entity_key = ?", arguments: [attKey1])
        }
        try vault.store.deleteAttachment(attachmentKey: attKey1)
        #expect(!FileManager.default.fileExists(atPath: resolvedURL.path))
        let delOutbox = try vault.outbox(entityType: "attachment", entityKey: attKey1)
        #expect(delOutbox.count == 1)
        #expect(delOutbox[0].operation == "delete")
        let delObj = try #require(JSONSerialization.jsonObject(with: Data((delOutbox[0].payloadJSON ?? "{}").utf8)) as? [String: Any])
        #expect(delObj["version"] as? Int == 8)
    }

    @Test func collectionCreateRenameAndRecursiveDeletePreservesItems() throws {
        let vault = try TempVault()
        defer { vault.cleanup() }

        #expect(throws: LibraryError.self) {
            _ = try vault.store.createCollection(name: "  ", parentKey: nil)
        }
        #expect(throws: LibraryError.self) {
            _ = try vault.store.createCollection(name: "Orphan", parentKey: "MISSING1")
        }

        let parent = try vault.store.createCollection(name: "Parent", parentKey: nil)
        let child = try vault.store.createCollection(name: "Child", parentKey: parent.key)
        let grandchild = try vault.store.createCollection(name: "Grandchild", parentKey: child.key)

        #expect(ZoteroKey.isValid(parent.key))
        #expect(child.parentKey == parent.key)
        #expect(grandchild.parentKey == child.key)

        let pdf = try vault.writePDF(named: "c.pdf", pages: ["collection test"])
        let itemKey = try vault.store.createItem(CreateItemInput(
            title: "Collection Member",
            collectionKeys: [grandchild.key]
        ))
        _ = try vault.store.attachLocalPDF(itemKey: itemKey, sourceURL: pdf)

        let oldPath = vault.root.appendingPathComponent("collections/Parent/Child/Grandchild")
        #expect(FileManager.default.fileExists(atPath: oldPath.path))

        // Rename child (simulate synced version 3 first)
        try vault.store.database.write { db in
            try db.execute(sql: "UPDATE collections SET version = 3, sync_state = 'synced' WHERE zotero_key = ?", arguments: [child.key])
            try db.execute(sql: "DELETE FROM sync_outbox WHERE entity_key = ?", arguments: [child.key])
        }
        try vault.store.renameCollection(key: child.key, name: "RenamedChild")
        #expect(!FileManager.default.fileExists(atPath: oldPath.path))
        #expect(FileManager.default.fileExists(atPath: vault.root.appendingPathComponent("collections/Parent/RenamedChild/Grandchild").path))

        let renameOutbox = try vault.outbox(entityType: "collection", entityKey: child.key)
        #expect(renameOutbox.count == 1)
        #expect(renameOutbox[0].operation == "upsert")
        let renameObj = try #require(JSONSerialization.jsonObject(with: Data((renameOutbox[0].payloadJSON ?? "{}").utf8)) as? [String: Any])
        #expect(renameObj["name"] as? String == "RenamedChild")
        #expect(renameObj["parentCollection"] as? String == parent.key)
        #expect(renameObj["version"] as? Int == 3)

        // Delete parent: parent (v0) clears outbox, child (v3) queues delete, grandchild (v0) clears outbox, item stays in library!
        try vault.store.deleteCollection(key: parent.key)

        let colCount = try vault.store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM collections") ?? -1
        }
        let itemCount = try vault.store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items WHERE zotero_key = ?", arguments: [itemKey]) ?? -1
        }
        #expect(colCount == 0)
        #expect(itemCount == 1)
        #expect(try vault.outbox(entityType: "collection", entityKey: parent.key).isEmpty)
        #expect(try vault.outbox(entityType: "collection", entityKey: grandchild.key).isEmpty)
        let childDeletes = try vault.outbox(entityType: "collection", entityKey: child.key)
        #expect(childDeletes.count == 1)
        #expect(childDeletes[0].operation == "delete")
        let unfiledDir = vault.root.appendingPathComponent("collections/_Unfiled")
        #expect((try? FileManager.default.contentsOfDirectory(atPath: unfiledDir.path).count) == 1)
    }

    @Test func ingestSourceIntoVaultArchivesLocalPDFWithCollectionsAndTags() async throws {
        let vault = try TempVault()
        defer { vault.cleanup() }

        let col = try vault.store.createCollection(name: "Ingested", parentKey: nil)
        let pdf = try vault.writePDF(named: "Local-Manuscript.pdf", pages: ["Local manuscript without identifiers"])

        let summary = try await LibraryStore.ingestSourceIntoVault(
            vaultRoot: vault.root,
            source: pdf.path,
            collectionKeys: [col.key],
            tags: ["local-import"]
        )

        #expect(ZoteroKey.isValid(summary.itemKey))
        #expect(!summary.duplicate)
        #expect(!summary.title.isEmpty)

        let membership = try vault.store.itemMembership(id: summary.itemKey)
        #expect(membership.collectionKeys == [col.key])
        #expect(membership.tags.contains("local-import"))

        let attachments = try vault.store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM attachments WHERE parent_item_key = ?", arguments: [summary.itemKey]) ?? 0
        }
        #expect(attachments == 1)
    }

    @Test func purgeItemsAndPurgeExpiredTrashBatchWritesReprojectAndChildDeletes() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-purge-batch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("vault", isDirectory: true)
        let scratch = base.appendingPathComponent("scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        try EmptyLibrary.create(at: root)

        let recorder = CRUDSQLRecorder()
        let store = try LibraryStore(vaultRoot: root, sqlObserver: { sql in
            recorder.record(sql)
        })

        let col = try store.createCollection(name: "BulkPurge", parentKey: nil)
        let pdfSource = scratch.appendingPathComponent("sample.pdf")
        try Data("%PDF-1.4\n%%EOF\n".utf8).write(to: pdfSource)

        var localKeys: [String] = []
        var syncedKeys: [String] = []
        var folders: [String] = []
        let annStore = AnnotationStore(library: store)

        for idx in 1...10 {
            let key = try store.createItem(CreateItemInput(
                title: "Purge Target \(idx)",
                authors: ["Author \(idx)"],
                year: 2025,
                collectionKeys: [col.key],
                tags: ["orphan-tag-\(idx)"]
            ))
            let attKey = try store.attachLocalPDF(itemKey: key, sourceURL: pdfSource)
            _ = try store.saveNote(itemKey: key, noteKey: nil, markdown: "Note for \(idx)")
            _ = try annStore.create(
                attachmentKey: attKey,
                type: "highlight",
                color: "#ffd400",
                pageIndex: 0,
                rects: [[10, 10, 100, 100]],
                text: "Quote \(idx)",
                comment: "Comment \(idx)",
                pageLabel: "1",
                pageHeight: 792
            )
            try store.database.write { db in
                try db.execute(
                    sql: """
                    INSERT INTO attachment_index (attachment_key, content_sha256, embedder_id, indexed_at)
                    VALUES (?, 'sha', 'hash', 100)
                    """,
                    arguments: [attKey]
                )
            }
            let folderRelPath = try #require(try store.database.read { db in
                try String.fetchOne(db, sql: "SELECT folder_rel_path FROM items WHERE zotero_key = ?", arguments: [key])
            })
            folders.append(folderRelPath)

            if idx <= 5 {
                localKeys.append(key)
            } else {
                syncedKeys.append(key)
            }
        }

        try store.database.write { db in
            for key in syncedKeys {
                try db.execute(
                    sql: "UPDATE items SET version = 7, sync_state = 'synced' WHERE zotero_key = ?",
                    arguments: [key]
                )
                try db.execute(
                    sql: "DELETE FROM sync_outbox WHERE entity_type = 'item' AND entity_key = ?",
                    arguments: [key]
                )
            }
        }

        recorder.reset()
        let writeGenBeforePurge = store.database.writeGeneration
        try store.purgeItems(keys: localKeys + syncedKeys)

        #expect(store.database.writeGeneration == writeGenBeforePurge + 1)
        let purgeStatements = recorder.snapshot()
        let beginWrites = purgeStatements.filter { $0.uppercased().contains("BEGIN IMMEDIATE") }
        let fullCollectionScans = purgeStatements.filter {
            $0.localizedCaseInsensitiveContains("SELECT item_key, collection_key FROM collection_items ORDER BY item_key, collection_key")
        }
        let scopedCollectionReads = purgeStatements.filter {
            $0.localizedCaseInsensitiveContains("SELECT item_key, collection_key")
                && $0.localizedCaseInsensitiveContains("FROM collection_items")
                && $0.localizedCaseInsensitiveContains("WHERE item_key IN (")
        }
        let orphanTagCleanups = purgeStatements.filter {
            $0.localizedCaseInsensitiveContains("DELETE FROM tags WHERE NOT EXISTS")
        }
        let batchedAttachmentIndexDeletes = purgeStatements.filter {
            $0.localizedCaseInsensitiveContains("DELETE FROM attachment_index WHERE attachment_key IN (")
        }
        let batchedAttachmentOutboxDeletes = purgeStatements.filter {
            $0.localizedCaseInsensitiveContains("DELETE FROM sync_outbox WHERE entity_type = 'attachment' AND entity_key IN (")
        }
        #expect(beginWrites.count == 1)
        #expect(fullCollectionScans.isEmpty)
        #expect(scopedCollectionReads.count == 1)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("collections/BulkPurge").path))
        // SQLite's trace callback reports the outer DELETE statement once plus once per deleted tag row
        // due to the ON DELETE CASCADE foreign key check on item_tags(tag_name).
        #expect(orphanTagCleanups.count == 11 || orphanTagCleanups.count == 1, "orphanTagCleanups=\(orphanTagCleanups.count)")
        #expect(batchedAttachmentIndexDeletes.count == 1)
        #expect(batchedAttachmentOutboxDeletes.count == 1)

        // All items, dependent tables, tags, and vault folders removed
        let counts = try store.database.read { db -> (items: Int, attachments: Int, attIndex: Int, notes: Int, annotations: Int, fts: Int, tags: Int) in
            (
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items") ?? -1,
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM attachments") ?? -1,
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM attachment_index") ?? -1,
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM notes") ?? -1,
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM annotations") ?? -1,
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fts_items") ?? -1,
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tags") ?? -1
            )
        }
        #expect(counts.items == 0)
        #expect(counts.attachments == 0)
        #expect(counts.attIndex == 0)
        #expect(counts.notes == 0)
        #expect(counts.annotations == 0)
        #expect(counts.fts == 0)
        #expect(counts.tags == 0)

        for folderRelPath in folders {
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(folderRelPath).path))
        }

        // Synced items have delete tombstones; local-only items have no outbox rows;
        // the setup collection's upsert row is preserved untouched.
        let outboxRows = try store.database.read { db in
            try Row.fetchAll(db, sql: "SELECT entity_type, entity_key, operation FROM sync_outbox WHERE entity_type != 'collection'")
        }
        #expect(outboxRows.count == syncedKeys.count)
        let deletedOutboxKeys = Set(outboxRows.map { $0["entity_key"] as String })
        #expect(deletedOutboxKeys == Set(syncedKeys))
        for row in outboxRows {
            #expect((row["entity_type"] as String) == "item")
            #expect((row["operation"] as String) == "delete")
        }
        let collectionOutboxCount = try store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_outbox WHERE entity_type = 'collection' AND entity_key = ? AND operation = 'upsert'", arguments: [col.key]) ?? 0
        }
        #expect(collectionOutboxCount == 1)

        // Verify purgeExpiredTrash delegates to purgeItems in a single write transaction
        var expiredKeys: [String] = []
        for idx in 1...6 {
            let key = try store.createItem(CreateItemInput(title: "Expired Trash \(idx)", year: 2024))
            expiredKeys.append(key)
        }
        try store.trashItems(keys: expiredKeys)
        try store.database.write { db in
            for key in expiredKeys {
                try db.execute(sql: "UPDATE items SET trashed_at = 100 WHERE zotero_key = ?", arguments: [key])
            }
        }

        recorder.reset()
        let writeGenBeforeExpired = store.database.writeGeneration
        let purgedCount = try store.purgeExpiredTrash(
            olderThanDays: 30,
            now: Date(timeIntervalSince1970: 100 + 31 * 86_400)
        )
        #expect(purgedCount == expiredKeys.count)
        #expect(store.database.writeGeneration == writeGenBeforeExpired + 1)
        let expiredStatements = recorder.snapshot()
        let expiredFullCollectionScans = expiredStatements.filter {
            $0.localizedCaseInsensitiveContains("SELECT item_key, collection_key FROM collection_items ORDER BY item_key, collection_key")
        }
        let expiredScopedCollectionReads = expiredStatements.filter {
            $0.localizedCaseInsensitiveContains("SELECT item_key, collection_key")
                && $0.localizedCaseInsensitiveContains("FROM collection_items")
                && $0.localizedCaseInsensitiveContains("WHERE item_key IN (")
        }
        #expect(expiredStatements.filter { $0.uppercased().contains("BEGIN IMMEDIATE") }.count == 1)
        #expect(expiredFullCollectionScans.isEmpty)
        // Expired items are already trashed (trashed_at IS NOT NULL), so projectionLinks(forItemKeys:)
        // short-circuits after the items query and skips querying collection_items altogether.
        #expect(expiredScopedCollectionReads.isEmpty)
    }
}

private final class CRUDSQLRecorder: @unchecked Sendable {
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

private struct OutboxCheckRow {
    var operation: String
    var payloadJSON: String?
}

private final class TempVault {
    let root: URL
    let scratch: URL
    let store: LibraryStore

    init() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-crud-tests-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("vault", isDirectory: true)
        scratch = base.appendingPathComponent("scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        try EmptyLibrary.create(at: root)
        store = try LibraryStore(vaultRoot: root)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    func outbox(entityType: String, entityKey: String) throws -> [OutboxCheckRow] {
        try store.database.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT operation, payload_json FROM sync_outbox WHERE entity_type = ? AND entity_key = ? ORDER BY id",
                arguments: [entityType, entityKey]
            ).map { row in
                OutboxCheckRow(operation: row["operation"], payloadJSON: row["payload_json"])
            }
        }
    }

    func writePDF(named name: String, pages: [String]) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else {
            throw LibraryError.invalidArgument("无法创建测试 PDF")
        }
        for pageText in pages {
            context.beginPDFPage(nil)
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.black,
            ]
            NSAttributedString(string: pageText, attributes: attrs).draw(in: CGRect(x: 48, y: 48, width: 516, height: 696))
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }
}
