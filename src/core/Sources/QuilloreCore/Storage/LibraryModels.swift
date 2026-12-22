import Foundation

public enum LibraryError: Error, Equatable, Sendable, CustomStringConvertible {
    case vaultUnspecified
    case vaultNotFound(String)
    case databaseNotFound(String)
    case itemNotFound(String)
    case collectionNotFound(String)
    case ambiguousCollection(query: String, candidates: [String])
    case invalidArgument(String)

    public var exitCode: Int32 {
        switch self {
        case .vaultUnspecified, .invalidArgument, .ambiguousCollection:
            return 2
        case .itemNotFound, .collectionNotFound:
            return 4
        case .vaultNotFound, .databaseNotFound:
            return 1
        }
    }

    public var description: String {
        switch self {
        case .vaultUnspecified:
            return "Pass --vault, or set vaultRoot in ~/.config/quillore/config.json"
        case .vaultNotFound(let path):
            return "Vault not found: \(path)"
        case .databaseNotFound(let path):
            return "Library database not found: \(path)"
        case .itemNotFound(let id):
            return "Item not found: \(id)"
        case .collectionNotFound(let name):
            return "Collection not found: \(name)"
        case .ambiguousCollection(let query, let candidates):
            return "Collection name is ambiguous: \(query)\n" + candidates.map { "  \($0)" }.joined(separator: "\n")
        case .invalidArgument(let message):
            return message
        }
    }
}

public struct LibraryCreator: Sendable, Equatable {
    public var firstName: String
    public var lastName: String
    public var name: String
    public var creatorType: String

    public init(firstName: String, lastName: String, name: String, creatorType: String) {
        self.firstName = firstName
        self.lastName = lastName
        self.name = name
        self.creatorType = creatorType
    }

    public var displayName: String {
        if !name.isEmpty { return name }
        return [firstName, lastName].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Last name, or the single-field name when Zotero stored only one field.
    public var familyName: String {
        if !lastName.isEmpty { return lastName }
        if !name.isEmpty { return name }
        return firstName
    }

    static func parse(_ json: String) -> [LibraryCreator] {
        guard let data = json.data(using: .utf8),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return rows.map { row in
            LibraryCreator(
                firstName: row["firstName"] as? String ?? "",
                lastName: row["lastName"] as? String ?? "",
                name: row["name"] as? String ?? "",
                creatorType: row["creatorType"] as? String ?? "author"
            )
        }
    }

    static func jsonText(_ creators: [LibraryCreator]) throws -> String {
        let rows: [[String: String]] = creators.map { creator in
            if !creator.name.isEmpty && creator.firstName.isEmpty && creator.lastName.isEmpty {
                return ["creatorType": creator.creatorType, "name": creator.name]
            }
            var row = [
                "creatorType": creator.creatorType,
                "firstName": creator.firstName,
                "lastName": creator.lastName,
            ]
            if !creator.name.isEmpty {
                row["name"] = creator.name
            }
            return row
        }
        let data = try StableJSON.data(from: rows, pretty: false)
        return String(decoding: data, as: UTF8.self)
    }

    func jsonObject() -> [String: Any] {
        var object: [String: Any] = [
            "creatorType": creatorType,
            "firstName": firstName,
            "lastName": lastName,
        ]
        if !name.isEmpty {
            object["name"] = name
        }
        return object
    }
}

public struct CollectionNode: Sendable, Equatable {
    public var key: String
    public var name: String
    public var path: String
    public var directCount: Int
    public var descendantCount: Int
    public var children: [CollectionNode]

    public init(key: String, name: String, path: String, directCount: Int, descendantCount: Int, children: [CollectionNode]) {
        self.key = key
        self.name = name
        self.path = path
        self.directCount = directCount
        self.descendantCount = descendantCount
        self.children = children
    }

    public func jsonObject() -> [String: Any] {
        [
            "children": children.map { $0.jsonObject() },
            "descendant_count": descendantCount,
            "direct_count": directCount,
            "key": key,
            "name": name,
            "path": path,
        ]
    }
}

public struct CollectionTree: Sendable, Equatable {
    public var collections: [CollectionNode]
    public var unfiled: Int

    public init(collections: [CollectionNode], unfiled: Int) {
        self.collections = collections
        self.unfiled = unfiled
    }

