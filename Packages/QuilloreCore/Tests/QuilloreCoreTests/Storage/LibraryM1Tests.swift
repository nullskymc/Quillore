import CryptoKit
import Darwin
import Foundation
import GRDB
import Testing
@testable import QuilloreCore

@Suite("M1 library")
struct LibraryM1Tests {
    @Test func citeKeyPrefersExplicitKeyThenGeneratesAndSuffixesInKeyOrder() {
        #expect(CiteKey.explicitCitationKey(extra: "Citation Key: Wang2021Tent\nmore") == "Wang2021Tent")
        #expect(CiteKey.generated(authorLastName: "Wáng", year: 2021, title: "The Tent: A Study") == "Wang2021Tent")
        #expect(CiteKey.generated(authorLastName: nil, year: nil, title: "On Adaptation") == "UnknownAdaptation")
        let assigned = CiteKey.assign([
            (zoteroKey: "BBBBBBBB", preferred: "Wang2021Tent"),
            (zoteroKey: "AAAAAAAA", preferred: "Wang2021Tent"),
        ])
        #expect(assigned["AAAAAAAA"] == "Wang2021Tent")
        #expect(assigned["BBBBBBBB"] == "Wang2021Tenta")
    }

    @Test func arxivParserStripsVersionAndPrefix() {
        #expect(ArxivIdentifier.parse(url: "https://arxiv.org/abs/2010.12345v2", doi: nil, extra: nil, archiveID: nil) == "2010.12345")
        #expect(ArxivIdentifier.parse(url: nil, doi: "10.48550/arXiv.2609.11393v3", extra: nil, archiveID: nil) == "2609.11393")
        #expect(ArxivIdentifier.parse(url: nil, doi: nil, extra: "arXiv: 2501.02497", archiveID: nil) == "2501.02497")
        #expect(ArxivIdentifier.parse(url: nil, doi: nil, extra: nil, archiveID: "2602.15927v1") == "2602.15927")
        #expect(ArxivIdentifier.normalize("arXiv:2010.12345v2") == "2010.12345")
        #expect(ArxivIdentifier.primaryClass(extra: "primaryClass: cs.LG", archiveLocation: nil) == "cs.LG")
        #expect(PublicationYear.parse("March 2021") == 2021)
    }

    @Test func bibTeXMapsTypesEscapesTextAndLeavesURLAlone() {
        let creators = [LibraryCreator(firstName: "Dequan", lastName: "Wang", name: "", creatorType: "author")]
        let article = BibTeX.entry(
            citeKey: "Wang2021Tent",
            itemType: "journalArticle",
            title: "A & B_Cost",
            creators: creators,
            year: 2021,
            venue: "Nature",
            doi: "10.1000/a_b",
            url: "https://example.com/a_b",
            arxivID: nil,
            primaryClass: nil,
            fields: ["volume": "12", "issue": "3", "pages": "1-4"]
        )
        #expect(article.hasPrefix("@article{Wang2021Tent,"))
        #expect(article.contains("author = {Wang, Dequan},"))
        #expect(article.contains("title = {{A \\& B\\_Cost}},"))
        #expect(article.contains("journal = {Nature},"))
        #expect(article.contains("url = {https://example.com/a_b}"))
        #expect(article.contains("doi = {10.1000/a_b}"))
        #expect(!article.contains("\\_b}"))

        let talk = BibTeX.entry(
            citeKey: "Wang2021Talk",
            itemType: "conferencePaper",
            title: "Tent",
            creators: creators,
            year: 2021,
            venue: "CVPR",
            doi: nil,
            url: nil,
            arxivID: nil,
            primaryClass: nil,
            fields: [:]
        )
        #expect(talk.hasPrefix("@inproceedings{"))
        #expect(talk.contains("booktitle = {CVPR}"))

        let preprint = BibTeX.entry(
            citeKey: "Smith2020Adaptation",
            itemType: "preprint",
            title: "Adaptation",
            creators: [LibraryCreator(firstName: "", lastName: "", name: "World Health Organization", creatorType: "author")],
            year: 2020,
            venue: nil,
            doi: nil,
            url: nil,
            arxivID: "2010.12345",
            primaryClass: "cs.LG",
            fields: [:]
        )
        #expect(preprint.hasPrefix("@misc{"))
        #expect(preprint.contains("author = {{World Health Organization}}"))
        #expect(preprint.contains("eprint = {2010.12345}"))
        #expect(preprint.contains("archivePrefix = {arXiv}"))
        #expect(preprint.contains("primaryClass = {cs.LG}"))

        let entries = ["b", "a"].map { key in
            BibliographyEntry(itemKey: key, citeKey: key, bibtex: "@misc{\(key),\n}\n")
        }.sorted { $0.citeKey < $1.citeKey }
        #expect(entries.map(\.citeKey) == ["a", "b"])
    }

