import AppKit
import CoreGraphics
import Foundation
import GRDB
@testable import QuilloreCore

struct BlobSyncBox {
    var root: URL
    var store: LibraryStore
    var blobs: URL
    var blobStore: LocalBlobStore
}

enum BlobSyncFixture {
    static func make() throws -> BlobSyncBox {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-blob-\(UUID().uuidString)", isDirectory: true)
        let blobs = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-blobs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try LibraryStore(vaultRoot: root)
        let blobStore = try LocalBlobStore(directory: blobs)
        return BlobSyncBox(root: root, store: store, blobs: blobs, blobStore: blobStore)
    }

    static func folder(key: String, title: String = "Paper") -> String {
        VaultPath.libraryFolderRelativePath(year: 2024, firstAuthorLastName: nil, title: title, zoteroKey: key)
    }

    @discardableResult
    static func addItem(
        _ box: BlobSyncBox,
        itemKey: String,
        attachmentKey: String,
        title: String = "Paper",
        text: String = "QUILLORETOKEN entropy minimization",
        localState: String = "present",
        sha256: String? = nil,
        remoteBackend: String? = nil,
        remoteObjectKey: String? = nil,
        remoteEtag: String? = nil,
        linkMode: String = "linked_url",
        citeKey: String? = nil,
        lastAccessed: Int64? = nil,
        writeFile: Bool = true
    ) throws -> URL {
        let folder = folder(key: itemKey, title: title)
        let relative = folder + "/paper.pdf"
        let url = try VaultLayout(root: box.root).url(relativePath: relative)
        if writeFile {
            try writePDF(at: url, pages: [text])
        }
        let digest = writeFile ? try ContentHash.sha256Hex(file: url) : sha256
        try box.store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year, cite_key,
                    folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES (?, 'conferencePaper', ?, '[]', 2024, ?, ?, '{}', 1, 1)
                """,
                arguments: [itemKey, title, citeKey, folder]
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes,
                    local_state, remote_backend, remote_object_key, remote_etag, zotero_link_mode,
                    last_accessed_at, updated_at
                ) VALUES (?, ?, 'paper.pdf', 'application/pdf', ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)
                """,
                arguments: [
                    attachmentKey,
                    itemKey,
                    relative,
                    sha256 ?? digest,
                    writeFile ? try AttachmentBytes.fileSize(url) : nil,
                    localState,
                    remoteBackend,
                    remoteObjectKey,
                    remoteEtag,
                    linkMode,
                    lastAccessed,
                ]
            )
        }
        return url
    }

    static func attachment(_ box: BlobSyncBox, key: String) throws -> Row {
        try box.store.database.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM attachments WHERE zotero_key = ?", arguments: [key]) else {
                throw TestFailure("missing attachment \(key)")
            }
            return row
        }
    }

    static func writePDF(at url: URL, pages: [String]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            throw TestFailure("pdf context")
        }
        for page in pages {
            context.beginPDFPage(nil)
            let line = NSAttributedString(
                string: page,
                attributes: [.font: NSFont.systemFont(ofSize: 12)]
            )
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            line.draw(in: CGRect(x: 36, y: 36, width: 540, height: 720))
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
        try (data as Data).write(to: url)
    }

    static func symlinks(under root: URL) -> [String] {
        let collections = root.appendingPathComponent("collections", isDirectory: true)
        guard FileManager.default.fileExists(atPath: collections.path(percentEncoded: false)) else { return [] }
        var found: [String] = []
        if let enumerator = FileManager.default.enumerator(at: collections, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator {
                if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path(percentEncoded: false))) != nil {
                    found.append(url.path(percentEncoded: false))
                }
            }
        }
        return found
    }
}

struct TestFailure: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

final class CountingBlobStore: BlobStore, @unchecked Sendable {
    let base: LocalBlobStore
    var rejectPutKey: String?
    private let lock = NSLock()
    private(set) var gets = 0

    init(_ base: LocalBlobStore) { self.base = base }
    var backendKind: String { base.backendKind }
    func healthCheck() async throws { try await base.healthCheck() }
    func stat(objectKey: String, providerId: String?) async throws -> BlobDescriptor? {
        try await base.stat(objectKey: objectKey, providerId: providerId)
    }
    func put(localURL: URL, objectKey: String, contentType: String, sha256: String, onProgress: (@Sendable (BlobTransferProgress) -> Void)?) async throws -> BlobDescriptor {
        if objectKey == rejectPutKey {
            throw BlobStoreError.io("rejected")
        }
        return try await base.put(localURL: localURL, objectKey: objectKey, contentType: contentType, sha256: sha256, onProgress: onProgress)
    }
    func get(objectKey: String, providerId: String?, to localURL: URL, onProgress: (@Sendable (BlobTransferProgress) -> Void)?) async throws -> BlobDescriptor {
        recordGet()
        try await Task.sleep(nanoseconds: 80_000_000)
        return try await base.get(objectKey: objectKey, providerId: providerId, to: localURL, onProgress: onProgress)
    }

    private func recordGet() {
        lock.lock()
        gets += 1
        lock.unlock()
    }
    func move(from oldKey: String, providerId: String?, to newKey: String) async throws -> BlobDescriptor {
        try await base.move(from: oldKey, providerId: providerId, to: newKey)
    }
    func delete(objectKey: String, providerId: String?) async throws {
        try await base.delete(objectKey: objectKey, providerId: providerId)
    }
    func list(prefix: String) async throws -> [BlobDescriptor] {
        try await base.list(prefix: prefix)
    }
}

struct UnitEmbedder: TextEmbedder {
    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] { [1, 0, 0, 0] }
}

final class ExplodingTransport: HTTPTransport, @unchecked Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        throw TestFailure("unexpected \(request.method) \(request.url.absoluteString)")
    }
}