    public func jsonObject() -> [String: Any] {
        [
            "collections": collections.map { $0.jsonObject() },
            "unfiled": unfiled,
        ]
    }
}

public struct ItemSummary: Sendable, Equatable {
    public var itemKey: String
    public var citeKey: String?
    public var title: String
    public var year: Int?
    public var itemType: String
    public var firstAuthor: String?
    public var collections: [String]
    public var tags: [String]
    public var hasPDF: Bool

    public func jsonObject() -> [String: Any] {
        [
            "cite_key": StableJSON.value(citeKey),
            "collections": collections,
            "first_author": StableJSON.value(firstAuthor),
            "has_pdf": hasPDF,
            "item_key": itemKey,
            "item_type": itemType,
            "tags": tags,
            "title": title,
            "year": StableJSON.value(year),
        ]
    }
}

public struct ItemList: Sendable, Equatable {
    public var items: [ItemSummary]

    public var count: Int { items.count }

    public func jsonObject() -> [String: Any] {
        [
            "count": items.count,
            "items": items.map { $0.jsonObject() },
        ]
    }
}

public struct AttachmentDetail: Sendable, Equatable {
    public var key: String
    public var filename: String
    public var contentType: String
    public var path: String?
    public var localState: String
    public var sizeBytes: Int64?
    public var pageCount: Int?
    public var sha256: String?
    public var title: String?
    public var url: String?
    public var linkMode: String
    public var remoteBackend: String?
    public var annotationCount: Int

    public func jsonObject() -> [String: Any] {
        [
            "annotation_count": annotationCount,
            "content_type": contentType,
            "filename": filename,
            "key": key,
            "link_mode": linkMode,
            "local_state": localState,
            "page_count": StableJSON.value(pageCount),
            "path": StableJSON.value(path),
            "remote_backend": StableJSON.value(remoteBackend),
            "sha256": StableJSON.value(sha256),
            "size_bytes": StableJSON.value(sizeBytes),
            "title": StableJSON.value(title),
            "url": StableJSON.value(url),
        ]
    }
}

public struct ItemDetail: Sendable, Equatable {
    public var itemKey: String
    public var citeKey: String?
    public var itemType: String
    public var title: String
    public var creators: [LibraryCreator]
    public var year: Int?
    public var date: String?
    public var venue: String?
    public var publisher: String? = nil
    public var pages: String? = nil
    public var volume: String? = nil
    public var issue: String? = nil
    public var place: String? = nil
    public var proceedingsTitle: String? = nil
    public var conferenceName: String? = nil
    public var doi: String?
    public var arxivID: String?
    public var url: String?
    public var abstract: String?
    public var folderPath: String
    public var pdfPath: String?
    public var attachments: [AttachmentDetail]
    public var collections: [String]
    public var tags: [String]
    public var noteCount: Int
    public var noteKeys: [String]
    public var annotationCount: Int
    public var syncState: String

    public func jsonObject() -> [String: Any] {
        [
            "abstract": StableJSON.value(abstract),
            "annotations": ["count": annotationCount],
            "arxiv_id": StableJSON.value(arxivID),
            "attachments": attachments.map { $0.jsonObject() },
            "cite_key": StableJSON.value(citeKey),
            "collections": collections,
            "conference_name": StableJSON.value(conferenceName),
            "creators": creators.map { $0.jsonObject() },
            "date": StableJSON.value(date),
            "deep_link": QuilloreDeepLink.open(itemKey: itemKey).urlString,
            "doi": StableJSON.value(doi),
            "folder_path": folderPath,
            "issue": StableJSON.value(issue),
            "item_key": itemKey,
            "item_type": itemType,
            "notes": ["count": noteCount, "keys": noteKeys],
            "pages": StableJSON.value(pages),
            "pdf_path": StableJSON.value(pdfPath),
            "place": StableJSON.value(place),
            "proceedings_title": StableJSON.value(proceedingsTitle),
            "publisher": StableJSON.value(publisher),
            "sync_state": syncState,
            "tags": tags,
            "title": title,
            "url": StableJSON.value(url),
            "venue": StableJSON.value(venue),
            "volume": StableJSON.value(volume),
            "year": StableJSON.value(year),
        ]
    }
}

public struct OrganizeResult: Sendable, Equatable {
    public var collections: [String]
    public var tags: [String]
    public var changed: Bool