    @Test func noteMarkupKeepsEmphasisLinksAndHeadings() {
        let markdown = NoteText.markdown(from: "<h4>Title</h4><p>Hello <strong>world</strong> <a href=\"https://ex.ample/a\">link</a> &#38; more</p>")
        #expect(markdown.contains("#### Title"))
        #expect(markdown.contains("**world**"))
        #expect(markdown.contains("[link](https://ex.ample/a)"))
        #expect(markdown.contains("& more"))
        let html = NoteText.html(from: markdown)
        #expect(html.contains("<h4>") || html.contains("<p>"))
        let file = NoteText.notesFile(notes: [("NOTEAAAA", "one"), ("NOTEBBBB", "two")])
        #expect(file == "<!-- quillore-note: NOTEAAAA -->\none\n\n<!-- quillore-note: NOTEBBBB -->\ntwo\n")
    }

    @Test func applyImportsKeysUnknownFieldSymlinksAndLeavesTheSourceUntouched() throws {
        let fixture = try M1Fixture()
        defer { fixture.cleanup() }
        let databaseBefore = try Data(contentsOf: fixture.databaseURL)
        let pdfBefore = try Data(contentsOf: fixture.keptPDF)
        let vault = fixture.root.appendingPathComponent("vault", isDirectory: true)

        let report = try ZoteroMigrator.apply(
            zoteroDirectory: fixture.zoteroURL,
            extraPDFDirectory: fixture.extraURL,
            vault: vault
        )

        #expect(try Data(contentsOf: fixture.databaseURL) == databaseBefore)
        #expect(try Data(contentsOf: fixture.keptPDF) == pdfBefore)
        #expect(report.items == 7)
        #expect(report.collections == 7)
        #expect(report.notes == 1)
        #expect(report.tags == 2)
        #expect(report.multiCollectionItems == 1)
        #expect(report.attachments.total == 8)
        #expect(report.attachments.copied == 6)
        #expect(report.attachments.missing == 1)
        #expect(report.attachments.linkedURL == 1)
        #expect(report.skipped.standaloneNotes == 1)
        #expect(report.skipped.standaloneAttachments == 1)
        #expect(report.skipped.trashed == 1)
        #expect(report.skipped.orphanPDFs == 2)
        #expect(report.duplicateSHA256Groups.count == 1)
        #expect(report.symlinks == 8)
        #expect(regularFiles(under: vault.appendingPathComponent("collections")).isEmpty)

        let store = try LibraryStore(vaultRoot: vault)
        let keys = try store.database.read { db in
            try String.fetchAll(db, sql: "SELECT zotero_key FROM items ORDER BY zotero_key")
        }
        #expect(keys == ["AAAAAAAA", "BBBBBBBB", "CCCCCCCC", "DDDDDDDD", "EEEEEEEE", "FFFFFFFF", "GGGGGGGG"])
        let raw = try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT raw_zotero_json FROM items WHERE zotero_key = 'AAAAAAAA'")
        }
        let object = try #require(JSONSerialization.jsonObject(with: Data((raw ?? "").utf8)) as? [String: Any])
        #expect(object["customKeep"] as? String == "keep-me")
        #expect(object["key"] as? String == "AAAAAAAA")
        let cite = try store.database.read { db in
            try String.fetchAll(db, sql: "SELECT cite_key FROM items WHERE zotero_key IN ('AAAAAAAA', 'BBBBBBBB') ORDER BY zotero_key")
        }
        #expect(cite == ["Wang2021Tent", "Wang2021Tenta"])
        let user = try store.database.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = 'zotero_user_id'")
        }
        #expect(user == "21042402")
        let states = try store.database.read { db in
            try Row.fetchAll(db, sql: "SELECT local_state, zotero_link_mode, rel_path FROM attachments WHERE parent_item_key = 'DDDDDDDD' ORDER BY zotero_key")
        }
        #expect(states.count == 2)
        #expect(states.contains { ($0["local_state"] as String) == "missing" && ($0["rel_path"] as String) != "" })
        #expect(states.contains { ($0["zotero_link_mode"] as String) == "linked_url" && ($0["rel_path"] as String) == "" })

        let paper = try #require(libraryFolder(vault, key: "AAAAAAAA")?.appendingPathComponent("paper.pdf"))
        let links = try symlinks(under: vault.appendingPathComponent("collections")).filter { link in
            realPath(link) == realPath(paper)
        }
        #expect(links.count == 3)
        for link in links {
            let destination = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
            #expect(!destination.hasPrefix("/"))
            #expect(destination.contains(".."))
        }
        #expect(FileManager.default.fileExists(atPath: vault.appendingPathComponent("collections/Time- Now").path))
        #expect(FileManager.default.fileExists(atPath: vault.appendingPathComponent("collections/04 Contrastive · Neighbor Learning").path))
        #expect(FileManager.default.fileExists(atPath: vault.appendingPathComponent("collections/Test-Time Intelligence (TTI · TTA · TTT)/01 Vision TTA").path))
        #expect(FileManager.default.fileExists(atPath: vault.appendingPathComponent("collections/_Unfiled").path))
        let notes = try String(contentsOf: try #require(libraryFolder(vault, key: "AAAAAAAA")).appendingPathComponent("notes.md"))
        #expect(notes.contains("<!-- quillore-note: NOTEAAAA -->"))
        #expect(notes.contains("**world**"))
        let annotations = try String(contentsOf: try #require(libraryFolder(vault, key: "AAAAAAAA")).appendingPathComponent("annotations.json"))
        #expect(annotations.trimmingCharacters(in: .whitespacesAndNewlines) == "[]")
    }

    @Test func applyRejectsAnExistingLibraryAndCleansAFailedStagingDirectory() throws {
        let fixture = try M1Fixture()
        defer { fixture.cleanup() }
        let occupied = fixture.root.appendingPathComponent("occupied", isDirectory: true)
        try FileManager.default.createDirectory(at: occupied.appendingPathComponent(".quillore"), withIntermediateDirectories: true)
        let existing = occupied.appendingPathComponent(".quillore/library.sqlite")
        try Data("already".utf8).write(to: existing)
        let before = try Data(contentsOf: existing)
        do {
            _ = try ZoteroMigrator.apply(zoteroDirectory: fixture.zoteroURL, extraPDFDirectory: fixture.extraURL, vault: occupied)
            Issue.record("apply should reject an existing library")
        } catch let error as ZoteroMigrationError {
            guard case .vaultAlreadyExists = error else {
                Issue.record("unexpected error \(error)")
                return
            }
        }
        #expect(try Data(contentsOf: existing) == before)

        let parent = fixture.root.appendingPathComponent("parent", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let vault = parent.appendingPathComponent("Vault", isDirectory: true)
        do {
            _ = try ZoteroMigrator.apply(
                zoteroDirectory: fixture.zoteroURL,
                extraPDFDirectory: fixture.extraURL,
                vault: vault,
                beforePublish: { throw ZoteroMigrationError.applyFailed("injected") }
            )
            Issue.record("injected failure should throw")
        } catch is ZoteroMigrationError {
        }
        #expect(!FileManager.default.fileExists(atPath: vault.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: parent.path)
        #expect(leftovers.isEmpty)
    }

    @Test func resolvesItemsAndCollectionsAndListsThem() throws {
        let fixture = try M1Fixture()
        defer { fixture.cleanup() }
        let vault = fixture.root.appendingPathComponent("vault", isDirectory: true)
        _ = try ZoteroMigrator.apply(zoteroDirectory: fixture.zoteroURL, extraPDFDirectory: fixture.extraURL, vault: vault)
        let store = try LibraryStore(vaultRoot: vault)

        #expect(try store.resolveItemKey("aaaaaaaa") == "AAAAAAAA")
        #expect(try store.resolveItemKey("Wang2021Tent") == "AAAAAAAA")
        #expect(try store.resolveItemKey("arXiv:2010.12345v9") == "CCCCCCCC")
        #expect(try store.resolveItemKey("no-such-item") == nil)
        #expect(try store.resolveCollectionKey("COLLVIS1") == "COLLVIS1")
        #expect(try store.resolveCollectionKey("Test-Time Intelligence (TTI · TTA · TTT)/01 Vision TTA") == "COLLVIS1")
        #expect(try store.resolveCollectionKey("Test-Time Intelligence (TTI / TTA / TTT)/01 Vision TTA") == "COLLVIS1")
        #expect(try store.resolveCollectionKey("01 Vision TTA") == "COLLVIS1")
        #expect(try store.resolveCollectionKey("vision tta") == "COLLVIS1")
        #expect(try store.resolveCollectionKey("Vision") == "COLLVIS1")
        do {
            _ = try store.resolveCollectionKey("Shared")
            Issue.record("Shared should be ambiguous")
        } catch let error as LibraryError {
            guard case .ambiguousCollection(_, let candidates) = error else {
                Issue.record("unexpected \(error)")
                return
            }
            #expect(candidates.count == 2)
        }

        let tree = try store.listTree()
        let root = try #require(tree.collections.first { $0.key == "COLLROOT" })
        #expect(root.directCount == 1)
        #expect(root.descendantCount == 2)
        #expect(root.children.first { $0.key == "COLLVIS1" }?.directCount == 2)
        #expect(tree.unfiled == 1)

        let recursive = try store.listItems(collection: "COLLROOT", unfiled: false, tag: nil, recent: nil)
        #expect(Set(recursive.items.map(\.itemKey)) == ["AAAAAAAA", "FFFFFFFF"])
        let unfiled = try store.listItems(collection: nil, unfiled: true, tag: nil, recent: nil)
        #expect(unfiled.items.map(\.itemKey) == ["CCCCCCCC"])
        let tagged = try store.listItems(collection: nil, unfiled: false, tag: "tta", recent: nil)
        #expect(tagged.items.map(\.itemKey) == ["AAAAAAAA"])
        let recent = try store.listItems(collection: nil, unfiled: false, tag: nil, recent: 1)
        #expect(recent.items.map(\.itemKey) == ["BBBBBBBB"])
        let ordered = try store.listItems(collection: nil, unfiled: false, tag: nil, recent: nil)
        #expect(ordered.items.prefix(2).map(\.itemKey) == ["BBBBBBBB", "AAAAAAAA"])

        let shown = try store.show(id: "Wang2021Tent")
        #expect(shown.itemKey == "AAAAAAAA")
        #expect(shown.pdfPath?.hasSuffix("/paper.pdf") == true)
        #expect(shown.collections.count == 3)
        #expect(shown.noteCount == 1)
        #expect(shown.syncState == "synced")
        let pdf = try #require(shown.attachments.first { $0.key == "ATTAAAA1" })
        #expect(pdf.title == "Full Text PDF")
        #expect(pdf.url == nil)
        #expect(pdf.linkMode == "imported_file")
        #expect(pdf.annotationCount == 0)
        let pdfJSON = pdf.jsonObject()
        #expect(pdfJSON["title"] as? String == "Full Text PDF")
        #expect(pdfJSON["url"] is NSNull)
        #expect(pdfJSON["link_mode"] as? String == "imported_file")
        #expect(pdfJSON["annotation_count"] as? Int == 0)
        #expect(pdfJSON["remote_backend"] is NSNull)
        #expect(pdfJSON["filename"] as? String == "paper.pdf")
        #expect(pdfJSON["content_type"] as? String == "application/pdf")
        #expect(pdfJSON["local_state"] as? String == "present")
        #expect(pdfJSON.keys.contains("path"))
        #expect(pdfJSON.keys.contains("sha256"))
        #expect(pdfJSON.keys.contains("size_bytes"))
        #expect(pdfJSON.keys.contains("page_count"))

        let linked = try store.show(id: "DDDDDDDD")
        let link = try #require(linked.attachments.first { $0.key == "ATTDDDD2" })
        #expect(link.title == "Example Page")
        #expect(link.url == "https://notes.example/page")
        #expect(link.linkMode == "linked_url")
        let untouched = try store.database.read { db in
            try Row.fetchOne(db, sql: "SELECT title, url FROM attachments WHERE zotero_key = 'ATTBBBB1'")
        }
        let untouchedTitle: String? = untouched?["title"]
        let untouchedURL: String? = untouched?["url"]
        #expect(untouchedTitle == nil)
        #expect(untouchedURL == nil)
    }

    @Test func organizeReprojectsWithoutMovingLibraryFilesAndNoteEditsAreSearchable() throws {
        let fixture = try M1Fixture()
        defer { fixture.cleanup() }
        let vault = fixture.root.appendingPathComponent("vault", isDirectory: true)
        _ = try ZoteroMigrator.apply(zoteroDirectory: fixture.zoteroURL, extraPDFDirectory: fixture.extraURL, vault: vault)
        let store = try LibraryStore(vaultRoot: vault)
        let paper = try #require(libraryFolder(vault, key: "GGGGGGGG")?.appendingPathComponent("paper.pdf"))
        let inodeBefore = inode(paper.path)
        let pathBefore = paper.path

        let removed = try store.organize(id: "GGGGGGGG", addCollections: [], removeCollections: ["Only F"], addTags: [], removeTags: [])
        #expect(removed.changed)
        #expect(removed.collections.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: vault.appendingPathComponent("collections/Only F").path))
        #expect(FileManager.default.fileExists(atPath: vault.appendingPathComponent("collections/_Unfiled").path))
        #expect(inode(paper.path) == inodeBefore)
        #expect(paper.path == pathBefore)
        let dirty = try store.database.read { db -> (String, Int) in
            let state = try String.fetchOne(db, sql: "SELECT sync_state FROM items WHERE zotero_key = 'GGGGGGGG'") ?? ""
            let outbox = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_outbox WHERE entity_key = 'GGGGGGGG'") ?? 0
            return (state, outbox)
        }
        #expect(dirty.0 == "dirty")
        #expect(dirty.1 == 1)
        let meta = try String(contentsOf: try #require(libraryFolder(vault, key: "GGGGGGGG")).appendingPathComponent("meta.json"))
        #expect(!meta.contains("Only F"))

        let again = try store.organize(id: "GGGGGGGG", addCollections: [], removeCollections: ["Only F"], addTags: [], removeTags: [])
        #expect(!again.changed)
        let outboxAfterRepeat = try store.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_outbox WHERE entity_key = 'GGGGGGGG'") ?? 0
        }
        #expect(outboxAfterRepeat == 1)

        let added = try store.organize(id: "GGGGGGGG", addCollections: ["COLLONLY"], removeCollections: [], addTags: ["fresh"], removeTags: [])
        #expect(added.changed)
        #expect(added.tags == ["fresh"])
        #expect(FileManager.default.fileExists(atPath: vault.appendingPathComponent("collections/Only F").path))
        #expect(inode(paper.path) == inodeBefore)

        let notes = try store.notes(id: "AAAAAAAA")
        #expect(notes.notes.map(\.key) == ["NOTEAAAA"])
        let appended = try store.appendNote(id: "AAAAAAAA", text: "ZephyrAppendToken")
        #expect(appended.fileText.contains("<!-- quillore-note: NOTEAAAA -->"))
        #expect(appended.fileText.contains("ZephyrAppendToken"))
        let onDisk = try String(contentsOf: try #require(libraryFolder(vault, key: "AAAAAAAA")).appendingPathComponent("notes.md"))
        #expect(onDisk == appended.fileText)
        let noteState = try store.database.read { db -> (String, Int) in
            let state = try String.fetchOne(db, sql: "SELECT sync_state FROM notes WHERE zotero_key = 'NOTEAAAA'") ?? ""
            let rows = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_outbox WHERE entity_type = 'note' AND entity_key = 'NOTEAAAA'") ?? 0
            return (state, rows)
        }
        #expect(noteState.0 == "dirty")
        #expect(noteState.1 == 1)
        let hits = try store.database.read { db in
            try String.fetchAll(db, sql: "SELECT item_key FROM fts_items WHERE fts_items MATCH ?", arguments: ["ZephyrAppendToken"])
        }
        #expect(hits == ["AAAAAAAA"])

        let created = try store.setNote(id: "BBBBBBBB", markdown: "A brand new note")
        let createdKey = try #require(created.notes.first?.key)
        #expect(ZoteroKey.isValid(createdKey))
        #expect(created.fileText.contains("<!-- quillore-note: \(createdKey) -->"))

        let bib = try store.bibliography(collection: nil, ids: nil)
        #expect(bib.map(\.citeKey) == bib.map(\.citeKey).sorted())
        let article = try #require(bib.first { $0.itemKey == "DDDDDDDD" })
        #expect(article.bibtex.hasPrefix("@article{"))
        #expect(article.bibtex.contains("title = {{A \\& B\\_Cost}}"))
        #expect(article.bibtex.contains("url = {https://example.com/a_b}"))
        #expect(!article.bibtex.contains("a\\_b"))
        let talk = try #require(bib.first { $0.itemKey == "BBBBBBBB" })
        #expect(talk.bibtex.hasPrefix("@inproceedings{"))
        #expect(talk.bibtex.contains("booktitle = {CVPR}"))
        let preprint = try #require(bib.first { $0.itemKey == "CCCCCCCC" })
        #expect(preprint.bibtex.hasPrefix("@misc{"))
        #expect(preprint.bibtex.contains("eprint = {2010.12345}"))
        #expect(preprint.bibtex.contains("archivePrefix = {arXiv}"))
        #expect(preprint.bibtex.contains("primaryClass = {cs.LG}"))
        let missing = Result { try store.bibliography(collection: nil, ids: ["missing-id"]) }
        #expect(throws: LibraryError.self) { try missing.get() }
    }
}

private func libraryFolder(_ vault: URL, key: String) -> URL? {
    let library = vault.appendingPathComponent("library", isDirectory: true)
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: library.path) else { return nil }
    guard let name = names.first(where: { $0.contains("[\(key)]") }) else { return nil }
    return library.appendingPathComponent(name, isDirectory: true)
}

private func inode(_ path: String) -> UInt64? {
    guard let number = try? FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? NSNumber else {
        return nil
    }
    return number.uint64Value
}

private func realPath(_ url: URL) -> String {
    guard let pointer = realpath(url.path, nil) else { return url.path }
    defer { free(pointer) }
    return String(cString: pointer)
}

private func symlinks(under directory: URL) throws -> [URL] {
    guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey]) else {
        return []
    }
    var links: [URL] = []
    for case let url as URL in enumerator {
        if (try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            links.append(url)
            enumerator.skipDescendants()
        }
    }
    return links
}