    public func jsonObject() -> [String: Any] {
        [
            "changed": changed,
            "collections": collections,
            "tags": tags,
        ]
    }
}

public struct NoteRecord: Sendable, Equatable {
    public var key: String
    public var title: String?
    public var markdown: String
    public var updatedAt: Int64
    public var syncState: String

    public func jsonObject() -> [String: Any] {
        [
            "key": key,
            "markdown": markdown,
            "sync_state": syncState,
            "title": StableJSON.value(title),
            "updated_at": updatedAt,
        ]
    }
}

public struct NoteDocument: Sendable, Equatable {
    public var itemKey: String
    public var notes: [NoteRecord]
    public var fileText: String

    public func jsonObject() -> [String: Any] {
        [
            "item_key": itemKey,
            "notes": notes.map { $0.jsonObject() },
        ]
    }
}

/// One collection in the app snapshot. `parentKey` is null for a root.
public struct AppCollection: Encodable, Sendable, Equatable {
    public var key: String
    public var name: String
    public var parentKey: String?

    public init(key: String, name: String, parentKey: String?) {
        self.key = key
        self.name = name
        self.parentKey = parentKey
    }

    public func jsonObject() -> [String: Any] {
        [
            "key": key,
            "name": name,
            "parentKey": StableJSON.value(parentKey),
        ]
    }
}

/// One attachment in the app snapshot. Field names match `WebApp/src/types.ts`.
public struct AppAttachment: Encodable, Sendable, Equatable {
    public var key: String
    public var title: String
    public var filename: String?
    public var contentType: String
    public var linkMode: String
    public var localState: String
    public var remoteBackend: String?
    public var url: String?
    public var sizeBytes: Int64?
    public var pageCount: Int?
    public var annotationCount: Int
    public var lastReadPage: Int? = nil
    public var lastReadScale: Double? = nil
    public var lastReadZoomMode: String? = nil
    public var lastReadDestY: Double? = nil
    public var autoCrop: Bool? = nil

    public func jsonObject() -> [String: Any] {
        [
            "annotationCount": annotationCount,
            "autoCrop": StableJSON.value(autoCrop),
            "contentType": contentType,
            "filename": StableJSON.value(filename),
            "key": key,
            "lastReadDestY": StableJSON.value(lastReadDestY),
            "lastReadPage": StableJSON.value(lastReadPage),
            "lastReadScale": StableJSON.value(lastReadScale),
            "lastReadZoomMode": StableJSON.value(lastReadZoomMode),
            "linkMode": linkMode,
            "localState": localState,
            "pageCount": StableJSON.value(pageCount),
            "remoteBackend": StableJSON.value(remoteBackend),
            "sizeBytes": jsonInteger(sizeBytes),
            "title": title,
            "url": StableJSON.value(url),
        ]
    }
}

/// One note in the app snapshot. `updatedAt` is a UTC `yyyy-MM-dd` date.
/// Full `markdown` is omitted from initial snapshots (nil) and fetched on demand via `notes.get`.
public struct AppNote: Encodable, Sendable, Equatable {
    public var key: String
    public var title: String
    public var markdown: String? = nil
    public var preview: String = ""
    public var updatedAt: String

    public init(
        key: String,
        title: String,
        markdown: String? = nil,
        preview: String = "",
        updatedAt: String
    ) {
        self.key = key
        self.title = title
        self.markdown = markdown
        self.preview = preview
        self.updatedAt = updatedAt
    }

    public func jsonObject() -> [String: Any] {
        var object: [String: Any] = [
            "key": key,
            "preview": preview,
            "title": title,
            "updatedAt": updatedAt,
        ]
        if let markdown {
            object["markdown"] = markdown
        }
        return object
    }
}

/// Full note payload returned by `notes.get`.
public struct AppNoteDetail: Codable, Sendable, Equatable {
    public var key: String
    public var itemKey: String
    public var title: String
    public var markdown: String
    public var preview: String
    public var updatedAt: String

    public init(
        key: String,
        itemKey: String,
        title: String,
        markdown: String,
        preview: String,
        updatedAt: String
    ) {
        self.key = key
        self.itemKey = itemKey
        self.title = title
        self.markdown = markdown
        self.preview = preview
        self.updatedAt = updatedAt
    }
}

/// Targeted incremental delta returned by mutation endpoints.
public struct AppLibraryDelta: Encodable, Sendable, Equatable {
    public var upsertItems: [AppLibraryItem]?
    public var removeItemKeys: [String]?
    public var upsertCollections: [AppCollection]?
    public var removeCollectionKeys: [String]?