private func regularFiles(under directory: URL) -> [URL] {
    guard let enumerator = FileManager.default.enumerator(
        at: directory,
        includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey]
    ) else {
        return []
    }
    var files: [URL] = []
    for case let url as URL in enumerator {
        let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        if values?.isSymbolicLink == true {
            enumerator.skipDescendants()
            continue
        }
        if values?.isRegularFile == true {
            files.append(url)
        }
    }
    return files
}

private struct M1Fixture {
    let root: URL
    let zoteroURL: URL
    let extraURL: URL
    let databaseURL: URL
    let keptPDF: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("quillore-m1-\(UUID().uuidString)", isDirectory: true)
        zoteroURL = root.appendingPathComponent("Zotero", isDirectory: true)
        extraURL = root.appendingPathComponent("papers", isDirectory: true)
        databaseURL = zoteroURL.appendingPathComponent("zotero.sqlite")
        keptPDF = zoteroURL.appendingPathComponent("storage/ATTAAAA1/file.pdf")
        try FileManager.default.createDirectory(at: zoteroURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: extraURL, withIntermediateDirectories: true)
        for key in ["ATTAAAA1", "ATTBBBB1", "ATTCCCC1", "ATTFFFF1", "ATTGGGG1"] {
            let directory = zoteroURL.appendingPathComponent("storage/\(key)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("%PDF-1.4\n\(key)\n".utf8).write(to: directory.appendingPathComponent("file.pdf"))
        }
        let duplicate = Data("%PDF-1.4\nduplicate-bytes\n".utf8)
        try duplicate.write(to: extraURL.appendingPathComponent("dup-a.pdf"))
        try duplicate.write(to: extraURL.appendingPathComponent("dup-b.pdf"))
        try Data("%PDF-1.4\norphan\n".utf8).write(to: extraURL.appendingPathComponent("orphan.pdf"))
        try Self.createDatabase(at: databaseURL, sql: Self.sql)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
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

    private static let sql = """
    PRAGMA journal_mode = DELETE;
    CREATE TABLE libraries (libraryID INTEGER PRIMARY KEY, type TEXT NOT NULL, version INT NOT NULL DEFAULT 0);
    CREATE TABLE itemTypes (itemTypeID INTEGER PRIMARY KEY, typeName TEXT NOT NULL);
    CREATE TABLE items (
      itemID INTEGER PRIMARY KEY,
      itemTypeID INT NOT NULL,
      dateAdded TEXT,
      dateModified TEXT,
      libraryID INT,
      key TEXT NOT NULL,
      version INT NOT NULL DEFAULT 0
    );
    CREATE TABLE fields (fieldID INTEGER PRIMARY KEY, fieldName TEXT NOT NULL);
    CREATE TABLE itemDataValues (valueID INTEGER PRIMARY KEY, value TEXT);
    CREATE TABLE itemData (itemID INT, fieldID INT, valueID INT, PRIMARY KEY (itemID, fieldID));
    CREATE TABLE creatorTypes (creatorTypeID INTEGER PRIMARY KEY, creatorType TEXT);
    CREATE TABLE creators (creatorID INTEGER PRIMARY KEY, firstName TEXT, lastName TEXT, fieldMode INT);
    CREATE TABLE itemCreators (itemID INT, creatorID INT, creatorTypeID INT, orderIndex INT, PRIMARY KEY (itemID, creatorID, creatorTypeID));
    CREATE TABLE tags (tagID INTEGER PRIMARY KEY, name TEXT NOT NULL);
    CREATE TABLE itemTags (itemID INT, tagID INT, type INT, PRIMARY KEY (itemID, tagID));
    CREATE TABLE collections (
      collectionID INTEGER PRIMARY KEY,
      collectionName TEXT NOT NULL,
      parentCollectionID INT,
      libraryID INT,
      key TEXT NOT NULL,
      version INT NOT NULL DEFAULT 0
    );
    CREATE TABLE collectionItems (collectionID INT, itemID INT, PRIMARY KEY (collectionID, itemID));
    CREATE TABLE itemAttachments (itemID INTEGER PRIMARY KEY, parentItemID INT, linkMode INT, contentType TEXT, path TEXT);
    CREATE TABLE itemNotes (itemID INTEGER PRIMARY KEY, parentItemID INT, note TEXT, title TEXT);
    CREATE TABLE deletedItems (itemID INTEGER PRIMARY KEY);
    CREATE TABLE settings (setting TEXT, key TEXT, value TEXT, PRIMARY KEY (setting, key));

    INSERT INTO libraries VALUES (1, 'user', 42);
    INSERT INTO itemTypes VALUES (1, 'journalArticle'), (2, 'attachment'), (3, 'note'), (4, 'conferencePaper'), (5, 'preprint');
    INSERT INTO items VALUES
      (1, 1, '2021-02-01 00:00:00', '2021-02-02 00:00:00', 1, 'AAAAAAAA', 3),
      (2, 4, '2022-08-01 00:00:00', '2022-08-02 00:00:00', 1, 'BBBBBBBB', 1),
      (3, 5, '2020-06-01 00:00:00', '2020-06-02 00:00:00', 1, 'CCCCCCCC', 1),
      (4, 1, '2018-01-01 00:00:00', '2018-01-02 00:00:00', 1, 'DDDDDDDD', 1),
      (5, 1, '2017-01-01 00:00:00', '2017-01-02 00:00:00', 1, 'EEEEEEEE', 1),
      (6, 1, '2019-03-01 00:00:00', '2019-03-02 00:00:00', 1, 'FFFFFFFF', 1),
      (7, 1, '2015-01-01 00:00:00', '2015-01-02 00:00:00', 1, 'GGGGGGGG', 1),
      (8, 3, '2021-02-03 00:00:00', '2021-02-04 00:00:00', 1, 'NOTEAAAA', 1),
      (9, 3, '2021-01-01 00:00:00', '2021-01-01 00:00:00', 1, 'NOTEALON', 1),
      (10, 2, '2021-02-01 00:00:00', '2021-02-01 00:00:00', 1, 'ATTAAAA1', 1),
      (11, 2, '2022-08-01 00:00:00', '2022-08-01 00:00:00', 1, 'ATTBBBB1', 1),
      (12, 2, '2020-06-01 00:00:00', '2020-06-01 00:00:00', 1, 'ATTCCCC1', 1),
      (13, 2, '2018-01-01 00:00:00', '2018-01-01 00:00:00', 1, 'ATTDDDD1', 1),
      (14, 2, '2018-01-01 00:00:00', '2018-01-01 00:00:00', 1, 'ATTDDDD2', 1),
      (15, 2, '2017-01-01 00:00:00', '2017-01-01 00:00:00', 1, 'ATTEEEE1', 1),
      (16, 2, '2019-03-01 00:00:00', '2019-03-01 00:00:00', 1, 'ATTFFFF1', 1),
      (17, 2, '2015-01-01 00:00:00', '2015-01-01 00:00:00', 1, 'ATTGGGG1', 1),
      (18, 2, '2019-01-01 00:00:00', '2019-01-01 00:00:00', 1, 'ATTALONE', 1),
      (19, 1, '2016-01-01 00:00:00', '2016-01-01 00:00:00', 1, 'TRASHED1', 1);
    INSERT INTO deletedItems VALUES (19);
    INSERT INTO itemAttachments VALUES
      (10, 1, 0, 'application/pdf', 'storage:file.pdf'),
      (11, 2, 0, 'application/pdf', 'storage:file.pdf'),
      (12, 3, 0, 'application/pdf', 'storage:file.pdf'),
      (13, 4, 0, 'application/pdf', 'storage:missing.pdf'),
      (14, 4, 3, 'text/html', 'https://example.com/page'),
      (15, 5, 2, 'application/pdf', '/Users/someone/Library/CloudStorage/OneDrive-个人/论文/dup-a.pdf'),
      (16, 6, 0, 'application/pdf', 'storage:file.pdf'),
      (17, 7, 0, 'application/pdf', 'storage:file.pdf'),
      (18, NULL, 0, 'application/pdf', 'storage:alone.pdf');
    INSERT INTO itemNotes VALUES
      (8, 1, '<p>Hello <strong>world</strong> &#38; more</p>', 'Hello'),
      (9, NULL, '<p>alone</p>', 'alone');
    INSERT INTO collections VALUES
      (1, 'Test-Time Intelligence (TTI / TTA / TTT)', NULL, 1, 'COLLROOT', 1),
      (2, '01 Vision TTA', 1, 1, 'COLLVIS1', 1),
      (3, '04 Contrastive / Neighbor Learning', NULL, 1, 'COLLNEST', 1),
      (4, 'Time: Now', NULL, 1, 'COLLTIME', 1),
      (5, 'Shared', NULL, 1, 'COLLSAME', 1),
      (6, 'Shared', 4, 1, 'COLLSAM2', 1),
      (7, 'Only F', NULL, 1, 'COLLONLY', 1);
    INSERT INTO collectionItems VALUES
      (1, 1), (2, 1), (3, 1), (4, 2), (5, 4), (5, 5), (2, 6), (7, 7);
    INSERT INTO creatorTypes VALUES (1, 'author');
    INSERT INTO creators VALUES
      (1, 'Dequan', 'Wang', 0),
      (2, 'Wei', 'Wang', 0),
      (3, 'Ann', 'Smith', 0),
      (4, 'Ada', 'Doe', 0),
      (5, 'Eve', 'Lee', 0),
      (6, 'Fay', 'Ng', 0),
      (7, 'Kim', 'Park', 0);
    INSERT INTO itemCreators VALUES
      (1, 1, 1, 0), (2, 2, 1, 0), (3, 3, 1, 0), (4, 4, 1, 0), (5, 5, 1, 0), (6, 6, 1, 0), (7, 7, 1, 0);
    INSERT INTO tags VALUES (1, 'tta'), (2, 'auto');
    INSERT INTO itemTags VALUES (1, 1, 0), (1, 2, 1);
    INSERT INTO fields VALUES
      (1, 'title'), (2, 'date'), (3, 'extra'), (4, 'abstractNote'), (5, 'DOI'),
      (6, 'url'), (7, 'customKeep'), (8, 'publicationTitle'), (9, 'proceedingsTitle');
    INSERT INTO itemDataValues VALUES
      (1, 'Tent: Fully Test-Time Adaptation by Entropy Minimization'),
      (2, '2021-02-01'),
      (3, 'Citation Key: Wang2021Tent'),
      (4, 'Entropy minimization.'),
      (5, '10.1000/tent'),
      (6, 'https://example.com/tent'),
      (7, 'keep-me'),
      (8, 'Nature'),
      (9, 'Tent Followup'),
      (10, '2021-08-01'),
      (11, 'The Adaptation Paper'),
      (12, '2020-06-01'),
      (13, 'primaryClass: cs.LG'),
      (14, 'https://arxiv.org/abs/2010.12345v2'),
      (15, 'A & B_Cost'),
      (16, '2018-01-01'),
      (17, 'https://example.com/a_b'),
      (18, '10.1000/abc'),
      (19, 'Duplicate Study'),
      (20, '2017-05-01'),
      (21, 'Child Only Paper'),
      (22, '2019-03-01'),
      (23, 'CVPR'),
      (24, 'Gamma Paper'),
      (25, '2015-01-01'),
      (26, 'Full Text PDF'),
      (27, 'https://example.com/ignore-me'),
      (28, 'Example Page'),
      (29, 'https://notes.example/page');
    INSERT INTO itemData VALUES
      (1, 1, 1), (1, 2, 2), (1, 3, 3), (1, 4, 4), (1, 5, 5), (1, 6, 6), (1, 7, 7), (1, 8, 8),
      (2, 1, 9), (2, 2, 10), (2, 9, 23),
      (3, 1, 11), (3, 2, 12), (3, 3, 13), (3, 6, 14),
      (4, 1, 15), (4, 2, 16), (4, 6, 17), (4, 5, 18), (4, 8, 8),
      (5, 1, 19), (5, 2, 20),
      (6, 1, 21), (6, 2, 22),
      (7, 1, 24), (7, 2, 25),
      (10, 1, 26), (10, 6, 27),
      (14, 1, 28), (14, 6, 29);
    INSERT INTO settings VALUES ('account', 'userID', '21042402');
    """
}