    public init(
        upsertItems: [AppLibraryItem]? = nil,
        removeItemKeys: [String]? = nil,
        upsertCollections: [AppCollection]? = nil,
        removeCollectionKeys: [String]? = nil
    ) {
        self.upsertItems = upsertItems
        self.removeItemKeys = removeItemKeys
        self.upsertCollections = upsertCollections
        self.removeCollectionKeys = removeCollectionKeys
    }
}

/// One top-level item in the app snapshot.
/// `recent` is true when an attachment was opened in the last 30 days.
/// `lastOpenedAt`, `createdAt`, and `updatedAt` are Unix timestamps in milliseconds, or nil.
public struct AppLibraryItem: Encodable, Sendable, Equatable {
    public var key: String
    public var title: String
    public var authors: [String]
    public var year: Int
    public var venue: String
    public var kind: String
    public var doi: String?
    public var arxiv: String?
    public var abstract: String
    public var tags: [String]
    public var collectionKeys: [String]
    public var attachments: [AppAttachment]
    public var notes: [AppNote]
    public var recent: Bool
    public var lastOpenedAt: Int64?
    public var url: String?
    public var dateRaw: String?
    public var publisher: String?
    public var pages: String?
    public var volume: String?
    public var issue: String?
    public var proceedingsTitle: String?
    public var conferenceName: String?
    public var place: String?
    public var createdAt: Int64?
    public var updatedAt: Int64?
    public var starred: Bool = false
    public var readStatus: String? = nil
    public var effectiveReadStatus: String = "inbox"
    public var trashedAt: Int64? = nil
    public var coverAnnotationKey: String? = nil
    public var primaryAttachmentKey: String? = nil

    public func jsonObject() -> [String: Any] {
        [
            "abstract": abstract,
            "arxiv": StableJSON.value(arxiv),
            "attachments": attachments.map { $0.jsonObject() },
            "authors": authors,
            "collectionKeys": collectionKeys,
            "conferenceName": StableJSON.value(conferenceName),
            "coverAnnotationKey": StableJSON.value(coverAnnotationKey),
            "createdAt": jsonInteger(createdAt),
            "dateRaw": StableJSON.value(dateRaw),
            "doi": StableJSON.value(doi),
            "effectiveReadStatus": effectiveReadStatus,
            "issue": StableJSON.value(issue),
            "key": key,
            "kind": kind,
            "lastOpenedAt": jsonInteger(lastOpenedAt),
            "notes": notes.map { $0.jsonObject() },
            "pages": StableJSON.value(pages),
            "place": StableJSON.value(place),
            "primaryAttachmentKey": StableJSON.value(primaryAttachmentKey),
            "proceedingsTitle": StableJSON.value(proceedingsTitle),
            "publisher": StableJSON.value(publisher),
            "readStatus": StableJSON.value(readStatus),
            "recent": recent,
            "starred": starred,
            "tags": tags,
            "title": title,
            "trashedAt": jsonInteger(trashedAt),
            "updatedAt": jsonInteger(updatedAt),
            "url": StableJSON.value(url),
            "venue": venue,
            "volume": StableJSON.value(volume),
            "year": year,
        ]
    }
}

/// `rel_path` and `local_state` for one attachment, used by `quillore://pdf`.
public struct PDFAttachmentLocation: Sendable, Equatable {
    public var relativePath: String
    public var localState: String
}

/// The whole library, small enough to send in one bridge response.
public struct AppLibrarySnapshot: Sendable, Equatable {
    public var vaultRoot: String
    public var collections: [AppCollection]
    public var items: [AppLibraryItem]

    public func jsonObject() -> [String: Any] {
        [
            "collections": collections.map { $0.jsonObject() },
            "items": items.map { $0.jsonObject() },
            "vaultRoot": vaultRoot,
        ]
    }

    public func jsonData() throws -> Data {
        try StableJSON.data(from: jsonObject(), pretty: false)
    }
}

private func jsonInteger(_ value: Int64?) -> Any {
    guard let value else { return NSNull() }
    return NSNumber(value: value)
}
